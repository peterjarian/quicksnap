import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let hotkey = HotkeyMonitor()
    private let capture = CaptureService()
    private var statusItem: NSStatusItem!
    private var popup: PopupController?
    private var holdTimer: Timer?
    private var hotkeyRetry: Timer?
    private var pressID = 0
    private var recording = false
    private var startingRecording = false
    private var stopRequested = false
    private var windows: [String: NSWindow] = [:]
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpStatusItem()
        hotkey.trigger = settings.trigger
        hotkey.onPress = { [weak self] in self?.handlePress() }
        hotkey.onRelease = { [weak self] in self?.handleRelease() }
        settings.$trigger.sink { [weak self] in self?.hotkey.trigger = $0 }.store(in: &bag)
        startHotkey()
        AIEditor.prepare()
        if !Permissions.allGranted { showPermissions() }
    }

    private func startHotkey() {
        if hotkey.start() {
            hotkeyRetry?.invalidate()
            hotkeyRetry = nil
        } else if hotkeyRetry == nil {
            // Input Monitoring not granted yet; keep trying until it is.
            hotkeyRetry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.startHotkey() }
            }
        }
    }

    // MARK: Shortcut handling

    private func handlePress() {
        guard !recording, !startingRecording else { return }
        pressID += 1
        let id = pressID
        let pressedAt = Date()
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: settings.holdDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdElapsed(id) }
        }
        Task { await takeScreenshot(id: id, pressedAt: pressedAt) }
    }

    private func handleRelease() {
        holdTimer?.invalidate()
        holdTimer = nil
        if recording {
            Task { await stopRecording() }
        } else if startingRecording {
            stopRequested = true
        } else if let s = popup?.session, case .holding = s.phase {
            s.phase = .ready
        }
    }

    private func holdElapsed(_ id: Int) {
        guard id == pressID, hotkey.isDown, !recording, !startingRecording else { return }
        Task { await startRecording() }
    }

    private func takeScreenshot(id: Int, pressedAt: Date?) async {
        do {
            let target = try await capture.makeTarget()
            let image = try await capture.screenshot(target)
            guard id == pressID, !recording, !startingRecording else { return }
            let holding = (pressedAt != nil && hotkey.isDown) ? pressedAt : nil
            present(CaptureSession(image: image, holding: holding), area: target.visibleFrame)
        } catch {
            captureFailed(error)
        }
    }

    private func startRecording() async {
        startingRecording = true
        stopRequested = false
        let url = CaptureSession.newFileURL(kind: "Recording", ext: "mp4")
        let session = CaptureSession(recordingTo: url)
        do {
            let target = try await capture.makeTarget()
            present(session, area: target.visibleFrame)
            try await capture.startRecording(target, to: url, showCursor: settings.showCursorInVideo)
            recording = true
            startingRecording = false
            session.phase = .recording(since: Date())
            setStatusIcon(recording: true)
            if stopRequested || !hotkey.isDown { await stopRecording() }
        } catch {
            startingRecording = false
            session.fail(error)
            if popup?.session !== session { captureFailed(error) }
        }
    }

    private func stopRecording() async {
        guard recording else { return }
        recording = false
        setStatusIcon(recording: false)
        let session = popup?.session
        session?.phase = .finishingRecording
        do {
            let url = try await capture.stopRecording()
            await session?.finishRecording(url)
        } catch {
            session?.fail(error)
        }
    }

    private func captureFailed(_ error: Error) {
        NSLog("Quicksnap capture failed: \(error)")
        if !Permissions.screenRecording { showPermissions(); return }
        let alert = NSAlert()
        alert.messageText = "Capture failed"
        alert.informativeText = error.localizedDescription
        NSApp.activate()
        alert.runModal()
    }

    // MARK: Popup

    private func present(_ session: CaptureSession, area: NSRect) {
        popup?.onClose = nil
        popup?.close()
        let controller = PopupController(session: session, area: area)
        controller.onClose = { [weak self, weak controller] in
            if self?.popup === controller { self?.popup = nil }
        }
        controller.onCrop = { [weak self, weak session] in
            guard let self, let session else { return }
            self.showCropEditor(for: session)
        }
        popup = controller
        controller.show()
    }

    private func showCropEditor(for session: CaptureSession) {
        guard let image = session.preview else { return }
        popup?.markInteracted()
        var window: NSWindow?
        let view = CropEditor(image: image) { rect in
            window?.close()
            if let rect, rect.width > 0.005, rect.height > 0.005 { session.crop(to: rect) }
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: screen.width * 0.75, height: screen.height * 0.8),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Crop"
        w.contentView = NSHostingView(rootView: view)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.sharingType = .none
        w.center()
        window = w
        windows["crop"] = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: Windows

    @objc private func showSettings() {
        showWindow("settings", title: "Quicksnap Settings", view: SettingsView())
    }

    @objc private func showPermissions() {
        showWindow("permissions", title: "Quicksnap Permissions", view: PermissionsView())
    }

    private func showWindow<V: View>(_ key: String, title: String, view: V) {
        if let w = windows[key], w.isVisible {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.title = title
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        windows[key] = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setStatusIcon(recording: false)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func setStatusIcon(recording: Bool) {
        let name = recording ? "record.circle.fill" : "camera.viewfinder"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Quicksnap")
        image?.isTemplate = !recording
        statusItem.button?.image = image
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Take Screenshot", #selector(menuScreenshot)))
        if recording { menu.addItem(item("Stop Recording", #selector(menuStopRecording))) }
        menu.addItem(.separator())

        let trigger = NSMenuItem(title: "Shortcut", action: nil, keyEquivalent: "")
        trigger.submenu = NSMenu()
        for mode in TriggerMode.allCases {
            let i = item(mode.title, #selector(pickTrigger(_:)))
            i.representedObject = mode.rawValue
            i.state = settings.trigger == mode ? .on : .off
            trigger.submenu?.addItem(i)
        }
        menu.addItem(trigger)

        let ai = NSMenuItem(title: "AI Edits", action: nil, keyEquivalent: "")
        ai.submenu = NSMenu()
        for p in AIProvider.allCases {
            let model = p == .claude ? settings.claudeModel : settings.codexModel
            let i = item("\(p.name) · \(model)", #selector(pickProvider(_:)))
            i.representedObject = p.rawValue
            i.state = settings.provider == p ? .on : .off
            ai.submenu?.addItem(i)
        }
        menu.addItem(ai)
        menu.addItem(.separator())
        menu.addItem(item("Open Captures Folder", #selector(openFolder)))
        if !Permissions.allGranted || !hotkey.isRunning {
            menu.addItem(item("⚠︎ Permissions…", #selector(showPermissions)))
        }
        menu.addItem(item("Settings…", #selector(showSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Quicksnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func menuScreenshot() {
        pressID += 1
        let id = pressID
        // Let the menu close before capturing.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            await takeScreenshot(id: id, pressedAt: nil)
        }
    }

    @objc private func menuStopRecording() { Task { await stopRecording() } }

    @objc private func pickTrigger(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let m = TriggerMode(rawValue: raw) { settings.trigger = m }
    }

    @objc private func pickProvider(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let p = AIProvider(rawValue: raw) { settings.provider = p }
    }

    @objc private func openFolder() { NSWorkspace.shared.open(settings.capturesFolder) }
}
