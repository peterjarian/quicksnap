import Foundation
import ImageIO

/// Runs a natural-language edit through the user's own `claude` / `codex` CLI or an ACP
/// agent from the registry (their existing login, no API key), which edits with QuickSnap's MCP tools.
enum AIEditor {
    enum AIError: LocalizedError {
        case cliNotFound(AIProvider), pathInvalid(String), notSignedIn(AIProvider), failed(String), badOutput(String), timedOut
        var errorDescription: String? {
            switch self {
            case .cliNotFound(let p) where p.isACP: return "AI edits need \(p.name), which isn't set up yet."
            case .cliNotFound(let p): return "AI edits need \(p.name), which isn't installed."
            case .pathInvalid(let path): return "Nothing runnable at \(path)."
            case .notSignedIn(let p) where p.isACP: return "\(p.name) isn't signed in. Open AI setup to sign in."
            case .notSignedIn(let p): return "\(p.name) isn't signed in. Run `\(p.binaryName)` in Terminal once to sign in."
            case .failed(let m): return m
            case .badOutput: return "The AI's answer didn't make sense. Try rephrasing."
            case .timedOut: return "The AI took over 2.5 minutes and was stopped. Try again."
            }
        }
    }

    struct EditResult {
        /// The edited file, or nil if the model made no changes.
        var output: URL?
        var message: String
        let folder: URL

        /// Removes the edit's temporary folder once the output has been taken.
        func cleanUp() { try? FileManager.default.removeItem(at: folder) }
    }

    // MARK: Entry point

    /// Lets the model edit `input` (a .png or .mp4) through QuickSnap's own MCP tools,
    /// run by the user's `claude` or `codex` CLI.
    static func edit(instruction: String, input: URL, provider: AIProvider, model: String, pathOverride: String) async throws -> EditResult {
        let binary: String
        var acpAgent: ACPAgent?
        if case .acp(let id) = provider {
            guard let agent = ACPRegistry.lookup(id) else { throw AIError.cliNotFound(provider) }
            acpAgent = agent
            binary = try ACPInstaller.launch(for: agent).executable
        } else {
            binary = try resolveBinary(provider, override: pathOverride)
        }
        let isVideo = input.pathExtension.lowercased() != "png"
        let dir = scratchDirectory()
        try FileManager.default.copyItem(at: input, to: dir.appendingPathComponent(isVideo ? "input.mp4" : "input.png"))

        // What the model sees first: the image (or a few frames) at "view" size.
        var jpegs: [Data] = []
        let size: CGSize
        var description: String
        if isVideo {
            let info = try await VideoOps.info(input)
            size = info.size
            let frames = await VideoOps.sampleFrames(input, duration: info.duration)
            jpegs = frames.compactMap { ImageOps.encode(ImageOps.resized($0.1, longEdge: MCPServer.viewEdge), as: .jpeg, quality: 0.8) }
            description = String(format: "Screen recording, %.1fs. Frames attached, in order, at %@.", info.duration,
                                 frames.map { String(format: "%.1fs", $0.0) }.joined(separator: ", "))
        } else {
            guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw AIError.failed("Couldn't read the image.") }
            let small = ImageOps.resized(img, longEdge: MCPServer.viewEdge)
            size = CGSize(width: img.width, height: img.height)
            jpegs = [ImageOps.encode(small, as: .jpeg, quality: 0.8)].compactMap { $0 }
            description = "Screenshot."
        }
        let k = MCPServer.viewScale(size)
        description += String(format: " Shown to you at %.0f×%.0f.\nInstruction: %@",
                              (size.width * k).rounded(), (size.height * k).rounded(), instruction)
        // Every edit runs on ffmpeg, so stop here (before starting the model) if it's missing.
        guard let ffmpeg = FFmpeg.locate(searchPath: loginPATH) else {
            try? FileManager.default.removeItem(at: dir)
            throw AIError.failed("AI edits need ffmpeg, which QuickSnap couldn't find. Install it with `brew install ffmpeg`.")
        }
        let system = MCPServer.instructions(isVideo: isVideo)
        let server = Bundle.main.executablePath ?? CommandLine.arguments[0]
        // The MCP server gets the ffmpeg we found, so both use the same binary.
        let serverArgs = ["--mcp", dir.path, "--ffmpeg", ffmpeg]

        let finalText: String
        do {
        switch provider {
        case .claude:
            finalText = try await runClaude(binary: binary, model: model, system: system, text: description,
                                            jpegs: jpegs, server: server, serverArgs: serverArgs, dir: dir)
        case .codex:
            finalText = try await runCodex(binary: binary, model: model, text: system + "\n\n" + description,
                                           jpegs: jpegs, server: server, serverArgs: serverArgs, dir: dir)
        case .acp:
            // ACP has no system prompt, so the instructions lead the user message.
            finalText = try await ACPSession.edit(agent: acpAgent!, model: model, text: system + "\n\n" + description,
                                                  jpegs: jpegs, server: server, serverArgs: serverArgs, dir: dir)
        }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }

        let fm = FileManager.default
        let out = dir.appendingPathComponent(isVideo ? "output.mp4" : "output.png")
        var message = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = try? Data(contentsOf: dir.appendingPathComponent("result.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let m = obj["message"] as? String {
            message = m
        }
        if message.isEmpty { message = "Done." }
        return EditResult(output: fm.fileExists(atPath: out.path) ? out : nil, message: message, folder: dir)
    }

    private static func runClaude(binary: String, model: String, system: String, text: String, jpegs: [Data],
                                  server: String, serverArgs: [String], dir: URL) async throws -> String {
        var content: [[String: Any]] = jpegs.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
        content.append(["type": "text", "text": text])
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var stdin = try JSONSerialization.data(withJSONObject: message)
        stdin.append(0x0A)
        let mcp = try JSONSerialization.data(withJSONObject: [
            "mcpServers": ["quicksnap": ["command": server, "args": serverArgs]],
        ])
        let args = [
            "-p", "--model", model,
            "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--tools", "", "--strict-mcp-config", "--mcp-config", String(data: mcp, encoding: .utf8)!,
            "--allowedTools", "mcp__quicksnap",
            "--no-session-persistence",
            "--system-prompt", system,
        ]
        let result = try await run(binary, args, stdin: stdin, cwd: dir, stopWhen: finishedFile(dir))
        if result.stoppedEarly { return "" } // the edit's message is in result.json
        var lastError: String?
        for line in result.stdout.split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "result" else { continue }
            if obj["is_error"] as? Bool == true {
                lastError = obj["result"] as? String ?? "Claude returned an error."
                continue
            }
            return obj["result"] as? String ?? ""
        }
        throw classify(.claude, lastError ?? failureText("claude", result))
    }

    private static func runCodex(binary: String, model: String, text: String, jpegs: [Data],
                                 server: String, serverArgs: [String], dir: URL) async throws -> String {
        let outURL = dir.appendingPathComponent("last-message.txt")
        func toml(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var args = [
            "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "-s", "read-only",
            "-m", model, "-c", "model_reasoning_effort=\"low\"",
            "-c", "mcp_servers.quicksnap.command=\(toml(server))",
            "-c", "mcp_servers.quicksnap.args=[\(serverArgs.map(toml).joined(separator: ", "))]",
            "-c", "mcp_servers.quicksnap.default_tools_approval_mode=\"approve\"",
            "-o", outURL.path,
        ]
        for (i, jpeg) in jpegs.enumerated() {
            let url = dir.appendingPathComponent("view\(i).jpg")
            try jpeg.write(to: url)
            args += ["-i", url.path]
        }
        // `-i` takes multiple values, so end option parsing before the prompt.
        args += ["--", text]
        let result = try await run(binary, args, stdin: nil, cwd: dir, stopWhen: finishedFile(dir))
        if let data = try? Data(contentsOf: outURL), let out = String(data: data, encoding: .utf8) {
            return out
        }
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("result.json").path) { return "" }
        throw classify(.codex, failureText("codex", result))
    }

    /// The MCP server writes this when the model finishes an edit. Whatever the model says after
    /// that is never shown, so the CLI is stopped as soon as it appears instead of waiting a turn or two.
    static func finishedFile(_ dir: URL) -> URL { dir.appendingPathComponent("result.json") }

    /// Turns raw CLI failure text into a specific error where we can recognize it.
    private static func classify(_ p: AIProvider, _ text: String) -> AIError {
        let t = text.lowercased()
        let auth = ["/login", "log in", "logged in", "not authenticated", "authentication", "unauthorized", "invalid api key", "401"]
        if auth.contains(where: t.contains) { return .notSignedIn(p) }
        return .failed(text)
    }

    private static func failureText(_ name: String, _ r: ProcessResult) -> String {
        let err = String(data: r.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tail = err.split(separator: "\n").suffix(3).joined(separator: " ")
        return "\(name) failed (exit \(r.status))" + (tail.isEmpty ? "." : ": \(tail)")
    }

    private static func scratchDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quicksnap/ai-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Finding the CLIs

    /// Apps launched from Finder don't inherit the shell PATH, so read it from a login shell once.
    static let loginPATH: String = {
        let fallback = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.bun/bin", "~/.npm-global/bin",
                        "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .map { NSString(string: $0).expandingTildeInPath }.joined(separator: ":")
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-l", "-i", "-c", "printf '__QS__%s__QS__' \"$PATH\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return fallback }
        let deadline = DispatchTime.now() + 5
        DispatchQueue.global().asyncAfter(deadline: deadline) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        guard let r = text.range(of: "__QS__"), let e = text.range(of: "__QS__", range: r.upperBound..<text.endIndex) else {
            return fallback
        }
        return String(text[r.upperBound..<e.lowerBound]) + ":" + fallback
    }()

    /// Call early (off the main thread) so the first edit doesn't wait on the login shell.
    static func prepare() {
        DispatchQueue.global(qos: .utility).async { _ = loginPATH }
    }

    /// Finds a program on the login shell's PATH.
    static func which(_ name: String) -> String? {
        loginPATH.split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func resolveBinary(_ provider: AIProvider, override: String) throws -> String {
        let fm = FileManager.default
        let custom = NSString(string: override.trimmingCharacters(in: .whitespaces)).expandingTildeInPath
        if !custom.isEmpty {
            if fm.isExecutableFile(atPath: custom) { return custom }
            throw AIError.pathInvalid(custom)
        }
        for dir in loginPATH.split(separator: ":") {
            let path = "\(dir)/\(provider.binaryName)"
            if fm.isExecutableFile(atPath: path) { return path }
        }
        throw AIError.cliNotFound(provider)
    }

    /// `--version` output, to confirm the binary actually runs.
    static func version(of binary: String) async throws -> String {
        let r = try await run(binary, ["--version"], stdin: nil, cwd: scratchDirectory(), timeout: 15)
        guard r.status == 0 else { throw AIError.failed(failureText(URL(fileURLWithPath: binary).lastPathComponent, r)) }
        let v = String(data: r.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return v.split(separator: "\n").first.map(String.init) ?? v
    }

    // MARK: Process

    struct ProcessResult {
        var stdout: Data
        var stderr: Data
        var status: Int32
        /// Stopped by us because `stopWhen` appeared, not by its own exit.
        var stoppedEarly = false
    }

    /// `stopWhen`: a file whose appearance means the work is done; the process is then terminated.
    static func run(_ binary: String, _ args: [String], stdin: Data?, cwd: URL, timeout: TimeInterval = 150,
                    stopWhen: URL? = nil) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: binary)
                p.arguments = args
                p.currentDirectoryURL = cwd
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = loginPATH
                // Don't look like a nested Claude Code session if launched from one.
                env.removeValue(forKey: "CLAUDECODE")
                env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
                p.environment = env
                let outPipe = Pipe(), errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe
                let inPipe = stdin != nil ? Pipe() : nil
                p.standardInput = inPipe ?? FileHandle.nullDevice
                do { try p.run() } catch {
                    continuation.resume(throwing: AIError.failed("Couldn't start \(binary): \(error.localizedDescription)"))
                    return
                }
                if let stdin, let inPipe {
                    DispatchQueue.global().async {
                        try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                        try? inPipe.fileHandleForWriting.close()
                    }
                }
                var timedOut = false
                let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let state = NSLock()
                var stoppedEarly = false, exited = false
                if let stopWhen {
                    DispatchQueue.global(qos: .userInitiated).async {
                        while !state.withLock({ exited }) {
                            if FileManager.default.fileExists(atPath: stopWhen.path) {
                                state.withLock { stoppedEarly = true }
                                p.terminate()
                                // A CLI that lingers over its shutdown isn't worth waiting for either.
                                usleep(300_000)
                                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                                return
                            }
                            usleep(20_000)
                        }
                    }
                }

                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                killer.cancel()
                let early = state.withLock { exited = true; return stoppedEarly }
                if timedOut && !early {
                    continuation.resume(throwing: AIError.timedOut)
                } else {
                    continuation.resume(returning: ProcessResult(stdout: outData, stderr: errData, status: p.terminationStatus,
                                                                 stoppedEarly: early))
                }
            }
        }
    }
}
