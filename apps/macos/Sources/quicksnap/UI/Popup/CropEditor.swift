import AppKit
import SwiftUI

/// Drag to draw a crop rectangle, drag inside it to move, drag corners to resize.
/// Works in normalized (0...1, top-left origin) image coordinates.
struct CropEditor: View {
    let image: NSImage
    let onDone: (CGRect?) -> Void

    @State private var rect = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    @State private var mode: DragMode?
    @State private var startRect = CGRect.zero

    private enum DragMode { case new(CGPoint), move, corner(Int) }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                let fit = fitted(image.size, in: geo.size)
                let r = CGRect(x: fit.minX + rect.minX * fit.width, y: fit.minY + rect.minY * fit.height,
                               width: rect.width * fit.width, height: rect.height * fit.height)
                ZStack(alignment: .topLeading) {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .frame(width: fit.width, height: fit.height)
                        .offset(x: fit.minX, y: fit.minY)
                    Path { p in p.addRect(fit); p.addRect(r) }
                        .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    Rectangle().strokeBorder(Color.white, lineWidth: 1.5)
                        .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                    ForEach(0..<4, id: \.self) { i in
                        let c = corner(i, of: r)
                        Circle().fill(.white).frame(width: 12, height: 12)
                            .shadow(radius: 2)
                            .offset(x: c.x - 6, y: c.y - 6)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag($0, fit: fit, viewRect: r) }
                    .onEnded { _ in mode = nil })
            }
            HStack {
                Text("Drag to select · drag corners to resize").foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { rect = CGRect(x: 0, y: 0, width: 1, height: 1) }
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Crop") { onDone(rect) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func fitted(_ size: NSSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let s = min(box.width / size.width, box.height / size.height)
        let w = size.width * s, h = size.height * s
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    private func corner(_ i: Int, of r: CGRect) -> CGPoint {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
         CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)][i]
    }

    private func drag(_ v: DragGesture.Value, fit: CGRect, viewRect: CGRect) {
        guard fit.width > 0 else { return }
        func norm(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max((p.x - fit.minX) / fit.width, 0), 1),
                    y: min(max((p.y - fit.minY) / fit.height, 0), 1))
        }
        if mode == nil {
            startRect = rect
            if let i = (0..<4).first(where: { hypot(corner($0, of: viewRect).x - v.startLocation.x,
                                                     corner($0, of: viewRect).y - v.startLocation.y) < 14 }) {
                mode = .corner(i)
            } else if viewRect.contains(v.startLocation) {
                mode = .move
            } else {
                mode = .new(norm(v.startLocation))
            }
        }
        let p = norm(v.location)
        switch mode {
        case .new(let a):
            rect = CGRect(x: min(a.x, p.x), y: min(a.y, p.y), width: abs(p.x - a.x), height: abs(p.y - a.y))
        case .move:
            let dx = v.translation.width / fit.width, dy = v.translation.height / fit.height
            rect.origin.x = min(max(startRect.minX + dx, 0), 1 - startRect.width)
            rect.origin.y = min(max(startRect.minY + dy, 0), 1 - startRect.height)
        case .corner(let i):
            // The opposite corner stays fixed.
            let fixed = [CGPoint(x: startRect.maxX, y: startRect.maxY), CGPoint(x: startRect.minX, y: startRect.maxY),
                         CGPoint(x: startRect.minX, y: startRect.minY), CGPoint(x: startRect.maxX, y: startRect.minY)][i]
            rect = CGRect(x: min(fixed.x, p.x), y: min(fixed.y, p.y), width: abs(p.x - fixed.x), height: abs(p.y - fixed.y))
        case nil: break
        }
    }
}
