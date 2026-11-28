import AppKit
import CoreGraphics
import SwiftUI

enum Permission: String {
    case inputMonitoring, screenRecording

    var title: String { self == .inputMonitoring ? "Input Monitoring" : "Screen Recording" }
    var pane: String { self == .inputMonitoring ? "Privacy_ListenEvent" : "Privacy_ScreenCapture" }
    var isGranted: Bool { self == .inputMonitoring ? CGPreflightListenEventAccess() : CGPreflightScreenCaptureAccess() }
}

enum Permissions {
    static var screenRecording: Bool { Permission.screenRecording.isGranted }
    static var inputMonitoring: Bool { Permission.inputMonitoring.isGranted }
    static var allGranted: Bool { screenRecording && inputMonitoring }

    /// Opens the right System Settings pane with a helper card pinned under it, the way
    /// T3 Code does it. Deliberately doesn't call macOS's own request API: that shows a
    /// second alert on top of Settings which stays around even after access is granted.
    @MainActor
    static func request(_ p: Permission, onGranted: @escaping () -> Void = {}) {
        guard !p.isGranted else { onGranted(); return }
        open(p.pane)
        PermissionHelper.shared.show(p, onGranted: onGranted)
    }

    static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Screen Recording only takes effect after a relaunch. Waits until this process has
    /// really exited before reopening, so `open` doesn't just re-activate the dying instance.
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open \"$0\"",
                          Bundle.main.bundlePath, String(getpid())]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Helper card pinned to System Settings

/// A small floating card that sits at the bottom of the System Settings window while it's
/// frontmost, with a QuickSnap tile you can drag into the permission list. It polls every
/// half second and goes away once access is granted or System Settings closes.
@MainActor
final class PermissionHelper {
    static let shared = PermissionHelper()
    private var panel: NSPanel?
    private var timer: Timer?
    private var permission: Permission?
    private var onGranted: (() -> Void)?
    private var sawSettings = false
    private var started = Date()

    func show(_ p: Permission, onGranted: @escaping () -> Void) {
        close()
        permission = p
        self.onGranted = onGranted
        sawSettings = false
        started = Date()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 132),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: PermissionHelperCard(permission: p, close: { [weak self] in self?.close() }))
        panel.contentView = host
        self.panel = panel
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        permission = nil
    }

    private func tick() {
        guard let p = permission, let panel else { return }
        if p.isGranted {
            let done = onGranted
            close()
            done?()
            return
        }
        guard let settings = Self.settingsWindow() else {
            // Settings was open and is now closed: the user is done with it.
            if sawSettings || Date().timeIntervalSince(started) > 10 { close() } else { panel.orderOut(nil) }
            return
        }
        sawSettings = true
        guard settings.frontmost else { panel.orderOut(nil); return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let sidebar: CGFloat = 216, inset: CGFloat = 16, height: CGFloat = 132
        let width = min(520, settings.frame.width - sidebar - 32)
        let x = settings.frame.minX + sidebar + (settings.frame.width - sidebar - width) / 2
        let top = settings.frame.maxY - height - inset // CG coordinates: origin top-left, y down
        let frame = NSRect(x: x.rounded(), y: (primaryHeight - top - height).rounded(), width: width.rounded(), height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// System Settings' main window in CG (top-left origin) coordinates. Window bounds of
    /// other apps don't need Screen Recording access; only their titles would.
    private static func settingsWindow() -> (frame: CGRect, frontmost: Bool)? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let pid = app.processIdentifier
        for w in list {
            guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowLayer as String] as? Int == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b), rect.width >= 500, rect.height >= 350 else { continue }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            return (rect, front == pid)
        }
        return nil
    }
}

private struct PermissionHelperCard: View {
    let permission: Permission
    let close: () -> Void
    @State private var hovering = false

    private var bundleURL: URL { Bundle.main.bundleURL }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("↑  Drag QuickSnap into the list above, or switch it on")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
            }
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path))
                    .resizable()
                    .frame(width: 32, height: 32)
                Text("QuickSnap").font(.system(size: 15, weight: .medium))
                Spacer()
                Text("Drag me").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                FileDragArea(url: { bundleURL }, onClick: { NSWorkspace.shared.activateFileViewerSelecting([bundleURL]) })
            }
            .help("Drag into the \(permission.title) list, or click to show in Finder")
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.1)))
        .onHover { hovering = $0 }
    }
}
