import AppKit

/// `quicksnap --demo <out-dir> <sample.png>`: shows the popup and Settings in each
/// state and saves a window screenshot of each, for reviewing the UI.
/// Nothing is written to the captures folder or the clipboard.
@MainActor
enum Demo {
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
            let w = app.showWindow("permissions", title: "QuickSnap Permissions", view: PermissionsView())
            w.sharingType = .readOnly
            try? await Task.sleep(for: .milliseconds(700))
            shoot(w.windowNumber, "13-permissions")
            print("done")
            exit(0)
        }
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
