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
    private var ringTimer: Timer?
    private var recordTimer: Timer?
    private var hotkeyRetry: Timer?
    private var pressID = 0
    private var pressedAt = Date()
    private var recording = false
    private var startingRecording = false
    private var stopRequested = false
    /// The screenshot taken at press time, shown on release.
    private var pendingShot: CGImage?
    private var pendingArea = NSRect.zero
    /// Released before the screenshot finished: show it as soon as it arrives.
    private var showShotWhenReady = false
    private var windows: [String: NSWindow] = [:]
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Updater.shared.start()
        setUpStatusItem()
        setUpMainMenu()
        hotkey.trigger = settings.trigger
        hotkey.onPress = { [weak self] in self?.handlePress() }
        hotkey.onRelease = { [weak self] in self?.handleRelease() }
        settings.$trigger.sink { [weak self] in self?.hotkey.trigger = $0 }.store(in: &bag)
        startHotkey()
        AIEditor.prepare()
        AIStatus.shared.refresh(full: false)
        if !settings.providerSetupDone { showOnboarding() } else if !Permissions.allGranted { showPermissions() }
    }

    private func startHotkey() {
        if hotkey.start() {
            hotkeyRetry?.invalidate()
            hotkeyRetry = nil
        } else if hotkeyRetry == nil {
            // Input Monitoring not granted yet; keep trying until it is.
            hotkeyRetry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.startHotkey() }
            }
        }
    }

    // MARK: Shortcut handling
    //
    // Press: take a screenshot right away (so it shows the screen as it was).
    // Release quickly: show it. Keep holding: after 0.3 s a ring appears and fills for a
    // second, then a recording starts. It keeps going after you let go, so your hands are
    // free; tap the shortcut again (or the pill's Stop button) to stop.

    private var swallowRelease = false

    private func handlePress() {
        if recording || startingRecording {
            swallowRelease = true
            requestStop()
            return
        }
        pressID += 1
        let id = pressID
        pressedAt = Date()
        pendingShot = nil
        showShotWhenReady = false
        pendingArea = Self.screenUnderMouse()
        invalidateTimers()
        ringTimer = Timer.scheduledTimer(withTimeInterval: Timing.holdRingDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showHoldRing(id) }
        }
        recordTimer = Timer.scheduledTimer(withTimeInterval: Timing.holdToRecord, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdElapsed(id) }
        }
        Task { await captureShot(id) }
    }

    private func handleRelease() {
        invalidateTimers()
        if swallowRelease { swallowRelease = false; return }
        // A recording that started from this hold keeps running hands-free.
        guard !recording, !startingRecording else { return }
        showShot()
    }

    private func requestStop() {
        if recording { Task { await stopRecording() } } else if startingRecording { stopRequested = true }
    }

    private func invalidateTimers() {
        ringTimer?.invalidate()
        recordTimer?.invalidate()
        ringTimer = nil
        recordTimer = nil
    }

    private func captureShot(_ id: Int) async {
        do {
            let target = try await capture.makeTarget()
            let image = try await capture.screenshot(target)
            guard id == pressID, !recording, !startingRecording else { return }
            pendingShot = image
            pendingArea = target.visibleFrame
            if showShotWhenReady { showShot() }
        } catch {
            guard id == pressID else { return }
            popup?.close()
            captureFailed(error)
        }
    }

    private func showShot() {
        guard let shot = pendingShot else { showShotWhenReady = true; return }
        pendingShot = nil
        showShotWhenReady = false
        present(CaptureSession(image: shot), area: pendingArea)
    }

    private func showHoldRing(_ id: Int) {
        guard id == pressID, hotkey.isDown, !recording, !startingRecording else { return }
        present(CaptureSession(holdingSince: pressedAt), area: pendingArea)
    }

    private func holdElapsed(_ id: Int) {
        guard id == pressID, hotkey.isDown, !recording, !startingRecording else { return }
        Task { await startRecording() }
    }

    private func startRecording() async {
        startingRecording = true
        stopRequested = false
        pendingShot = nil
        showShotWhenReady = false
        let url = CaptureSession.newFileURL(kind: "Recording", ext: "mp4")
        let session: CaptureSession
        if let s = popup?.session, case .holding = s.phase {
            session = s
            s.beginRecording(to: url)
        } else {
            session = CaptureSession(recordingTo: url)
            present(session, area: pendingArea)
        }
        do {
            let target = try await capture.makeTarget()
            try await capture.startRecording(target, to: url, showCursor: true)
            recording = true
            startingRecording = false
            session.phase = .recording(since: Date())
            setStatusIcon(recording: true)
            if stopRequested { await stopRecording() }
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
        NSLog("QuickSnap capture failed: \(error)")
        if !Permissions.screenRecording { showPermissions(); return }
        let alert = NSAlert()
        alert.messageText = "Couldn't capture the screen"
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private static func screenUnderMouse() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    // MARK: Popup

    @discardableResult
    func present(_ session: CaptureSession, area: NSRect) -> PopupController {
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
        controller.onOpenSettings = { [weak self] in self?.showSettings() }
        controller.onOpenSetup = { [weak self] in self?.showProviderSetup(connecting: Settings.shared.provider) }
        controller.onStopRecording = { [weak self] in self?.requestStop() }
        popup = controller
        controller.show()
        return controller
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
        w.contentView = NSHostingView(rootView: view.glassButtons())
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.sharingType = .none
        w.center()
        window = w
        windows["crop"] = w
        bringToFront(w)
    }

    // MARK: Windows

    @objc func showSettings() {
        showWindow("settings", title: "QuickSnap Settings", view: SettingsView())
    }

    @objc func showPermissions() {
        showWindow("permissions", title: "QuickSnap Permissions", view: PermissionsView(onDone: { [weak self] in
            self?.windows["permissions"]?.close()
        }))
    }

    @objc func showProviderSetupFromMenu() { showProviderSetup() }

    /// First run: Welcome → Permissions → AI setup, in one window.
    @discardableResult
    func showOnboarding(_ model: OnboardingModel? = nil) -> NSWindow {
        let model = model ?? OnboardingModel()
        return showWindow("onboarding", title: "Welcome to QuickSnap", view: OnboardingView(model: model, onFinish: { [weak self] in
            self?.windows["onboarding"]?.close()
        }))
    }

    /// The AI provider setup. `connecting` jumps straight to installing / signing in to that provider.
    @discardableResult
    func showProviderSetup(connecting provider: AIProvider? = nil) -> NSWindow {
        windows["setup"]?.close()
        let model = ProviderSetupModel(selection: (provider ?? settings.provider).listed)
        if provider != nil { model.connect() }
        return showWindow("setup", title: "Set Up AI Edits", view: ProviderSetupView(model: model, onDone: { [weak self] in
            self?.windows["setup"]?.close()
        }))
    }

    @discardableResult
    func showWindow<V: View>(_ key: String, title: String, view: V) -> NSWindow {
        if let w = windows[key], w.isVisible {
            bringToFront(w)
            return w
        }
        let host = NSHostingController(rootView: view.glassButtons())
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.title = title
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        windows[key] = w
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateActivationPolicy(closing: w) }
        }
        bringToFront(w)
        return w
    }

    /// While Settings or Permissions is open, QuickSnap acts like a normal app (Dock icon,
    /// ⌘-Tab, app menu) so the window doesn't get lost behind other apps. It goes back to
    /// menu-bar-only when they close.
    private func updateActivationPolicy(closing: NSWindow? = nil) {
        let open = windows.values.contains { $0 !== closing && $0.isVisible && $0.title != "Crop" }
        let policy: NSApplication.ActivationPolicy = open ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// A menu-bar-only app isn't reliably activated by the cooperative `NSApp.activate()`,
    /// which leaves its windows behind whatever app is frontmost.
    private func bringToFront(_ w: NSWindow) {
        if windows.values.contains(w), w.title != "Crop" { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
    }

    // MARK: Menus

    /// Shown while Settings is open; also makes ⌘C/⌘V/⌘W work in its fields.
    private func setUpMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu()
        app.addItem(item("Settings…", #selector(showSettings), key: ","))
        if Updater.shared.isEnabled { app.addItem(item("Check for Updates…", #selector(checkForUpdates))) }
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "Hide QuickSnap", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        app.addItem(NSMenuItem(title: "Quit QuickSnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = app
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        window.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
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
        let image = recording
            ? NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "QuickSnap")
            : BrandIcon.menuBar
        statusItem.button?.image = image
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let version = Updater.shared.pendingVersion {
            let u = item("Update to QuickSnap \(version)…", #selector(checkForUpdates))
            u.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
            menu.addItem(u)
            menu.addItem(.separator())
        }
        if recording {
            menu.addItem(item("Stop Recording", #selector(menuStopRecording)))
        } else {
            let shot = item("Take Screenshot", #selector(menuScreenshot))
            shot.image = BrandIcon.menuBar
            menu.addItem(shot)
        }
        let hint = NSMenuItem(title: "Tap \(settings.trigger.short) · hold to record", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())
        let folder = item("Open Captures Folder", #selector(openFolder))
        folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(folder)
        if !Permissions.allGranted || !hotkey.isRunning {
            let p = item("Grant Permissions…", #selector(showPermissions))
            p.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            menu.addItem(p)
        }
        if !AIStatus.shared.state.isUsable {
            let ai = item("Set Up AI Edits…", #selector(showProviderSetupFromMenu))
            ai.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            menu.addItem(ai)
        }
        let s = item("Settings…", #selector(showSettings), key: ",")
        s.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(s)
        if Updater.shared.isEnabled, Updater.shared.pendingVersion == nil {
            menu.addItem(item("Check for Updates…", #selector(checkForUpdates)))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit QuickSnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func menuScreenshot() {
        pressID += 1
        let id = pressID
        pendingShot = nil
        showShotWhenReady = true
        // Let the menu close before capturing.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            await captureShot(id)
        }
    }

    @objc private func menuStopRecording() { Task { await stopRecording() } }

    @objc private func checkForUpdates() { Updater.shared.checkForUpdates() }

    @objc private func openFolder() { NSWorkspace.shared.open(settings.capturesFolder) }
}
