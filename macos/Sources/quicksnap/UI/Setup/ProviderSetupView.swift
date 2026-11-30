import AppKit
import SwiftUI

/// The one-time "who runs AI edits?" setup: pick the claude / codex CLI or any agent from
/// the ACP registry, then install it, connect, and sign in if needed.
@MainActor
final class ProviderSetupModel: ObservableObject {
    enum Step: Int { case choose, connect, done }

    enum Phase: Equatable {
        case idle
        case installing(Double?)
        case connecting
        case needsAuth([ACPSession.AuthMethod])
        /// A sign-in is running (browser flow), or was handed to Terminal (`terminal == true`).
        case signingIn(method: String, terminal: Bool)
        case ready(String)
        /// The built-in CLI isn't installed.
        case missingCLI
        /// npx / uvx isn't on PATH.
        case missingRunner(String)
        case failed(String)
        /// The download itself failed (offline, server error, bad checksum).
        case installFailed(String)
        /// A custom path for the built-in CLI (from Settings) points at nothing runnable.
        case badPath(String)
    }

    /// Plain words for the errors people actually hit while downloading.
    static func friendly(_ error: Error) -> String {
        if let u = error as? URLError {
            switch u.code {
            case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .cannotConnectToHost, .timedOut:
                return "Your Mac seems to be offline. Check your internet connection, then try again."
            default: break
            }
        }
        return error.localizedDescription
    }

    @Published var step: Step = .choose
    @Published var query = ""
    @Published var selection: AIProvider?
    @Published var phase: Phase = .idle
    @Published var models: [ACPSession.ModelOption] = []
    @Published var model = ""
    /// Providers ready without any setup (installed CLIs, downloaded agents).
    @Published private(set) var installed: Set<AIProvider> = []
    /// What setup actually connected: the selection, or for Claude Code / Codex without their
    /// CLI, the official ACP version QuickSnap installs instead (same account).
    @Published private(set) var effective: AIProvider?
    /// npx downloading the agent on its first start: bytes so far, and the total when the
    /// registry says. nil when nothing is being downloaded.
    @Published private(set) var fetch: Fetch?
    struct Fetch: Equatable {
        var done: Int64
        var total: Int64?
        /// The registry's total, while it still holds: it leaves out deeper dependencies, so
        /// past it only the amount so far is shown.
        var knownTotal: Int64? { total.flatMap { done <= $0 ? $0 : nil } }
    }
    private var work: Task<Void, Never>?

    init(selection: AIProvider? = nil) {
        self.selection = selection
    }

    /// Hand-ranked by how widely used each agent is; the registry itself has no popularity data.
    /// Anything not listed follows alphabetically.
    static let popularity: [String] = [
        "claude", "codex", "gemini", "github-copilot-cli", "cursor", "opencode", "cline", "amp-acp",
        "goose", "kilo", "qwen-code", "junie", "kiro", "auggie", "factory-droid", "mistral-vibe",
        "devin", "grok-build", "antigravity-acp", "kimi-code", "qoder", "codebuddy-code", "poolside",
    ]

    /// Registry entries that are the same product as a built-in CLI (same account, same agent).
    static let twins: Set<String> = ["claude-acp", "codex-acp"]

    /// Every provider in one list: by popularity, or by match quality then popularity while searching.
    func options(_ agents: [ACPAgent]) -> [AIProvider] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        /// Lower is better; nil = no match. Names beat ids beat descriptions, which only count from 3 letters.
        func score(name: String, id: String, other: [String]) -> Int? {
            guard !q.isEmpty else { return 0 }
            let n = name.lowercased()
            if n.hasPrefix(q) { return 0 }
            if n.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(q) }) { return 1 }
            if n.contains(q) || id.lowercased().contains(q) { return 2 }
            if q.count >= 3, other.contains(where: { $0.lowercased().contains(q) }) { return 3 }
            return nil
        }
        let all: [(AIProvider, Int?)] = AIProvider.builtIn.map { p in
            (p, score(name: p.name, id: p.binaryName, other: [Self.builtInDescription(p), p == .claude ? "anthropic" : "openai"]))
        } + agents.filter { !Self.twins.contains($0.id) }.map { a in
            (.acp(a.id), score(name: a.name, id: a.id, other: [a.description] + (a.authors ?? [])))
        }
        func rank(_ p: AIProvider) -> Int {
            let key = p.isACP ? p.iconID : p.rawValue
            return Self.popularity.firstIndex(of: key) ?? Self.popularity.count
        }
        return all.compactMap { p, s in s.map { (p, $0) } }
            .sorted { a, b in
                (a.1, rank(a.0), a.0.name.lowercased()) < (b.1, rank(b.0), b.0.name.lowercased())
            }
            .map(\.0)
    }

    static func builtInDescription(_ p: AIProvider) -> String {
        switch p {
        case .claude: return "Anthropic's coding agent. Uses the claude CLI you're signed into."
        case .codex: return "OpenAI's coding agent. Uses the codex CLI you're signed into."
        case .acp(let id): return ACPRegistry.lookup(id)?.description ?? ""
        }
    }

    func refreshInstalled(_ agents: [ACPAgent]) {
        Task.detached {
            var found: Set<AIProvider> = []
            for p in AIProvider.builtIn where (try? AIEditor.resolveBinary(p, override: Settings.shared.pathOverride(for: p))) != nil {
                found.insert(p)
            }
            for a in agents {
                if case .binary = a.method, ACPInstaller.isInstalled(a) { found.insert(.acp(a.id)) }
            }
            await MainActor.run { [found] in self.installed = found }
        }
    }

    // MARK: Connecting

    /// Each install / connect / sign-in run gets a number; results from an older run
    /// (after Back, Try Again or Cancel) are ignored.
    private var attempt = 0
    private var isCurrent: Bool { !Task.isCancelled && attempt == runningAttempt }
    @TaskLocal private static var currentAttempt = -1
    private var runningAttempt: Int { Self.currentAttempt }

    private func start(_ body: @escaping @MainActor () async -> Void) {
        work?.cancel()
        attempt += 1
        let a = attempt
        work = Task {
            guard !Task.isCancelled, self.attempt == a else { return } // cancelled before it began
            await Self.$currentAttempt.withValue(a) { await body() }
        }
    }

    func connect() {
        guard let p = selection else { return }
        effective = nil
        step = .connect
        models = []
        model = Settings.shared.model(for: p)
        start { await self.run(p) }
    }

    /// Stops whatever is running (download, connection, sign-in).
    func cancel() {
        work?.cancel()
        work = nil
        attempt += 1
        fetch = nil
    }

    func back() {
        cancel()
        step = .choose
        phase = .idle
        effective = nil
    }

    func retry() { if let p = selection { start { await self.run(p) } } }

    private func run(_ p: AIProvider) async {
        guard isCurrent else { return }
        phase = .connecting
        guard case .acp(let id) = p else {
            let override = Settings.shared.pathOverride(for: p)
            let result: Result<String, Error> = await Task.detached {
                do {
                    let path = try AIEditor.resolveBinary(p, override: override)
                    let v = try await AIEditor.version(of: path)
                    return .success([v, NSString(string: path).abbreviatingWithTildeInPath].filter { !$0.isEmpty }.joined(separator: " · "))
                } catch { return .failure(error) }
            }.value
            guard isCurrent else { return }
            switch result {
            case .success(let detail):
                effective = p
                phase = .ready(detail)
            case .failure(AIEditor.AIError.cliNotFound):
                // No CLI: install the official ACP version instead, when it can run here.
                if let twin = p.acpTwin, let agent = ACPRegistry.lookup(twin),
                   ACPInstaller.runner(agent).map({ AIEditor.which($0) != nil }) ?? true {
                    effective = .acp(twin)
                    // Start from the model saved for that version, if one was ever saved
                    // ("" is a real choice there: the agent's default).
                    if let saved = Settings.shared.acpModels[twin] { model = saved }
                    await runACP(twin, shownAs: p)
                } else {
                    phase = .missingCLI
                }
            case .failure(AIEditor.AIError.pathInvalid(let path)): phase = .badPath(path)
            case .failure(let e): phase = .failed(e.localizedDescription)
            }
            return
        }
        effective = p
        await runACP(id, shownAs: p)
    }

    private func runACP(_ id: String, shownAs p: AIProvider) async {
        guard let agent = ACPRegistry.shared.agent(id) ?? ACPRegistry.lookup(id) else {
            phase = .failed("This agent isn't in the registry anymore."); return
        }
        if !ACPInstaller.isInstalled(agent) {
            if let runner = ACPInstaller.runner(agent) { phase = .missingRunner(runner); return }
            phase = .installing(nil)
            let a = runningAttempt
            do {
                try await ACPInstaller.install(agent) { f in
                    Task { @MainActor in
                        guard self.attempt == a, case .installing = self.phase else { return }
                        self.phase = .installing(f)
                    }
                }
            } catch {
                if isCurrent { phase = .installFailed(Self.friendly(error)) }
                return
            }
            installed.insert(.acp(id))
        }
        guard isCurrent else { return }
        phase = .connecting
        var watcher: Task<Void, Never>?
        var downloading: NpxDownload?
        var startTimeout: Double = 240
        if case .npx(let pkg) = agent.method {
            let download = NpxDownload(pkg)
            if await Task.detached(operation: { !download.isComplete }).value {
                downloading = download
                await Task.detached { download.removeLeftover() }.value
                guard isCurrent else { return }
                // On a slow connection the download alone can take many minutes. The bar shows
                // it's moving, and Back stops it.
                startTimeout = 1800
                fetch = Fetch(done: 0, total: nil)
                watcher = watch(download)
            }
        }
        let probe = await ACPSession.probe(agent, startTimeout: startTimeout)
        watcher?.cancel()
        if let downloading { await Task.detached { downloading.releaseLock() }.value } // the probe stopped npx
        if attempt == runningAttempt { fetch = nil }
        guard isCurrent else { return }
        switch probe {
        case .ready(let models, let current, let version):
            self.models = models
            Settings.shared.setACPModelOptions(models, for: id)
            if !model.isEmpty, !models.contains(where: { $0.id == model }) { model = "" }
            let how = ACPAgent.Method.label(agent.method)
            phase = .ready(["v\(version ?? agent.version)", how, current.flatMap { c in models.first { $0.id == c }?.name }.flatMap { $0.lowercased().hasPrefix("default") ? nil : "default model \($0)" }]
                .compactMap { $0 }.joined(separator: " · "))
        case .needsAuth(let methods): phase = .needsAuth(methods)
        case .failed(let message): phase = .failed(message)
        }
    }

    /// Follows npx filling its cache folder until the download is complete.
    private func watch(_ download: NpxDownload) -> Task<Void, Never> {
        let a = runningAttempt
        return Task {
            let sizer = Task {
                let total = await download.expectedBytes()
                if !Task.isCancelled, self.attempt == a, total != nil { self.fetch?.total = total }
            }
            defer { sizer.cancel() }
            while !Task.isCancelled {
                let (done, complete) = await Task.detached { (download.bytesOnDisk(), download.isComplete) }.value
                guard !Task.isCancelled, self.attempt == a, self.fetch != nil else { return }
                if complete { self.fetch = nil; return }
                self.fetch?.done = done
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func signIn(_ method: ACPSession.AuthMethod) {
        guard case .acp(let id) = effective ?? selection, let agent = ACPRegistry.lookup(id) else { return }
        phase = .signingIn(method: method.name, terminal: method.type == "terminal")
        start {
            do {
                try await ACPSession.authenticate(agent, method)
                if method.type == "terminal" { return } // the user comes back and presses Check Again
                guard self.isCurrent else { return }
                await self.runACP(id, shownAs: self.selection ?? .acp(id))
            } catch {
                if self.isCurrent { self.phase = .failed(error.localizedDescription) }
            }
        }
    }

    /// Saves the choice. Returns false if there's nothing to save.
    func finish() {
        guard let p = effective ?? selection else { return }
        let s = Settings.shared
        s.provider = p
        if p.isACP { s.model = model }
        s.providerSetupDone = true
        AIStatus.shared.refresh(full: true)
    }

    /// "Use …": save the choice and show the finished screen.
    func complete() {
        finish()
        withAnimation(.snappy(duration: 0.3)) { step = .done }
    }

    /// Where the step indicator is: 0 choose, 1 install, 2 connect, 3 done.
    var progress: (current: Int, completed: Int) {
        switch step {
        case .choose: return (0, 0)
        case .done: return (3, 4)
        case .connect:
            switch phase {
            case .installing, .installFailed, .missingCLI, .missingRunner, .badPath: return (1, 1)
            case .connecting where fetch != nil: return (1, 1)
            case .ready: return (3, 3)
            default: return (2, 2)
            }
        }
    }

    var isReady: Bool { if case .ready = phase { return true } else { return false } }
}

private extension ACPAgent.Method {
    static func label(_ m: ACPAgent.Method?) -> String? {
        switch m {
        case .binary: return "installed by QuickSnap"
        case .npx: return "runs with npx"
        case .uvx: return "runs with uvx"
        case nil: return nil
        }
    }
}

struct ProviderSetupView: View {
    @ObservedObject var model: ProviderSetupModel
    @ObservedObject private var registry = ACPRegistry.shared
    var onDone: () -> Void

    var body: some View {
        Group {
            switch model.step {
            case .choose: ProviderChooser(model: model, registry: registry, onSkip: skip)
            case .connect: ProviderConnect(model: model, onDone: model.complete)
            case .done: ProviderDone(model: model, onClose: onDone)
            }
        }
        .animation(.snappy(duration: 0.3), value: model.step)
        .frame(width: 600, height: 640)
        .onAppear {
            model.refreshInstalled(registry.agents)
            registry.refresh()
        }
        .onDisappear { model.cancel() }
    }

    private func skip() {
        Settings.shared.providerSetupDone = true
        onDone()
    }
}

// MARK: Step 1: choose

private struct ProviderChooser: View {
    @ObservedObject var model: ProviderSetupModel
    @ObservedObject var registry: ACPRegistry
    var onSkip: () -> Void
    @FocusState private var searchFocused: Bool

    var body: some View {
        let flat = model.options(registry.agents)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    AppGlyph(size: 46)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Choose an AI agent").font(.title2.weight(.semibold))
                        Text("QuickSnap hands AI edits to an agent you already use, with your own account. You can change this later in Settings.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                searchField(flat)
            }
            .padding(.horizontal, 22)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2, pinnedViews: []) {
                        ForEach(flat) { row($0) }
                        if flat.isEmpty {
                            VStack(spacing: 6) {
                                Image(systemName: "magnifyingglass").font(.title).foregroundStyle(.tertiary)
                                Text("No agents match “\(model.query)”").foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .onChange(of: model.selection) { _, s in
                    if let s { withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(s.id) } }
                }
            }

            Divider()
            HStack {
                Button("Skip for Now", action: onSkip)
                Spacer()
                Link(destination: URL(string: "https://agentclientprotocol.com/get-started/registry")!) {
                    Text("About the ACP Registry").font(.callout)
                }
                .buttonStyle(.link)
                .padding(.trailing, 8)
                Button("Continue") { model.connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selection.map { s in !flat.contains(s) } ?? true)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .onAppear { searchFocused = true }
    }

    private func searchField(_ flat: [AIProvider]) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search Claude, Codex, Gemini, Copilot…", text: $model.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onKeyPress(.downArrow) { move(1, flat); return .handled }
                .onKeyPress(.upArrow) { move(-1, flat); return .handled }
            if registry.refreshing {
                ProgressView().controlSize(.small).help("Updating the registry…")
            }
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain)
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.primary.opacity(0.08)))
        .onChange(of: model.query) { _, _ in
            if !model.query.isEmpty { model.selection = model.options(registry.agents).first }
        }
    }

    private func move(_ delta: Int, _ flat: [AIProvider]) {
        guard !flat.isEmpty else { return }
        let i = model.selection.flatMap { flat.firstIndex(of: $0) } ?? (delta > 0 ? -1 : flat.count)
        model.selection = flat[min(max(i + delta, 0), flat.count - 1)]
    }

    private func row(_ p: AIProvider) -> some View {
        ProviderRow(provider: p, selected: model.selection == p, installed: model.installed.contains(p))
            .id(p.id)
            .onTapGesture(count: 2) { model.selection = p; model.connect() }
            .simultaneousGesture(TapGesture().onEnded { model.selection = p })
    }
}

private struct ProviderRow: View {
    let provider: AIProvider
    let selected: Bool
    let installed: Bool
    @State private var hovering = false

    var body: some View {
        let agent = provider.acpAgent
        HStack(spacing: 12) {
            ProviderIconTile(provider: provider, size: 36, selected: selected)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(provider.name).font(.system(size: 13, weight: .semibold))
                    if let agent { Text(agent.version).font(.caption).foregroundStyle(.tertiary).monospacedDigit() }
                    if installed {
                        Text("Installed")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.green.opacity(0.14), in: Capsule())
                    }
                }
                Text(agent?.description ?? ProviderSetupModel.builtInDescription(provider))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(kind)
                .font(.caption)
                .foregroundStyle(.tertiary)
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color.accentColor)
                .opacity(selected ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.14) : hovering ? Color.primary.opacity(0.05) : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var kind: String {
        guard let agent = provider.acpAgent else { return "CLI" }
        return agent.method?.label ?? ""
    }
}

// MARK: Step 2: connect

private struct ProviderConnect: View {
    @ObservedObject var model: ProviderSetupModel
    var onDone: () -> Void
    @State private var copied = false

    var body: some View {
        let p = model.selection ?? .claude
        let agent = p.acpAgent
        VStack(spacing: 0) {
            ZStack {
                SetupSteps(progress: model.progress)
                HStack {
                    Button { model.back() } label: { Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)) }
                        .buttonStyle(.borderless)
                        .help("All agents")
                    Spacer()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)

            Spacer(minLength: 0)
            VStack(spacing: 10) {
                ProviderIconTile(provider: p, size: 80)
                    .shadow(color: (ProviderBrand.color(p.iconID)?.tint ?? .black).opacity(0.35), radius: 20, y: 6)
                Text(p.name).font(.title.weight(.semibold))
                Text(agent?.description ?? (model.effective?.isACP == true
                    ? "There's no \(p.binaryName) CLI on this Mac, so QuickSnap sets up its own copy. It uses your \(p == .claude ? "Claude" : "ChatGPT") account."
                    : ProviderSetupModel.builtInDescription(p)))
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
                if let agent { meta(agent) }
            }
            .padding(.top, 6)
            .padding(.horizontal, 30)

            VStack(spacing: 0) {
                statusCard(p, agent)
            }
            .padding(.horizontal, 30)
            .padding(.top, 24)

            Spacer(minLength: 0)
            Spacer(minLength: 0)
            Divider()
            HStack {
                Button("Back") { model.back() }
                Spacer()
                Button("Use \(p.name)", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.isReady)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
    }

    private static func fetchDetail(_ f: ProviderSetupModel.Fetch) -> String {
        let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let amount = f.knownTotal.map { "\(size(f.done)) of \(size($0))" } ?? "\(size(f.done)) so far"
        // The amount on a line of its own, so the card doesn't change height as the numbers grow.
        return "It runs with npx, which downloads it once, on the first start.\n\(amount)"
    }

    private func meta(_ a: ACPAgent) -> some View {
        HStack(spacing: 6) {
            Text("v\(a.version)")
            if let by = a.authors?.first { Text("·"); Text(by).lineLimit(1) }
            if let lic = a.license { Text("·"); Text(lic) }
            if let url = a.homepage { Text("·"); Link("Website", destination: url).buttonStyle(.link) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func statusCard(_ p: AIProvider, _ agent: ACPAgent?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.phase {
            case .connecting where model.fetch != nil:
                let f = model.fetch!
                StatusRow(state: .working, title: "Downloading \(p.name)…", detail: Self.fetchDetail(f))
                ProgressView(value: f.knownTotal.map { min(Double(f.done) / Double(max($0, 1)), 0.99) } ?? 0)
                    .progressViewStyle(.linear).opacity(f.knownTotal == nil ? 0.4 : 1)
            case .idle, .connecting:
                StatusRow(state: .working, title: "Connecting to \(p.name)…",
                          detail: (agent ?? model.effective?.acpAgent) != nil ? "Starting the agent and checking your sign-in." : "Checking the \(p.binaryName) CLI.")
            case .installing(let f):
                StatusRow(state: .working, title: "Downloading \(p.name)…",
                          detail: agent.flatMap { if case .binary(let t) = $0.method, t.sha256 != nil { return true } else { return nil } } != nil
                            ? "Into QuickSnap's own folder, checked against the registry's checksum."
                            : "Into QuickSnap's own folder.")
                ProgressView(value: f ?? 0).progressViewStyle(.linear).opacity(f == nil ? 0.4 : 1)
            case .ready(let detail) where model.effective?.isACP == false:
                // Only `--version` was checked: say what we know, and how to sign in if needed.
                StatusRow(state: .done, title: "Found \(p.name)",
                          detail: detail + "\nQuickSnap uses the account you're signed into there. Not signed in yet? Run `\(p.binaryName)` in Terminal once.")
            case .ready(let detail):
                StatusRow(state: .done, title: "\(p.name) is ready", detail: detail)
                if (model.effective ?? p).isACP { modelPicker }
            case .needsAuth(let methods):
                StatusRow(state: .attention, title: "Sign in to \(p.name)",
                          detail: "QuickSnap uses your own \(p.name) account. Pick how to sign in:")
                VStack(spacing: 8) {
                    ForEach(methods, id: \.id) { m in
                        Button { model.signIn(m) } label: {
                            HStack {
                                Image(systemName: m.type == "terminal" ? "terminal" : "person.badge.key")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.name).fontWeight(.medium)
                                    if let d = m.description, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                }
                                Spacer()
                                Image(systemName: "arrow.up.forward").foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            case .signingIn(let method, let terminal):
                StatusRow(state: terminal ? .attention : .working, title: terminal ? "Finish signing in in Terminal" : "Signing in with \(method)…",
                          detail: terminal ? "When Terminal says you're signed in, come back here." : "Continue in your browser. QuickSnap waits here.")
                HStack {
                    Spacer()
                    if terminal { Button("Check Again") { model.retry() } } else { Button("Cancel") { model.retry() } }
                }
            case .missingCLI:
                StatusRow(state: .attention, title: "\(p.name) isn't installed",
                          detail: "Paste this in Terminal, then run `\(p.binaryName)` once to sign in.")
                command(p.installCommand)
                HStack {
                    Link("Install guide", destination: p.installURL).font(.callout).buttonStyle(.link)
                    Spacer()
                    Button("Check Again") { model.retry() }
                }
            case .missingRunner(let runner):
                let node = runner == "npx"
                StatusRow(state: .attention, title: "\(p.name) needs \(node ? "Node.js" : "uv")",
                          detail: "It runs with `\(runner)`, which isn't installed. Install \(node ? "Node.js" : "uv"), then check again.")
                command(node ? "brew install node" : "curl -LsSf https://astral.sh/uv/install.sh | sh")
                HStack {
                    Link(node ? "nodejs.org" : "uv docs",
                         destination: URL(string: node ? "https://nodejs.org" : "https://docs.astral.sh/uv/")!).font(.callout).buttonStyle(.link)
                    Spacer()
                    Button("Check Again") { model.retry() }
                }
            case .failed(let message):
                StatusRow(state: .failed, title: "Couldn't connect to \(p.name)", detail: message)
                HStack { Spacer(); Button("Try Again") { model.retry() } }
            case .badPath(let path):
                StatusRow(state: .failed, title: "\(p.name) isn't at the path set in Settings",
                          detail: NSString(string: path).abbreviatingWithTildeInPath)
                HStack {
                    Spacer()
                    Button("Locate…") { locate(p) }
                    Button("Use Default") { Settings.shared.setPathOverride("", for: p); model.retry() }
                }
            case .installFailed(let message):
                StatusRow(state: .failed, title: "Couldn't download \(p.name)", detail: message)
                HStack { Spacer(); Button("Try Again") { model.retry() } }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)))
        .animation(.snappy(duration: 0.2), value: model.phase)
    }

    private func locate(_ p: AIProvider) {
        let panel = NSOpenPanel()
        panel.message = "Choose the \(p.binaryName) program"
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSString(string: "~/.local/bin").expandingTildeInPath)
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            Settings.shared.setPathOverride(url.path, for: p)
            model.retry()
        }
    }

    private var modelPicker: some View {
        HStack {
            Image(systemName: "cpu").foregroundStyle(.secondary).frame(width: 22)
            Text("Model")
            Spacer()
            Picker("", selection: $model.model) {
                Text("Agent default").tag("")
                if !model.models.isEmpty { Divider() }
                ForEach(model.models, id: \.id) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.models.isEmpty)
        }
    }

    private func command(_ text: String) -> some View {
        HStack(spacing: 0) {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .padding(.horizontal, 10)
            Spacer(minLength: 8)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            }
            .controlSize(.small)
            .padding(.trailing, 5)
        }
        .frame(height: 30)
        .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct StatusRow: View {
    enum State { case working, done, attention, failed }
    let state: State
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                switch state {
                case .working: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .attention: Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            .font(.title3)
            .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(.init(detail)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: Step indicator

/// Choose → Install → Connect → Done, as dots joined by lines.
private struct SetupSteps: View {
    let progress: (current: Int, completed: Int)
    private let titles = ["Choose", "Install", "Connect", "Done"]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(titles.indices, id: \.self) { i in
                VStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .fill(i < progress.completed ? AnyShapeStyle(Color.accentColor)
                                  : i == progress.current ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.primary.opacity(0.08)))
                        if i < progress.completed {
                            Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        } else if i == progress.current {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                        }
                    }
                    .frame(width: 16, height: 16)
                    Text(titles[i])
                        .font(.caption2.weight(i == progress.current ? .semibold : .regular))
                        .foregroundStyle(i <= progress.current ? .primary : .secondary)
                }
                .frame(width: 58)
                if i < titles.count - 1 {
                    Rectangle()
                        .fill(i < progress.completed ? Color.accentColor : Color.primary.opacity(0.12))
                        .frame(width: 34, height: 1.5)
                        .padding(.top, 7)
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: progress.current)
        .animation(.snappy(duration: 0.25), value: progress.completed)
    }
}

// MARK: Step 3: done

private struct ProviderDone: View {
    @ObservedObject var model: ProviderSetupModel
    @ObservedObject private var settings = Settings.shared
    var onClose: () -> Void
    @State private var appeared = false

    var body: some View {
        let p = model.selection ?? settings.provider
        VStack(spacing: 0) {
            SetupSteps(progress: model.progress)
                .padding(.top, 18)

            Spacer(minLength: 0)
            ZStack(alignment: .bottomTrailing) {
                ProviderIconTile(provider: p, size: 88)
                    .shadow(color: (ProviderBrand.color(p.iconID)?.tint ?? .black).opacity(0.35), radius: 22, y: 6)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .background(Circle().fill(.background).padding(2))
                    .offset(x: 10, y: 10)
                    .scaleEffect(appeared ? 1 : 0.3)
                    .opacity(appeared ? 1 : 0)
            }
            Text("You're all set").font(.largeTitle.weight(.semibold)).padding(.top, 22)
            Text("AI edits now run through \(p.name), with your own account.")
                .font(.title3).foregroundStyle(.secondary)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 0) {
                tip(number: 1, title: "Take a screenshot", detail: "Tap \(settings.trigger.short). Hold them to record instead.") {
                    HStack(spacing: 4) { ForEach(0..<2, id: \.self) { _ in Keycap(settings.trigger == .bothShift ? "⇧" : "⌘") } }
                }
                Divider().padding(.leading, 52)
                tip(number: 2, title: "Describe an edit", detail: "Type it under the preview and press Return.") {
                    HStack(spacing: 7) {
                        AIOrb(active: false, size: 13)
                        Text("Blur the email addresses").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.1)))
                }
            }
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)))
            .padding(.horizontal, 44)
            .padding(.top, 30)

            Spacer(minLength: 0)
            Spacer(minLength: 0)
            Divider()
            HStack {
                Text("Change this anytime in Settings → AI edits.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6).delay(0.15)) { appeared = true } }
    }

    private func tip<Trailing: View>(number: Int, title: String, detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 24)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct Keycap: View {
    let symbol: String
    init(_ symbol: String) { self.symbol = symbol }
    var body: some View {
        Text(symbol)
            .font(.system(size: 13, weight: .medium))
            .frame(width: 28, height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.background.opacity(0.8))
                    .shadow(color: .black.opacity(0.25), radius: 0, y: 1)
            )
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.primary.opacity(0.15)))
    }
}
