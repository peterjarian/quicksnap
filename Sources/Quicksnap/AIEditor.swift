import Foundation

/// Turns a natural-language edit instruction into `EditOp`s by asking a small model
/// through the user's own `claude` or `codex` CLI (their existing login, no API key).
enum AIEditor {
    enum AIError: LocalizedError {
        case cliNotFound(String), failed(String), badOutput(String), timedOut
        var errorDescription: String? {
            switch self {
            case .cliNotFound(let name):
                return "Couldn't find the `\(name)` CLI. Install it or set its path in Settings."
            case .failed(let m): return m
            case .badOutput(let m): return "The model's reply wasn't usable: \(m)"
            case .timedOut: return "The model took too long (over 90s)."
            }
        }
    }

    struct Media {
        var jpegs: [Data]
        /// Describes the media to the model, e.g. "Screenshot, 3024x1964 px."
        var description: String
        var isVideo: Bool
    }

    // MARK: Prompt

    private static let imageRules = """
    You are the edit engine of a screenshot tool. You get a screenshot and an instruction. \
    You cannot draw; you only output edit operations, which the app applies.
    Coordinates are normalized 0..1 relative to the image as given, origin at the TOP-LEFT. \
    x,y = top-left corner of a region, w,h = its size. Locate the exact element the user means \
    and include a small margin around it.
    Operations:
    - crop: keep only region x,y,w,h.
    - blur: blur region x,y,w,h (to hide text or details).
    - redact: cover region x,y,w,h with a solid black box.
    - highlight: draw a red rectangle around region x,y,w,h.
    - rotate: value = degrees clockwise (90, 180 or 270).
    - scale: value = resize factor (0.5 = half size).
    All region coordinates refer to the ORIGINAL image, even if you also crop. The app applies \
    blur/redact/highlight first, then crop, then rotate, then scale.
    Set every unused numeric field to 0. message = one short sentence saying what you did, \
    or why you couldn't (with ops empty).
    """

    private static let videoRules = """
    You are the edit engine of a screen-recording tool. You get frames sampled from a video \
    (timestamps listed) and an instruction. You only output edit operations, which the app applies.
    Coordinates are normalized 0..1 relative to the frame, origin at the TOP-LEFT.
    Operations:
    - crop: keep only region x,y,w,h for the whole video.
    - trim: keep only the part from start to end (seconds).
    - scale: value = resize factor (0.5 = half size).
    Blur, redact, highlight and rotate are not supported for videos; say so in message.
    Set every unused numeric field to 0. message = one short sentence saying what you did, \
    or why you couldn't (with ops empty).
    """

    private static let schema = """
    {"type":"object","additionalProperties":false,"required":["message","ops"],"properties":{\
    "message":{"type":"string"},\
    "ops":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["type","x","y","w","h","value","start","end"],"properties":{\
    "type":{"type":"string","enum":["crop","blur","redact","highlight","rotate","scale","trim"]},\
    "x":{"type":"number"},"y":{"type":"number"},"w":{"type":"number"},"h":{"type":"number"},\
    "value":{"type":"number"},"start":{"type":"number"},"end":{"type":"number"}}}}}}
    """

    // MARK: Entry point

    static func plan(instruction: String, media: Media, settings: Settings) async throws -> EditPlan {
        let provider = settings.provider
        let model = settings.model
        let binary = try resolveBinary(provider.binaryName, override: settings.pathOverride(for: provider))
        let rules = media.isVideo ? videoRules : imageRules
        let userText = "\(media.description)\nInstruction: \(instruction)"
        switch provider {
        case .claude:
            return try await runClaude(binary: binary, model: model, system: rules, text: userText, jpegs: media.jpegs)
        case .codex:
            return try await runCodex(binary: binary, model: model, text: rules + "\n\n" + userText, jpegs: media.jpegs)
        }
    }

    private static func runClaude(binary: String, model: String, system: String, text: String, jpegs: [Data]) async throws -> EditPlan {
        var content: [[String: Any]] = jpegs.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
        content.append(["type": "text", "text": text])
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var stdin = try JSONSerialization.data(withJSONObject: message)
        stdin.append(0x0A)

        let args = [
            "-p", "--model", model,
            "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--tools", "", "--strict-mcp-config", "--no-session-persistence",
            "--system-prompt", system,
            "--json-schema", schema,
        ]
        let result = try await run(binary, args, stdin: stdin, cwd: scratchDirectory())
        var lastError: String?
        for line in result.stdout.split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "result" else { continue }
            if obj["is_error"] as? Bool == true {
                lastError = obj["result"] as? String ?? "Claude returned an error."
                continue
            }
            if let structured = obj["structured_output"],
               let data = try? JSONSerialization.data(withJSONObject: structured),
               let plan = try? JSONDecoder().decode(EditPlan.self, from: data) {
                return plan
            }
            if let text = obj["result"] as? String { return try decodePlan(text) }
        }
        throw AIError.failed(lastError ?? failureText("claude", result))
    }

    private static func runCodex(binary: String, model: String, text: String, jpegs: [Data]) async throws -> EditPlan {
        let dir = scratchDirectory()
        let schemaURL = dir.appendingPathComponent("schema.json")
        let outURL = dir.appendingPathComponent("out.json")
        try schema.data(using: .utf8)!.write(to: schemaURL)
        var args = [
            "exec", "--ephemeral", "--skip-git-repo-check", "-s", "read-only",
            "-m", model, "-c", "model_reasoning_effort=\"low\"",
            "--output-schema", schemaURL.path, "-o", outURL.path,
        ]
        for (i, jpeg) in jpegs.enumerated() {
            let url = dir.appendingPathComponent("frame\(i).jpg")
            try jpeg.write(to: url)
            args += ["-i", url.path]
        }
        // `-i` takes multiple values, so end option parsing before the prompt.
        args += ["--", text]
        let result = try await run(binary, args, stdin: nil, cwd: dir)
        guard let data = try? Data(contentsOf: outURL), let out = String(data: data, encoding: .utf8),
              !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIError.failed(failureText("codex", result))
        }
        return try decodePlan(out)
    }

    private static func decodePlan(_ text: String) throws -> EditPlan {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}") { s = String(s[a...b]) }
        guard let data = s.data(using: .utf8), let plan = try? JSONDecoder().decode(EditPlan.self, from: data) else {
            throw AIError.badOutput(String(text.prefix(200)))
        }
        return plan
    }

    private static func failureText(_ name: String, _ r: ProcessResult) -> String {
        let err = String(data: r.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tail = err.split(separator: "\n").suffix(3).joined(separator: " ")
        return "\(name) failed (exit \(r.status))" + (tail.isEmpty ? "." : ": \(tail)")
    }

    private static func scratchDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Quicksnap/ai-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Finding the CLIs

    /// Apps launched from Finder don't inherit the shell PATH, so read it from a login shell once.
    private static let loginPATH: String = {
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

    static func resolveBinary(_ name: String, override: String) throws -> String {
        let fm = FileManager.default
        let custom = NSString(string: override.trimmingCharacters(in: .whitespaces)).expandingTildeInPath
        if !custom.isEmpty {
            if fm.isExecutableFile(atPath: custom) { return custom }
            throw AIError.cliNotFound(custom)
        }
        for dir in loginPATH.split(separator: ":") {
            let path = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: path) { return path }
        }
        throw AIError.cliNotFound(name)
    }

    /// Path and `--version` output, for the Settings "Test" button.
    static func check(_ provider: AIProvider, settings: Settings) async -> String {
        do {
            let bin = try resolveBinary(provider.binaryName, override: settings.pathOverride(for: provider))
            let r = try await run(bin, ["--version"], stdin: nil, cwd: scratchDirectory(), timeout: 15)
            let v = String(data: r.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "✓ \(bin)  \(v)"
        } catch {
            return "✗ \(error.localizedDescription)"
        }
    }

    // MARK: Process

    struct ProcessResult {
        var stdout: Data
        var stderr: Data
        var status: Int32
    }

    static func run(_ binary: String, _ args: [String], stdin: Data?, cwd: URL, timeout: TimeInterval = 90) async throws -> ProcessResult {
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
                if timedOut {
                    continuation.resume(throwing: AIError.timedOut)
                } else {
                    continuation.resume(returning: ProcessResult(stdout: outData, stderr: errData, status: p.terminationStatus))
                }
            }
        }
    }
}
