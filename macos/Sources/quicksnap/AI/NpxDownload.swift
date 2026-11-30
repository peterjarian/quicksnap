import CryptoKit
import os
import Foundation

/// What npx does on an agent's first start: it downloads the package into its own cache
/// (`<npm cache>/_npx/<hash>`) before the agent can answer. Copilot alone is over 200 MB, so
/// setup watches that folder fill up and shows real progress instead of a spinner.
struct NpxDownload: Sendable {
    let spec: String
    /// `<npm cache>/_npx/<hash>`: where npx installs `spec`.
    let folder: URL

    init(spec: String, cache: URL) {
        self.spec = spec
        // npx names the folder after the first 16 hex digits of the spec's SHA-512.
        let hash = SHA512.hash(data: Data(spec.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        folder = cache.appendingPathComponent("_npx/\(hash)", isDirectory: true)
    }

    /// The download for `spec`, in the cache npm itself reports when started like the agent:
    /// from `cwd`, with the agent's `env`, so .npmrc files and npm_config_* variables count.
    /// nil when npm can't say; setup then doesn't watch or clean anything.
    static func locate(spec: String, cwd: URL, env: [String: String]) async -> NpxDownload? {
        guard let npm = AIEditor.which("npm"), let cache = await npmCache(npm, cwd: cwd, env: env) else { return nil }
        return NpxDownload(spec: spec, cache: cache)
    }

    /// `npm config get cache`, killed after 15 seconds. Its output goes to a file rather than a
    /// pipe, so a child process that keeps a pipe open can't hold setup up.
    private static func npmCache(_ npm: String, cwd: URL, env extra: [String: String]) async -> URL? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap-npm-cache-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: out.path, contents: nil), let handle = try? FileHandle(forWritingTo: out) else { return nil }
        defer { try? handle.close(); try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: npm)
        p.arguments = ["config", "get", "cache"]
        p.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = AIEditor.loginPATH
        for (k, v) in extra { env[k] = v }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = handle
        p.standardError = FileHandle.nullDevice
        let exited: Bool = await withCheckedContinuation { done in
            let once = OSAllocatedUnfairLock(initialState: false)
            func finish(_ ok: Bool) { if once.withLock({ let first = !$0; $0 = true; return first }) { done.resume(returning: ok) } }
            p.terminationHandler = { _ in finish(true) }
            do { try p.run() } catch { finish(false); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                finish(false)
            }
        }
        guard exited, p.terminationStatus == 0, let text = try? String(contentsOf: out, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces),
              line.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: line, isDirectory: true)
    }

    /// npx writes the folder's package.json last, once everything is in place.
    var isComplete: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("package.json").path) }

    /// A download that was cut off (window closed, timed out) leaves node_modules without a
    /// package.json, and npx then fails on it every time instead of downloading again.
    /// Removes such a leftover so the next start begins fresh, but never one that's still being
    /// installed (from a terminal, say): npm holds `concurrency.lock` there and touches it every
    /// second; older npm versions have no lock, so the folder must also have been quiet a while.
    ///
    /// The deletion itself happens under npm's lock (an atomically created folder), so an npx
    /// that starts meanwhile waits for it instead of losing its files.
    func removeLeftover() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appendingPathComponent("node_modules").path), !isComplete else { return }
        let quiet = Date().addingTimeInterval(-Self.quietTime)
        var newest = Self.modified(folder)
        if let items = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in items { newest = max(newest, Self.modified(url)) }
        }
        guard newest < quiet else { return }
        let lock = folder.appendingPathComponent("concurrency.lock", isDirectory: true)
        // A lock left by an npx that was killed: take it over the way npm does, once it's stale.
        if fm.fileExists(atPath: lock.path) {
            guard Self.modified(lock) < quiet else { return }
            try? fm.removeItem(at: lock)
        }
        guard (try? fm.createDirectory(at: lock, withIntermediateDirectories: false)) != nil else { return }
        // Empties the folder and keeps it: npx installs into an empty folder like a new one, and
        // nothing is deleted once the lock is released.
        defer { try? fm.removeItem(at: lock) }
        for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != lock.lastPathComponent {
            try? fm.removeItem(at: item)
        }
    }

    /// npm calls its lock stale after a minute without a touch.
    private static let quietTime: TimeInterval = 90

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Bytes downloaded so far (unpacked, as npx writes them).
    func bytesOnDisk() -> Int64 {
        let modules = folder.appendingPathComponent("node_modules", isDirectory: true)
        guard let files = FileManager.default.enumerator(at: modules, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in files {
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }

    /// The package's unpacked size, plus the platform package it pulls in for this Mac and its
    /// direct dependencies (at their latest version, close enough for a progress bar), from the
    /// npm registry. nil when the registry can't be reached or doesn't say. Deeper dependencies
    /// aren't counted, so the setup screen stops showing a total once the download passes it.
    func expectedBytes() async -> Int64? {
        guard let (name, version) = Self.split(spec), let doc = await Self.manifest(name, version) else { return nil }
        guard let own = Self.size(doc) else { return nil }
        let optional = (doc["optionalDependencies"] as? [String: String]) ?? [:]
        let regular = ((doc["dependencies"] as? [String: String]) ?? [:]).filter { optional[$0.key] == nil }
        let extras = await withTaskGroup(of: Int64.self) { group in
            for (dep, v) in optional where Self.isExact(v) {
                group.addTask {
                    guard let d = await Self.manifest(dep, v), Self.fitsThisMac(d) else { return 0 }
                    return Self.size(d) ?? 0
                }
            }
            for (dep, v) in regular {
                group.addTask { await Self.manifest(dep, Self.isExact(v) ? v : "latest").flatMap(Self.size) ?? 0 }
            }
            return await group.reduce(0, +)
        }
        let total = own + extras
        return total > 0 ? total : nil
    }

    // MARK: Helpers

    /// "@scope/name@1.2.3" → ("@scope/name", "1.2.3"); no version means "latest".
    static func split(_ spec: String) -> (String, String)? {
        guard let at = spec.lastIndex(of: "@"), at != spec.startIndex else { return spec.isEmpty ? nil : (spec, "latest") }
        let name = String(spec[..<at]), version = String(spec[spec.index(after: at)...])
        return name.isEmpty || version.isEmpty ? nil : (name, version)
    }

    private static func isExact(_ v: String) -> Bool { v.first?.isNumber == true && !v.contains(where: { " ^~<>=|*x".contains($0) }) }

    private static func size(_ doc: [String: Any]) -> Int64? { (doc["dist"] as? [String: Any])?["unpackedSize"] as? Int64 }

    private static func fitsThisMac(_ doc: [String: Any]) -> Bool {
        #if arch(arm64)
        let cpu = "arm64"
        #else
        let cpu = "x64"
        #endif
        func allows(_ key: String, _ value: String) -> Bool {
            guard let list = doc[key] as? [String], !list.isEmpty else { return true }
            if list.contains("!\(value)") { return false }
            return list.contains(value) || list.allSatisfy { $0.hasPrefix("!") }
        }
        return allows("os", "darwin") && allows("cpu", cpu)
    }

    private static func manifest(_ name: String, _ version: String) async -> [String: Any]? {
        let path = name.replacingOccurrences(of: "/", with: "%2F")
        guard let url = URL(string: "https://registry.npmjs.org/\(path)/\(version)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
