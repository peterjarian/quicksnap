import CryptoKit
import Foundation

/// What npx does on an agent's first start: it downloads the package into its own cache
/// (`<npm cache>/_npx/<hash>`) before the agent can answer. Copilot alone is over 200 MB, so
/// setup watches that folder fill up and shows real progress instead of a spinner.
struct NpxDownload: Sendable {
    let spec: String
    /// `<npm cache>/_npx/<hash>`: where npx installs `spec`.
    let folder: URL

    /// Whether the cache is QuickSnap's own, so nothing else installs there.
    let owned: Bool

    init(spec: String, cache: URL, owned: Bool) {
        self.spec = spec
        self.owned = owned
        // npx names the folder after the first 16 hex digits of the spec's SHA-512.
        let hash = SHA512.hash(data: Data(spec.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        folder = cache.appendingPathComponent("_npx/\(hash)", isDirectory: true)
    }

    /// QuickSnap runs npx agents with a cache of its own (see `ACPInstaller.npmCache`) unless the
    /// agent picks one itself.
    init(_ package: ACPAgent.Package) {
        if let theirs = package.env?.first(where: { $0.key.lowercased() == "npm_config_cache" })?.value, !theirs.isEmpty {
            self.init(spec: package.package, cache: URL(fileURLWithPath: NSString(string: theirs).expandingTildeInPath, isDirectory: true), owned: false)
        } else {
            self.init(spec: package.package, cache: ACPInstaller.npmCache, owned: true)
        }
    }

    /// A spec with an exact version: once installed, npx starts it without downloading. Others
    /// (`@latest`, ranges) can download an update into the same folder at any start.
    var isPinned: Bool { Self.split(spec).map { Self.isExact($0.1) } ?? false }

    /// npx writes the folder's package.json last, once everything is in place.
    var isComplete: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("package.json").path) }

    private var isLeftover: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("node_modules").path) && !isComplete }

    /// A download that was cut off (window closed, timed out) leaves node_modules without a
    /// package.json, and npx then fails on it every time instead of downloading again.
    /// Empties such a leftover so the next start begins fresh. Only in QuickSnap's own cache,
    /// where only QuickSnap's npx runs, and only while none of those is using this folder
    /// (`NpxActivity`, which also keeps new ones from starting until it's done).
    ///
    /// npm 11 also holds `concurrency.lock` there while it installs. A lock is only taken over
    /// once it's stale, or when this QuickSnap saw its own npx for the folder exit: an npx that
    /// outlived a QuickSnap crash keeps its install.
    func removeLeftover() {
        guard owned else { return }
        let fm = FileManager.default
        NpxActivity.whileIdle(folder.path) { abandoned in
            guard isLeftover else { return }
            let lock = folder.appendingPathComponent("concurrency.lock", isDirectory: true)
            if fm.fileExists(atPath: lock.path) {
                func age() -> TimeInterval {
                    Date().timeIntervalSince((try? lock.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                }
                // A live npm touches its lock every second. One QuickSnap saw exit leaves it
                // untouched: give that a few seconds to show (npm rounds the time to seconds).
                if abandoned {
                    // Until it's been untouched long enough, or clearly is still being touched.
                    let deadline = Date().addingTimeInterval(Self.untouched + 1)
                    while age() < Self.untouched, Date() < deadline {
                        Thread.sleep(forTimeInterval: max(0.05, Self.untouched - age() + 0.05))
                    }
                }
                guard age() > Self.staleLock || (abandoned && age() >= Self.untouched) else { return }
                try? fm.removeItem(at: lock)
            }
            guard (try? fm.createDirectory(at: lock, withIntermediateDirectories: false)) != nil else { return }
            defer { try? fm.removeItem(at: lock) }
            // Empties the folder and keeps it: npx installs into an empty folder like a new one.
            for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != lock.lastPathComponent {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// npm treats its lock as stale after a minute without a touch; a little more to be safe.
    private static let staleLock: TimeInterval = 90
    /// Long enough without a touch to tell a lock nobody holds from one npm keeps touching.
    private static let untouched: TimeInterval = 3.5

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

    /// A full version (1.2.3, 1.2.3-beta.1+build), not a range like 1.2 or ^1.2.3.
    private static func isExact(_ v: String) -> Bool {
        v.range(of: #"^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$"#, options: .regularExpression) != nil
    }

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

/// The npx agents QuickSnap is running right now, by install folder (setup, AI edits), and the
/// folders whose npx QuickSnap saw exit since it started.
enum NpxActivity {
    private struct State { var running: [String: Int] = [:]; var exited: Set<String> = [] }
    private static let state = NSLock()
    nonisolated(unsafe) private static var current = State()

    /// Waits while setup clears the folder, so an npx never starts on a half-deleted one.
    static func begin(_ folder: String) {
        state.withLock { current.running[folder, default: 0] += 1; current.exited.remove(folder) }
    }

    static func end(_ folder: String) {
        state.withLock {
            if let n = current.running[folder], n > 1 { current.running[folder] = n - 1; return }
            current.running[folder] = nil
            current.exited.insert(folder)
        }
    }

    /// Runs `body` if no QuickSnap npx uses `folder`, with new ones held off until it returns.
    /// `abandoned`: QuickSnap's last npx there has exited, so whatever lock it held is stale.
    static func whileIdle(_ folder: String, _ body: (_ abandoned: Bool) -> Void) {
        state.withLock {
            guard current.running[folder] == nil else { return }
            body(current.exited.contains(folder))
        }
    }
}
