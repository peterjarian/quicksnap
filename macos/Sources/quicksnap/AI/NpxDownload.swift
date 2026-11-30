import CryptoKit
import Foundation

/// What npx does on an agent's first start: it downloads the package into its own cache
/// (`<npm cache>/_npx/<hash>`) before the agent can answer. Copilot alone is over 200 MB, so
/// setup watches that folder fill up and shows real progress instead of a spinner.
struct NpxDownload: Sendable {
    let spec: String
    /// `<npm cache>/_npx/<hash>`: where npx installs `spec`.
    let folder: URL

    init(spec: String) {
        self.spec = spec
        // npx names the folder after the first 16 hex digits of the spec's SHA-512.
        let hash = SHA512.hash(data: Data(spec.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        folder = Self.cacheDir.appendingPathComponent("_npx/\(hash)", isDirectory: true)
    }

    /// npx writes the folder's package.json last, once everything is in place.
    var isComplete: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("package.json").path) }

    /// A download that was cut off (window closed, timed out) leaves node_modules without a
    /// package.json, and npx then fails on it every time instead of downloading again.
    /// Removes such a leftover so the next start begins fresh.
    func removeLeftover() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path), !isComplete else { return }
        try? fm.removeItem(at: folder)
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

    /// The package's unpacked size plus the platform package it pulls in for this Mac, from the
    /// npm registry. nil when the registry can't be reached or doesn't say.
    func expectedBytes() async -> Int64? {
        guard let (name, version) = Self.split(spec), let doc = await Self.manifest(name, version) else { return nil }
        guard var total = (doc["dist"] as? [String: Any])?["unpackedSize"] as? Int64 else { return nil }
        let optional = (doc["optionalDependencies"] as? [String: String]) ?? [:]
        let extras = await withTaskGroup(of: Int64.self) { group in
            for (dep, v) in optional where Self.isExact(v) {
                group.addTask {
                    guard let d = await Self.manifest(dep, v), Self.fitsThisMac(d) else { return 0 }
                    return (d["dist"] as? [String: Any])?["unpackedSize"] as? Int64 ?? 0
                }
            }
            return await group.reduce(0, +)
        }
        total += extras
        return total > 0 ? total : nil
    }

    // MARK: Helpers

    /// `npm_config_cache`, else `cache=` in ~/.npmrc, else npm's default ~/.npm.
    private static var cacheDir: URL {
        let env = ProcessInfo.processInfo.environment
        if let c = env["npm_config_cache"] ?? env["NPM_CONFIG_CACHE"], !c.isEmpty {
            return URL(fileURLWithPath: NSString(string: c).expandingTildeInPath, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let rc = try? String(contentsOf: home.appendingPathComponent(".npmrc"), encoding: .utf8) {
            for line in rc.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, parts[0] == "cache", !parts[1].isEmpty {
                    return URL(fileURLWithPath: NSString(string: parts[1]).expandingTildeInPath, isDirectory: true)
                }
            }
        }
        return home.appendingPathComponent(".npm", isDirectory: true)
    }

    /// "@scope/name@1.2.3" → ("@scope/name", "1.2.3"); no version means "latest".
    static func split(_ spec: String) -> (String, String)? {
        guard let at = spec.lastIndex(of: "@"), at != spec.startIndex else { return spec.isEmpty ? nil : (spec, "latest") }
        let name = String(spec[..<at]), version = String(spec[spec.index(after: at)...])
        return name.isEmpty || version.isEmpty ? nil : (name, version)
    }

    private static func isExact(_ v: String) -> Bool { v.first?.isNumber == true && !v.contains(where: { " ^~<>=|*x".contains($0) }) }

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
