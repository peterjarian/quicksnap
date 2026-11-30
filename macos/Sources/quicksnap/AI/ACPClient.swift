import AppKit
import CryptoKit
import Foundation

/// The command that starts an ACP agent (it then speaks JSON-RPC over stdio).
struct ACPLaunch {
    var executable: String
    var args: [String]
    var env: [String: String]
    /// The installed version, for binary agents (may be older than the registry's).
    var version: String?
    /// For an npx agent in QuickSnap's own cache: the folder npx installs it in. While this
    /// launch runs, setup leaves that folder alone (`NpxActivity`).
    var npxFolder: String?
}

// MARK: Installing and launching registry agents

enum ACPInstaller {
    static var agentsDir: URL { ACPRegistry.supportDir.appendingPathComponent("Agents", isDirectory: true) }
    /// npm's cache for agents that run with npx.
    static var npmCache: URL { ACPRegistry.supportDir.appendingPathComponent("npm-cache", isDirectory: true) }

    /// Registry ids and versions become folder names, so they must be one plain path component.
    static func isSafeComponent(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("..")
            && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-+".unicodeScalars.contains($0) }
    }

    private static func agentDir(_ a: ACPAgent) -> URL? {
        guard isSafeComponent(a.id) else { return nil }
        return agentsDir.appendingPathComponent(a.id, isDirectory: true)
    }

    static func installDir(_ a: ACPAgent) -> URL? {
        guard let dir = agentDir(a), isSafeComponent(a.version) else { return nil }
        return dir.appendingPathComponent(a.version, isDirectory: true)
    }

    /// `cmd` inside `dir`, or nil if it would point outside it (`..`, absolute paths, symlinks out).
    private static func command(_ cmd: String, in dir: URL) -> URL? {
        var c = cmd
        if c.hasPrefix("./") { c.removeFirst(2) }
        guard !c.isEmpty, !c.hasPrefix("/") else { return nil }
        let url = dir.appendingPathComponent(c).standardizedFileURL
        let root = dir.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(root) else { return nil }
        return url
    }

    /// What an install recorded about how to start it, so a newer registry version
    /// doesn't make an already-installed agent look missing.
    private struct Installed: Codable {
        let cmd: String
        let args: [String]
        let env: [String: String]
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
        case .binary:
            // The registry's current version, else any version installed earlier.
            let fm = FileManager.default
            var candidates: [URL] = []
            if let current = installDir(a) { candidates.append(current) }
            if let root = agentDir(a), let others = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
                candidates += others.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted {
                    let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d0 > d1
                }
            }
            for dir in candidates {
                guard let data = try? Data(contentsOf: dir.appendingPathComponent(".quicksnap-launch.json")),
                      let info = try? JSONDecoder().decode(Installed.self, from: data),
                      let bin = command(info.cmd, in: dir), fm.isExecutableFile(atPath: bin.path) else { continue }
                return ACPLaunch(executable: bin.path, args: info.args, env: info.env, version: dir.lastPathComponent)
            }
            throw AIEditor.AIError.cliNotFound(.acp(a.id))
        case .npx(let p):
            guard let npx = AIEditor.which("npx") else { throw AIEditor.AIError.cliNotFound(.acp(a.id)) }
            // A cache of QuickSnap's own (unless the agent picks one): nothing else installs
            // there, so setup can safely clear a download that was cut off.
            let download = NpxDownload(p)
            var env = p.env ?? [:]
            if download.owned { env["npm_config_cache"] = npmCache.path }
            return ACPLaunch(executable: npx, args: ["-y", p.package] + (p.args ?? []), env: env,
                             npxFolder: download.owned ? download.folder.path : nil)
        case .uvx(let p):
            guard let uvx = AIEditor.which("uvx") else { throw AIEditor.AIError.cliNotFound(.acp(a.id)) }
            return ACPLaunch(executable: uvx, args: [p.package] + (p.args ?? []), env: p.env ?? [:])
        case nil:
            throw AIEditor.AIError.failed("\(a.name) doesn't support macOS.")
        }
    }

    /// Downloads, verifies and unpacks a binary agent. Package agents need no install step.
    /// The new version is checked in a staging folder first; older versions are only removed
    /// once it's in place.
    static func install(_ a: ACPAgent, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard case .binary(let t) = a.method else { return }
        guard let url = URL(string: t.archive), url.scheme == "https" else { throw AIEditor.AIError.failed("Bad download link for \(a.name).") }
        guard let dest = installDir(a) else { throw AIEditor.AIError.failed("\(a.name) has an invalid registry entry.") }
        let fm = FileManager.default
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        let staging = agentsDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let archive = staging.appendingPathComponent("download")
        try await Downloader.download(url, to: archive, progress: progress)
        try Task.checkCancellation()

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
            // bsdtar refuses absolute paths and `..` entries unless told otherwise.
            try run("/usr/bin/tar", ["-xf", archive.path, "-C", out.path])
        } else {
            guard let target = command(t.cmd, in: out) else { throw AIEditor.AIError.failed("\(a.name) has an invalid registry entry.") }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: archive, to: target)
        }

        var isDir: ObjCBool = false
        guard let bin = command(t.cmd, in: out), fm.fileExists(atPath: bin.resolvingSymlinksInPath().path, isDirectory: &isDir), !isDir.boolValue else {
            throw AIEditor.AIError.failed("\(a.name)'s download doesn't contain \(t.cmd).")
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        guard fm.isExecutableFile(atPath: bin.path) else { throw AIEditor.AIError.failed("\(a.name)'s download doesn't contain a program at \(t.cmd).") }
        let info = Installed(cmd: t.cmd, args: t.args ?? [], env: t.env ?? [:])
        try JSONEncoder().encode(info).write(to: out.appendingPathComponent(".quicksnap-launch.json"))
        try Task.checkCancellation()

        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: out, to: dest)
        for old in (try? fm.contentsOfDirectory(at: dest.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent != dest.lastPathComponent {
            try? fm.removeItem(at: old)
        }
    }

    static func uninstall(_ a: ACPAgent) {
        if let dir = agentDir(a) { try? FileManager.default.removeItem(at: dir) }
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

/// URLSession download with progress callbacks; cancelling the Swift task cancels the download.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let dest: URL
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?
    private var moveError: Error?

    private init(dest: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.dest = dest
        self.progress = progress
    }

    static func download(_ url: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let d = Downloader(dest: dest, progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url)
                d.lock.withLock {
                    d.continuation = c
                    d.task = task
                }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            d.lock.withLock { d.task }?.cancel()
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
        let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { continuation = nil }
            return continuation
        }
        if let error = error ?? moveError { c?.resume(throwing: error) } else { c?.resume() }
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
    /// Writes go through one serial queue, so a stalled agent never blocks the caller
    /// (and timeouts are armed before anything is written).
    private let writer = DispatchQueue(label: "quicksnap.acp.writer")
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var closedReason: String?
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
        for (k, v) in launch.env {
            // One spelling only: npm reads npm_config_* in any case, and two would conflict.
            for other in env.keys where other != k && other.caseInsensitiveCompare(k) == .orderedSame { env[other] = nil }
            env[k] = v
        }
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in self?.received(h.availableData) }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { return }
            if d.isEmpty { h.readabilityHandler = nil; return }
            self.lock.withLock {
                self.stderrTail.append(d)
                if self.stderrTail.count > 8192 { self.stderrTail = self.stderrTail.suffix(4096) }
            }
        }
        let npxFolder = launch.npxFolder
        process.terminationHandler = { [weak self] p in
            if let npxFolder { NpxActivity.end(npxFolder) }
            // Handle replies it wrote just before exiting, then fail whatever is still waiting.
            guard let self else { return }
            let out = self.output.fileHandleForReading
            out.readabilityHandler = nil
            if let rest = try? out.readToEnd(), !rest.isEmpty { self.received(rest) }
            self.shutDown("exited (code \(p.terminationStatus))")
        }
        if let npxFolder { NpxActivity.begin(npxFolder) }
        do { try process.run() } catch {
            if let npxFolder { NpxActivity.end(npxFolder) }
            throw AIEditor.AIError.failed("Couldn't start \(launch.executable): \(error.localizedDescription)")
        }
    }

    deinit { close() }

    func close() {
        shutDown("was stopped")
        if process.isRunning { process.terminate() }
    }

    /// The last few lines the agent wrote to stderr, for error messages.
    var stderrSummary: String {
        lock.lock(); defer { lock.unlock() }
        let text = String(data: stderrTail, encoding: .utf8) ?? ""
        return text.split(separator: "\n").suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Sends a request and waits for its reply. Throws `Timeout`, `CancellationError` if the
    /// calling task is cancelled, or `RPCError` (including when the agent goes away).
    func request(_ method: String, _ params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let id = lock.withLock {
            defer { nextID += 1 }
            return nextID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if let reason = lock.withLock({ () -> String? in
                    if closedReason == nil { pending[id] = c }
                    return closedReason
                }) {
                    c.resume(throwing: RPCError(code: -1, message: "The agent \(reason)."))
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.resolve(id, .failure(Timeout()))
                }
                if Task.isCancelled { resolve(id, .failure(CancellationError())); return }
                send(["jsonrpc": "2.0", "id": id, "method": method, "params": params], request: id)
            }
        } onCancel: {
            resolve(id, .failure(CancellationError()))
        }
    }

    func notify(_ method: String, _ params: [String: Any]) {
        send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// `request`: the id of a request; it's dropped if it was cancelled or timed out before its turn.
    private func send(_ obj: [String: Any], request: Int? = nil) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            if let request, self?.lock.withLock({ self?.pending[request] == nil }) ?? true { return }
            try? handle.write(contentsOf: data) // SIGPIPE is ignored app-wide (main.swift)
        }
    }

    private func resolve(_ id: Int, _ result: Result<[String: Any], Error>) {
        let c = lock.withLock { pending.removeValue(forKey: id) }
        c?.resume(with: result)
    }

    /// Marks the connection closed and fails every waiting request; later requests fail at once.
    private func shutDown(_ why: String) {
        let all = lock.withLock { () -> [CheckedContinuation<[String: Any], Error>] in
            if closedReason == nil { closedReason = why }
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        output.fileHandleForReading.readabilityHandler = nil
        guard !all.isEmpty else { return }
        Thread.sleep(forTimeInterval: 0.1) // let stderr drain so the error says why
        let tail = stderrSummary
        let message = "The agent \(why)" + (tail.isEmpty ? "." : ": \(tail)")
        for c in all { c.resume(throwing: RPCError(code: -1, message: message)) }
    }

    private func received(_ data: Data) {
        guard !data.isEmpty else { shutDown("closed its connection"); return }
        var lines: [Data] = []
        lock.withLock {
            buffer.append(data)
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
            }
        }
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
            "clientCapabilities": [
                "fs": ["readTextFile": false, "writeTextFile": false],
                "terminal": false,
                "auth": ["terminal": true], // sign-in methods that run in Terminal are supported
            ],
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
    /// `startTimeout`: how long the agent may take to answer at all (longer while npx downloads it).
    static func probe(_ agent: ACPAgent, startTimeout: Double = 240) async -> Probe {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap/acp-probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let conn: ACPConnection
        do { conn = try ACPConnection(try ACPInstaller.launch(for: agent), cwd: dir) } catch {
            return .failed(error.localizedDescription)
        }
        defer { conn.close() }
        do {
            // Generous: npx/uvx may download the package on first run.
            let initResult = try await conn.request("initialize", initializeParams(), timeout: startTimeout)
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
        try Task.checkCancellation()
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

    /// Terminal auth, per the ACP spec: the agent's usual command with the method's args
    /// appended and its env applied, run interactively in Terminal. The exit status is shown.
    private static func openInTerminal(launch: ACPLaunch, args: [String], env: [String: String], title: String) throws {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Variable names come from the agent: only plain identifiers, and never ones that
        // change which program runs, what it loads or which certificates it trusts.
        let validName = try NSRegularExpression(pattern: "^[A-Za-z_][A-Za-z0-9_]*$")
        let risky = ["PATH", "NODE_OPTIONS", "NODE_PATH", "PYTHONPATH", "PYTHONHOME", "SSL_CERT_FILE", "SSL_CERT_DIR",
                     "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
                     "http_proxy", "https_proxy", "all_proxy"]
        let exports = (launch.env.merging(env) { $1 })
            .filter { k, _ in
                validName.firstMatch(in: k, range: NSRange(k.startIndex..., in: k)) != nil
                    && !risky.contains(k) && !k.hasPrefix("DYLD_") && !k.hasPrefix("LD_")
            }
            .sorted { $0.key < $1.key }
            // One spelling only: npm reads npm_config_* in any case, and two would conflict.
            .map { "unset \($0.key.uppercased()) \($0.key.lowercased()); export \($0.key)=\(q($0.value))" }
        let command = ([launch.executable] + launch.args + args).map(q).joined(separator: " ")
        let banner = "Signing in to \(title) for QuickSnap. When it's done, return to QuickSnap and press Check Again."
        let script = """
        #!/bin/zsh -l
        clear
        printf '%s\\n\\n' \(q(banner))
        printf 'Running: %s\\n\\n' \(q(command))
        \(exports.joined(separator: "\n"))
        \(command)
        status=$?
        echo
        if [ $status -eq 0 ]; then echo "Signed in. You can close this window."; else echo "Sign-in didn't finish (exit $status)."; fi
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap-signin-\(UUID().uuidString.prefix(8)).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    /// One AI edit through an ACP agent: QuickSnap's MCP server is passed to the session,
    /// tool permissions are granted for QuickSnap's tools only, and the reply text is returned.
    static func edit(agent: ACPAgent, model: String, text: String, jpegs: [Data], server: String, serverArgs: [String], dir: URL) async throws -> String {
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

            let mcp: [String: Any] = ["name": "quicksnap", "command": server, "args": serverArgs, "env": [Any]()]
            let session: [String: Any]
            do {
                session = try await conn.request("session/new", ["cwd": dir.path, "mcpServers": [mcp]], timeout: 60)
            } catch let e as ACPConnection.RPCError where e.isAuthRequired {
                throw AIEditor.AIError.notSignedIn(provider)
            }
            guard let sessionID = session["sessionId"] as? String else { throw AIEditor.AIError.failed("\(agent.name) didn't start a session.") }

            let m = models(session)
            if !model.isEmpty, model != m.current {
                // An explicit model choice must take effect; don't quietly edit with another one.
                let pick = "Pick another model in Settings → AI edits."
                if m.configID == nil && m.options.isEmpty {
                    throw AIEditor.AIError.failed("\(agent.name) doesn't let QuickSnap choose a model. Set the model to Agent default in Settings → AI edits.")
                }
                if !m.options.isEmpty, !m.options.contains(where: { $0.id == model }) {
                    throw AIEditor.AIError.failed("\(agent.name) doesn't offer “\(model)” anymore. \(pick)")
                }
                do {
                    if let configID = m.configID {
                        _ = try await conn.request("session/set_config_option",
                                                   ["sessionId": sessionID, "configId": configID, "value": model], timeout: 20)
                    } else {
                        _ = try await conn.request("session/set_model", ["sessionId": sessionID, "modelId": model], timeout: 20)
                    }
                } catch let e as ACPConnection.RPCError {
                    throw AIEditor.AIError.failed("\(agent.name) couldn't switch to “\(model)”: \(e.message). \(pick)")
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
            // The edit is finished once result.json is written; don't wait for the agent's closing words.
            let finished = AIEditor.finishedFile(dir)
            let watcher = Task.detached {
                while !Task.isCancelled {
                    if FileManager.default.fileExists(atPath: finished.path) {
                        conn.notify("session/cancel", ["sessionId": sessionID])
                        conn.close()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            defer { watcher.cancel() }
            do {
                let result = try await conn.request("session/prompt", ["sessionId": sessionID, "prompt": prompt], timeout: 150)
                let edited = ["output.png", "output.mp4", "result.json"].contains {
                    FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
                }
                switch result["stopReason"] as? String {
                case "refusal":
                    throw AIEditor.AIError.failed("\(agent.name) declined the edit.")
                case "max_tokens"?, "max_turn_requests"?, "cancelled"?:
                    if edited { break } // it got somewhere; keep what it did
                    throw AIEditor.AIError.failed("\(agent.name) stopped before finishing the edit. Try again, or ask for less at once.")
                default: break
                }
            } catch is ACPConnection.Timeout {
                conn.notify("session/cancel", ["sessionId": sessionID])
                throw AIEditor.AIError.timedOut
            } catch is ACPConnection.RPCError where FileManager.default.fileExists(atPath: finished.path) {
                return "" // we closed it ourselves; the edit's message is in result.json
            }
            return reply.text
        } catch let e as ACPConnection.RPCError {
            if e.isAuthRequired { throw AIEditor.AIError.notSignedIn(provider) }
            throw AIEditor.AIError.failed("\(agent.name): \(e.message)")
        } catch is ACPConnection.Timeout {
            throw AIEditor.AIError.failed("\(agent.name) didn't answer in time.")
        }
    }

    private static let ourTools = Set((MCPServer.tools(isVideo: false) + MCPServer.tools(isVideo: true)).compactMap { $0["name"] as? String })
    /// A whole tool identity, nothing else around it: "mcp__quicksnap__blur", "quicksnap__blur",
    /// "quicksnap: blur", "quicksnap.blur", "quicksnap/blur".
    private static let toolPattern = try! NSRegularExpression(pattern: "^(?:mcp__)?quicksnap(?:__|\\.|/|: ?)([a-z_]+)$")

    private static func ourIdentity(_ s: String) -> Bool {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard let m = toolPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return false }
        return ourTools.contains(String(s[r]))
    }

    /// Whether a permission request is for one of QuickSnap's own MCP tools. Identities must
    /// match exactly (a path that happens to contain "quicksnap/crop" doesn't count), and every
    /// explicit tool name the agent gives must agree.
    static func isQuickSnapTool(_ call: [String: Any]) -> Bool {
        // QuickSnap's tools never edit files, run commands or fetch, whatever they're called.
        if ["edit", "delete", "move", "execute", "fetch"].contains(call["kind"] as? String ?? "") { return false }
        var names = [call["name"], call["toolName"]].compactMap { $0 as? String }
        for case let d as [String: Any] in (call["_meta"] as? [String: Any] ?? [:]).values {
            names += ["toolName", "name"].compactMap { d[$0] as? String }
        }
        if !names.isEmpty { return names.allSatisfy(ourIdentity) }
        // No explicit name: fall back to the title, which then has to be exactly one of ours.
        return (call["title"] as? String).map(ourIdentity) ?? false
    }

    /// Allow QuickSnap's own tools, once. Everything else is refused: the agent has no business
    /// reading or writing files, running commands or fetching during an edit.
    private static func permissionOutcome(_ params: [String: Any]) -> [String: Any] {
        let options = params["options"] as? [[String: Any]] ?? []
        let call = params["toolCall"] as? [String: Any] ?? [:]
        func pick(_ kinds: [String]) -> String? {
            for k in kinds { if let o = options.first(where: { $0["kind"] as? String == k }) { return o["optionId"] as? String } }
            return nil
        }
        let id = isQuickSnapTool(call) ? pick(["allow_once"]) : pick(["reject_once", "reject_always"])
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
