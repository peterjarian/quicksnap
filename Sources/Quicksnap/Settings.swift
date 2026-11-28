import Foundation
import Combine

enum TriggerMode: String, CaseIterable, Identifiable {
    case bothCommand, bothShift, either
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bothCommand: return "Both ⌘ keys (left + right)"
        case .bothShift: return "Both ⇧ keys (left + right)"
        case .either: return "Both ⌘ or both ⇧"
        }
    }
}

enum AIProvider: String, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var name: String { self == .claude ? "Claude" : "Codex" }
    var binaryName: String { rawValue }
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
    /// Seconds the shortcut must stay held before a screenshot turns into a recording.
    @Published var holdDelay: Double { didSet { d.set(holdDelay, forKey: "holdDelay") } }
    @Published var showCursorInVideo: Bool { didSet { d.set(showCursorInVideo, forKey: "showCursorInVideo") } }
    /// Seconds before an untouched popup hides itself. 0 = never.
    @Published var autoHide: Double { didSet { d.set(autoHide, forKey: "autoHide") } }

    static let defaultClaudeModel = "haiku"
    static let defaultCodexModel = "gpt-6-luna"

    private init() {
        trigger = TriggerMode(rawValue: d.string(forKey: "trigger") ?? "") ?? .either
        provider = AIProvider(rawValue: d.string(forKey: "provider") ?? "") ?? .claude
        claudeModel = d.string(forKey: "claudeModel") ?? Settings.defaultClaudeModel
        codexModel = d.string(forKey: "codexModel") ?? Settings.defaultCodexModel
        claudePath = d.string(forKey: "claudePath") ?? ""
        codexPath = d.string(forKey: "codexPath") ?? ""
        holdDelay = d.object(forKey: "holdDelay") as? Double ?? 0.5
        showCursorInVideo = d.object(forKey: "showCursorInVideo") as? Bool ?? true
        autoHide = d.object(forKey: "autoHide") as? Double ?? 20
    }

    var model: String { provider == .claude ? claudeModel : codexModel }
    func pathOverride(for p: AIProvider) -> String { p == .claude ? claudePath : codexPath }
    var providerLabel: String { "\(provider.name) · \(model)" }

    var capturesFolder: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Quicksnap", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
