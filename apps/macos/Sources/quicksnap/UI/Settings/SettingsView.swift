import AppKit
import Combine
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared
    @ObservedObject var ai = AIStatus.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// The user picked "Other…"; a model outside the suggestions also counts as custom.
    @State private var wantsCustomModel = false
    @State private var copiedCommand = false
    @State private var showInstallHelp = false

    private var customModel: Bool {
        wantsCustomModel || !settings.provider.suggestedModels.contains { $0.id == settings.model }
    }

    var body: some View {
        Form {
            Section {
                header
            }

            Section {
                SettingRow("Shortcut", icon: "command", color: .gray) {
                    Picker("", selection: $settings.trigger) {
                        ForEach(TriggerMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            } header: {
                Text("Capture")
            } footer: {
                Text("Tap \(settings.trigger.short) for a screenshot. Hold them for a second to start recording, then tap again to stop.")
                    .settingsFooter()
            }

            Section {
                HStack(spacing: 10) {
                    ProviderIconTile(provider: settings.provider, size: 22)
                    Text("Provider")
                    Spacer()
                    Text(settings.provider.name).foregroundStyle(.secondary)
                    Button("Change…") { wantsCustomModel = false; openSetup(nil) }
                }
                SettingRow("Model", icon: "cpu", color: .indigo) { modelPicker }
                if customModel {
                    TextField("Model name", text: $settings.model,
                              prompt: Text(settings.provider.isACP ? "Model id" : settings.provider.defaultModel))
                        .textFieldStyle(.roundedBorder)
                }
                statusRow
            } header: {
                Text("AI edits")
            } footer: {
                Text(settings.provider.isACP
                     ? "QuickSnap runs \(settings.provider.name) over the Agent Client Protocol with your own account. It edits with QuickSnap's own tools (exact text detection, blur, crop, arrows…), so a small, fast model is plenty."
                     : "QuickSnap runs the \(settings.provider.name) you're already signed into. No API key needed. It edits with QuickSnap's own tools (exact text detection, blur, crop, arrows…), so a small, fast model is plenty.")
                    .settingsFooter()
            }

            Section {
                SettingRow("Open at login", icon: "power", color: .green) {
                    Toggle("", isOn: $launchAtLogin)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: launchAtLogin) { _, on in
                            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                            catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                        }
                }
                SettingRow("Save captures to", icon: "folder.fill", color: .blue) {
                    Menu {
                        Button("Show in Finder") { NSWorkspace.shared.open(settings.capturesFolder) }
                        Button("Choose Folder…", action: chooseCapturesFolder)
                        if settings.capturesPath != nil {
                            Divider()
                            Button("Use Default (Pictures/QuickSnap)") { settings.capturesPath = nil }
                        }
                    } label: {
                        Label {
                            Text(settings.capturesFolder.lastPathComponent)
                        } icon: {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: settings.capturesFolder.path))
                        }
                    }
                    .fixedSize()
                    .help(tilde(settings.capturesFolder.path))
                }
            } header: {
                Text("General")
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { ai.refresh(full: true) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 14) {
            AppGlyph(size: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text("QuickSnap").font(.title2.weight(.semibold))
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    // MARK: AI

    private var modelPicker: some View {
        Picker("", selection: Binding(
            get: { customModel ? "__custom__" : settings.model },
            set: { v in
                if v == "__custom__" { wantsCustomModel = true } else { wantsCustomModel = false; settings.model = v }
            }
        )) {
            ForEach(settings.provider.suggestedModels, id: \.id) { Text($0.label).tag($0.id) }
            Divider()
            Text("Other…").tag("__custom__")
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Always a single row of the same height, so switching providers doesn't make the window jump.
    @ViewBuilder private var statusRow: some View {
        let p = settings.provider
        HStack {
            switch ai.state {
            case .checking:
                StatusLine(symbol: nil, color: .secondary, title: "Looking for \(p.name)…", detail: " ")
                Spacer()
            case .ready(let path, let version):
                StatusLine(symbol: "checkmark.circle.fill", color: .green, title: "Ready",
                           detail: [version, tilde(path)].filter { !$0.isEmpty }.joined(separator: " · "))
                Spacer()
                if !settings.path.isEmpty { Button("Use Default") { setPath("") } }
            case .missing where p.isACP:
                StatusLine(symbol: "exclamationmark.triangle.fill", color: .orange,
                           title: "\(p.name) isn't set up", detail: "AI edits are off until it is.")
                Spacer()
                Button("Set Up…") { openSetup(p) }
            case .missing:
                StatusLine(symbol: "exclamationmark.triangle.fill", color: .orange,
                           title: "\(p.name) isn't installed", detail: "AI edits are off until it is.")
                Spacer()
                Button("How to Install…") { showInstallHelp = true }
                    .popover(isPresented: $showInstallHelp, arrowEdge: .bottom) { installHelp(p) }
            case .badPath(let path):
                StatusLine(symbol: "xmark.octagon.fill", color: .red, title: "\(p.name) isn't at this path", detail: tilde(path))
                Spacer()
                Button("Locate…", action: locate)
                Button("Use Default") { setPath("") }
            case .broken(let message):
                StatusLine(symbol: "exclamationmark.triangle.fill", color: .orange,
                           title: "Found \(p.binaryName), but it didn't start", detail: message)
                Spacer()
                Button("Check Again") { ai.refresh(full: true) }
            }
        }
        .controlSize(.small)
        .frame(minHeight: 36)
    }

    private func installHelp(_ p: AIProvider) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Install \(p.name)").font(.headline)
            Text("Paste this in Terminal, then run `\(p.binaryName)` once to sign in.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                Text(p.installCommand)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                Spacer(minLength: 8)
                Button(copiedCommand ? "Copied" : "Copy") { copy(p.installCommand) }
                    .controlSize(.small)
                    .padding(.trailing, 5)
            }
            .frame(height: 30)
            .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            HStack {
                Link("Install guide", destination: p.installURL).buttonStyle(.link)
                Spacer()
                Button("Locate…") { showInstallHelp = false; locate() }
                Button("Check Again") { showInstallHelp = false; ai.refresh(full: true) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 400)
    }

    private func openSetup(_ p: AIProvider?) {
        (NSApp.delegate as? AppDelegate)?.showProviderSetup(connecting: p)
    }

    private func chooseCapturesFolder() {
        let panel = NSOpenPanel()
        panel.message = "Choose where QuickSnap saves screenshots and recordings"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = settings.capturesFolder
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { settings.capturesPath = url.path }
    }

    private func setPath(_ path: String) {
        settings.path = path
        ai.refresh(full: true)
    }

    private func locate() {
        let panel = NSOpenPanel()
        panel.message = "Choose the \(settings.provider.binaryName) program"
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSString(string: "~/.local/bin").expandingTildeInPath)
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { setPath(url.path) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedCommand = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copiedCommand = false }
    }

    private func tilde(_ path: String) -> String { NSString(string: path).abbreviatingWithTildeInPath }
}

// MARK: Building blocks

/// A row with a System Settings–style colored icon tile.
private struct SettingRow<Trailing: View>: View {
    let title: String
    let icon: String
    let color: Color
    @ViewBuilder let trailing: Trailing

    init(_ title: String, icon: String, color: Color, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.color = color
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(title)
            Spacer()
            trailing
        }
    }
}

private struct StatusLine: View {
    let symbol: String?
    let color: Color
    let title: String
    let detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if let symbol { Image(systemName: symbol).foregroundStyle(color) } else { ProgressView().controlSize(.mini) }
            }
            .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                if let detail, !detail.isEmpty {
                    Text(.init(detail)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }
}

/// The real app icon (Resources/AppIcon.icon), as macOS renders it.
struct AppGlyph: View {
    let size: CGFloat
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size * 1.2, height: size * 1.2) // icon art has transparent padding
            .frame(width: size, height: size)
    }
}

private extension Text {
    func settingsFooter() -> some View {
        self.font(.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Permissions

struct PermissionsView: View {
    @State private var screen = Permissions.screenRecording
    @State private var input = Permissions.inputMonitoring
    /// Permissions the user went to allow. macOS often only applies them after a reopen.
    @State private var asked: Set<String> = []
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    var onDone: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                AppGlyph(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(input && screen ? "You're all set" : "QuickSnap needs two permissions")
                        .font(.title3.weight(.semibold))
                    Text(input && screen ? "Tap both ⌘ keys to take a screenshot." : "Your captures stay on your Mac unless you use AI edits.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 0) {
                row(.inputMonitoring, "To notice when you press the shortcut.", granted: input) { allowButton(.inputMonitoring) }
                Divider().padding(.leading, 44)
                row(.screenRecording, "To take screenshots and record your screen.", granted: screen) { allowButton(.screenRecording) }
            }
            .background(.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if !asked.isEmpty && !(input && screen) {
                Text("Switched it on but it still says Allow? macOS sometimes only applies it after QuickSnap reopens.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(22)
        .frame(width: 480)
        .onReceive(timer) { _ in refresh() }
    }

    @ViewBuilder private func allowButton(_ p: Permission) -> some View {
        HStack(spacing: 6) {
            if asked.contains(p.rawValue) {
                Button("Reopen QuickSnap") { Permissions.relaunch() }
                    .help("macOS applies \(p.title) after QuickSnap reopens")
            }
            Button("Allow…") {
                asked.insert(p.rawValue)
                Permissions.request(p) { refresh() }
            }
        }
    }

    private func refresh() {
        let wasDone = input && screen
        screen = Permissions.screenRecording
        input = Permissions.inputMonitoring
        if !wasDone && input && screen {
            PermissionHelper.shared.close()
            Task { try? await Task.sleep(for: .seconds(1.2)); onDone() }
        }
    }

    private func row<B: View>(_ p: Permission, _ detail: String, granted: Bool, @ViewBuilder button: () -> B) -> some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted ? .green : .secondary).font(.title2)
                .frame(width: 22)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if granted { Text("Allowed").font(.callout).foregroundStyle(.secondary) } else { button() }
        }
        .padding(12)
        .animation(.snappy, value: granted)
    }
}
