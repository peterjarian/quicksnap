import Combine
import Foundation

/// Whether the chosen AI CLI is usable, shown in Settings and used by the popup
/// to explain what's missing instead of failing on submit.
@MainActor
final class AIStatus: ObservableObject {
    static let shared = AIStatus()

    enum State: Equatable {
        case checking
        /// Found the binary; `version` is empty until a full check has run.
        case ready(path: String, version: String)
        case missing
        /// A custom path was set but nothing runnable is there.
        case badPath(String)
        /// The binary exists but `--version` failed.
        case broken(String)

        var isUsable: Bool { if case .ready = self { return true } else { return false } }
    }

    @Published private(set) var state: State = .checking
    /// For screenshots of specific states (`--demo`): pins `state`.
    var pinned: State? { didSet { if let pinned { state = pinned } } }
    private let settings = Settings.shared
    private var generation = 0
    private var bag = Set<AnyCancellable>()

    private init() {
        settings.$provider.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh(full: true) }
        }.store(in: &bag)
    }

    /// `full` also runs `--version` (Settings); otherwise only checks the binary exists (popup).
    func refresh(full: Bool) {
        guard pinned == nil else { return }
        generation += 1
        let gen = generation
        let provider = settings.provider
        let override = settings.pathOverride(for: provider)
        // Only show "checking" if it takes a moment, so quick checks don't flash.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if gen == generation { state = .checking }
        }
        if case .acp(let id) = provider {
            Task {
                let next: State = await Task.detached {
                    guard let agent = ACPRegistry.lookup(id), let launch = try? ACPInstaller.launch(for: agent) else { return .missing }
                    return .ready(path: launch.executable, version: "v\(agent.version)")
                }.value
                guard gen == generation, pinned == nil else { return }
                generation += 1
                state = next
            }
            return
        }
        Task {
            let resolved: Result<String, Error> = await Task.detached {
                Result { try AIEditor.resolveBinary(provider, override: override) }
            }.value
            var next: State
            switch resolved {
            case .failure(AIEditor.AIError.pathInvalid(let p)): next = .badPath(p)
            case .failure: next = .missing
            case .success(let path):
                next = .ready(path: path, version: "")
                if !full, case .ready(path, let known) = state { next = .ready(path: path, version: known) }
                if full {
                    do { next = .ready(path: path, version: try await AIEditor.version(of: path)) } catch {
                        next = .broken(error.localizedDescription)
                    }
                }
            }
            guard gen == generation, pinned == nil else { return }
            generation += 1 // cancels the pending "checking"
            state = next
        }
    }
}
