import SwiftUI

/// First run, in one window: Welcome → Permissions → AI setup (choose, install, connect, done).
@MainActor
final class OnboardingModel: ObservableObject {
    enum Page: Int { case welcome, permissions, ai }

    @Published var page: Page
    /// `--demo-flow`: show the permissions page as a new user sees it.
    @Published var demoPermissionsMissing = false
    let setup = ProviderSetupModel(selection: .claude)

    init() {
        let s = Settings.shared
        if !s.welcomeSeen && Permissions.allGranted {
            // Updating from a version without onboarding: skip the intro, only the AI step is new.
            s.welcomeSeen = true
        }
        page = !s.welcomeSeen ? .welcome : !Permissions.allGranted ? .permissions : .ai
    }

    func next() {
        withAnimation(.snappy(duration: 0.3)) {
            switch page {
            case .welcome:
                Settings.shared.welcomeSeen = true
                page = Permissions.allGranted ? .ai : .permissions
            case .permissions: page = .ai
            case .ai: break
            }
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    var onFinish: () -> Void

    var body: some View {
        ZStack {
            switch model.page {
            case .welcome:
                WelcomePage(onStart: model.next).transition(.opacity)
            case .permissions:
                PermissionsPage(onContinue: model.next, pretendMissing: model.demoPermissionsMissing)
                    .id(model.demoPermissionsMissing)
                    .transition(.opacity)
            case .ai:
                ProviderSetupView(model: model.setup, onDone: onFinish).transition(.opacity)
            }
        }
        .frame(width: 600, height: 640)
    }
}

// MARK: Welcome

private struct WelcomePage: View {
    var onStart: () -> Void
    @ObservedObject private var settings = Settings.shared
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            AppGlyph(size: 112)
                .shadow(color: .blue.opacity(0.25), radius: 30, y: 8)
                .scaleEffect(appeared ? 1 : 0.85)
                .opacity(appeared ? 1 : 0)
            Text("Welcome to QuickSnap")
                .font(.system(size: 30, weight: .bold))
                .padding(.top, 20)
            Text("Screenshots and recordings you can edit with a sentence.")
                .font(.title3).foregroundStyle(.secondary)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 18) {
                feature("camera.viewfinder", .blue, "Tap \(settings.trigger.chord) to capture",
                        "A screenshot of the screen you're on, saved and copied to your clipboard.")
                feature("record.circle", .red, "Hold to record",
                        "Keep holding for a second. Recording continues hands-free; tap again to stop.")
                feature("sparkles", .purple, "Edit with a sentence",
                        "“Blur the email addresses”, “trim the first 2 seconds”. Your own AI agent does it.")
            }
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.top, 34)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 8)

            Spacer(minLength: 0)
            Spacer(minLength: 0)
            Button(action: onStart) {
                Text("Get Started").font(.headline).frame(width: 220, height: 30)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            Text("Takes about a minute.").font(.caption).foregroundStyle(.secondary)
                .padding(.top, 10)
                .padding(.bottom, 28)
        }
        .padding(.horizontal, 40)
        .onAppear { withAnimation(.spring(response: 0.6, dampingFraction: 0.8).delay(0.05)) { appeared = true } }
    }

    private func feature(_ symbol: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: Permissions

private struct PermissionsPage: View {
    var onContinue: () -> Void
    var pretendMissing = false
    @State private var input = false
    @State private var screen = false
    /// Permissions the user went to allow; macOS often only applies them after a reopen.
    @State private var asked: Set<Permission> = []
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var granted: Bool { input && screen }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Image(systemName: granted ? "checkmark.shield.fill" : "hand.raised.fill")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 88, height: 88)
                .background((granted ? Color.green : Color.blue).gradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: (granted ? Color.green : Color.blue).opacity(0.3), radius: 22, y: 6)
                .contentTransition(.symbolEffect(.replace))
            Text(granted ? "Permissions are on" : "Two quick permissions")
                .font(.system(size: 28, weight: .bold))
                .padding(.top, 22)
            Text("QuickSnap only looks at your screen when you capture. Your captures stay on your Mac unless you use AI edits.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
                .padding(.top, 6)

            VStack(spacing: 0) {
                row(.inputMonitoring, symbol: "keyboard", "So the ⌘⌘ shortcut works from any app.", granted: input)
                Divider().padding(.leading, 62)
                row(.screenRecording, symbol: "rectangle.dashed.badge.record", "To take screenshots and recordings.", granted: screen)
            }
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)))
            .padding(.horizontal, 50)
            .padding(.top, 28)

            if !asked.isEmpty && !granted {
                Text("Switched it on but it still says Allow? macOS sometimes only applies it after QuickSnap reopens.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 60)
                    .padding(.top, 12)
            }

            Spacer(minLength: 0)
            Spacer(minLength: 0)
            Divider()
            HStack {
                if !granted {
                    Button("Set Up Later", action: onContinue)
                }
                Spacer()
                Button("Continue", action: onContinue)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!granted)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .onAppear { refresh() }
        .onReceive(timer) { _ in refresh() }
    }

    private func refresh() {
        guard !pretendMissing else { return }
        input = Permissions.inputMonitoring
        screen = Permissions.screenRecording
        if granted { PermissionHelper.shared.close() }
    }

    private func row(_ p: Permission, symbol: String, _ detail: String, granted: Bool) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.gray.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).fontWeight(.semibold)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                HStack(spacing: 6) {
                    if asked.contains(p) { Button("Reopen QuickSnap") { Permissions.relaunch() } }
                    Button("Allow…") {
                        asked.insert(p)
                        Permissions.request(p) { refresh() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .animation(.snappy, value: granted)
    }
}
