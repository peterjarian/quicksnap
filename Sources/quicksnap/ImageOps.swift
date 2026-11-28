import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// One edit operation. Region coordinates are normalized 0...1 with the origin
/// at the top-left of the image the model saw. Unused fields are 0.
struct EditOp: Codable, Equatable {
    var type: String
    var x: Double = 0
    var y: Double = 0
    var w: Double = 0
    var h: Double = 0
    /// rotate: degrees clockwise. scale: factor.
    var value: Double = 0
    /// trim (video only): seconds.
    var start: Double = 0
    var end: Double = 0

    static func crop(_ r: CGRect) -> EditOp {
        EditOp(type: "crop", x: r.minX, y: r.minY, w: r.width, h: r.height)
    }
}

enum ImageOps {
    static let regionTypes: Set<String> = ["blur", "redact", "highlight"]
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Applies ops in a fixed order: region effects, then crop, then rotate, then scale.
    /// All region coordinates refer to the input image.
    static func apply(_ ops: [EditOp], to image: CGImage) -> CGImage {
        var out = image
        let regions = ops.filter { regionTypes.contains($0.type) }
        if !regions.isEmpty { out = drawRegions(regions, on: out) }
        if let crop = ops.last(where: { $0.type == "crop" }) {
            let r = pixelRect(crop, in: out)
            if r.width >= 2, r.height >= 2, let c = out.cropping(to: r) { out = c }
        }
        for op in ops where op.type == "rotate" { out = rotate(out, degrees: op.value) }
        for op in ops where op.type == "scale" { out = scale(out, factor: op.value) }
        return out
    }

    /// Normalized top-left rect -> integral pixel rect with top-left origin, clamped to the image.
    static func pixelRect(_ op: EditOp, in image: CGImage) -> CGRect {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let r = CGRect(x: op.x * W, y: op.y * H, width: op.w * W, height: op.h * H).integral
        return r.intersection(CGRect(x: 0, y: 0, width: W, height: H))
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func drawRegions(_ ops: [EditOp], on image: CGImage) -> CGImage {
        let W = image.width, H = image.height
        guard let ctx = makeContext(width: W, height: H) else { return image }
        let full = CGRect(x: 0, y: 0, width: W, height: H)
        ctx.draw(image, in: full)
        let source = CIImage(cgImage: image)
        for op in ops {
            let top = pixelRect(op, in: image)
            guard top.width >= 1, top.height >= 1 else { continue }
            // CoreGraphics/CoreImage use a bottom-left origin.
            let r = CGRect(x: top.minX, y: CGFloat(H) - top.maxY, width: top.width, height: top.height)
            switch op.type {
            case "blur":
                let sigma = max(12, min(r.width, r.height) * 0.3)
                let blurred = source.clampedToExtent()
                    .applyingGaussianBlur(sigma: Double(sigma))
                    .cropped(to: r)
                if let cg = ciContext.createCGImage(blurred, from: r) { ctx.draw(cg, in: r) }
            case "redact":
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fill(r)
            case "highlight":
                let line = max(4, CGFloat(W) / 350)
                ctx.setStrokeColor(NSColor.systemRed.cgColor)
                ctx.setLineWidth(line)
                let path = CGPath(roundedRect: r.insetBy(dx: -line / 2, dy: -line / 2),
                                  cornerWidth: line * 1.5, cornerHeight: line * 1.5, transform: nil)
                ctx.addPath(path)
                ctx.strokePath()
            default: break
            }
        }
        return ctx.makeImage() ?? image
    }

    private static func rotate(_ image: CGImage, degrees: Double) -> CGImage {
        let quarter = ((Int((degrees / 90).rounded()) % 4) + 4) % 4
        guard quarter != 0 else { return image }
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let swap = quarter % 2 == 1
        let outW = Int(swap ? H : W), outH = Int(swap ? W : H)
        guard let ctx = makeContext(width: outW, height: outH) else { return image }
        ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
        ctx.rotate(by: -CGFloat(quarter) * .pi / 2) // clockwise
        ctx.draw(image, in: CGRect(x: -W / 2, y: -H / 2, width: W, height: H))
        return ctx.makeImage() ?? image
    }

    static func scale(_ image: CGImage, factor: Double) -> CGImage {
        let f = min(max(factor, 0.05), 4)
        guard abs(f - 1) > 0.001 else { return image }
        let w = max(1, Int(Double(image.width) * f)), h = max(1, Int(Double(image.height) * f))
        guard let ctx = makeContext(width: w, height: h) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    // MARK: Annotations (pixel coordinates, top-left origin)

    static func color(named name: String?) -> NSColor {
        switch name?.lowercased() {
        case "yellow": return .systemYellow
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "white": return .white
        case "black": return .black
        case "orange": return .systemOrange
        case "purple": return .systemPurple
        default: return .systemRed
        }
    }

    /// Draws into a copy of `image` with a top-left-origin, y-down context.
    private static func annotate(_ image: CGImage, _ draw: (CGContext, CGFloat) -> Void) -> CGImage {
        let W = image.width, H = image.height
        guard let ctx = makeContext(width: W, height: H) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
        ctx.translateBy(x: 0, y: CGFloat(H))
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx, max(4, CGFloat(max(W, H)) / 400))
        return ctx.makeImage() ?? image
    }

    static func arrow(on image: CGImage, from a: CGPoint, to b: CGPoint, color: NSColor) -> CGImage {
        annotate(image) { ctx, line in
            let angle = atan2(b.y - a.y, b.x - a.x)
            let head = line * 4.5
            let shaftEnd = CGPoint(x: b.x - cos(angle) * head * 0.8, y: b.y - sin(angle) * head * 0.8)
            ctx.setStrokeColor(color.cgColor)
            ctx.setFillColor(color.cgColor)
            ctx.setLineWidth(line)
            ctx.setLineCap(.round)
            ctx.setShadow(offset: .zero, blur: line, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.move(to: a)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()
            ctx.move(to: b)
            ctx.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
            ctx.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
            ctx.closePath()
            ctx.fillPath()
        }
    }

    /// A rounded label in `color` with white bold text, top-left corner at `origin`.
    static func label(on image: CGImage, text: String, at origin: CGPoint, fontSize: CGFloat, color: NSColor) -> CGImage {
        annotate(image) { ctx, _ in
            let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let size = attr.size()
            let pad = fontSize * 0.45
            let box = CGRect(x: origin.x, y: origin.y, width: size.width + pad * 2, height: size.height + pad)
            ctx.setShadow(offset: .zero, blur: fontSize * 0.3, color: NSColor.black.withAlphaComponent(0.3).cgColor)
            ctx.setFillColor(color.cgColor)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: fontSize * 0.4, cornerHeight: fontSize * 0.4, transform: nil))
            ctx.fillPath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            let gc = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            attr.draw(at: CGPoint(x: box.minX + pad, y: box.minY + pad / 2))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func resized(_ image: CGImage, longEdge: Double) -> CGImage {
        let edge = Double(max(image.width, image.height))
        return edge > longEdge ? scale(image, factor: longEdge / edge) : image
    }

    static func crop(_ image: CGImage, to r: CGRect) -> CGImage {
        let rect = r.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard rect.width >= 2, rect.height >= 2 else { return image }
        return image.cropping(to: rect) ?? image
    }

    // MARK: Encoding

    static func encode(_ image: CGImage, as type: UTType, quality: Double = 0.9) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
