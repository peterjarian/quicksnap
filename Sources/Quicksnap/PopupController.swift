import AppKit
import SwiftUI

/// Borderless floating panel that can take keyboard focus (for the prompt field)
/// without activating the app or stealing focus until it's clicked.
final class PopupPanel: NSPanel {
    var onEscape: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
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

@MainActor
final class PopupController: NSObject, NSWindowDelegate {
    let session: CaptureSession
    private let panel = PopupPanel()
    private var area: NSRect
    private var hideTask: Task<Void, Never>?
    private var interacted = false
    private var userMoved = false
    private var repositioning = false
    var onClose: (() -> Void)?
    var onCrop: (() -> Void)?

    init(session: CaptureSession, area: NSRect) {
        self.session = session
        self.area = area
        super.init()
        let actions = PopupActions(
            close: { [weak self] in self?.close() },
            crop: { [weak self] in self?.onCrop?() },
            open: { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.open(self.session.fileURL)
            },
            reveal: { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.activateFileViewerSelecting([self.session.fileURL])
            },
            interacted: { [weak self] in self?.markInteracted() }
        )
        let host = NSHostingController(rootView: PopupView(session: session, actions: actions))
        host.sizingOptions = [.preferredContentSize]
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        panel.contentViewController = host
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.close() }
    }

    func show() {
        reposition()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        scheduleHide()
    }

    func close() {
        hideTask?.cancel()
        let panel = self.panel
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; panel.animator().alphaValue = 0 }) {
            panel.orderOut(nil)
        }
        onClose?()
    }

    func markInteracted() {
        interacted = true
        hideTask?.cancel()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = Settings.shared.autoHide
        guard seconds > 0 else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !self.interacted else { return }
            if self.session.phase == .ready && !self.session.busy { self.close() } else { self.scheduleHide() }
        }
    }

    /// Keep the panel pinned to the bottom-right of the screen as its height changes.
    private func reposition() {
        guard !userMoved else { return }
        repositioning = true
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: area.maxX - size.width - 16, y: area.minY + 16))
        repositioning = false
    }

    func windowDidResize(_ notification: Notification) { reposition() }

    func windowDidMove(_ notification: Notification) {
        if !repositioning, panel.isVisible, NSEvent.pressedMouseButtons != 0 { userMoved = true }
    }
}
