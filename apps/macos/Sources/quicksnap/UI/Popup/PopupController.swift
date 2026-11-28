import AppKit
import Combine
import SwiftUI

/// Borderless floating panel that can take keyboard focus (for the prompt field)
/// without activating the app or stealing focus until it's clicked.
final class PopupPanel: NSPanel {
    var onEscape: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        sharingType = .none // never appears in captures
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// Shows the popup at the top-center of the captured screen and hides it on its own:
/// 4 s after a screenshot (6 s for a recording), paused while hovered, 1.5 s after the
/// pointer leaves, 8 s once the user has engaged. Never while typing, editing or showing an error.
@MainActor
final class PopupController: NSObject, NSWindowDelegate {
    let session: CaptureSession
    private let panel = PopupPanel()
    private var area: NSRect
    private var hideTask: Task<Void, Never>?
    private var hovering = false
    private var engaged = false
    private var fading = false
    private var fadeID = 0
    private var userMoved = false
    private var repositioning = false
    private var lastEditCount = 0
    private var bag = Set<AnyCancellable>()
    var onClose: (() -> Void)?
    var onCrop: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenSetup: (() -> Void)?
    var onStopRecording: (() -> Void)?
    /// `--demo`: never auto-hide, and allow window capture.
    var demo = false { didSet { panel.sharingType = demo ? .readOnly : .none } }

    init(session: CaptureSession, area: NSRect) {
        self.session = session
        self.area = area
        super.init()
        let actions = PopupActions(
            close: { [weak self] in self?.close() },
            crop: { [weak self] in self?.engage(); self?.onCrop?() },
            open: { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.open(self.session.fileURL)
                self.close()
            },
            reveal: { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.activateFileViewerSelecting([self.session.fileURL])
                self.close()
            },
            openSettings: { [weak self] in self?.onOpenSettings?(); self?.close() },
            openSetup: { [weak self] in self?.onOpenSetup?(); self?.close() },
            stopRecording: { [weak self] in self?.onStopRecording?() },
            hover: { [weak self] in self?.setHovering($0) },
            engaged: { [weak self] in self?.engage() }
        )
        let host = NSHostingController(rootView: PopupView(session: session, actions: actions))
        host.sizingOptions = [.preferredContentSize]
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        panel.contentViewController = host
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.close() }
        session.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.sessionChanged() }
            .store(in: &bag)
    }

    var windowNumber: Int { panel.windowNumber }

    func show() {
        reposition()
        let final = panel.frame.origin
        panel.setFrameOrigin(NSPoint(x: final.x, y: final.y + 8))
        panel.alphaValue = 0
        if Demo.inBackground {
            // `--demo`: stay behind the user's windows; screencapture -l still sees it.
            panel.level = .normal
            panel.order(.below, relativeTo: 0)
        } else {
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup {
            $0.duration = Timing.fadeIn
            $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(final)
        }
        scheduleHide()
    }

    /// Explicit dismissal (esc, close button, replaced by a new capture).
    func close() { dismiss(duration: Timing.fadeOutDismiss) }

    func markInteracted() { engage() }

    private func dismiss(duration: Double) {
        hideTask?.cancel()
        bag.removeAll()
        let panel = self.panel
        NSAnimationContext.runAnimationGroup({ $0.duration = duration; panel.animator().alphaValue = 0 }) {
            panel.orderOut(nil)
            // Tear down the SwiftUI tree so an inline video stops playing.
            panel.contentViewController = nil
        }
        onClose?()
    }

    // MARK: Auto-hide

    private var blocked: Bool {
        session.phase != .ready || session.busy || session.errorMessage != nil
            || !session.prompt.isEmpty || demo
    }

    private func engage() {
        engaged = true
        scheduleHide()
    }

    private func setHovering(_ h: Bool) {
        hovering = h
        if h { cancelHide() } else { scheduleHide(after: engaged ? Timing.afterEngaged : Timing.leaveGrace) }
    }

    private func sessionChanged() {
        if session.editCount != lastEditCount {
            lastEditCount = session.editCount
            engaged = true
        }
        if blocked { cancelHide() } else if hideTask == nil && !hovering { scheduleHide() }
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
        if fading {
            fading = false
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        }
    }

    private func scheduleHide(after seconds: Double? = nil) {
        cancelHide()
        guard !blocked, !hovering else { return }
        let delay = seconds ?? (engaged ? Timing.afterEngaged : session.isVideo ? Timing.recordingVisible : Timing.screenshotVisible)
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.fadeOut()
        }
    }

    /// The timed fade is slow enough to catch: hovering during it brings the popup back.
    private func fadeOut() {
        fading = true
        fadeID += 1
        let id = fadeID
        let panel = self.panel
        NSAnimationContext.runAnimationGroup({
            $0.duration = Timing.fadeOutTimed
            $0.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fading, self.fadeID == id else { return }
                self.fading = false
                self.dismiss(duration: 0)
            }
        }
    }

    // MARK: Position

    /// Keep the panel pinned to the top-center of the screen as its size changes.
    private func reposition() {
        guard !userMoved else { return }
        repositioning = true
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: (area.midX - size.width / 2).rounded(), y: area.maxY - size.height - 10))
        repositioning = false
    }

    func windowDidResize(_ notification: Notification) { reposition() }

    func windowDidMove(_ notification: Notification) {
        if !repositioning, panel.isVisible, NSEvent.pressedMouseButtons != 0 { userMoved = true }
    }
}
