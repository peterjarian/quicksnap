import AppKit

/// `quicksnap --demo <out-dir> <sample.png>`: shows the popup and Settings in each
/// state and saves a window screenshot of each, for reviewing the UI.
/// Nothing is written to the captures folder or the clipboard.
@MainActor
enum Demo {
    /// Demo windows open behind everything and never activate the app, so screenshots
    /// can be taken while someone keeps working.
    static let inBackground = request != nil || flowRequest != nil

    /// `quicksnap --demo-flow <out-dir> <sample.png>`: runs the real first-time setup for Claude Code
    /// as if its CLI weren't installed (so QuickSnap downloads Claude Agent), screenshots each step
    /// as it happens, then makes a real first edit. The user's settings are restored afterwards.
    static var flowRequest: (out: URL, image: URL)? {
        let a = CommandLine.arguments
        guard a.count >= 4, a[1] == "--demo-flow" else { return nil }
        return (URL(fileURLWithPath: a[2], isDirectory: true), URL(fileURLWithPath: a[3]))
    }

    static func runFlow(_ app: AppDelegate, out: URL, image: URL) {
        guard let src = CGImageSourceCreateWithURL(image as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("can't read \(image.path)"); exit(1) }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let s = Settings.shared
        let saved = (s.provider, s.acpModels, s.providerSetupDone, s.welcomeSeen)
        func restore() {
            s.welcomeSeen = saved.3
            s.provider = saved.0
            s.acpModels = saved.1
            s.providerSetupDone = saved.2
        }
        func snap(_ n: Int, _ w: Int, _ name: String) { shoot(w, "\(n)-\(name)", in: out) }

        Task {
            try? await Task.sleep(for: .milliseconds(600)) // let launch finish before ordering windows in
            if let agent = ACPRegistry.lookup("claude-acp") { ACPInstaller.uninstall(agent) } // show a real download
            let onboarding = OnboardingModel()
            onboarding.page = .welcome
            let model = onboarding.setup
            model.pretendCLIMissing = true
            let w = app.showOnboarding(onboarding)
            w.sharingType = .readOnly
            try? await Task.sleep(for: .milliseconds(1500))
            snap(0, w.windowNumber, "welcome")
            onboarding.demoPermissionsMissing = true
            onboarding.page = .permissions
            try? await Task.sleep(for: .milliseconds(900))
            snap(0, w.windowNumber, "permissions-new-user")
            onboarding.demoPermissionsMissing = false
            try? await Task.sleep(for: .milliseconds(1500))
            snap(0, w.windowNumber, "permissions-allowed")
            onboarding.page = .ai
            try? await Task.sleep(for: .milliseconds(1200))
            snap(1, w.windowNumber, "choose")

            model.connect()
            var shotDownload = false, shotConnect = false
            let deadline = Date().addingTimeInterval(300)
            loop: while Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                switch model.phase {
                case .installing(let f) where !shotDownload && (f ?? 0) > 0.4:
                    shotDownload = true
                    snap(2, w.windowNumber, "downloading")
                case .connecting where shotDownload && !shotConnect:
                    shotConnect = true
                    try? await Task.sleep(for: .milliseconds(400))
                    snap(3, w.windowNumber, "connecting")
                case .ready:
                    try? await Task.sleep(for: .milliseconds(600))
                    break loop
                case .failed(let m), .missingRunner(let m), .installFailed(let m):
                    try? await Task.sleep(for: .milliseconds(600))
                    snap(9, w.windowNumber, "failed"); print("failed:", m); restore(); exit(1)
                case .needsAuth:
                    snap(9, w.windowNumber, "needs-sign-in"); print("needs sign-in"); restore(); exit(1)
                default: break
                }
            }
            model.model = "haiku"
            try? await Task.sleep(for: .milliseconds(300))
            snap(4, w.windowNumber, "ready")

            model.complete()
            try? await Task.sleep(for: .milliseconds(1400))
            snap(5, w.windowNumber, "done")
            w.close()

            // First real edit with the new provider.
            AIStatus.shared.refresh(full: false)
            try? await Task.sleep(for: .milliseconds(800))
            let area = NSScreen.main?.visibleFrame ?? .zero
            let session = CaptureSession(image: img, persist: false)
            let c = app.present(session, area: area)
            c.demo = true
            session.prompt = "blur the email addresses"
            try? await Task.sleep(for: .milliseconds(900))
            snap(6, c.windowNumber, "first-edit-typing")
            session.submitPrompt()
            try? await Task.sleep(for: .milliseconds(2500))
            snap(7, c.windowNumber, "first-edit-working")
            while session.busy { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .milliseconds(900))
            snap(8, c.windowNumber, "first-edit-done")
            print("message:", session.message ?? session.errorMessage ?? "-")
            c.close()
            restore()
            print("done")
            exit(0)
        }
    }

    static var request: (out: URL, image: URL)? {
        let a = CommandLine.arguments
        guard a.count >= 4, a[1] == "--demo" else { return nil }
        return (URL(fileURLWithPath: a[2], isDirectory: true), URL(fileURLWithPath: a[3]))
    }

    static func run(_ app: AppDelegate, out: URL, image: URL) {
        guard let src = CGImageSourceCreateWithURL(image as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            print("can't read \(image.path)"); exit(1)
        }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let area = NSScreen.main?.visibleFrame ?? .zero
        let ai = AIStatus.shared
        let ready = AIStatus.State.ready(path: NSString(string: "~/.local/bin/claude").expandingTildeInPath,
                                         version: "2.1.332 (Claude Code)")

        func popup(_ name: String, state: AIStatus.State = ready, _ configure: (CaptureSession) -> Void = { _ in }) async {
            ai.pinned = state
            let s = CaptureSession(image: img, persist: false)
            configure(s)
            let c = app.present(s, area: area)
            c.demo = true
            try? await Task.sleep(for: .milliseconds(700))
            shoot(c.windowNumber, name)
            c.close()
            try? await Task.sleep(for: .milliseconds(250))
        }

        func pill(_ name: String, _ make: () -> CaptureSession) async {
            ai.pinned = ready
            let c = app.present(make(), area: area)
            c.demo = true
            try? await Task.sleep(for: .milliseconds(600))
            shoot(c.windowNumber, name)
            c.close()
            try? await Task.sleep(for: .milliseconds(250))
        }

        func settings(_ name: String, state: AIStatus.State) async {
            ai.pinned = state
            let w = app.showWindow("settings", title: "QuickSnap Settings", view: SettingsView())
            w.sharingType = .readOnly
            try? await Task.sleep(for: .milliseconds(900))
            shoot(w.windowNumber, name)
            w.close()
            try? await Task.sleep(for: .milliseconds(250))
        }

        Task {
            try? await Task.sleep(for: .milliseconds(500))
            await popup("1-popup-screenshot")
            await popup("2-popup-typing") { $0.setDemoState(prompt: "blur the email addresses") }
            await popup("3-popup-editing") { $0.setDemoState(busy: true) }
            await popup("4-popup-edited") { $0.setDemoState(message: "Blurred 3 email addresses.", edited: true) }
            await popup("5-popup-cli-missing", state: .missing)
            await popup("6-popup-not-signed-in") { $0.setDemoState(error: AIEditor.AIError.notSignedIn(.claude)) }
            await popup("7-popup-timed-out") { $0.setDemoState(error: AIEditor.AIError.timedOut) }
            if CommandLine.arguments.count >= 5 {
                ai.pinned = ready
                let s = CaptureSession(demoVideo: URL(fileURLWithPath: CommandLine.arguments[4]))
                let c = app.present(s, area: area)
                c.demo = true
                try? await Task.sleep(for: .milliseconds(1500))
                shoot(c.windowNumber, "14-popup-video")
                c.close()
                try? await Task.sleep(for: .milliseconds(250))
            }
            await pill("8-pill-hold") { CaptureSession(holdingSince: Date().addingTimeInterval(-0.38)) }
            await pill("9-pill-recording") {
                let s = CaptureSession(holdingSince: Date())
                s.phase = .recording(since: Date().addingTimeInterval(-12))
                return s
            }
            await settings("10-settings-ready", state: ready)
            await settings("11-settings-cli-missing", state: .missing)
            await settings("12-settings-bad-path", state: .badPath("/usr/local/bin/claude-old"))
            await setupScreens(app)
            let w = app.showWindow("permissions", title: "QuickSnap Permissions", view: PermissionsView())
            w.sharingType = .readOnly
            try? await Task.sleep(for: .milliseconds(700))
            shoot(w.windowNumber, "13-permissions")
            print("done")
            exit(0)
        }
    }

    /// The AI provider setup in each state, plus Settings with an ACP agent chosen.
    private static func setupScreens(_ app: AppDelegate) async {
        func setup(_ name: String, select: AIProvider, query: String = "", wait: Int = 1200,
                   _ configure: (ProviderSetupModel) -> Void = { _ in }) async {
            let model = ProviderSetupModel(selection: select)
            model.demo = true
            model.query = query
            configure(model)
            let w = app.showWindow("setup", title: "Set Up AI Edits", view: ProviderSetupView(model: model, onDone: {}))
            w.sharingType = .readOnly
            try? await Task.sleep(for: .milliseconds(wait))
            shoot(w.windowNumber, name)
            w.close()
            try? await Task.sleep(for: .milliseconds(250))
        }
        let models = Settings.shared.acpModelOptions(for: "claude-acp").isEmpty
            ? [.init(id: "default", name: "Default"), .init(id: "haiku", name: "Haiku"), .init(id: "sonnet", name: "Sonnet")]
            : Settings.shared.acpModelOptions(for: "claude-acp")
        await setup("15-setup-choose", select: .claude)
        await setup("16-setup-search", select: .acp("gemini"), query: "gem")
        await setup("17-setup-downloading", select: .acp("goose")) { $0.pin(.connect, .installing(0.42)) }
        await setup("18-setup-sign-in", select: .acp("gemini")) {
            $0.pin(.connect, .needsAuth([
                .init(id: "oauth-personal", name: "Log in with Google", description: "Opens your browser to sign in.", type: "agent", args: [], env: [:]),
                .init(id: "gemini-api-key", name: "Use a Gemini API key", description: "Sign in from Terminal.", type: "terminal", args: [], env: [:]),
            ]))
        }
        await setup("19-setup-ready", select: .acp("claude-acp")) {
            $0.pin(.connect, .ready("v0.113.0 · installed by QuickSnap"), models: models, model: "haiku")
        }
        await setup("20-setup-needs-node", select: .acp("qwen-code")) { $0.pin(.connect, .missingRunner("npx")) }

        // Settings with an ACP agent, without changing the user's saved choice.
        let s = Settings.shared
        let saved = (s.provider, s.acpModels)
        s.provider = .acp("claude-acp")
        s.setACPModelOptions(models, for: "claude-acp")
        s.model = "haiku"
        AIStatus.shared.pinned = .ready(path: NSString(string: "~/Library/Application Support/QuickSnap/Agents/claude-acp/0.113.0/claude-agent-acp").expandingTildeInPath,
                                        version: "v0.113.0")
        let w = app.showWindow("settings", title: "QuickSnap Settings", view: SettingsView())
        w.sharingType = .readOnly
        try? await Task.sleep(for: .milliseconds(900))
        shoot(w.windowNumber, "21-settings-acp")
        w.close()
        s.provider = saved.0
        s.acpModels = saved.1
        try? await Task.sleep(for: .milliseconds(250))
    }

    private static func shoot(_ windowNumber: Int, _ name: String, in dir: URL? = nil) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        let path = (dir ?? request!.out).appendingPathComponent("\(name).png").path
        p.arguments = ["-x", "-o", "-l", String(windowNumber), path]
        try? p.run()
        p.waitUntilExit()
        // A window that was just ordered in sometimes can't be captured yet; try again briefly.
        for _ in 0..<8 where !FileManager.default.fileExists(atPath: path) {
            Thread.sleep(forTimeInterval: 0.3)
            let r = Process()
            r.executableURL = p.executableURL
            r.arguments = p.arguments
            try? r.run()
            r.waitUntilExit()
        }
        print(path)
    }
}
