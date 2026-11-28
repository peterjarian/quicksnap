import Foundation

/// Finds and runs ffmpeg for the AI-edit MCP server's `ffmpeg` tool.
///
/// ffmpeg is never run through a shell. The model only supplies a filtergraph and extra
/// output options; QuickSnap adds the input, the output path and the safety flags, and
/// checks every argument so files stay inside the session folder.
enum FFmpeg {
    struct Failure: Error { let message: String }

    // MARK: Locating

    /// A bundled `QuickSnap.app/Contents/Resources/ffmpeg` first, then `searchPath`
    /// (pass `AIEditor.loginPATH` from the app; the MCP server uses its own PATH).
    static func locate(searchPath: String? = nil) -> String? {
        let fm = FileManager.default
        if let bundled = Bundle.main.path(forResource: "ffmpeg", ofType: nil), fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let env = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let fallback = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin"
        for dir in [searchPath ?? env, fallback].joined(separator: ":").split(separator: ":") {
            let path = "\(dir)/ffmpeg"
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    // MARK: Argument checks

    /// Options the model may not pass: we set them, or they read/write files we don't control.
    private static let bannedOptions: Set<String> = [
        "-i", "-y", "-n", "-nostdin", "-stdin", "-filter_complex_script", "-filter_script", "-/filter_complex",
        "-attach", "-dump_attachment", "-protocol_whitelist", "-protocol_blacklist", "-safe", "-progress",
        "-vstats_file", "-passlogfile", "-report", "-sdp_file", "-init_hw_device", "-filter_hw_device",
    ]

    /// Protocols that reach outside the session folder (`pipe:1` would write over our MCP stdout).
    private static let protocolPattern = try! NSRegularExpression(
        pattern: #"(^|[^A-Za-z0-9_])(pipe|fd|tcp|udp|rtp|srtp?|https?|rtmp\w*|ftp|sftp|tls|unix|concatf?|subfile|data|crypto|cache|async|file|gopher|icecast|mmsh|mmst|zmq|ipfs|ipns|smb|libssh|bluray|android_content|tee):"#,
        options: [.caseInsensitive])
    /// A path value that starts at / or ~, e.g. `fontfile=/etc/x` or `'~/x'`.
    private static let absolutePattern = try! NSRegularExpression(pattern: #"(^|[=:'",;\[\s])\s*[/~]"#)
    /// Filters that open files or streams by themselves.
    private static let fileFilterPattern = try! NSRegularExpression(pattern: #"(^|[^A-Za-z0-9_])a?movie\s*="#)

    static func check(_ s: String) throws {
        func matches(_ re: NSRegularExpression) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        if s.contains("..") { throw Failure(message: "`..` isn't allowed: files must stay in the working folder (\(s)).") }
        if s.contains("://") || matches(protocolPattern) {
            throw Failure(message: "URLs and protocols aren't allowed; only the current file is available (\(s)).")
        }
        if matches(absolutePattern) { throw Failure(message: "Absolute paths aren't allowed (\(s)).") }
        if matches(fileFilterPattern) { throw Failure(message: "The movie/amovie filters aren't allowed; there's only one input.") }
        if bannedOptions.contains(s.lowercased()) || s.hasPrefix("-/") {
            throw Failure(message: "\(s) isn't allowed; QuickSnap sets the input, output and these flags itself.")
        }
    }

    // MARK: Running

    /// Video encoder settings appended when the model doesn't choose a codec itself.
    static func defaultVideoCodec(_ ffmpeg: String) -> [String] {
        let r = try? run(ffmpeg, ["-hide_banner", "-encoders"], cwd: FileManager.default.temporaryDirectory, timeout: 10, captureStdout: true)
        if let out = r?.stdout, out.contains(" libx264 ") {
            return ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p"]
        }
        // LGPL builds have no libx264; VideoToolbox is always there on macOS.
        return ["-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p"]
    }

    /// Builds the full argument list (`videoCodec` non-nil for video sessions) for one edit: `-i input [-filter_complex filter] args... output`.
    static func editArguments(input: String, output: String, filter: String?, args: [String],
                              videoCodec: [String]?) throws -> [String] {
        if let filter { try check(filter) }
        for a in args { try check(a) }
        var out = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-protocol_whitelist", "file", "-i", input]
        if let filter, !filter.trimmingCharacters(in: .whitespaces).isEmpty { out += ["-filter_complex", filter] }
        out += args
        let lower = Set(args.map { $0.lowercased() })
        if let videoCodec {
            if lower.isDisjoint(with: ["-c", "-codec", "-c:v", "-vcodec", "-codec:v"]) { out += videoCodec }
            if lower.isDisjoint(with: ["-c", "-codec", "-c:a", "-acodec", "-codec:a", "-an"]) { out += ["-c:a", "aac"] }
            if !lower.contains("-movflags") { out += ["-movflags", "+faststart"] }
        } else if lower.isDisjoint(with: ["-frames:v", "-vframes", "-frames"]) {
            out += ["-frames:v", "1", "-update", "1"]
        }
        out.append(output)
        return out
    }

    struct Result {
        var status: Int32
        var stderr: String
        var stdout: String
        var timedOut: Bool
    }

    /// Runs ffmpeg directly (no shell) in `cwd`, killing it after `timeout` seconds.
    static func run(_ binary: String, _ args: [String], cwd: URL, timeout: TimeInterval = 90, captureStdout: Bool = false) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": cwd.path, "TMPDIR": cwd.path]
        let errPipe = Pipe(), outPipe = Pipe()
        p.standardError = errPipe
        // Never let ffmpeg write to our stdout: that's the MCP channel.
        p.standardOutput = captureStdout ? outPipe : FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { throw Failure(message: "Couldn't start ffmpeg: \(error.localizedDescription)") }
        var timedOut = false
        let killer = DispatchWorkItem {
            guard p.isRunning else { return }
            timedOut = true
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var outData = Data()
        let group = DispatchGroup()
        if captureStdout {
            group.enter()
            DispatchQueue.global().async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        killer.cancel()
        return Result(status: p.terminationStatus, stderr: String(decoding: errData, as: UTF8.self),
                      stdout: String(decoding: outData, as: UTF8.self), timedOut: timedOut)
    }

    /// The last few meaningful lines of ffmpeg's stderr, for a tool error.
    static func tail(_ stderr: String, lines: Int = 8) -> String {
        let all = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return all.suffix(lines).joined(separator: "\n")
    }
}
