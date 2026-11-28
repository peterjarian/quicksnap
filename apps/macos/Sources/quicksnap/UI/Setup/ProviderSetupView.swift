import AppKit
import SwiftUI

/// The one-time "who runs AI edits?" setup: pick the claude / codex CLI or any agent from
/// the ACP registry, then install it, connect, and sign in if needed.
@MainActor
final class ProviderSetupModel: ObservableObject {
    enum Step { case choose, connect }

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
    }

    @Published var step: Step = .choose
    @Published var query = ""
    @Published var selection: AIProvider?
    @Published var phase: Phase = .idle
    @Published var models: [ACPSession.ModelOption] = []
    @Published var model = ""
    /// Providers ready without any setup (installed CLIs, downloaded agents).
    @Published private(set) var installed: Set<AIProvider> = []
    /// `--demo`: don't start real installs or checks.
    var demo = false

    /// `--demo`: show a specific state.
    func pin(_ step: Step, _ phase: Phase, models: [ACPSession.ModelOption] = [], model: String = "") {
        demo = true
        self.step = step
        self.phase = phase
        self.models = models
        self.model = model
    }
    private var work: Task<Void, Never>?

    init(selection: AIProvider? = nil) {
        self.selection = selection
    }

    func options(_ agents: [ACPAgent]) -> (builtIn: [AIProvider], registry: [AIProvider]) {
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
        func ranked<T>(_ items: [T], _ key: (T) -> Int?, _ make: (T) -> AIProvider) -> [AIProvider] {
            items.compactMap { i in key(i).map { (i, $0) } }
                .enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
                .map { make($0.element.0) }
        }
        let builtIn = ranked(AIProvider.builtIn, {
            score(name: $0.name, id: $0.binaryName, other: [Self.builtInDescription($0), $0 == .claude ? "anthropic" : "openai"])
        }, { $0 })
        let registry = ranked(agents, { a in score(name: a.name, id: a.id, other: [a.description] + (a.authors ?? [])) }, { .acp($0.id) })
        return (builtIn, registry)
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

    func connect() {
        guard let p = selection else { return }
        step = .connect
        models = []
        model = Settings.shared.model(for: p)
        guard !demo else { return }
        work?.cancel()
        work = Task { await run(p) }
    }

    func back() {
        work?.cancel()
        work = nil
        step = .choose
        phase = .idle
    }

    func retry() { if let p = selection { work?.cancel(); work = Task { await run(p) } } }

    private func run(_ p: AIProvider) async {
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
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let detail): phase = .ready(detail)
            case .failure(AIEditor.AIError.cliNotFound): phase = .missingCLI
            case .failure(let e): phase = .failed(e.localizedDescription)
            }
            return
        }
        guard let agent = ACPRegistry.shared.agent(id) ?? ACPRegistry.lookup(id) else {
            phase = .failed("This agent isn't in the registry anymore."); return
        }
        if !ACPInstaller.isInstalled(agent) {
            if let runner = ACPInstaller.runner(agent) { phase = .missingRunner(runner); return }
            phase = .installing(nil)
            do {
                try await ACPInstaller.install(agent) { f in
                    Task { @MainActor in if case .installing = self.phase { self.phase = .installing(f) } }
                }
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
                return
            }
            installed.insert(p)
        }
        guard !Task.isCancelled else { return }
        phase = .connecting
        let probe = await ACPSession.probe(agent)
        guard !Task.isCancelled else { return }
        switch probe {
        case .ready(let models, let current, let version):
            self.models = models
            Settings.shared.setACPModelOptions(models, for: id)
            if !model.isEmpty, !models.contains(where: { $0.id == model }) { model = "" }
            let how = ACPAgent.Method.label(agent.method)
            phase = .ready(["v\(version ?? agent.version)", how, current.flatMap { c in models.first { $0.id == c }?.name }.flatMap { $0.lowercased() == "default" ? nil : "default model \($0)" }]
                .compactMap { $0 }.joined(separator: " · "))
        case .needsAuth(let methods): phase = .needsAuth(methods)
        case .failed(let message): phase = .failed(message)
        }
    }

    func signIn(_ method: ACPSession.AuthMethod) {
        guard case .acp(let id) = selection, let agent = ACPRegistry.lookup(id) else { return }
        phase = .signingIn(method: method.name, terminal: method.type == "terminal")
        work?.cancel()
        work = Task {
            do {
                try await ACPSession.authenticate(agent, method)
                if method.type == "terminal" { return } // the user comes back and presses Check Again
                await run(.acp(id))
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
            }
        }
    }

    /// Saves the choice. Returns false if there's nothing to save.
    func finish() {
        guard let p = selection else { return }
        let s = Settings.shared
        s.provider = p
        if p.isACP { s.model = model }
        s.providerSetupDone = true
        AIStatus.shared.refresh(full: true)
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
            case .connect: ProviderConnect(model: model, onDone: { model.finish(); onDone() })
            }
        }
        .frame(width: 600, height: 640)
        .onAppear {
            model.refreshInstalled(registry.agents)
            if !model.demo { registry.refresh() }
        }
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
        let options = model.options(registry.agents)
        let flat = options.builtIn + options.registry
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
                        if !options.builtIn.isEmpty {
                            sectionHeader("Your CLIs", detail: nil)
                            ForEach(options.builtIn) { row($0) }
                        }
                        if !options.registry.isEmpty {
                            sectionHeader("ACP Registry", detail: "\(options.registry.count) agents")
                                .padding(.top, options.builtIn.isEmpty ? 0 : 10)
                            ForEach(options.registry) { row($0) }
                        }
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
            let o = model.options(registry.agents)
            if !model.query.isEmpty { model.selection = (o.builtIn + o.registry).first }
        }
    }

    private func move(_ delta: Int, _ flat: [AIProvider]) {
        guard !flat.isEmpty else { return }
        let i = model.selection.flatMap { flat.firstIndex(of: $0) } ?? (delta > 0 ? -1 : flat.count)
        model.selection = flat[min(max(i + delta, 0), flat.count - 1)]
    }

    private func sectionHeader(_ title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            if let detail { Text(detail).font(.caption).foregroundStyle(.tertiary) }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 4)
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
            HStack {
                Button { model.back() } label: { Label("All Agents", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)

            Spacer(minLength: 0)
            VStack(spacing: 10) {
                ProviderIconTile(provider: p, size: 72)
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                Text(p.name).font(.title.weight(.semibold))
                Text(agent?.description ?? ProviderSetupModel.builtInDescription(p))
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

    private func meta(_ a: ACPAgent) -> some View {
        HStack(spacing: 6) {
            Text("v\(a.version)")
            if let by = a.authors?.first { Text("·"); Text(by).lineLimit(1) }
            if let lic = a.license { Text("·"); Text(lic) }
            if let url = a.homepage { Text("·"); Link("Website", destination: url) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func statusCard(_ p: AIProvider, _ agent: ACPAgent?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.phase {
            case .idle, .connecting:
                StatusRow(state: .working, title: "Connecting to \(p.name)…",
                          detail: agent.map { ACPInstaller.runner($0) != nil ? "The first start can take a minute while \(ACPInstaller.runner($0)!) fetches it." : "Starting the agent and checking your sign-in." } ?? "Checking the \(p.binaryName) CLI.")
            case .installing(let f):
                StatusRow(state: .working, title: "Downloading \(p.name)…",
                          detail: agent.flatMap { if case .binary(let t) = $0.method, t.sha256 != nil { return true } else { return nil } } != nil
                            ? "Into QuickSnap's own folder, checked against the registry's checksum."
                            : "Into QuickSnap's own folder.")
                ProgressView(value: f ?? 0).progressViewStyle(.linear).opacity(f == nil ? 0.4 : 1)
            case .ready(let detail):
                StatusRow(state: .done, title: "\(p.name) is ready", detail: detail)
                if p.isACP { modelPicker }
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
                    Link("Install guide", destination: p.installURL).font(.callout)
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
                         destination: URL(string: node ? "https://nodejs.org" : "https://docs.astral.sh/uv/")!).font(.callout)
                    Spacer()
                    Button("Check Again") { model.retry() }
                }
            case .failed(let message):
                StatusRow(state: .failed, title: "Couldn't connect to \(p.name)", detail: message)
                HStack { Spacer(); Button("Try Again") { model.retry() } }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)))
        .animation(.snappy(duration: 0.2), value: model.phase)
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
