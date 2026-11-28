import Foundation
import Combine

enum TriggerMode: String, CaseIterable, Identifiable {
    case bothCommand, bothShift, either
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bothCommand: return "Both ⌘ Command keys"
        case .bothShift: return "Both ⇧ Shift keys"
        case .either: return "Both ⌘ or both ⇧"
        }
    }
    var chord: String {
        switch self {
        case .bothCommand: return "⌘⌘"
        case .bothShift: return "⇧⇧"
        case .either: return "⌘⌘"
        }
    }
    var short: String {
        switch self {
        case .bothCommand: return "both ⌘ keys"
        case .bothShift: return "both ⇧ keys"
        case .either: return "both ⌘ or both ⇧ keys"
        }
    }
}

/// Who runs AI edits: the user's own `claude` / `codex` CLI, or any agent from the
/// ACP registry (spoken to over the Agent Client Protocol).
enum AIProvider: Hashable, Identifiable {
    case claude, codex
    case acp(String) // registry id

    static let builtIn: [AIProvider] = [.claude, .codex]

    init?(rawValue: String) {
        switch rawValue {
        case "claude": self = .claude
        case "codex": self = .codex
        case let s where s.hasPrefix("acp:") && s.count > 4: self = .acp(String(s.dropFirst(4)))
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .acp(let id): return "acp:\(id)"
        }
    }

    var id: String { rawValue }
    /// The registry's ACP version of a built-in CLI, installed when the CLI itself is missing.
    var acpTwin: String? {
        switch self {
        case .claude: return "claude-acp"
        case .codex: return "codex-acp"
        case .acp: return nil
        }
    }
    /// How this provider appears in the setup list: the ACP versions of Claude Code and
    /// Codex are shown as those two.
    var listed: AIProvider {
        switch self {
        case .acp(let id) where id == AIProvider.claude.acpTwin: return .claude
        case .acp(let id) where id == AIProvider.codex.acpTwin: return .codex
        default: return self
        }
    }
    var isACP: Bool { if case .acp = self { return true } else { return false } }
    var acpAgent: ACPAgent? { if case .acp(let id) = self { return ACPRegistry.lookup(id) } else { return nil } }

    var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .acp(let id): return acpAgent?.name ?? id
        }
    }

    /// Registry icon to show for this provider (the built-in CLIs borrow their ACP twins').
    var iconID: String {
        switch self {
        case .claude: return "claude-acp"
        case .codex: return "codex-acp"
        case .acp(let id): return id
        }
    }

    var binaryName: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .acp(let id): return id
        }
    }

    /// Empty for ACP agents: they use their own default unless the user picks a model.
    var defaultModel: String {
        switch self {
        case .claude: return "haiku"
        case .codex: return "gpt-6-luna"
        case .acp: return ""
        }
    }

    /// Small, fast models worth offering; the user can still type any other.
    var suggestedModels: [(id: String, label: String)] {
        switch self {
        case .claude: return [("haiku", "Haiku · fastest"), ("sonnet", "Sonnet"), ("opus", "Opus · slowest")]
        case .codex: return [("gpt-6-luna", "gpt-6-luna · fastest")]
        case .acp(let id): return [("", "Agent default")] + Settings.shared.acpModelOptions(for: id).map { ($0.id, $0.name) }
        }
    }

    var installCommand: String {
        switch self {
        case .claude: return "curl -fsSL https://claude.ai/install.sh | bash"
        case .codex: return "npm install -g @openai/codex"
        case .acp: return ""
        }
    }

    var installURL: URL {
        switch self {
        case .claude: return URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!
        case .codex: return URL(string: "https://github.com/openai/codex")!
        case .acp: return acpAgent?.homepage ?? URL(string: "https://agentclientprotocol.com/get-started/registry")!
        }
    }
}

/// Fixed interaction timings (chosen to feel natural, deliberately not user settings).
enum Timing {
    /// The hold ring appears after this, so quick taps never flash any UI.
    static let holdRingDelay = 0.3
    /// Hold the shortcut this long and the screenshot turns into a recording
    /// (the ring then has a full second to read and fill).
    static let holdToRecord = 1.3
    /// Untouched popup lifetime.
    static let screenshotVisible = 4.0
    static let recordingVisible = 6.0
    /// After the pointer leaves the popup.
    static let leaveGrace = 1.5
    /// After the user engaged (focused the AI field, got an edit result).
    static let afterEngaged = 8.0
    static let fadeIn = 0.18
    static let fadeOutTimed = 0.35
    static let fadeOutDismiss = 0.15
}

/// App settings, persisted in UserDefaults.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var trigger: TriggerMode { didSet { d.set(trigger.rawValue, forKey: "trigger") } }
    @Published var provider: AIProvider { didSet { d.set(provider.rawValue, forKey: "provider") } }
    @Published var claudeModel: String { didSet { d.set(claudeModel, forKey: "claudeModel") } }
    @Published var codexModel: String { didSet { d.set(codexModel, forKey: "codexModel") } }
    /// Chosen model per ACP agent id ("" = the agent's default).
    @Published var acpModels: [String: String] { didSet { d.set(acpModels, forKey: "acpModels") } }
    @Published var claudePath: String { didSet { d.set(claudePath, forKey: "claudePath") } }
    @Published var codexPath: String { didSet { d.set(codexPath, forKey: "codexPath") } }
    /// Where captures are saved; nil = ~/Pictures/QuickSnap.
    @Published var capturesPath: String? { didSet { d.set(capturesPath, forKey: "capturesPath") } }
    /// The welcome page of the first-run onboarding was seen.
    @Published var welcomeSeen: Bool { didSet { d.set(welcomeSeen, forKey: "welcomeSeen") } }
    /// The one-time AI provider setup has been completed (or skipped).
    @Published var providerSetupDone: Bool { didSet { d.set(providerSetupDone, forKey: "providerSetupDone") } }
    /// Models each ACP agent reported during setup, so Settings can offer them.
    @Published private var acpModelCatalog: [String: [ACPSession.ModelOption]] {
        didSet { d.set(try? JSONEncoder().encode(acpModelCatalog), forKey: "acpModelCatalog") }
    }

    private init() {
        trigger = TriggerMode(rawValue: d.string(forKey: "trigger") ?? "") ?? .either
        provider = AIProvider(rawValue: d.string(forKey: "provider") ?? "") ?? .claude
        claudeModel = d.string(forKey: "claudeModel") ?? AIProvider.claude.defaultModel
        codexModel = d.string(forKey: "codexModel") ?? AIProvider.codex.defaultModel
        acpModels = d.dictionary(forKey: "acpModels") as? [String: String] ?? [:]
        claudePath = d.string(forKey: "claudePath") ?? ""
        codexPath = d.string(forKey: "codexPath") ?? ""
        capturesPath = d.string(forKey: "capturesPath")
        providerSetupDone = d.bool(forKey: "providerSetupDone")
        welcomeSeen = d.bool(forKey: "welcomeSeen")
        acpModelCatalog = d.data(forKey: "acpModelCatalog")
            .flatMap { try? JSONDecoder().decode([String: [ACPSession.ModelOption]].self, from: $0) } ?? [:]
    }

    var model: String {
        get { model(for: provider) }
        set {
            switch provider {
            case .claude: claudeModel = newValue
            case .codex: codexModel = newValue
            case .acp(let id): acpModels[id] = newValue
            }
        }
    }

    func model(for p: AIProvider) -> String {
        switch p {
        case .claude: return claudeModel
        case .codex: return codexModel
        case .acp(let id): return acpModels[id] ?? ""
        }
    }

    /// Custom binary path; only the built-in CLIs have one (ACP agents are managed by QuickSnap).
    var path: String {
        get { pathOverride(for: provider) }
        set {
            switch provider {
            case .claude: claudePath = newValue
            case .codex: codexPath = newValue
            case .acp: break
            }
        }
    }

    func setPathOverride(_ path: String, for p: AIProvider) {
        switch p {
        case .claude: claudePath = path
        case .codex: codexPath = path
        case .acp: break
        }
    }

    func pathOverride(for p: AIProvider) -> String {
        switch p {
        case .claude: return claudePath
        case .codex: return codexPath
        case .acp: return ""
        }
    }

    func acpModelOptions(for id: String) -> [ACPSession.ModelOption] { acpModelCatalog[id] ?? [] }
    func setACPModelOptions(_ options: [ACPSession.ModelOption], for id: String) { acpModelCatalog[id] = options }

    var providerLabel: String {
        let m = model
        guard !m.isEmpty else { return provider.name }
        let label = provider.isACP ? provider.suggestedModels.first { $0.id == m }?.label ?? m : m
        return "\(provider.name) · \(label)"
    }

    var capturesFolder: URL {
        let url = capturesPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/QuickSnap", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
