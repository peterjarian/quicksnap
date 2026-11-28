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

enum AIProvider: String, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var name: String { self == .claude ? "Claude Code" : "Codex" }
    var binaryName: String { rawValue }
    var defaultModel: String { self == .claude ? "haiku" : "gpt-6-luna" }
    /// Small, fast models worth offering; the user can still type any other.
    var suggestedModels: [(id: String, label: String)] {
        switch self {
        case .claude: return [("haiku", "Haiku · fastest"), ("sonnet", "Sonnet"), ("opus", "Opus · slowest")]
        case .codex: return [("gpt-6-luna", "gpt-6-luna · fastest")]
        }
    }
    var installCommand: String {
        self == .claude ? "curl -fsSL https://claude.ai/install.sh | bash" : "npm install -g @openai/codex"
    }
    var installURL: URL {
        URL(string: self == .claude ? "https://docs.claude.com/en/docs/claude-code/setup" : "https://github.com/openai/codex")!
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
    @Published var claudePath: String { didSet { d.set(claudePath, forKey: "claudePath") } }
    @Published var codexPath: String { didSet { d.set(codexPath, forKey: "codexPath") } }
    /// Where captures are saved; nil = ~/Pictures/QuickSnap.
    @Published var capturesPath: String? { didSet { d.set(capturesPath, forKey: "capturesPath") } }

    private init() {
        trigger = TriggerMode(rawValue: d.string(forKey: "trigger") ?? "") ?? .either
        provider = AIProvider(rawValue: d.string(forKey: "provider") ?? "") ?? .claude
        claudeModel = d.string(forKey: "claudeModel") ?? AIProvider.claude.defaultModel
        codexModel = d.string(forKey: "codexModel") ?? AIProvider.codex.defaultModel
        claudePath = d.string(forKey: "claudePath") ?? ""
        codexPath = d.string(forKey: "codexPath") ?? ""
        capturesPath = d.string(forKey: "capturesPath")
    }

    var model: String {
        get { provider == .claude ? claudeModel : codexModel }
        set { if provider == .claude { claudeModel = newValue } else { codexModel = newValue } }
    }

    var path: String {
        get { pathOverride(for: provider) }
        set { if provider == .claude { claudePath = newValue } else { codexPath = newValue } }
    }

    func pathOverride(for p: AIProvider) -> String { p == .claude ? claudePath : codexPath }
    var providerLabel: String { "\(provider.name) · \(model)" }

    var capturesFolder: URL {
        let url = capturesPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/QuickSnap", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
