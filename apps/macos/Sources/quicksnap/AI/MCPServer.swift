import AppKit
import AVFoundation
import Vision

/// `quicksnap --mcp <session-dir>`: a stdio MCP server the claude / codex CLI starts for one
/// AI edit. It edits `input.png` (or `input.mp4`) in that folder, writes the latest result to
/// `output.png` / `output.mp4`, and the closing message to `result.json`.
///
/// The model works in "view" coordinates: pixels of the image as it sees it (the long edge
/// scaled to at most `viewEdge`). Edits are applied to the full-resolution image.
final class MCPServer {
    static let viewEdge = 1280.0

    private let dir: URL
    private var image: CGImage?
    private var imageHistory: [CGImage] = []
    private var video: URL?
    private var videoHistory: [URL] = []
    private var textBoxes: [Int: CGRect] = [:] // view coordinates, from the last find_text

    init(dir: URL) {
        self.dir = dir
        let png = dir.appendingPathComponent("input.png")
        let mp4 = dir.appendingPathComponent("input.mp4")
        if let src = CGImageSourceCreateWithURL(png as CFURL, nil) {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        } else if FileManager.default.fileExists(atPath: mp4.path) {
            video = mp4
        }
    }

    // MARK: Stdio JSON-RPC loop

    func run() -> Never {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue } // notifications need no reply
            switch method {
            case "initialize":
                reply(id, [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "quicksnap", "version": "1.0"],
                ])
            case "tools/list":
                reply(id, ["tools": video != nil ? Self.videoTools : Self.imageTools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                reply(id, call(name, args))
            case "ping":
                reply(id, [String: Any]())
            default:
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "Unknown method \(method)"]])
            }
        }
        exit(0)
    }

    private func reply(_ id: Any?, _ result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id!, "result": result])
    }

    private func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    // MARK: Tool results

    private struct ToolError: Error { let message: String }

    private func call(_ name: String, _ a: [String: Any]) -> [String: Any] {
        do {
            let content = video != nil ? try callVideo(name, a) : try callImage(name, a)
            return ["content": content]
        } catch let e as ToolError {
            return ["content": [text(e.message)], "isError": true]
        } catch {
            return ["content": [text(error.localizedDescription)], "isError": true]
        }
    }

    private func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }

    private func jpeg(_ img: CGImage) -> [String: Any] {
        let data = ImageOps.encode(img, as: .jpeg, quality: 0.8) ?? Data()
        return ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/jpeg"]
    }

    // MARK: Image tools

    private var viewScale: Double {
        guard let image else { return 1 }
        return min(1, Self.viewEdge / Double(max(image.width, image.height)))
    }

    private var viewSize: (w: Int, h: Int) {
        guard let image else { return (0, 0) }
        return (Int((Double(image.width) * viewScale).rounded()), Int((Double(image.height) * viewScale).rounded()))
    }

    /// View rect -> full-resolution rect.
    private func full(_ r: CGRect) -> CGRect {
        let f = 1 / viewScale
        return CGRect(x: r.minX * f, y: r.minY * f, width: r.width * f, height: r.height * f)
    }

    private func view(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX * viewScale, y: r.minY * viewScale, width: r.width * viewScale, height: r.height * viewScale)
    }

    private func rect(_ v: Any?) throws -> CGRect {
        guard let d = v as? [String: Any], let x = num(d["x"]), let y = num(d["y"]), let w = num(d["w"]), let h = num(d["h"]) else {
            throw ToolError(message: "A region needs x, y, w, h (pixels in the image as you see it).")
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    /// Regions from `regions` and/or `text_ids` (boxes from find_text), in view coordinates.
    private func regions(_ a: [String: Any]) throws -> [CGRect] {
        var out = try (a["regions"] as? [Any] ?? []).map(rect)
        for id in a["text_ids"] as? [Any] ?? [] {
            guard let i = (id as? NSNumber)?.intValue, let r = textBoxes[i] else {
                throw ToolError(message: "Unknown text id \(id). Call find_text first.")
            }
            out.append(r)
        }
        guard !out.isEmpty else { throw ToolError(message: "Give `regions` and/or `text_ids`.") }
        return out
    }

    private func current() throws -> CGImage {
        guard let image else { throw ToolError(message: "No image loaded.") }
        return image
    }

    /// Records an edit, saves it, and shows the model the result.
    private func commit(_ new: CGImage, _ what: String) throws -> [[String: Any]] {
        if let image { imageHistory.append(image) }
        image = new
        textBoxes = [:]
        try save()
        let (w, h) = viewSize
        return [text("\(what) The image is now \(w)×\(h). Here's the result; check it."),
                jpeg(ImageOps.resized(new, longEdge: Self.viewEdge))]
    }

    private func save() throws {
        let out = dir.appendingPathComponent("output.png")
        if imageHistory.isEmpty {
            try? FileManager.default.removeItem(at: out)
        } else if let image, let data = ImageOps.encode(image, as: .png) {
            try data.write(to: out)
        }
    }

    private func callImage(_ name: String, _ a: [String: Any]) throws -> [[String: Any]] {
        let img = try current()
        let (vw, vh) = viewSize
        switch name {
        case "find_text":
            return [text(try findText(in: img, query: a["query"] as? String, pattern: a["pattern"] as? String))]

        case "find_faces":
            let req = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: img).perform([req])
            let faces = (req.results ?? []).map { obs -> String in
                let r = visionRect(obs.boundingBox, vw, vh)
                return String(format: "{x: %.0f, y: %.0f, w: %.0f, h: %.0f}", r.minX, r.minY, r.width, r.height)
            }
            return [text(faces.isEmpty ? "No faces found." : "Faces:\n" + faces.joined(separator: "\n"))]

        case "zoom":
            let r = try rect(a["region"])
            let crop = ImageOps.crop(img, to: full(r))
            return [text(String(format: "Region x %.0f, y %.0f, w %.0f, h %.0f at higher resolution. Coordinates stay those of the full image.",
                                r.minX, r.minY, r.width, r.height)),
                    jpeg(ImageOps.resized(crop, longEdge: 1024))]

        case "blur", "redact", "highlight":
            let pad = num(a["padding"]) ?? (name == "highlight" ? 6 : 3)
            let ops = try regions(a).map { r -> EditOp in
                let v = r.insetBy(dx: -pad, dy: -pad)
                return EditOp(type: name, x: v.minX / Double(vw), y: v.minY / Double(vh), w: v.width / Double(vw), h: v.height / Double(vh))
            }
            let verb = ["blur": "Blurred", "redact": "Redacted", "highlight": "Highlighted"][name]!
            return try commit(ImageOps.apply(ops, to: img), "\(verb) \(ops.count) region\(ops.count == 1 ? "" : "s").")

        case "crop":
            let r = try rect(a["region"])
            return try commit(ImageOps.crop(img, to: full(r)), "Cropped.")

        case "rotate":
            let deg = num(a["degrees"]) ?? 90
            return try commit(ImageOps.apply([EditOp(type: "rotate", value: deg)], to: img), "Rotated \(Int(deg))°.")

        case "scale":
            let f = num(a["factor"]) ?? 1
            return try commit(ImageOps.scale(img, factor: min(max(f, 0.05), 4)), "Scaled by \(f).")

        case "arrow":
            guard let from = a["from"] as? [String: Any], let to = a["to"] as? [String: Any],
                  let fx = num(from["x"]), let fy = num(from["y"]), let tx = num(to["x"]), let ty = num(to["y"]) else {
                throw ToolError(message: "arrow needs from {x,y} and to {x,y}.")
            }
            let f = 1 / viewScale
            return try commit(ImageOps.arrow(on: img, from: CGPoint(x: fx * f, y: fy * f), to: CGPoint(x: tx * f, y: ty * f),
                                             color: ImageOps.color(named: a["color"] as? String)), "Drew an arrow.")

        case "label":
            guard let t = a["text"] as? String, let x = num(a["x"]), let y = num(a["y"]) else {
                throw ToolError(message: "label needs text, x, y.")
            }
            let f = 1 / viewScale
            return try commit(ImageOps.label(on: img, text: t, at: CGPoint(x: x * f, y: y * f),
                                             fontSize: (num(a["size"]) ?? 18) * f, color: ImageOps.color(named: a["color"] as? String)),
                              "Added a label.")

        case "undo":
            guard let prev = imageHistory.popLast() else { throw ToolError(message: "Nothing to undo.") }
            image = prev
            textBoxes = [:]
            try save()
            return [text("Undone. The image is now \(viewSize.w)×\(viewSize.h)."), jpeg(ImageOps.resized(prev, longEdge: Self.viewEdge))]

        case "done":
            return [text(try finish(a))]

        default:
            throw ToolError(message: "Unknown tool \(name).")
        }
    }

    private func visionRect(_ bb: CGRect, _ vw: Int, _ vh: Int) -> CGRect {
        CGRect(x: bb.minX * Double(vw), y: (1 - bb.maxY) * Double(vh), width: bb.width * Double(vw), height: bb.height * Double(vh))
    }

    /// On-device OCR. With `query` / `pattern`, returns tight boxes around just the matches.
    private func findText(in img: CGImage, query: String?, pattern: String?) throws -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: img).perform([req])
        let (vw, vh) = viewSize
        let regex = try pattern.flatMap { p -> NSRegularExpression? in
            do { return try NSRegularExpression(pattern: p, options: [.caseInsensitive]) } catch {
                throw ToolError(message: "Invalid pattern: \(error.localizedDescription)")
            }
        }
        let q = query?.trimmingCharacters(in: .whitespaces).lowercased()
        textBoxes = [:]
        var lines: [String] = []
        for obs in req.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let s = cand.string
            var ranges: [Range<String.Index>] = []
            if let regex {
                for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                    if let r = Range(m.range, in: s) { ranges.append(r) }
                }
            } else if let q, !q.isEmpty {
                var from = s.startIndex
                while let r = s.range(of: q, options: .caseInsensitive, range: from..<s.endIndex) {
                    ranges.append(r)
                    from = r.upperBound
                }
            } else {
                ranges = [s.startIndex..<s.endIndex]
            }
            for r in ranges {
                guard let box = try? cand.boundingBox(for: r)?.boundingBox else { continue }
                let v = visionRect(box, vw, vh)
                let id = textBoxes.count + 1
                textBoxes[id] = v
                lines.append(String(format: "[%d] \"%@\" {x: %.0f, y: %.0f, w: %.0f, h: %.0f}",
                                    id, String(s[r]), v.minX, v.minY, v.width, v.height))
            }
        }
        if lines.isEmpty { return "No matching text found." }
        let cap = 300
        let more = lines.count > cap ? "\n… \(lines.count - cap) more; pass query or pattern to narrow down." : ""
        return "Text boxes (use their ids with blur/redact/highlight via text_ids):\n" + lines.prefix(cap).joined(separator: "\n") + more
    }

    private func finish(_ a: [String: Any]) throws -> String {
        // Small models sometimes name the argument differently ("summary"…); take any text given.
        let message = (a["message"] as? String) ?? a.values.compactMap { $0 as? String }.first ?? "Done."
        let data = try JSONSerialization.data(withJSONObject: ["message": message])
        try data.write(to: dir.appendingPathComponent("result.json"))
        return "Saved. You're finished; reply with nothing else."
    }

    // MARK: Video tools

    private func videoInfo() throws -> (size: CGSize, duration: Double) {
        guard let video else { throw ToolError(message: "No video loaded.") }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<(size: CGSize, duration: Double), Error> = .failure(ToolError(message: "Couldn't read the video."))
        Task.detached { do { result = .success(try await VideoOps.info(video)) } catch { result = .failure(error) }; sem.signal() }
        sem.wait()
        return try result.get()
    }

    private func frame(at t: Double) -> CGImage? {
        guard let video else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?
        Task.detached { img = await VideoOps.frame(video, at: t); sem.signal() }
        sem.wait()
        return img
    }

    private func applyVideo(_ ops: [EditOp], _ what: String) throws -> [[String: Any]] {
        guard let video else { throw ToolError(message: "No video loaded.") }
        let dest = dir.appendingPathComponent("edit-\(videoHistory.count + 1).mp4")
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        Task.detached { do { try await VideoOps.apply(ops, to: video, dest: dest) } catch { failure = error }; sem.signal() }
        sem.wait()
        if let failure { throw failure }
        videoHistory.append(video)
        self.video = dest
        try saveVideo()
        let info = try videoInfo()
        var out = [text(String(format: "%@ The video is now %.0f×%.0f, %.1fs. First frame:", what, info.size.width, info.size.height, info.duration))]
        if let f = frame(at: 0) { out.append(jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))) }
        return out
    }

    private func saveVideo() throws {
        let out = dir.appendingPathComponent("output.mp4")
        try? FileManager.default.removeItem(at: out)
        if !videoHistory.isEmpty, let video { try FileManager.default.copyItem(at: video, to: out) }
    }

    private func callVideo(_ name: String, _ a: [String: Any]) throws -> [[String: Any]] {
        let info = try videoInfo()
        let scale = min(1, Self.viewEdge / Double(max(info.size.width, info.size.height)))
        let vw = info.size.width * scale, vh = info.size.height * scale
        switch name {
        case "frame":
            let t = min(max(num(a["time"]) ?? 0, 0), info.duration)
            guard let f = frame(at: t) else { throw ToolError(message: "Couldn't read a frame at \(t)s.") }
            return [text(String(format: "Frame at %.1fs (%.0f×%.0f):", t, vw, vh)), jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))]
        case "trim":
            let start = num(a["start"]) ?? 0, end = num(a["end"]) ?? info.duration
            return try applyVideo([EditOp(type: "trim", start: start, end: end)], String(format: "Kept %.1fs–%.1fs.", start, end))
        case "crop":
            let r = try rect(a["region"])
            return try applyVideo([EditOp(type: "crop", x: r.minX / vw, y: r.minY / vh, w: r.width / vw, h: r.height / vh)], "Cropped.")
        case "scale":
            let f = num(a["factor"]) ?? 1
            return try applyVideo([EditOp(type: "scale", value: f)], "Scaled by \(f).")
        case "undo":
            guard let prev = videoHistory.popLast() else { throw ToolError(message: "Nothing to undo.") }
            video = prev
            try saveVideo()
            return [text("Undone.")]
        case "done":
            return [text(try finish(a))]
        default:
            throw ToolError(message: "Unknown tool \(name).")
        }
    }

    // MARK: Tool definitions

    private static let region: [String: Any] = [
        "type": "object", "required": ["x", "y", "w", "h"],
        "properties": ["x": ["type": "number"], "y": ["type": "number"], "w": ["type": "number"], "h": ["type": "number"]],
        "description": "Pixels in the image as you see it, origin top-left.",
    ]
    private static let point: [String: Any] = [
        "type": "object", "required": ["x", "y"], "properties": ["x": ["type": "number"], "y": ["type": "number"]],
    ]
    private static let colorProp: [String: Any] = [
        "type": "string", "enum": ["red", "yellow", "green", "blue", "orange", "purple", "white", "black"], "description": "Default red.",
    ]

    private static func tool(_ name: String, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": props, "required": required]]
    }

    private static let regionsProps: [String: Any] = [
        "regions": ["type": "array", "items": region],
        "text_ids": ["type": "array", "items": ["type": "integer"], "description": "Box ids from the last find_text."],
        "padding": ["type": "number", "description": "Extra pixels around each region."],
    ]

    static let doneTool = tool("done", "Call once when finished, with one short sentence for the user about what you did (or why you couldn't).",
                               ["message": ["type": "string"]], required: ["message"])

    static let imageTools: [[String: Any]] = [
        tool("find_text", "On-device OCR with exact boxes. Use `query` for literal text or `pattern` (regex) for kinds of text, e.g. emails. Without either, lists every line.",
             ["query": ["type": "string"], "pattern": ["type": "string"]]),
        tool("find_faces", "Exact boxes of faces in the image."),
        tool("zoom", "See a region at higher resolution before acting on it.", ["region": region], required: ["region"]),
        tool("blur", "Blur regions so their content can't be read.", regionsProps),
        tool("redact", "Cover regions with solid black boxes.", regionsProps),
        tool("highlight", "Draw red rounded rectangles around regions.", regionsProps),
        tool("crop", "Keep only this region.", ["region": region], required: ["region"]),
        tool("rotate", "Rotate clockwise.", ["degrees": ["type": "number", "enum": [90, 180, 270]]], required: ["degrees"]),
        tool("scale", "Resize by a factor (0.5 = half).", ["factor": ["type": "number"]], required: ["factor"]),
        tool("arrow", "Draw an arrow pointing at something; `to` is the tip.", ["from": point, "to": point, "color": colorProp], required: ["from", "to"]),
        tool("label", "Add a short text label; x, y is its top-left corner.",
             ["text": ["type": "string"], "x": ["type": "number"], "y": ["type": "number"],
              "size": ["type": "number", "description": "Font size in pixels, default 18."], "color": colorProp],
             required: ["text", "x", "y"]),
        tool("undo", "Undo the last edit."),
        doneTool,
    ]

    static let videoTools: [[String: Any]] = [
        tool("frame", "See the frame at a time (seconds).", ["time": ["type": "number"]], required: ["time"]),
        tool("trim", "Keep only the part from start to end (seconds).", ["start": ["type": "number"], "end": ["type": "number"]], required: ["start", "end"]),
        tool("crop", "Keep only this region of the frame for the whole video.", ["region": region], required: ["region"]),
        tool("scale", "Resize by a factor (0.5 = half).", ["factor": ["type": "number"]], required: ["factor"]),
        tool("undo", "Undo the last edit."),
        doneTool,
    ]

    /// Short system prompt; the tool descriptions carry the details.
    static func instructions(isVideo: Bool, size: String) -> String {
        if isVideo {
            return """
            You edit a screen recording for the user with the quicksnap tools. Frames you see are \(size); \
            coordinates are pixels in them, origin top-left. Look at frames before cutting. Make only the edits \
            asked for, then call done with one short sentence. Blur, redact and annotations aren't supported for \
            videos; say so in done.
            """
        }
        return """
        You edit a screenshot for the user with the quicksnap tools. The image you see is \(size); all coordinates \
        are pixels in it, origin top-left. To act on text, call find_text first (query for literal text, pattern for \
        kinds like emails or phone numbers) and pass its ids to blur/redact/highlight: those boxes are exact, your \
        estimates aren't. Use zoom when something is small. Each edit returns the result: check it and undo or fix \
        mistakes. Make only the edits asked for, then call done with one short sentence.
        """
    }
}
