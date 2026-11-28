import Combine
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var claudeCheck = ""
    @State private var codexCheck = ""

    var body: some View {
        Form {
            Section("Shortcut") {
                Picker("Trigger", selection: $settings.trigger) {
                    ForEach(TriggerMode.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Hold to record after") {
                    HStack {
                        Slider(value: $settings.holdDelay, in: 0.25...1.5, step: 0.05)
                        Text(String(format: "%.2fs", settings.holdDelay)).monospacedDigit().frame(width: 48)
                    }
                }
                Toggle("Show cursor in recordings", isOn: $settings.showCursorInVideo)
                Text("Tap the shortcut for a screenshot. Keep holding it to record; let go to stop.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("AI edits") {
                Picker("Use", selection: $settings.provider) {
                    ForEach(AIProvider.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                cliRow(.claude, model: $settings.claudeModel, path: $settings.claudePath,
                       defaultModel: Settings.defaultClaudeModel, check: $claudeCheck)
                cliRow(.codex, model: $settings.codexModel, path: $settings.codexPath,
                       defaultModel: Settings.defaultCodexModel, check: $codexCheck)
                Text("Uses the claude / codex CLI you're already logged into. Pick a small, fast model; it only has to find coordinates.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("General") {
                LabeledContent("Hide popup after") {
                    Picker("", selection: $settings.autoHide) {
                        Text("Never").tag(0.0)
                        Text("10 s").tag(10.0)
                        Text("20 s").tag(20.0)
                        Text("60 s").tag(60.0)
                    }
                    .labelsHidden()
                }
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
                LabeledContent("Captures") {
                    Button("Open Folder") { NSWorkspace.shared.open(settings.capturesFolder) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func cliRow(_ provider: AIProvider, model: Binding<String>, path: Binding<String>,
                        defaultModel: String, check: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(provider.name).font(.headline)
            TextField("Model", text: model, prompt: Text(defaultModel))
            TextField("CLI path", text: path, prompt: Text("auto-detect `\(provider.binaryName)`"))
            HStack {
                Button("Test") {
                    check.wrappedValue = "Checking…"
                    Task { check.wrappedValue = await AIEditor.check(provider, settings: settings) }
                }
                Text(check.wrappedValue).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PermissionsView: View {
    @State private var screen = Permissions.screenRecording
    @State private var input = Permissions.inputMonitoring
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Quicksnap needs two permissions").font(.title2.bold())
            row("Input Monitoring", "To notice when you press both ⌘ or both ⇧ keys.", granted: input) {
                Permissions.requestInputMonitoring()
            }
            row("Screen Recording", "To take screenshots and record your screen.", granted: screen) {
                Permissions.requestScreenRecording()
            }
            Text("After granting Screen Recording, macOS may ask you to quit and reopen the app.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Relaunch Quicksnap") { Permissions.relaunch() }
            }
        }
        .padding(24)
        .frame(width: 460)
        .onReceive(timer) { _ in
            screen = Permissions.screenRecording
            input = Permissions.inputMonitoring
        }
    }

    private func row(_ title: String, _ detail: String, granted: Bool, request: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted { Button("Grant…", action: request) }
        }
    }
}
