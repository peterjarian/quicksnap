import AppKit
import AVFoundation
import Vision

/// `quicksnap --mcp <session-dir> [--ffmpeg <path|none>]`: a stdio MCP server the claude / codex
/// CLI starts for one AI edit. It edits `input.png` (or `input.mp4`) in that folder, writes the
/// latest result to `output.png` / `output.mp4`, and the closing message to `result.json`.
///
/// The model works in "view" coordinates: pixels of the image as it sees it (the long edge
/// scaled to at most `viewEdge`). QuickSnap's own tools map them to full resolution; the
/// `ffmpeg` tool works in full-resolution pixels, so boxes are reported in both.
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

    /// "640×360 as you see it, 1280×720 at full resolution (×2)": the line the model needs for ffmpeg.
    private func sizeLine() throws -> String {
        let s = try fullSize(), (w, h) = try viewSize()
        let k = 1 / Self.viewScale(s)
        return String(format: "%d×%d as you see it, %.0f×%.0f at full resolution (×%@)", w, h, s.width, s.height, Self.factor(k))
    }

    static func factor(_ k: Double) -> String {
        let s = String(format: "%.4f", k)
        return s.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }

    /// View rect -> full-resolution rect.
    private func full(_ r: CGRect, scale: Double? = nil) -> CGRect {
        let f = 1 / (scale ?? viewScale)
        return CGRect(x: r.minX * f, y: r.minY * f, width: r.width * f, height: r.height * f)
    }

    private func fmt(_ r: CGRect) -> String {
        String(format: "{x: %.0f, y: %.0f, w: %.0f, h: %.0f}", r.minX, r.minY, r.width, r.height)
    }

    /// A view box plus its full-resolution box, for ffmpeg.
    private func boxText(_ v: CGRect, scale: Double) -> String {
        "\(fmt(v)) full \(fmt(full(v, scale: scale).integral))"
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
            let faces = (req.results ?? []).map { boxText(visionRect($0.boundingBox, vw, vh), scale: s) }
            return [text(at + (faces.isEmpty ? "No faces found." : "Faces:\n" + faces.joined(separator: "\n")))]

        case "zoom":
            let (img, at) = try still(a)
            let r = try rect(a["region"])
            let crop = ImageOps.crop(img, to: full(r))
            return [text(at + "Region \(boxText(r, scale: viewScale)) at higher resolution. Coordinates stay those of the full frame."),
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
                lines.append("[\(id)] \"\(str[r])\" \(boxText(v, scale: s))")
            }
        }
        if lines.isEmpty { return "No matching text found." }
        let cap = 300
        let more = lines.count > cap ? "\n… \(lines.count - cap) more; pass query or pattern to narrow down." : ""
        var uses: [String] = []
        if !isVideo { uses.append("use their ids with blur/redact/highlight via text_ids") }
        if ffmpeg != nil { uses.append("use the full boxes with ffmpeg") }
        let use = uses.isEmpty ? "" : " (" + uses.joined(separator: ", or ") + ")"
        return "Text boxes as you see them, then at full resolution\(use):\n" + lines.prefix(cap).joined(separator: "\n") + more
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
        guard let ffmpeg else {
            throw ToolError(message: "ffmpeg isn't installed, so this tool can't run. Tell the user to install it (brew install ffmpeg).")
        }
        let filter = (a["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = (a["args"] as? [Any] ?? []).map { ($0 as? NSNumber)?.stringValue ?? "\($0)" }
        guard filter?.isEmpty == false || !args.isEmpty else {
            throw ToolError(message: "Give a `filter` and/or `args`.")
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
            throw ToolError(message: "ffmpeg took too long and was stopped. Try something simpler.")
        }
        guard r.status == 0, (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0 else {
            try? FileManager.default.removeItem(at: dest)
            let tail = FFmpeg.tail(r.stderr)
            throw ToolError(message: "ffmpeg failed (exit \(r.status)):\n" + (tail.isEmpty ? "no output file" : tail))
        }
        if !isVideo {
            guard let src = CGImageSourceCreateWithURL(dest as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw ToolError(message: "ffmpeg's output isn't a readable image.")
            }
            try? FileManager.default.removeItem(at: dest) // the image lives in memory now
            return try commit(img, "ffmpeg done.")
        }
        return try commitVideo(dest, "ffmpeg done.", previewTime: num(a["preview_time"]) ?? 0)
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
            let verb = ["blur": "Blurred", "redact": "Redacted", "highlight": "Highlighted"][name]!
            return try commit(ImageOps.apply(ops, to: img), "\(verb) \(ops.count) region\(ops.count == 1 ? "" : "s").")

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

        // Fallbacks, only listed when ffmpeg isn't available.
        case "crop" where ffmpeg == nil:
            return try commit(ImageOps.crop(img, to: full(try rect(a["region"]))), "Cropped.")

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
            return [text(at + "frame, \(try sizeLine()):"), jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))]

        // Fallbacks, only listed when ffmpeg isn't available.
        case "trim" where ffmpeg == nil:
            let start = num(a["start"]) ?? 0, end = num(a["end"]) ?? info.duration
            return try applyVideo([EditOp(type: "trim", start: start, end: end)], String(format: "Kept %.1fs–%.1fs.", start, end))
        case "crop" where ffmpeg == nil:
            let r = try rect(a["region"])
            let w = Double(vw), h = Double(vh)
            return try applyVideo([EditOp(type: "crop", x: r.minX / w, y: r.minY / h, w: r.width / w, h: r.height / h)], "Cropped.")
        case "scale" where ffmpeg == nil:
            let f = num(a["factor"]) ?? 1
            return try applyVideo([EditOp(type: "scale", value: f)], "Scaled by \(f).")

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
    private static let timeProp: [String: Any] = ["type": "number", "description": "Seconds into the video (default 0)."]

    private static func tool(_ name: String, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": props, "required": required]]
    }

    private static let regionsProps: [String: Any] = [
        "regions": ["type": "array", "items": region],
        "text_ids": ["type": "array", "items": ["type": "integer"], "description": "Box ids from the last find_text."],
        "padding": ["type": "number", "description": "Extra pixels around each region."],
    ]

    private static let doneTool = tool("done", "Call once when finished, with one short sentence for the user about what you did (or why you couldn't).",
                                       ["message": ["type": "string"]], required: ["message"])
    private static let undoTool = tool("undo", "Undo the last edit.")

    private static func findTextTool(video: Bool) -> [String: Any] {
        var props: [String: Any] = ["query": ["type": "string"], "pattern": ["type": "string"]]
        if video { props["time"] = timeProp }
        return tool("find_text", "On-device OCR with exact boxes" + (video ? " in the frame at `time`" : "")
                    + ", as you see them and at full resolution. Use `query` for literal text or `pattern` (regex) for kinds of text, e.g. emails. Without either, lists every line.",
                    props)
    }

    private static func ffmpegTool(video: Bool) -> [String: Any] {
        let kind = video ? "video" : "image"
        var props: [String: Any] = [
            "filter": ["type": "string", "description": "A filtergraph, passed as -filter_complex. The input is [0:v]" + (video ? " (audio [0:a])" : "") + "."],
            "args": ["type": "array", "items": ["type": "string"],
                     "description": "Extra output options, one per item, e.g. " + (video ? #"["-ss", "2", "-to", "8"] or ["-an"]"# : #"["-vf", "transpose=1"]"# ) + "."],
        ]
        if video { props["preview_time"] = ["type": "number", "description": "Which frame of the result to show you (seconds, default 0)."] }
        var d = """
        Run ffmpeg on the current \(kind). QuickSnap adds -i <current file>, the output file and encoding; you give `filter` \
        and/or `args` (no file paths, URLs or extra inputs). ffmpeg works in FULL-RESOLUTION pixels: use the `full` boxes from \
        find_text/find_faces, or multiply what you see by the scale factor. Examples, with X:Y:W:H a full-resolution box:
        blur: [0:v]crop=W:H:X:Y,gblur=sigma=40:steps=3[b];[0:v][b]overlay=X:Y (for text keep sigma ≥ 40 and pad the box \
        by ~10px; weaker blurs stay readable)
        black box: drawbox=x=X:y=Y:w=W:h=H:color=black:t=fill
        several regions: crop each from [0:v] (split it first) and chain overlays.
        """
        if video {
            d += """

            only during part of the video: overlay=X:Y:enable='between(t,2,5)' (drawbox takes enable= too).
            trim: args ["-ss","2","-to","8"]. Also crop=W:H:X:Y, scale=iw/2:-2, setpts=PTS/2 (speed up; add -an), fps=15. Keep sizes even.
            Returns a frame of the result; check it.
            """
        } else {
            d += """

            Also crop=W:H:X:Y, scale=iw/2:-1, transpose=1 (90° clockwise), hflip, eq=brightness=0.1.
            Returns the result; check it.
            """
        }
        return tool("ffmpeg", d, props)
    }

    static func tools(isVideo: Bool, hasFFmpeg: Bool) -> [[String: Any]] {
        if isVideo {
            var list: [[String: Any]] = [
                tool("frame", "See the frame at a time (seconds).", ["time": timeProp], required: ["time"]),
                findTextTool(video: true),
                tool("find_faces", "Exact boxes of faces in the frame at `time`, as you see them and at full resolution.", ["time": timeProp]),
                tool("zoom", "See a region of the frame at `time` at higher resolution.", ["region": region, "time": timeProp], required: ["region"]),
            ]
            if hasFFmpeg {
                list.append(ffmpegTool(video: true))
            } else {
                list += [
                    tool("trim", "Keep only the part from start to end (seconds).", ["start": ["type": "number"], "end": ["type": "number"]], required: ["start", "end"]),
                    tool("crop", "Keep only this region of the frame for the whole video.", ["region": region], required: ["region"]),
                    tool("scale", "Resize by a factor (0.5 = half).", ["factor": ["type": "number"]], required: ["factor"]),
                ]
            }
            return list + [undoTool, doneTool]
        }
        var list: [[String: Any]] = [
            findTextTool(video: false),
            tool("find_faces", "Exact boxes of faces in the image, as you see them and at full resolution."),
            tool("zoom", "See a region at higher resolution before acting on it.", ["region": region], required: ["region"]),
            tool("blur", "Blur regions so their content can't be read.", regionsProps),
            tool("redact", "Cover regions with solid black boxes.", regionsProps),
            tool("highlight", "Draw red rounded rectangles around regions.", regionsProps),
            tool("arrow", "Draw an arrow pointing at something; `to` is the tip.", ["from": point, "to": point, "color": colorProp], required: ["from", "to"]),
            tool("label", "Add a short text label; x, y is its top-left corner.",
                 ["text": ["type": "string"], "x": ["type": "number"], "y": ["type": "number"],
                  "size": ["type": "number", "description": "Font size in pixels, default 18."], "color": colorProp],
                 required: ["text", "x", "y"]),
        ]
        if hasFFmpeg {
            list.append(ffmpegTool(video: false))
        } else {
            list += [
                tool("crop", "Keep only this region.", ["region": region], required: ["region"]),
                tool("rotate", "Rotate clockwise.", ["degrees": ["type": "number", "enum": [90, 180, 270]]], required: ["degrees"]),
                tool("scale", "Resize by a factor (0.5 = half).", ["factor": ["type": "number"]], required: ["factor"]),
            ]
        }
        return list + [undoTool, doneTool]
    }

    /// Short system prompt; the tool descriptions carry the details.
    /// `size` is the full-resolution size of the image or video.
    static func instructions(isVideo: Bool, size: CGSize, hasFFmpeg: Bool) -> String {
        let k = viewScale(size)
        let view = String(format: "%.0f×%.0f", (size.width * k).rounded(), (size.height * k).rounded())
        let fullRes = String(format: "%.0f×%.0f", size.width, size.height)
        let scale = """
        Coordinates for find_text, zoom\(isVideo ? "" : " and the drawing tools") are pixels in what you see (\(view)), origin \
        top-left. The ffmpeg tool works at full resolution, \(fullRes): multiply by \(factor(1 / k)), or use the `full` boxes \
        that find_text and find_faces report.
        """
        if isVideo {
            let tools: String
            if hasFFmpeg {
                tools = """
                Edit with the ffmpeg tool (blur, cover, trim, crop, resize, speed, and more). \(scale) To blur or cover text, \
                call find_text with a time (and query or pattern) for exact boxes; if it moves or only shows for part of the \
                video, look at frames at several times and use enable='between(t,a,b)' per region.
                """
            } else {
                tools = """
                Frames you see are \(view); coordinates are pixels in them, origin top-left. Only trim, crop and scale are \
                available because ffmpeg isn't installed; for blur, redaction or annotations, say in done that they need \
                ffmpeg (brew install ffmpeg).
                """
            }
            return """
            You edit a screen recording for the user with the quicksnap tools. \(tools) Look at frames before cutting. Each edit \
            returns a frame: check it and undo or fix mistakes. Make only the edits asked for, then call done with one short sentence.
            """
        }
        let extra = hasFFmpeg
            ? " For anything else (crop, rotate, resize, colors, effects) use the ffmpeg tool. \(scale)"
            : " The image you see is \(view); all coordinates are pixels in it, origin top-left."
        return """
        You edit a screenshot for the user with the quicksnap tools.\(extra) To act on text, call find_text first (query for \
        literal text, pattern for kinds like emails or phone numbers) and pass its ids to blur/redact/highlight: those boxes \
        are exact, your estimates aren't. Use zoom when something is small. Each edit returns the result: check it and undo \
        or fix mistakes. Make only the edits asked for, then call done with one short sentence.
        """
    }
}
