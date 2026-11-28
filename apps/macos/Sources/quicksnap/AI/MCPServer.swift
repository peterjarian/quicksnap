import AppKit
import AVFoundation
import Vision

/// `quicksnap --mcp <session-dir> [--ffmpeg <path|none>]`: a stdio MCP server the claude / codex
/// CLI starts for one AI edit. It edits `input.png` (or `input.mp4`) in that folder, writes the
/// latest result to `output.png` / `output.mp4`, and the closing message to `result.json`.
///
/// The model works in "view" coordinates: pixels of the image as it sees it (the long edge
/// scaled to at most `viewEdge`). QuickSnap's own tools map them to full resolution, so the
/// model only meets real pixels in the raw `ffmpeg` tool.
final class MCPServer {
    static let viewEdge = 1280.0

    private let dir: URL
    private let ffmpeg: String?
    private lazy var videoCodec: [String] = ffmpeg.map(FFmpeg.defaultVideoCodec) ?? []
    private var image: CGImage?
    private var imageHistory: [CGImage] = []
    private var video: URL?
    private var videoHistory: [URL] = []
    private var videoMeta: (size: CGSize, duration: Double)?
    private var textBoxes: [Int: CGRect] = [:] // view coordinates, from the last find_text
    private var editCount = 0

    private var isVideo: Bool { video != nil }

    init(dir: URL, ffmpeg: String?) {
        self.dir = dir
        self.ffmpeg = ffmpeg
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
                reply(id, ["tools": Self.tools(isVideo: isVideo, hasFFmpeg: ffmpeg != nil)])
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
            return ["content": try callTool(name, a)]
        } catch let e as ToolError {
            return ["content": [text(e.message)], "isError": true]
        } catch let e as FFmpeg.Failure {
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

    // MARK: Coordinates

    static func viewScale(_ size: CGSize) -> Double {
        min(1, viewEdge / Double(max(size.width, size.height, 1)))
    }

    /// Full-resolution size of the current image or video.
    private func fullSize() throws -> CGSize {
        if let image { return CGSize(width: image.width, height: image.height) }
        return try videoInfo().size
    }

    private var viewScale: Double { (try? fullSize()).map(Self.viewScale) ?? 1 }

    private func viewSize() throws -> (w: Int, h: Int) {
        let s = try fullSize(), k = Self.viewScale(s)
        return (Int((s.width * k).rounded()), Int((s.height * k).rounded()))
    }

    /// "2560×1600 (shown to you at 1280×800)": the real size, which only the ffmpeg tool needs.
    private func sizeLine() throws -> String {
        let s = try fullSize(), (w, h) = try viewSize()
        let real = String(format: "%.0f×%.0f", s.width, s.height)
        return w == Int(s.width) && h == Int(s.height) ? real : "\(real) (shown to you at \(w)×\(h))"
    }

    /// View rect -> full-resolution rect.
    private func full(_ r: CGRect, scale: Double? = nil) -> CGRect {
        let f = 1 / (scale ?? viewScale)
        return CGRect(x: r.minX * f, y: r.minY * f, width: r.width * f, height: r.height * f)
    }

    private func fmt(_ r: CGRect) -> String {
        String(format: "{x: %.0f, y: %.0f, w: %.0f, h: %.0f}", r.minX, r.minY, r.width, r.height)
    }

    private func rect(_ v: Any?) throws -> CGRect {
        guard let d = v as? [String: Any], let x = num(d["x"]), let y = num(d["y"]), let w = num(d["w"]), let h = num(d["h"]) else {
            throw ToolError(message: "A region needs x, y, w and h, in pixels of the image as you see it.")
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    /// Regions from `regions` and/or `text_ids` (boxes from find_text), in view coordinates.
    private func regions(_ a: [String: Any]) throws -> [CGRect] {
        var out = try (a["regions"] as? [Any] ?? []).map(rect)
        for id in a["text_ids"] as? [Any] ?? [] {
            guard let i = (id as? NSNumber)?.intValue, let r = textBoxes[i] else {
                throw ToolError(message: "There's no text id \(id). Call find_text first; ids only last until the next edit.")
            }
            out.append(r)
        }
        guard !out.isEmpty else { throw ToolError(message: "Say what to change: text_ids from find_text, or regions.") }
        return out
    }

    // MARK: Tools shared by images and videos

    private func callTool(_ name: String, _ a: [String: Any]) throws -> [[String: Any]] {
        switch name {
        case "find_text":
            let (img, at) = try still(a)
            return [text(at + (try findText(in: img, query: a["query"] as? String, pattern: a["pattern"] as? String)))]

        case "find_faces":
            let (img, at) = try still(a)
            let s = Self.viewScale(CGSize(width: img.width, height: img.height))
            let vw = Double(img.width) * s, vh = Double(img.height) * s
            let req = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: img).perform([req])
            let faces = (req.results ?? []).map { fmt(visionRect($0.boundingBox, vw, vh)) }
            return [text(at + (faces.isEmpty ? "No faces found." : "Faces (pass these as regions):\n" + faces.joined(separator: "\n")))]

        case "zoom":
            let (img, at) = try still(a)
            let r = try rect(a["region"])
            let crop = ImageOps.crop(img, to: full(r))
            return [text(at + "Close-up of \(fmt(r)). Positions are still those of the whole \(isVideo ? "frame" : "image")."),
                    jpeg(ImageOps.resized(crop, longEdge: 1024))]

        case "ffmpeg":
            return try runFFmpeg(a)

        case "undo":
            return try undo()

        case "done":
            return [text(try finish(a))]

        default:
            return isVideo ? try callVideo(name, a) : try callImage(name, a)
        }
    }

    /// The image, or for a video the frame at `time` (with a "At 2.0s: " prefix).
    private func still(_ a: [String: Any]) throws -> (CGImage, String) {
        if let image { return (image, "") }
        let info = try videoInfo()
        let t = min(max(num(a["time"]) ?? 0, 0), info.duration)
        guard let f = frame(at: t) else { throw ToolError(message: "Couldn't read a frame at \(t)s.") }
        return (f, String(format: "At %.2fs: ", t))
    }

    private func visionRect(_ bb: CGRect, _ vw: Double, _ vh: Double) -> CGRect {
        CGRect(x: bb.minX * vw, y: (1 - bb.maxY) * vh, width: bb.width * vw, height: bb.height * vh)
    }

    /// On-device OCR. With `query` / `pattern`, returns tight boxes around just the matches.
    private func findText(in img: CGImage, query: String?, pattern: String?) throws -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: img).perform([req])
        let s = Self.viewScale(CGSize(width: img.width, height: img.height))
        let vw = Double(img.width) * s, vh = Double(img.height) * s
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
            let str = cand.string
            var ranges: [Range<String.Index>] = []
            if let regex {
                for m in regex.matches(in: str, range: NSRange(str.startIndex..., in: str)) {
                    if let r = Range(m.range, in: str) { ranges.append(r) }
                }
            } else if let q, !q.isEmpty {
                var from = str.startIndex
                while let r = str.range(of: q, options: .caseInsensitive, range: from..<str.endIndex) {
                    ranges.append(r)
                    from = r.upperBound
                }
            } else {
                ranges = [str.startIndex..<str.endIndex]
            }
            for r in ranges {
                guard let box = try? cand.boundingBox(for: r)?.boundingBox else { continue }
                let v = visionRect(box, vw, vh)
                let id = textBoxes.count + 1
                textBoxes[id] = v
                lines.append("[\(id)] \"\(str[r])\" \(fmt(v))")
            }
        }
        if lines.isEmpty { return "No matching text found." }
        let cap = 300
        let more = lines.count > cap ? "\n… \(lines.count - cap) more; use query or pattern to narrow it down." : ""
        let canMark = !isVideo || ffmpeg != nil
        let use = canMark ? " Pass the ids to blur, redact or highlight." : ""
        let moves = isVideo ? " These positions are for this moment only: if the text moves, check other times too." : ""
        let note = (use + moves).trimmingCharacters(in: .whitespaces)
        return "Found:\n" + lines.prefix(cap).joined(separator: "\n") + more + (note.isEmpty ? "" : "\n" + note)
    }

    private func finish(_ a: [String: Any]) throws -> String {
        let message = (a["message"] as? String) ?? "Done."
        let data = try JSONSerialization.data(withJSONObject: ["message": message])
        try data.write(to: dir.appendingPathComponent("result.json"))
        return "Saved. You're finished; reply with nothing else."
    }

    private func undo() throws -> [[String: Any]] {
        textBoxes = [:]
        if isVideo {
            guard let prev = videoHistory.popLast() else { throw ToolError(message: "Nothing to undo.") }
            video = prev
            videoMeta = nil
            try saveVideo()
            var out = [text("Undone. The video is now \(try sizeLine()), \(String(format: "%.1f", try videoInfo().duration))s. First frame:")]
            if let f = frame(at: 0) { out.append(jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))) }
            return out
        }
        guard let prev = imageHistory.popLast() else { throw ToolError(message: "Nothing to undo.") }
        image = prev
        try save()
        return [text("Undone. The image is now \(try sizeLine())."), jpeg(ImageOps.resized(prev, longEdge: Self.viewEdge))]
    }

    // MARK: ffmpeg

    private func runFFmpeg(_ a: [String: Any]) throws -> [[String: Any]] {
        let filter = (a["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = (a["args"] as? [Any] ?? []).map { ($0 as? NSNumber)?.stringValue ?? "\($0)" }
        guard filter?.isEmpty == false || !args.isEmpty else {
            throw ToolError(message: "Give a filter, args, or both.")
        }
        return try ffmpegEdit(filter: filter, args: args, previewTime: num(a["preview_time"]) ?? 0, what: "Done.")
    }

    /// Runs one ffmpeg pass on the current file and makes the result current.
    private func ffmpegEdit(filter: String?, args: [String], previewTime: Double, what: String) throws -> [[String: Any]] {
        guard let ffmpeg else {
            throw ToolError(message: "ffmpeg isn't installed, so this can't be done. Tell the user it needs ffmpeg (brew install ffmpeg).")
        }
        editCount += 1
        // Edited images live in memory; write the current one out for ffmpeg (removed afterwards).
        let tempInput = !isVideo && !imageHistory.isEmpty ? "edit-\(editCount)-in.png" : nil
        let input = video?.lastPathComponent ?? tempInput ?? "input.png"
        let output = "edit-\(editCount).\(isVideo ? "mp4" : "png")"
        let argv = try FFmpeg.editArguments(input: input, output: output, filter: filter, args: args,
                                            videoCodec: isVideo ? videoCodec : nil)
        if let tempInput {
            guard let image, let data = ImageOps.encode(image, as: .png) else { throw ToolError(message: "Couldn't write the image.") }
            try data.write(to: dir.appendingPathComponent(tempInput))
        }
        defer { if let tempInput { try? FileManager.default.removeItem(at: dir.appendingPathComponent(tempInput)) } }
        let r = try FFmpeg.run(ffmpeg, argv, cwd: dir, timeout: isVideo ? 120 : 30)
        let dest = dir.appendingPathComponent(output)
        if r.timedOut {
            try? FileManager.default.removeItem(at: dest)
            throw ToolError(message: "That took too long and was stopped. Try something simpler.")
        }
        guard r.status == 0, (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0 else {
            try? FileManager.default.removeItem(at: dest)
            let tail = FFmpeg.tail(r.stderr)
            throw ToolError(message: "ffmpeg failed:\n" + (tail.isEmpty ? "no output file" : tail))
        }
        if !isVideo {
            guard let src = CGImageSourceCreateWithURL(dest as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw ToolError(message: "ffmpeg's output isn't a readable image.")
            }
            try? FileManager.default.removeItem(at: dest) // the image lives in memory now
            return try commit(img, what)
        }
        return try commitVideo(dest, what, previewTime: previewTime)
    }

    /// blur / redact / highlight on a video: builds the ffmpeg filter so the model never has to.
    private func markVideo(_ name: String, _ a: [String: Any]) throws -> [[String: Any]] {
        let info = try videoInfo()
        let k = 1 / viewScale
        let pad = num(a["padding"]) ?? (name == "highlight" ? 6 : 4)
        let frame = CGRect(origin: .zero, size: info.size)
        // Full-resolution boxes with even sizes (needed for yuv420p).
        let boxes = try regions(a).compactMap { r -> (x: Int, y: Int, w: Int, h: Int)? in
            let f = CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k)
                .insetBy(dx: -pad * k, dy: -pad * k).intersection(frame).integral
            guard f.width >= 2, f.height >= 2 else { return nil }
            return (Int(f.minX) & ~1, Int(f.minY) & ~1, max(2, Int(f.width) & ~1), max(2, Int(f.height) & ~1))
        }
        guard !boxes.isEmpty else { throw ToolError(message: "Those regions are outside the frame.") }

        let from = max(num(a["from"]) ?? 0, 0)
        let to = min(num(a["to"]) ?? info.duration, info.duration)
        guard to > from else { throw ToolError(message: "`to` has to be after `from`.") }
        let whole = from <= 0.01 && to >= info.duration - 0.01
        let enable = whole ? "" : String(format: ":enable='between(t,%.3f,%.3f)'", from, to)
        let when = whole ? "" : String(format: " from %.1fs to %.1fs", from, to)

        let filter: String
        switch name {
        case "blur":
            // Strong enough that text stays unreadable; weaker blurs leave it legible.
            let n = boxes.count
            var parts = ["[0:v]split=\(n + 1)[v0]" + (1...n).map { "[c\($0)]" }.joined()]
            for (i, b) in boxes.enumerated() {
                let sigma = max(40, min(b.w, b.h) / 2)
                parts.append("[c\(i + 1)]crop=\(b.w):\(b.h):\(b.x):\(b.y),gblur=sigma=\(sigma):steps=3[b\(i + 1)]")
            }
            for (i, b) in boxes.enumerated() {
                let out = i == n - 1 ? "" : "[v\(i + 1)]"
                parts.append("[v\(i)][b\(i + 1)]overlay=\(b.x):\(b.y)\(enable)\(out)")
            }
            filter = parts.joined(separator: ";")
        default:
            let style = name == "redact" ? "color=black:t=fill" : "color=red:t=\(max(3, Int((4 * k).rounded())))"
            filter = boxes.map { "drawbox=x=\($0.x):y=\($0.y):w=\($0.w):h=\($0.h):\(style)\(enable)" }.joined(separator: ",")
        }
        let verb = ["blur": "Blurred", "redact": "Covered", "highlight": "Highlighted"][name]!
        let what = "\(verb) \(boxes.count) area\(boxes.count == 1 ? "" : "s")\(when)."
        return try ffmpegEdit(filter: filter, args: [], previewTime: whole ? 0 : (from + to) / 2, what: what)
    }

    // MARK: Image tools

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
        return [text("\(what) The image is now \(try sizeLine()). Here's the result; check it."),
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
        let (vw, vh) = try viewSize()
        let f = 1 / viewScale
        switch name {
        case "blur", "redact", "highlight":
            let pad = num(a["padding"]) ?? (name == "highlight" ? 6 : 3)
            let ops = try regions(a).map { r -> EditOp in
                let v = r.insetBy(dx: -pad, dy: -pad)
                return EditOp(type: name, x: v.minX / Double(vw), y: v.minY / Double(vh), w: v.width / Double(vw), h: v.height / Double(vh))
            }
            let verb = ["blur": "Blurred", "redact": "Covered", "highlight": "Highlighted"][name]!
            return try commit(ImageOps.apply(ops, to: img), "\(verb) \(ops.count) area\(ops.count == 1 ? "" : "s").")

        case "arrow":
            guard let from = a["from"] as? [String: Any], let to = a["to"] as? [String: Any],
                  let fx = num(from["x"]), let fy = num(from["y"]), let tx = num(to["x"]), let ty = num(to["y"]) else {
                throw ToolError(message: "arrow needs from {x,y} and to {x,y}.")
            }
            return try commit(ImageOps.arrow(on: img, from: CGPoint(x: fx * f, y: fy * f), to: CGPoint(x: tx * f, y: ty * f),
                                             color: ImageOps.color(named: a["color"] as? String)), "Drew an arrow.")

        case "label":
            guard let t = a["text"] as? String, let x = num(a["x"]), let y = num(a["y"]) else {
                throw ToolError(message: "label needs text, x, y.")
            }
            return try commit(ImageOps.label(on: img, text: t, at: CGPoint(x: x * f, y: y * f),
                                             fontSize: (num(a["size"]) ?? 18) * f, color: ImageOps.color(named: a["color"] as? String)),
                              "Added a label.")

        case "crop":
            return try commit(ImageOps.crop(img, to: full(try rect(a["region"]))), "Cropped.")

        // Fallbacks, only listed when ffmpeg isn't available.

        case "rotate" where ffmpeg == nil:
            let deg = num(a["degrees"]) ?? 90
            return try commit(ImageOps.apply([EditOp(type: "rotate", value: deg)], to: img), "Rotated \(Int(deg))°.")

        case "scale" where ffmpeg == nil:
            let s = num(a["factor"]) ?? 1
            return try commit(ImageOps.scale(img, factor: min(max(s, 0.05), 4)), "Scaled by \(s).")

        default:
            throw ToolError(message: "Unknown tool \(name).")
        }
    }

    // MARK: Video tools

    private func videoInfo() throws -> (size: CGSize, duration: Double) {
        if let videoMeta { return videoMeta }
        guard let video else { throw ToolError(message: "No video loaded.") }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<(size: CGSize, duration: Double), Error> = .failure(ToolError(message: "Couldn't read the video."))
        Task.detached { do { result = .success(try await VideoOps.info(video)) } catch { result = .failure(error) }; sem.signal() }
        sem.wait()
        let info = try result.get()
        videoMeta = info
        return info
    }

    private func frame(at t: Double) -> CGImage? {
        guard let video else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?
        Task.detached { img = await VideoOps.frame(video, at: t); sem.signal() }
        sem.wait()
        return img
    }

    /// Makes `dest` the current video and shows the model a frame of it.
    private func commitVideo(_ dest: URL, _ what: String, previewTime: Double = 0) throws -> [[String: Any]] {
        let previous = video
        let previousMeta = videoMeta
        video = dest
        videoMeta = nil
        let info: (size: CGSize, duration: Double)
        do { info = try videoInfo() } catch {
            video = previous
            videoMeta = previousMeta
            throw ToolError(message: "The result isn't a readable video: \(error.localizedDescription)")
        }
        if let previous { videoHistory.append(previous) }
        textBoxes = [:]
        try saveVideo()
        let t = min(max(previewTime, 0), max(info.duration - 0.05, 0))
        var out = [text(String(format: "%@ The video is now %@, %.1fs. Frame at %.1fs:", what, try sizeLine(), info.duration, t))]
        if let f = frame(at: t) { out.append(jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))) }
        return out
    }

    private func applyVideo(_ ops: [EditOp], _ what: String) throws -> [[String: Any]] {
        guard let video else { throw ToolError(message: "No video loaded.") }
        editCount += 1
        let dest = dir.appendingPathComponent("edit-\(editCount).mp4")
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        Task.detached { do { try await VideoOps.apply(ops, to: video, dest: dest) } catch { failure = error }; sem.signal() }
        sem.wait()
        if let failure { throw failure }
        return try commitVideo(dest, what)
    }

    private func saveVideo() throws {
        let out = dir.appendingPathComponent("output.mp4")
        try? FileManager.default.removeItem(at: out)
        if !videoHistory.isEmpty, let video { try FileManager.default.copyItem(at: video, to: out) }
    }

    private func callVideo(_ name: String, _ a: [String: Any]) throws -> [[String: Any]] {
        let info = try videoInfo()
        let (vw, vh) = try viewSize()
        switch name {
        case "frame":
            let (f, at) = try still(a)
            return [text(at + "the frame:"), jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))]

        case "blur", "redact", "highlight":
            return try markVideo(name, a)

        case "trim":
            let start = num(a["start"]) ?? 0, end = num(a["end"]) ?? info.duration
            return try applyVideo([EditOp(type: "trim", start: start, end: end)], String(format: "Kept %.1fs to %.1fs.", start, end))
        case "crop":
            let r = try rect(a["region"])
            let w = Double(vw), h = Double(vh)
            return try applyVideo([EditOp(type: "crop", x: r.minX / w, y: r.minY / h, w: r.width / w, h: r.height / h)], "Cropped.")

        // Fallback, only listed when ffmpeg isn't available.
        case "scale" where ffmpeg == nil:
            let f = num(a["factor"]) ?? 1
            return try applyVideo([EditOp(type: "scale", value: f)], "Scaled by \(f).")

        default:
            throw ToolError(message: "Unknown tool \(name).")
        }
    }

    // MARK: Tool definitions
    //
    // Written for the model: say what each tool is for and when to reach for it, not how it works.

    private static let region: [String: Any] = [
        "type": "object", "required": ["x", "y", "w", "h"],
        "properties": ["x": ["type": "number"], "y": ["type": "number"], "w": ["type": "number"], "h": ["type": "number"]],
        "description": "A box in pixels of the image as you see it, from the top-left corner.",
    ]
    private static let point: [String: Any] = [
        "type": "object", "required": ["x", "y"], "properties": ["x": ["type": "number"], "y": ["type": "number"]],
    ]
    private static let colorProp: [String: Any] = [
        "type": "string", "enum": ["red", "yellow", "green", "blue", "orange", "purple", "white", "black"], "description": "Default red.",
    ]
    private static let timeProp: [String: Any] = ["type": "number", "description": "Seconds into the recording. Default 0."]

    private static func tool(_ name: String, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": props, "required": required]]
    }

    /// What to blur, redact or highlight; for videos also when.
    private static func markProps(video: Bool) -> [String: Any] {
        var p: [String: Any] = [
            "text_ids": ["type": "array", "items": ["type": "integer"], "description": "Ids from find_text. Use these for text."],
            "regions": ["type": "array", "items": region, "description": "Boxes, for anything that isn't text, or from find_faces."],
            "padding": ["type": "number", "description": "Extra space around each area, in pixels. Optional."],
        ]
        if video {
            p["from"] = ["type": "number", "description": "Start, in seconds. Leave out to start at the beginning."]
            p["to"] = ["type": "number", "description": "End, in seconds. Leave out to go to the end."]
        }
        return p
    }

    private static func markTools(video: Bool) -> [[String: Any]] {
        let when = video ? " Use from and to if it's only on screen for part of the recording." : ""
        return [
            tool("blur", "Blur things so they can't be read, like emails, names or keys." + when, markProps(video: video)),
            tool("redact", "Cover things with solid black boxes." + when, markProps(video: video)),
            tool("highlight", "Draw a red outline around things to point them out." + when, markProps(video: video)),
        ]
    }

    private static let doneTool = tool("done", "Call this once at the end, with one short sentence for the user about what you did, or why you couldn't.",
                                       ["message": ["type": "string"]], required: ["message"])
    private static let undoTool = tool("undo", "Undo the last edit.")

    private static func findTextTool(video: Bool) -> [String: Any] {
        var props: [String: Any] = [
            "query": ["type": "string", "description": "Words to look for."],
            "pattern": ["type": "string", "description": "A regex, for kinds of text like emails or phone numbers."],
        ]
        if video { props["time"] = timeProp }
        let what = video ? "Find text in the frame at a moment of the recording" : "Find text in the image"
        return tool("find_text", what + " and get its exact position. Use this before blurring, covering or highlighting text, "
                    + "and pass its ids on: they're exact, guessed boxes aren't. Leave out query and pattern to list all text.", props)
    }

    private static func ffmpegTool(video: Bool) -> [String: Any] {
        var props: [String: Any] = [
            "filter": ["type": "string", "description": "An ffmpeg filtergraph. The input is [0:v]" + (video ? ", audio [0:a]." : ".")],
            "args": ["type": "array", "items": ["type": "string"],
                     "description": "Extra output options, e.g. " + (video ? #"["-an"] to drop the sound."# : #"["-vf", "transpose=1"]."#)],
        ]
        if video { props["preview_time"] = ["type": "number", "description": "Which moment of the result to show you. Default 0."] }
        let examples = video
            ? "changing speed (setpts=PTS/2, with -an), resizing (scale=iw/2:-2) or adjusting colours"
            : "rotating (transpose=1 turns it right), flipping, resizing (scale=iw/2:-1) or adjusting colours"
        return tool("ffmpeg", "Run ffmpeg for anything the other tools don't do, such as \(examples). "
                    + "QuickSnap supplies the input and output files. Pixel positions here are the real size, "
                    + "which edit results tell you, not the size you see.", props)
    }

    static func tools(isVideo: Bool, hasFFmpeg: Bool) -> [[String: Any]] {
        if isVideo {
            var list: [[String: Any]] = [
                tool("frame", "Look at the recording at a moment.", ["time": timeProp], required: ["time"]),
                findTextTool(video: true),
                tool("find_faces", "Find faces in the frame at a moment and get their boxes.", ["time": timeProp]),
                tool("zoom", "Look closer at part of a frame, for small details.", ["region": region, "time": timeProp], required: ["region"]),
            ]
            if hasFFmpeg { list += markTools(video: true) }
            list += [
                tool("trim", "Keep only the part between start and end, in seconds.",
                     ["start": ["type": "number"], "end": ["type": "number"]], required: ["start", "end"]),
                tool("crop", "Keep only this part of the frame, for the whole recording.", ["region": region], required: ["region"]),
            ]
            if hasFFmpeg {
                list.append(ffmpegTool(video: true))
            } else {
                list.append(tool("scale", "Resize. 0.5 is half size.", ["factor": ["type": "number"]], required: ["factor"]))
            }
            return list + [undoTool, doneTool]
        }
        var list: [[String: Any]] = [
            findTextTool(video: false),
            tool("find_faces", "Find faces in the image and get their boxes."),
            tool("zoom", "Look closer at part of the image, for small details.", ["region": region], required: ["region"]),
        ] + markTools(video: false) + [
            tool("arrow", "Draw an arrow pointing at something. `to` is where the tip goes.", ["from": point, "to": point, "color": colorProp], required: ["from", "to"]),
            tool("label", "Add a short text label. x and y are its top-left corner.",
                 ["text": ["type": "string"], "x": ["type": "number"], "y": ["type": "number"],
                  "size": ["type": "number", "description": "Font size. Default 18."], "color": colorProp],
                 required: ["text", "x", "y"]),
            tool("crop", "Keep only this part of the image.", ["region": region], required: ["region"]),
        ]
        if hasFFmpeg {
            list.append(ffmpegTool(video: false))
        } else {
            list += [
                tool("rotate", "Rotate clockwise.", ["degrees": ["type": "number", "enum": [90, 180, 270]]], required: ["degrees"]),
                tool("scale", "Resize. 0.5 is half size.", ["factor": ["type": "number"]], required: ["factor"]),
            ]
        }
        return list + [undoTool, doneTool]
    }

    /// The system prompt: the job and how to work. The tools explain themselves.
    static func instructions(isVideo: Bool, hasFFmpeg: Bool) -> String {
        let thing = isVideo ? "screen recording" : "screenshot"
        var s = """
        You edit a \(thing) for the user. Make only the changes they ask for. Each edit shows you the result: check it, \
        and undo or fix anything that's off. When you're finished, call done with one short sentence for the user.
        """
        if isVideo && !hasFFmpeg {
            s += " Blurring, covering or highlighting things in a recording needs ffmpeg, which isn't installed. If that's asked for, say so in done."
        }
        return s
    }
}
