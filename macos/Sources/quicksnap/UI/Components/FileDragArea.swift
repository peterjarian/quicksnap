import AppKit
import SwiftUI

/// Drags the real file at `url` (SwiftUI's `onDrag` hands over a temporary copy instead,
/// which for an app bundle shows up as an extra QuickSnap.app). Also handles click,
/// double-click and the right-click menu, since it sits on top of the view.
struct FileDragArea: NSViewRepresentable {
    let url: () -> URL
    var dragImage: () -> NSImage? = { nil }
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var menu: (() -> [MenuAction])?

    struct MenuAction {
        var title: String
        var action: (() -> Void)?  // nil = separator
        static let separator = MenuAction(title: "", action: nil)
    }

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) { view.config = self }

    final class DragView: NSView, NSDraggingSource {
        var config: FileDragArea?
        private var downEvent: NSEvent?
        private var dragged = false
        private var actions: [() -> Void] = []

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            downEvent = event
            dragged = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let config, let down = downEvent, !dragged else { return }
            let a = down.locationInWindow, b = event.locationInWindow
            guard hypot(b.x - a.x, b.y - a.y) > 3 else { return }
            dragged = true
            let url = config.url()
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let image = config.dragImage() ?? NSWorkspace.shared.icon(forFile: url.path)
            let size = image.size.width > 0 ? NSSize(width: 64, height: 64 * image.size.height / image.size.width) : NSSize(width: 64, height: 64)
            let p = convert(down.locationInWindow, from: nil)
            item.setDraggingFrame(NSRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height),
                                  contents: image)
            beginDraggingSession(with: [item], event: down, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            defer { downEvent = nil }
            guard !dragged, let config else { return }
            if event.clickCount == 2 { config.onDoubleClick?() } else if event.clickCount == 1 { config.onClick?() }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let items = config?.menu?(), !items.isEmpty else { return nil }
            let menu = NSMenu()
            actions = []
            for a in items {
                guard let action = a.action else { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: a.title, action: #selector(runAction(_:)), keyEquivalent: "")
                item.target = self
                item.tag = actions.count
                actions.append(action)
                menu.addItem(item)
            }
            return menu
        }

        @objc private func runAction(_ sender: NSMenuItem) {
            if actions.indices.contains(sender.tag) { actions[sender.tag]() }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .link, .generic] : []
        }
    }
}
