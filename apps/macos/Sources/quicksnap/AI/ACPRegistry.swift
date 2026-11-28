import AppKit
import Combine
import Foundation

/// One agent from the ACP registry (https://agentclientprotocol.com/get-started/registry).
struct ACPAgent: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let version: String
    let description: String
    var repository: String?
    var website: String?
    var authors: [String]?
    var license: String?
    var icon: String?
    let distribution: Distribution

    struct Distribution: Codable, Hashable {
        var binary: [String: BinaryTarget]?
        var npx: Package?
        var uvx: Package?
    }

    struct BinaryTarget: Codable, Hashable {
        let archive: String
        let cmd: String
        var args: [String]?
        var env: [String: String]?
        var sha256: String?
    }

    struct Package: Codable, Hashable {
        let package: String
        var args: [String]?
        var env: [String: String]?
    }

    /// How QuickSnap runs this agent on this Mac, best option first.
    enum Method: Hashable {
        case binary(BinaryTarget), npx(Package), uvx(Package)

        var label: String {
            switch self {
            case .binary: return "Download"
            case .npx: return "npx"
            case .uvx: return "uvx"
            }
        }
    }

    static var platformKey: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }

    var method: Method? {
        if let b = distribution.binary?[Self.platformKey] { return .binary(b) }
        if let n = distribution.npx { return .npx(n) }
        if let u = distribution.uvx { return .uvx(u) }
        return nil
    }

    var homepage: URL? { (website ?? repository).flatMap(URL.init(string:)) }
}

/// The ACP registry: a bundled snapshot (Resources/acp-registry.json) for offline use,
/// replaced by a cached copy of the live registry once one has been fetched.
@MainActor
final class ACPRegistry: ObservableObject {
    static let shared = ACPRegistry()
    static let url = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    /// Agents runnable on this Mac, sorted by name.
    @Published private(set) var agents: [ACPAgent]
    @Published private(set) var refreshing = false
    @Published private(set) var lastRefreshFailed = false

    private init() {
        agents = Self.loadLocal()
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let (data, response) = try await URLSession.shared.data(from: Self.url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let fresh = try Self.decode(data)
                try? FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
                try? data.write(to: Self.cacheURL)
                agents = fresh
                Self.setSnapshot(fresh)
                lastRefreshFailed = false
            } catch {
                lastRefreshFailed = true
            }
        }
    }

    func agent(_ id: String) -> ACPAgent? { agents.first { $0.id == id } }

    // MARK: Loading (thread-safe; used off the main actor too, e.g. by `--edit`)

    nonisolated static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuickSnap", isDirectory: true)
    }
    nonisolated static var cacheURL: URL { supportDir.appendingPathComponent("acp-registry.json") }

    nonisolated static func loadLocal() -> [ACPAgent] {
        let bundled = Bundle.main.url(forResource: "acp-registry", withExtension: "json")
        for url in [cacheURL, bundled].compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url), let agents = try? decode(data), !agents.isEmpty { return agents }
        }
        return []
    }

    nonisolated static func decode(_ data: Data) throws -> [ACPAgent] {
        struct File: Decodable {
            let agents: [Lossy]
        }
        /// Skips entries this version can't read instead of failing the whole registry.
        struct Lossy: Decodable {
            let agent: ACPAgent?
            init(from decoder: Decoder) throws { agent = try? ACPAgent(from: decoder) }
        }
        return try JSONDecoder().decode(File.self, from: data).agents
            .compactMap(\.agent)
            .filter { $0.method != nil && ACPInstaller.isSafeComponent($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Lookup that works from any thread (AIEditor runs off the main actor).
    nonisolated static func lookup(_ id: String) -> ACPAgent? {
        lock.lock(); defer { lock.unlock() }
        if snapshot == nil { snapshot = loadLocal() }
        return snapshot?.first { $0.id == id }
    }
    nonisolated private static func setSnapshot(_ agents: [ACPAgent]) {
        lock.lock(); snapshot = agents; lock.unlock()
    }
    nonisolated(unsafe) private static var snapshot: [ACPAgent]?
    private nonisolated static let lock = NSLock()
}

/// Provider icons: monochrome 16×16 SVGs from the registry, bundled in Resources/ProviderIcons,
/// downloaded and cached for agents added to the registry after this build.
@MainActor
final class ProviderIcons: ObservableObject {
    static let shared = ProviderIcons()
    @Published private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    private static var cacheDir: URL { ACPRegistry.supportDir.appendingPathComponent("ProviderIcons", isDirectory: true) }

    /// `id` is a registry id; `remote` is the registry's icon URL, if any.
    func image(_ id: String, remote: String? = nil) -> NSImage? {
        if let img = images[id] { return img }
        guard ACPInstaller.isSafeComponent(id) else { return nil } // ids become file names below
        let bundled = Bundle.main.url(forResource: id, withExtension: "svg", subdirectory: "ProviderIcons")
        let cached = Self.cacheDir.appendingPathComponent("\(id).svg")
        for url in [bundled, cached].compactMap({ $0 }) {
            if let img = Self.make(try? Data(contentsOf: url)) {
                images[id] = img
                return img
            }
        }
        if let remote, let url = URL(string: remote), !loading.contains(id) {
            loading.insert(id)
            Task {
                defer { loading.remove(id) } // a failed fetch is retried the next time the icon is drawn
                guard let (data, _) = try? await URLSession.shared.data(from: url), let img = Self.make(data) else { return }
                try? FileManager.default.createDirectory(at: Self.cacheDir, withIntermediateDirectories: true)
                try? data.write(to: cached)
                images[id] = img
            }
        }
        return nil
    }

    private static func make(_ data: Data?) -> NSImage? {
        guard let data, let img = NSImage(data: data) else { return nil }
        img.isTemplate = true // registry icons are single-color (`currentColor`)
        return img
    }
}
