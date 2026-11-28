import AppKit
import CryptoKit
import Foundation

/// The command that starts an ACP agent (it then speaks JSON-RPC over stdio).
struct ACPLaunch {
    var executable: String
    var args: [String]
    var env: [String: String]
}

// MARK: Installing and launching registry agents

enum ACPInstaller {
    static var agentsDir: URL { ACPRegistry.supportDir.appendingPathComponent("Agents", isDirectory: true) }

    static func installDir(_ a: ACPAgent) -> URL {
        agentsDir.appendingPathComponent(a.id, isDirectory: true).appendingPathComponent(a.version, isDirectory: true)
    }

    private static func binaryPath(_ a: ACPAgent, _ t: ACPAgent.BinaryTarget) -> URL {
        var cmd = t.cmd
        if cmd.hasPrefix("./") { cmd.removeFirst(2) }
        return installDir(a).appendingPathComponent(cmd)
    }

    /// The tool a package agent needs (`npx` / `uvx`), or nil for binaries.
    static func runner(_ a: ACPAgent) -> String? {
        switch a.method {
        case .npx: return "npx"
        case .uvx: return "uvx"
        default: return nil
        }
    }

    /// Ready to launch without a download (binary already installed, or npx/uvx on PATH).
    static func isInstalled(_ a: ACPAgent) -> Bool { (try? launch(for: a)) != nil }

    static func launch(for a: ACPAgent) throws -> ACPLaunch {
        switch a.method {
        case .binary(let t):
            let path = binaryPath(a, t)
            guard FileManager.default.isExecutableFile(atPath: path.path) else { throw AIEditor.AIError.cliNotFound(.acp(a.id)) }
            return ACPLaunch(executable: path.path, args: t.args ?? [], env: t.env ?? [:])
        case .npx(let p):
            guard let npx = AIEditor.which("npx") else { throw AIEditor.AIError.cliNotFound(.acp(a.id)) }
            return ACPLaunch(executable: npx, args: ["-y", p.package] + (p.args ?? []), env: p.env ?? [:])
        case .uvx(let p):
            guard let uvx = AIEditor.which("uvx") else { throw AIEditor.AIError.cliNotFound(.acp(a.id)) }
            return ACPLaunch(executable: uvx, args: [p.package] + (p.args ?? []), env: p.env ?? [:])
        case nil:
            throw AIEditor.AIError.failed("\(a.name) doesn't support macOS.")
        }
    }

    /// Downloads, verifies and unpacks a binary agent. Package agents need no install step.
    static func install(_ a: ACPAgent, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard case .binary(let t) = a.method else { return }
        guard let url = URL(string: t.archive) else { throw AIEditor.AIError.failed("Bad download link for \(a.name).") }
        let fm = FileManager.default
        let staging = agentsDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let archive = staging.appendingPathComponent(url.lastPathComponent)
        try await Downloader.download(url, to: archive, progress: progress)

        if let expected = t.sha256?.lowercased() {
            let data = try Data(contentsOf: archive, options: .alwaysMapped)
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw AIEditor.AIError.failed("\(a.name)'s download didn't match its checksum.") }
        }

        let out = staging.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".zip") {
            try run("/usr/bin/ditto", ["-x", "-k", archive.path, out.path])
        } else if [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".tar"].contains(where: name.hasSuffix) {
            try run("/usr/bin/tar", ["-xf", archive.path, "-C", out.path])
        } else {
            var cmd = t.cmd
            if cmd.hasPrefix("./") { cmd.removeFirst(2) }
            try fm.moveItem(at: archive, to: out.appendingPathComponent(cmd))
        }

        let dest = installDir(a)
        try? fm.removeItem(at: dest.deletingLastPathComponent()) // older versions
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: out, to: dest)
        let bin = binaryPath(a, t)
        guard fm.fileExists(atPath: bin.path) else {
            throw AIEditor.AIError.failed("\(a.name)'s download doesn't contain \(t.cmd).")
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
    }

    static func uninstall(_ a: ACPAgent) {
        try? FileManager.default.removeItem(at: installDir(a).deletingLastPathComponent())
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw AIEditor.AIError.failed("Couldn't unpack the download.") }
    }
}

/// URLSession download with progress callbacks.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let dest: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    private init(dest: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.dest = dest
        self.progress = progress
    }

    static func download(_ url: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let d = Downloader(dest: dest, progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            d.continuation = c
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        if expected > 0 { progress(Double(written) / Double(expected)) }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            moveError = AIEditor.AIError.failed("Download failed (HTTP \(http.statusCode)).")
            return
        }
        do { try FileManager.default.moveItem(at: location, to: dest) } catch { moveError = error }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? moveError { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}

// MARK: JSON-RPC connection

/// One running ACP agent process, talking newline-delimited JSON-RPC 2.0 over stdio.
final class ACPConnection: @unchecked Sendable {
    struct RPCError: LocalizedError {
        let code: Int
        let message: String
        var errorDescription: String? { message }
        var isAuthRequired: Bool {
            code == -32000 || message.lowercased().contains("auth")
        }
    }

    struct Timeout: Error {}

    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var stderrTail = Data()
    private var buffer = Data()

    /// Notifications from the agent (`session/update`), on a background queue.
    var onNotification: (@Sendable (String, [String: Any]) -> Void)?
    /// Requests from the agent (`session/request_permission`…). Return the result, or nil for "method not found".
    var onRequest: (@Sendable (String, [String: Any]) -> [String: Any]?)?

    init(_ launch: ACPLaunch, cwd: URL) throws {
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.args
        process.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = AIEditor.loginPATH
        env.removeValue(forKey: "CLAUDECODE")
        env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
        for (k, v) in launch.env { env[k] = v }
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in self?.received(h.availableData) }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.lock.lock()
            self.stderrTail.append(d)
            if self.stderrTail.count > 8192 { self.stderrTail = self.stderrTail.suffix(4096) }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] p in self?.failAll("exited (code \(p.terminationStatus))") }
        do { try process.run() } catch {
            throw AIEditor.AIError.failed("Couldn't start \(launch.executable): \(error.localizedDescription)")
        }
    }

    deinit { close() }

    func close() {
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    /// The last few lines the agent wrote to stderr, for error messages.
    var stderrSummary: String {
        lock.lock(); defer { lock.unlock() }
        let text = String(data: stderrTail, encoding: .utf8) ?? ""
        return text.split(separator: "\n").suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    func request(_ method: String, _ params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let id = lock.withLock {
            defer { nextID += 1 }
            return nextID
        }
        return try await withCheckedThrowingContinuation { c in
            lock.withLock { pending[id] = c }
            send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolve(id, .failure(Timeout()))
            }
        }
    }

    func notify(_ method: String, _ params: [String: Any]) {
        send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        try? input.fileHandleForWriting.write(contentsOf: data)
    }

    private func resolve(_ id: Int, _ result: Result<[String: Any], Error>) {
        lock.lock()
        let c = pending.removeValue(forKey: id)
        lock.unlock()
        c?.resume(with: result)
    }

    private func failAll(_ why: String) {
        // Give stderr a moment to drain so the error says why.
        Thread.sleep(forTimeInterval: 0.1)
        let tail = stderrSummary
        lock.lock()
        let all = pending
        pending.removeAll()
        lock.unlock()
        let message = "The agent \(why)" + (tail.isEmpty ? "." : ": \(tail)")
        for c in all.values { c.resume(throwing: RPCError(code: -1, message: message)) }
    }

    private func received(_ data: Data) {
        guard !data.isEmpty else { return }
        var lines: [Data] = []
        lock.lock()
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines { handle(line) }
    }

    private func handle(_ line: Data) {
        if ProcessInfo.processInfo.environment["QUICKSNAP_ACP_DEBUG"] != nil {
            FileHandle.standardError.write(Data("ACP <- ".utf8) + line.prefix(600) + Data("\n".utf8))
        }
        guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let method = msg["method"] as? String
        let params = msg["params"] as? [String: Any] ?? [:]
        if let method {
            if let id = msg["id"] {
                if let result = onRequest?(method, params) {
                    send(["jsonrpc": "2.0", "id": id, "result": result])
                } else {
                    send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
                }
            } else {
                onNotification?(method, params)
            }
            return
        }
        guard let id = (msg["id"] as? NSNumber)?.intValue else { return }
        if let err = msg["error"] as? [String: Any] {
            var message = err["message"] as? String ?? "Unknown error"
            if let details = (err["data"] as? [String: Any])?["details"] as? String ?? err["data"] as? String {
                message += " (\(details))"
            }
            resolve(id, .failure(RPCError(code: (err["code"] as? NSNumber)?.intValue ?? 0, message: message)))
        } else {
            resolve(id, .success(msg["result"] as? [String: Any] ?? [:]))
        }
    }
}

// MARK: Setup checks, sign-in and edits

enum ACPSession {
    struct ModelOption: Codable, Hashable {
        let id: String
        let name: String
    }

    struct AuthMethod: Hashable {
        let id: String
        let name: String
        let description: String?
        /// "agent" (the agent signs in itself, e.g. in the browser) or "terminal".
        let type: String
        let args: [String]
        let env: [String: String]
    }

    enum Probe {
        case ready(models: [ModelOption], current: String?, version: String?)
        case needsAuth([AuthMethod])
        case failed(String)
    }

    static func initializeParams() -> [String: Any] {
        [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
            "clientInfo": ["name": "quicksnap", "title": "QuickSnap",
                           "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"],
        ]
    }

    static func authMethods(_ initResult: [String: Any]) -> [AuthMethod] {
        (initResult["authMethods"] as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            let meta = (m["_meta"] as? [String: Any])?["terminal-auth"] as? [String: Any]
            return AuthMethod(id: id, name: m["name"] as? String ?? id, description: m["description"] as? String,
                              type: m["type"] as? String ?? (meta != nil ? "terminal" : "agent"),
                              args: m["args"] as? [String] ?? meta?["args"] as? [String] ?? [],
                              env: m["env"] as? [String: String] ?? meta?["env"] as? [String: String] ?? [:])
        }
    }

    /// Models the agent offers, from `configOptions` (category "model") or the older `models` field.
    static func models(_ session: [String: Any]) -> (options: [ModelOption], current: String?, configID: String?) {
        for opt in session["configOptions"] as? [[String: Any]] ?? [] where opt["category"] as? String == "model" {
            var out: [ModelOption] = []
            for o in opt["options"] as? [[String: Any]] ?? [] {
                if let group = o["options"] as? [[String: Any]] {
                    out += group.compactMap(option)
                } else if let m = option(o) {
                    out.append(m)
                }
            }
            return (out, opt["currentValue"] as? String, opt["id"] as? String)
        }
        if let m = session["models"] as? [String: Any] {
            let out = (m["availableModels"] as? [[String: Any]] ?? []).compactMap { d -> ModelOption? in
                guard let id = d["modelId"] as? String else { return nil }
                return ModelOption(id: id, name: d["name"] as? String ?? id)
            }
            return (out, m["currentModelId"] as? String, nil)
        }
        return ([], nil, nil)
    }

    private static func option(_ d: [String: Any]) -> ModelOption? {
        guard let v = d["value"] as? String else { return nil }
        return ModelOption(id: v, name: d["name"] as? String ?? v)
    }

    /// Starts the agent and opens a throwaway session, to tell whether it's installed and signed in.
    static func probe(_ agent: ACPAgent) async -> Probe {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap/acp-probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let conn: ACPConnection
        do { conn = try ACPConnection(try ACPInstaller.launch(for: agent), cwd: dir) } catch {
            return .failed(error.localizedDescription)
        }
        defer { conn.close() }
        do {
            // Generous: npx/uvx may download the package on first run.
            let initResult = try await conn.request("initialize", initializeParams(), timeout: 240)
            let version = (initResult["agentInfo"] as? [String: Any])?["version"] as? String
            let auth = authMethods(initResult)
            do {
                let session = try await conn.request("session/new", ["cwd": dir.path, "mcpServers": [Any]()], timeout: 90)
                let m = models(session)
                return .ready(models: m.options, current: m.current, version: version)
            } catch let e as ACPConnection.RPCError where e.isAuthRequired && !auth.isEmpty {
                return .needsAuth(auth)
            }
        } catch is ACPConnection.Timeout {
            return .failed("\(agent.name) didn't answer in time.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Starts a sign-in. "terminal" methods open Terminal and return right away; "agent"
    /// methods let the agent run its own flow (usually a browser) and return when it's done.
    static func authenticate(_ agent: ACPAgent, _ method: AuthMethod) async throws {
        let launch = try ACPInstaller.launch(for: agent)
        if method.type == "terminal" {
            try openInTerminal(launch: launch, args: method.args, env: method.env, title: agent.name)
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap/acp-probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let conn = try ACPConnection(launch, cwd: dir)
        defer { conn.close() }
        _ = try await conn.request("initialize", initializeParams(), timeout: 240)
        _ = try await conn.request("authenticate", ["methodId": method.id], timeout: 600)
    }

    /// Terminal auth: run the agent with the method's args (replacing the default ones) in Terminal.
    private static func openInTerminal(launch: ACPLaunch, args: [String], env: [String: String], title: String) throws {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Package agents keep the package name; only the agent's own default args are replaced.
        var base = [launch.executable]
        if launch.executable.hasSuffix("/npx") { base += Array(launch.args.prefix(2)) }
        if launch.executable.hasSuffix("/uvx") { base += Array(launch.args.prefix(1)) }
        let exports = (launch.env.merging(env) { $1 }).map { "export \($0.key)=\(q($0.value))" }
        let script = """
        #!/bin/zsh -l
        clear
        echo "Signing in to \(title) for QuickSnap. Return to QuickSnap when you're done."
        echo
        \(exports.joined(separator: "\n"))
        \((base + args).map(q).joined(separator: " "))
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap-signin-\(UUID().uuidString.prefix(8)).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    /// One AI edit through an ACP agent: QuickSnap's MCP server is passed to the session,
    /// tool permissions are granted for QuickSnap's tools only, and the reply text is returned.
    static func edit(agent: ACPAgent, model: String, text: String, jpegs: [Data], server: String, dir: URL) async throws -> String {
        let provider = AIProvider.acp(agent.id)
        let conn = try ACPConnection(try ACPInstaller.launch(for: agent), cwd: dir)
        defer { conn.close() }

        let reply = Reply()
        conn.onNotification = { method, params in
            guard method == "session/update", let u = params["update"] as? [String: Any],
                  u["sessionUpdate"] as? String == "agent_message_chunk",
                  let c = u["content"] as? [String: Any], c["type"] as? String == "text", let t = c["text"] as? String else { return }
            reply.append(t, message: u["messageId"] as? String)
        }
        conn.onRequest = { method, params in
            guard method == "session/request_permission" else { return nil }
            return ["outcome": permissionOutcome(params)]
        }

        do {
            let initResult = try await conn.request("initialize", initializeParams(), timeout: 120)
            let caps = (initResult["agentCapabilities"] as? [String: Any])?["promptCapabilities"] as? [String: Any]
            let images = caps?["image"] as? Bool == true

            let mcp: [String: Any] = ["name": "quicksnap", "command": server, "args": ["--mcp", dir.path], "env": [Any]()]
            let session: [String: Any]
            do {
                session = try await conn.request("session/new", ["cwd": dir.path, "mcpServers": [mcp]], timeout: 60)
            } catch let e as ACPConnection.RPCError where e.isAuthRequired {
                throw AIEditor.AIError.notSignedIn(provider)
            }
            guard let sessionID = session["sessionId"] as? String else { throw AIEditor.AIError.failed("\(agent.name) didn't start a session.") }

            let m = models(session)
            if !model.isEmpty, model != m.current {
                if let configID = m.configID {
                    _ = try? await conn.request("session/set_config_option",
                                                ["sessionId": sessionID, "configId": configID, "value": model], timeout: 20)
                } else if !m.options.isEmpty {
                    _ = try? await conn.request("session/set_model", ["sessionId": sessionID, "modelId": model], timeout: 20)
                }
            }

            var prompt: [[String: Any]] = []
            var body = text
            if images {
                prompt = jpegs.map { ["type": "image", "mimeType": "image/jpeg", "data": $0.base64EncodedString()] }
            } else {
                body += "\n\n(Images aren't attached. Use the quicksnap zoom or frame tools to look at the content first.)"
            }
            prompt.append(["type": "text", "text": body])
            do {
                let result = try await conn.request("session/prompt", ["sessionId": sessionID, "prompt": prompt], timeout: 150)
                if result["stopReason"] as? String == "refusal" { throw AIEditor.AIError.failed("\(agent.name) declined the edit.") }
            } catch is ACPConnection.Timeout {
                conn.notify("session/cancel", ["sessionId": sessionID])
                throw AIEditor.AIError.timedOut
            }
            return reply.text
        } catch let e as ACPConnection.RPCError {
            if e.isAuthRequired { throw AIEditor.AIError.notSignedIn(provider) }
            throw AIEditor.AIError.failed("\(agent.name): \(e.message)")
        } catch is ACPConnection.Timeout {
            throw AIEditor.AIError.failed("\(agent.name) didn't answer in time.")
        }
    }

    /// Allow QuickSnap's own tools; refuse anything that would touch files, run commands or fetch.
    private static func permissionOutcome(_ params: [String: Any]) -> [String: Any] {
        let options = params["options"] as? [[String: Any]] ?? []
        let call = params["toolCall"] as? [String: Any] ?? [:]
        let described = (try? JSONSerialization.data(withJSONObject: call)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let kind = call["kind"] as? String ?? "other"
        let ours = described.contains("quicksnap")
        let allowed = ours || !["edit", "delete", "move", "execute", "fetch"].contains(kind)
        func pick(_ kinds: [String]) -> String? {
            for k in kinds { if let o = options.first(where: { $0["kind"] as? String == k }) { return o["optionId"] as? String } }
            return nil
        }
        let id = allowed ? pick(["allow_once", "allow_always"]) : pick(["reject_once", "reject_always"])
        guard let id else { return ["outcome": "cancelled"] }
        return ["outcome": "selected", "optionId": id]
    }

    /// The agent's last message (earlier ones are thinking out loud between tool calls).
    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var parts = ""
        private var messageID: String?
        func append(_ s: String, message: String?) {
            lock.lock()
            if let message, message != messageID { messageID = message; parts = "" }
            parts += s
            lock.unlock()
        }
        var text: String { lock.lock(); defer { lock.unlock() }; return parts }
    }
}
