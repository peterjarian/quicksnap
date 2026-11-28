import AppKit

/// `quicksnap --demo <out-dir> <sample.png>`: shows the popup and Settings in each
/// state and saves a window screenshot of each, for reviewing the UI.
/// Nothing is written to the captures folder or the clipboard.
@MainActor
enum Demo {
    /// Demo windows open behind everything and never activate the app, so screenshots
    /// can be taken while someone keeps working.
    static let inBackground = request != nil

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

    private static func shoot(_ windowNumber: Int, _ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        let path = request!.out.appendingPathComponent("\(name).png").path
        p.arguments = ["-x", "-o", "-l", String(windowNumber), path]
        try? p.run()
        p.waitUntilExit()
        print(path)
    }
}
