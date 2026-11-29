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
///
/// All changes go through one `edit` tool that takes the whole job as a list of steps, so a
/// typical edit is a single model turn. Steps name what to change ("the emails"), and QuickSnap
/// finds it when the step runs. Consecutive steps are merged into one ffmpeg pass (QuickSnap
/// builds the command for blur/redact/highlight/crop/trim), which for a recording means one
/// encode however many steps there are. QuickSnap's own code only covers what ffmpeg can't:
/// finding text and faces, showing frames, and drawing arrows and labels.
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
    /// Set while an `edit` call runs: the steps not yet handed to ffmpeg.
    private var plan: Plan?

    /// Steps collected for one ffmpeg pass, and what the file will look like once they've run.
    private struct Plan {
        /// Filters in order. `{in}` / `{out}` are the pads, `{p}` a prefix for a filter's own labels.
        var filters: [String] = []
        /// Full-resolution size after the crops so far.
        var size: CGSize
        /// The crops so far, as one box in pixels of the file on disk.
        var crop: CGRect?
        /// The part kept by the trims so far, in seconds of the file on disk.
        var start = 0.0
        var end: Double?
        var previewTime = 0.0
    }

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
                reply(id, ["tools": Self.tools(isVideo: isVideo)])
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

    /// Full-resolution size of the image or video on disk.
    private func savedSize() throws -> CGSize {
        if let image { return CGSize(width: image.width, height: image.height) }
        return try videoInfo().size
    }

    /// Full-resolution size as the next step meets it (crops earlier in the same call included).
    private func fullSize() throws -> CGSize { try plan?.size ?? savedSize() }

    /// Length in seconds as the next step meets it (trims earlier in the same call included).
    private func currentDuration() throws -> Double {
        let d = try videoInfo().duration
        guard let plan else { return d }
        return max((plan.end ?? d) - plan.start, 0)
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

    /// What a blur / redact / highlight step points at, in view coordinates: text found now
    /// (`match`, `pattern`), faces, `regions`, and `text_ids` from an earlier find_text.
    private func targets(_ a: [String: Any]) throws -> [CGRect] {
        var out = try (a["regions"] as? [Any] ?? []).map(rect)
        for id in a["text_ids"] as? [Any] ?? [] {
            guard let i = (id as? NSNumber)?.intValue, let r = textBoxes[i] else {
                throw ToolError(message: "There's no text id \(id). Ids come from find_text and only last until the next edit; use match or pattern instead.")
            }
            out.append(r)
        }
        let match = (a["match"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let pattern = a["pattern"] as? String
        let faces = a["faces"] as? Bool == true
        if match != nil || pattern != nil || faces {
            let (img, _) = try still(["time": num(a["time"]) ?? num(a["from"]) ?? 0])
            if match != nil || pattern != nil {
                let found = try recognize(img, query: match, pattern: pattern).map(\.box)
                guard !found.isEmpty else {
                    throw ToolError(message: "No text matching \(match.map { "“\($0)”" } ?? pattern!) was found\(isVideo ? " at that moment" : "").")
                }
                out += found
            }
            if faces {
                let found = try findFaces(img)
                guard !found.isEmpty else { throw ToolError(message: "No faces were found\(isVideo ? " at that moment" : "").") }
                out += found
            }
        }
        guard !out.isEmpty else { throw ToolError(message: "Say what to change: match, pattern, faces or regions.") }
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
            let faces = try findFaces(img).map(fmt)
            return [text(at + (faces.isEmpty ? "No faces found." : "Faces (pass these as regions):\n" + faces.joined(separator: "\n")))]

        case "zoom":
            let (img, at) = try still(a)
            let r = try rect(a["region"])
            let crop = ImageOps.crop(img, to: full(r))
            return [text(at + "Close-up of \(fmt(r)). Positions are still those of the whole \(isVideo ? "frame" : "image")."),
                    jpeg(ImageOps.resized(crop, longEdge: 1024))]

        case "frame" where isVideo:
            let (f, at) = try still(a)
            return [text(at + "the frame:"), jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))]

        case "edit":
            return try edit(a)

        case "undo":
            return try undo()

        case "done":
            return [text(try finish(a))]

        default:
            throw ToolError(message: "Unknown tool \(name).")
        }
    }

    /// The image, or for a video the frame at `time` (with a "At 2.0s: " prefix). During an
    /// `edit` call it's what the next step meets: crops and trims earlier in the call applied.
    private func still(_ a: [String: Any]) throws -> (CGImage, String) {
        var img: CGImage, at = ""
        if let image {
            img = image
        } else {
            let t = min(max(num(a["time"]) ?? 0, 0), try currentDuration())
            let real = min(t + (plan?.start ?? 0), try videoInfo().duration)
            guard let f = frame(at: real) else { throw ToolError(message: "Couldn't read a frame at \(t)s.") }
            img = f
            at = String(format: "At %.2fs: ", t)
        }
        if let crop = plan?.crop { img = ImageOps.crop(img, to: crop) }
        return (img, at)
    }

    private func findFaces(_ img: CGImage) throws -> [CGRect] {
        let s = Self.viewScale(CGSize(width: img.width, height: img.height))
        let vw = Double(img.width) * s, vh = Double(img.height) * s
        let req = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: img).perform([req])
        return (req.results ?? []).map { visionRect($0.boundingBox, vw, vh) }
    }

    private func visionRect(_ bb: CGRect, _ vw: Double, _ vh: Double) -> CGRect {
        CGRect(x: bb.minX * vw, y: (1 - bb.maxY) * vh, width: bb.width * vw, height: bb.height * vh)
    }

    /// On-device OCR. With `query` / `pattern`, returns tight boxes (view coordinates) around just the matches.
    private func recognize(_ img: CGImage, query: String?, pattern: String?) throws -> [(text: String, box: CGRect)] {
        let regex = try pattern.flatMap { p -> NSRegularExpression? in
            do { return try NSRegularExpression(pattern: p, options: [.caseInsensitive]) } catch {
                throw ToolError(message: "Invalid pattern: \(error.localizedDescription)")
            }
        }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: img).perform([req])
        let s = Self.viewScale(CGSize(width: img.width, height: img.height))
        let vw = Double(img.width) * s, vh = Double(img.height) * s
        let q = query?.trimmingCharacters(in: .whitespaces).lowercased()
        var found: [(text: String, box: CGRect)] = []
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
                found.append((String(str[r]), visionRect(box, vw, vh)))
            }
        }
        return found
    }

    /// The find_text tool: lists matches with ids that blur / redact / highlight steps accept.
    private func findText(in img: CGImage, query: String?, pattern: String?) throws -> String {
        textBoxes = [:]
        var lines: [String] = []
        for (i, m) in try recognize(img, query: query, pattern: pattern).enumerated() {
            textBoxes[i + 1] = m.box
            lines.append("[\(i + 1)] \"\(m.text)\" \(fmt(m.box))")
        }
        if lines.isEmpty { return "No matching text found." }
        let cap = 300
        let more = lines.count > cap ? "\n… \(lines.count - cap) more; use query or pattern to narrow it down." : ""
        let moves = isVideo ? " These positions are for this moment only: if the text moves, check other times too." : ""
        return "Found:\n" + lines.prefix(cap).joined(separator: "\n") + more + "\nPass the ids as text_ids to a blur, redact or highlight step." + moves
    }

    private func finish(_ a: [String: Any]) throws -> String {
        // Small models sometimes name the argument differently ("summary"…); take any text given.
        let message = (a["message"] as? String) ?? a.values.compactMap { $0 as? String }.first ?? "Done."
        let data = try JSONSerialization.data(withJSONObject: ["message": message])
        // QuickSnap stops the model as soon as this file appears, so it has to arrive whole.
        try data.write(to: dir.appendingPathComponent("result.json"), options: .atomic)
        return "Saved. You're finished."
    }

    private func undo() throws -> [[String: Any]] {
        textBoxes = [:]
        if isVideo {
            guard let prev = videoHistory.last else { throw ToolError(message: "Nothing to undo.") }
            try publishVideo(prev, edited: videoHistory.count > 1)
            videoHistory.removeLast()
            video = prev
            videoMeta = nil
            var out = [text("Undone. The video is now \(try sizeLine()), \(String(format: "%.1f", try videoInfo().duration))s. First frame:")]
            if let f = frame(at: 0) { out.append(jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))) }
            return out
        }
        guard let prev = imageHistory.last else { throw ToolError(message: "Nothing to undo.") }
        try publish(prev, edited: imageHistory.count > 1)
        imageHistory.removeLast()
        image = prev
        return [text("Undone. The image is now \(try sizeLine())."), jpeg(ImageOps.resized(prev, longEdge: Self.viewEdge))]
    }

    // MARK: ffmpeg

    /// Runs one ffmpeg pass on the current file and makes the result current (not yet published).
    private func ffmpegEdit(filter: String?, args: [String]) throws {
        guard let ffmpeg else {
            throw ToolError(message: "ffmpeg isn't available, so nothing can be edited. Tell the user QuickSnap couldn't find ffmpeg.")
        }
        editCount += 1
        let fm = FileManager.default
        // Each run gets its own folder holding only its input, so whatever ffmpeg is told to write
        // (extra outputs included) can't touch the session's history or outputs.
        let work = dir.appendingPathComponent("run-\(editCount)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let ext = isVideo ? "mp4" : "png"
        let input = work.appendingPathComponent("in.\(ext)")
        if let video {
            // A private copy, never a link: ffmpeg may be told to write over it. On APFS this is a cheap clone.
            try fm.copyItem(at: video, to: input)
        } else {
            guard let image, let data = ImageOps.encode(image, as: .png) else { throw ToolError(message: "Couldn't write the image.") }
            try data.write(to: input)
        }
        let argv = try FFmpeg.editArguments(input: input.lastPathComponent, output: "out.\(ext)", filter: filter, args: args,
                                            videoCodec: isVideo ? videoCodec : nil)
        let r = try FFmpeg.run(ffmpeg, argv, cwd: work, timeout: isVideo ? 120 : 30)
        let out = work.appendingPathComponent("out.\(ext)")
        if r.timedOut { throw ToolError(message: "That took too long and was stopped. Try something simpler.") }
        guard r.status == 0, (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0 else {
            let tail = FFmpeg.tail(r.stderr)
            throw ToolError(message: "ffmpeg failed:\n" + (tail.isEmpty ? "no output file" : tail))
        }
        if !isVideo {
            // Read from memory: images decode lazily, and the file is gone once this returns.
            guard let data = try? Data(contentsOf: out), let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw ToolError(message: "ffmpeg's output isn't a readable image.")
            }
            image = img
            return
        }
        let dest = dir.appendingPathComponent("edit-\(editCount).mp4")
        try fm.moveItem(at: out, to: dest)
        let previous = (video, videoMeta)
        video = dest
        videoMeta = nil
        do { _ = try videoInfo() } catch {
            (video, videoMeta) = previous
            throw ToolError(message: "The result isn't a readable video: \(error.localizedDescription)")
        }
    }

    // MARK: The edit tool

    /// Runs a list of steps as one edit: all of them, or (if one fails) none.
    private func edit(_ a: [String: Any]) throws -> [[String: Any]] {
        guard let steps = a["steps"] as? [Any], !steps.isEmpty else {
            throw ToolError(message: "Give the steps to run, e.g. steps: [{op: \"blur\", pattern: \"…\"}].")
        }
        let before = (image: image, video: video, meta: videoMeta)
        var notes: [String] = []
        do {
            plan = Plan(size: try savedSize())
            for (i, raw) in steps.enumerated() {
                let s = raw as? [String: Any] ?? [:]
                do { notes.append(try step(s)) } catch {
                    throw ToolError(message: "Step \(i + 1) (\(s["op"] as? String ?? "no op")) failed: \(describe(error))")
                }
            }
            try flush()
            if let video { try publishVideo(video, edited: true) } else if let image { try publish(image, edited: true) }
        } catch {
            plan = nil
            (image, video, videoMeta) = before
            throw ToolError(message: describe(error) + "\nNothing was changed. Fix the steps and send them all again.")
        }
        let previewTime = plan?.previewTime ?? 0
        plan = nil
        textBoxes = [:]
        if let old = before.video { videoHistory.append(old) } else if let old = before.image { imageHistory.append(old) }
        let summary = notes.joined(separator: " ")
        if let message = a["message"] as? String, !message.trimmingCharacters(in: .whitespaces).isEmpty {
            return [text(summary + " " + (try finish(["message": message])))]
        }
        if let image {
            return [text("\(summary) The image is now \(try sizeLine()). Here's the result; check it, then call done."),
                    jpeg(ImageOps.resized(image, longEdge: Self.viewEdge))]
        }
        let info = try videoInfo()
        let t = min(max(previewTime, 0), max(info.duration - 0.05, 0))
        var out = [text(String(format: "%@ The video is now %@, %.1fs. Check this frame at %.1fs, then call done.", summary, try sizeLine(), info.duration, t))]
        if let f = frame(at: t) { out.append(jpeg(ImageOps.resized(f, longEdge: Self.viewEdge))) }
        return out
    }

    private func describe(_ error: Error) -> String {
        (error as? ToolError)?.message ?? (error as? FFmpeg.Failure)?.message ?? error.localizedDescription
    }

    /// Runs the steps collected so far in one ffmpeg pass.
    private func flush() throws {
        guard let p = plan else { return }
        var args: [String] = []
        if p.start > 0 || p.end != nil {
            let end = try p.end ?? videoInfo().duration
            args = ["-ss", String(format: "%.3f", p.start), "-to", String(format: "%.3f", end)]
        }
        guard !p.filters.isEmpty || !args.isEmpty else { return }
        var parts: [String] = []
        for (i, f) in p.filters.enumerated() {
            parts.append(f.replacingOccurrences(of: "{in}", with: i == 0 ? "[0:v]" : "[s\(i)]")
                .replacingOccurrences(of: "{out}", with: i == p.filters.count - 1 ? "" : "[s\(i + 1)]")
                .replacingOccurrences(of: "{p}", with: "f\(i)"))
        }
        plan = nil // ffmpegEdit works on the file on disk
        defer { plan = Plan(size: (try? savedSize()) ?? p.size, previewTime: max(p.previewTime - p.start, 0)) }
        try ffmpegEdit(filter: parts.isEmpty ? nil : parts.joined(separator: ";"), args: args)
    }

    private func step(_ a: [String: Any]) throws -> String {
        let op = a["op"] as? String ?? ""
        switch op {
        case "blur", "redact", "highlight":
            return try mark(op, a)

        case "crop":
            let b = try box(try rect(a["region"]), pad: 0)
            let origin = plan?.crop?.origin ?? .zero
            plan?.filters.append("{in}crop=\(b.w):\(b.h):\(b.x):\(b.y){out}")
            plan?.crop = CGRect(x: origin.x + Double(b.x), y: origin.y + Double(b.y), width: Double(b.w), height: Double(b.h))
            plan?.size = CGSize(width: b.w, height: b.h)
            return "Cropped."

        case "trim" where isVideo:
            let d = try currentDuration(), offset = plan?.start ?? 0
            let start = max(num(a["start"]) ?? 0, 0), end = min(num(a["end"]) ?? d, d)
            guard end - start > 0.05 else { throw ToolError(message: "end has to be after start.") }
            plan?.start = offset + start
            plan?.end = offset + end
            return String(format: "Kept %.1fs to %.1fs.", start, end)

        case "arrow" where !isVideo:
            guard let from = a["from"] as? [String: Any], let to = a["to"] as? [String: Any],
                  let fx = num(from["x"]), let fy = num(from["y"]), let tx = num(to["x"]), let ty = num(to["y"]) else {
                throw ToolError(message: "arrow needs from {x,y} and to {x,y}.")
            }
            try flush()
            let f = 1 / viewScale
            image = ImageOps.arrow(on: try current(), from: CGPoint(x: fx * f, y: fy * f), to: CGPoint(x: tx * f, y: ty * f),
                                   color: ImageOps.color(named: a["color"] as? String))
            return "Drew an arrow."

        case "label" where !isVideo:
            guard let t = a["text"] as? String, let x = num(a["x"]), let y = num(a["y"]) else {
                throw ToolError(message: "label needs text, x, y.")
            }
            try flush()
            let f = 1 / viewScale
            image = ImageOps.label(on: try current(), text: t, at: CGPoint(x: x * f, y: y * f),
                                   fontSize: (num(a["size"]) ?? 18) * f, color: ImageOps.color(named: a["color"] as? String))
            return "Added a label."

        case "ffmpeg":
            let filter = (a["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let args = (a["args"] as? [Any] ?? []).map { ($0 as? NSNumber)?.stringValue ?? "\($0)" }
            guard filter?.isEmpty == false || !args.isEmpty else { throw ToolError(message: "Give a filter, args, or both.") }
            // The model's own command can't be merged with ours: run what's collected, then it.
            try flush()
            plan = nil
            defer { plan = Plan(size: (try? savedSize()) ?? .zero, previewTime: num(a["preview_time"]) ?? 0) }
            try ffmpegEdit(filter: filter, args: args)
            return "Ran ffmpeg."

        default:
            let ops = isVideo ? "blur, redact, highlight, crop, trim, ffmpeg" : "blur, redact, highlight, crop, arrow, label, ffmpeg"
            throw ToolError(message: "Unknown op. Use one of: \(ops).")
        }
    }

    /// A view-coordinate box (plus padding) as a full-resolution box with even numbers (needed for yuv420p).
    private func box(_ r: CGRect, pad: Double) throws -> (x: Int, y: Int, w: Int, h: Int) {
        let k = 1 / viewScale, size = try fullSize()
        // Clamp in floating point first, so huge numbers can't overflow Int.
        let f = CGRect(x: (r.minX - pad) * k, y: (r.minY - pad) * k, width: (r.width + 2 * pad) * k, height: (r.height + 2 * pad) * k)
            .intersection(CGRect(origin: .zero, size: size))
        guard !f.isNull, f.width > 0, f.height > 0 else { throw ToolError(message: "That area is outside the \(isVideo ? "frame" : "image").") }
        // Round outward (start down, end up, both to even) so nothing asked for is left uncovered.
        func span(_ lo: Double, _ hi: Double, _ limit: Int) -> (Int, Int) {
            var a = Int(floor(lo)) & ~1, b = min(limit, (Int(ceil(hi)) + 1) & ~1)
            if b - a < 2 { a = max(0, b - 2); b = min(limit, a + 2) } // one pixel at an odd edge: grow inward
            return (a, b)
        }
        let (x0, x1) = span(f.minX, f.maxX, Int(size.width)), (y0, y1) = span(f.minY, f.maxY, Int(size.height))
        return (x0, y0, x1 - x0, y1 - y0)
    }

    /// blur / redact / highlight: builds the ffmpeg filter so the model never has to.
    private func mark(_ name: String, _ a: [String: Any]) throws -> String {
        let k = 1 / viewScale
        let pad = num(a["padding"]) ?? (name == "highlight" ? 6 : 4)
        let boxes = try targets(a).map { try box($0, pad: pad) }

        let duration = isVideo ? try currentDuration() : 0
        let from = max(num(a["from"]) ?? 0, 0)
        let to = min(num(a["to"]) ?? duration, duration)
        let whole = !isVideo || (from <= 0.01 && to >= duration - 0.01)
        guard whole || to > from else { throw ToolError(message: "`to` has to be after `from`.") }
        // ffmpeg's clock is the file's own, so add what earlier trims in this call cut off the front.
        let offset = plan?.start ?? 0
        let enable = whole ? "" : String(format: ":enable='between(t,%.3f,%.3f)'", from + offset, to + offset)
        let when = whole ? "" : String(format: " from %.1fs to %.1fs", from, to)

        let filter: String
        switch name {
        case "blur":
            // Strong enough that text stays unreadable; weaker blurs leave it legible.
            let n = boxes.count
            var parts = ["{in}split=\(n + 1)[{p}v0]" + (1...n).map { "[{p}c\($0)]" }.joined()]
            for (i, b) in boxes.enumerated() {
                let sigma = max(40, min(b.w, b.h) / 2)
                parts.append("[{p}c\(i + 1)]crop=\(b.w):\(b.h):\(b.x):\(b.y),gblur=sigma=\(sigma):steps=3[{p}b\(i + 1)]")
            }
            for (i, b) in boxes.enumerated() {
                let out = i == n - 1 ? "{out}" : "[{p}v\(i + 1)]"
                parts.append("[{p}v\(i)][{p}b\(i + 1)]overlay=\(b.x):\(b.y)\(enable)\(out)")
            }
            filter = parts.joined(separator: ";")
        default:
            let style = name == "redact" ? "color=black:t=fill" : "color=red:t=\(max(3, Int((4 * k).rounded())))"
            filter = "{in}" + boxes.map { "drawbox=x=\($0.x):y=\($0.y):w=\($0.w):h=\($0.h):\(style)\(enable)" }.joined(separator: ",") + "{out}"
        }
        plan?.filters.append(filter)
        if !whole { plan?.previewTime = (from + to) / 2 + offset }
        let verb = ["blur": "Blurred", "redact": "Covered", "highlight": "Highlighted"][name]!
        return "\(verb) \(boxes.count) area\(boxes.count == 1 ? "" : "s")\(when)."
    }

    // MARK: Image tools

    private func current() throws -> CGImage {
        guard let image else { throw ToolError(message: "No image loaded.") }
        return image
    }

    /// Writes output.png (atomically), or removes it when there are no edits.
    private func publish(_ img: CGImage, edited: Bool) throws {
        let out = dir.appendingPathComponent("output.png")
        guard edited else { try removeIfPresent(out); return }
        guard let data = ImageOps.encode(img, as: .png) else { throw ToolError(message: "Couldn't save the image.") }
        try data.write(to: out, options: .atomic)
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

    private func removeIfPresent(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Makes output.mp4 a copy of `current` (or removes it when there are no edits), replacing it in one step.
    private func publishVideo(_ current: URL, edited: Bool) throws {
        let fm = FileManager.default
        let out = dir.appendingPathComponent("output.mp4")
        guard edited else { try removeIfPresent(out); return }
        let staged = dir.appendingPathComponent("output.staged.mp4")
        try? fm.removeItem(at: staged)
        try fm.copyItem(at: current, to: staged)
        if fm.fileExists(atPath: out.path) {
            _ = try fm.replaceItemAt(out, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: out)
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

    private static let doneTool = tool("done", "Finish, with one short sentence for the user about what you did, or why you couldn't. "
                                       + "Not needed after an edit call that had a message.",
                                       ["message": ["type": "string"]], required: ["message"])
    private static let undoTool = tool("undo", "Undo the last edit.")

    private static func findTextTool(video: Bool) -> [String: Any] {
        var props: [String: Any] = [
            "query": ["type": "string", "description": "Words to look for."],
            "pattern": ["type": "string", "description": "A regex, for kinds of text like emails or phone numbers."],
        ]
        if video { props["time"] = timeProp }
        let what = video ? "Find text in the frame at a moment of the recording" : "Find text in the image"
        return tool("find_text", what + " and see where it is. Only needed to check what's there before deciding; "
                    + "edit finds text itself. Leave out query and pattern to list all text.", props)
    }

    /// The one tool that changes anything: the whole job as a list of steps.
    private static func editTool(video: Bool) -> [String: Any] {
        let thing = video ? "recording" : "image"
        var ops = [
            "blur: make things unreadable, like emails, names or keys.",
            "redact: cover things with solid black boxes.",
            "highlight: draw a red outline around things to point them out.",
        ]
        var props: [String: Any] = [
            "match": ["type": "string", "description": "For blur, redact, highlight: words to find in the \(thing), as written there. Every place they appear is used."],
            "pattern": ["type": "string", "description": "For blur, redact, highlight: a regex for a kind of text, like emails or phone numbers."],
            "faces": ["type": "boolean", "description": "For blur, redact, highlight: true to use every face."],
            "regions": ["type": "array", "items": region, "description": "For blur, redact, highlight: boxes, for things that aren't text."],
            "text_ids": ["type": "array", "items": ["type": "integer"], "description": "For blur, redact, highlight: ids from an earlier find_text call."],
            "padding": ["type": "number", "description": "Extra space around each area, in pixels. Optional."],
            "region": region,
            "filter": ["type": "string", "description": "For ffmpeg: a filtergraph. The input is [0:v]" + (video ? ", audio [0:a]." : ".")],
            "args": ["type": "array", "items": ["type": "string"],
                     "description": "For ffmpeg: extra output options, e.g. " + (video ? #"["-an"] to drop the sound."# : #"["-vf", "transpose=1"]."#)],
        ]
        if video {
            ops += [
                "trim: keep only the part between `start` and `end`, in seconds.",
                "crop: keep only `region` of the frame, for the whole recording.",
            ]
            props["from"] = ["type": "number", "description": "For blur, redact, highlight: when it starts, in seconds. Leave out to start at the beginning."]
            props["to"] = ["type": "number", "description": "For blur, redact, highlight: when it ends, in seconds. Leave out to go to the end."]
            props["time"] = ["type": "number", "description": "The moment to look for match, pattern or faces. Default: `from`, else 0."]
            props["start"] = ["type": "number"]
            props["end"] = ["type": "number"]
            props["preview_time"] = ["type": "number", "description": "For ffmpeg: which moment of the result to show you."]
        } else {
            ops += [
                "arrow: draw an arrow `from` a point `to` a point; `to` is where the tip goes. Optional `color`.",
                "label: write a short `text` with its top-left corner at `x`, `y`. Optional `size` (default 18) and `color`.",
                "crop: keep only `region` of the image.",
            ]
            props["from"] = point
            props["to"] = point
            props["text"] = ["type": "string"]
            props["x"] = ["type": "number"]
            props["y"] = ["type": "number"]
            props["size"] = ["type": "number"]
            props["color"] = colorProp
        }
        let examples = video
            ? "changing speed (setpts=PTS/2, with -an), resizing (scale=iw/2:-2) or adjusting colours"
            : "rotating (transpose=1 turns it right), flipping, resizing (scale=iw/2:-1) or adjusting colours"
        ops.append("ffmpeg: anything else, such as \(examples), with `filter` and/or `args`. Pixel positions in it are the real size, "
                   + "not the size you see. GPL-only filters such as boxblur, delogo and eq may be missing: use gblur or avgblur, "
                   + "drawbox, and colorlevels, curves or hue instead.")
        props["op"] = ["type": "string", "enum": ops.map { String($0.prefix { $0 != ":" }) }, "description": ops.joined(separator: "\n")]

        let moving = video ? " Text is found at one moment (`time`); if it moves or only shows for a while, look first and use `from` and `to`." : ""
        let description = """
        Change the \(thing). Give every step the job needs, in order, in one call; each step works on the result of the one before. \
        For text, say what to find with `match` or `pattern` and QuickSnap locates it exactly; you don't need find_text first.\(moving) \
        Positions are in pixels of the \(thing) as you see it; put crop last so they stay that way. \
        Add `message` when this call completes the job: the edit is saved and you're finished. \
        Leave `message` out only when you need to see the result before deciding what's next. \
        If any step fails, nothing is changed and you're told why.
        """
        return tool("edit", description, [
            "steps": ["type": "array", "minItems": 1,
                      "items": ["type": "object", "properties": props, "required": ["op"]]],
            "message": ["type": "string", "description": "One short sentence for the user about what you did. Giving it finishes the job."],
        ], required: ["steps"])
    }

    static func tools(isVideo: Bool) -> [[String: Any]] {
        let look: [[String: Any]] = isVideo ? [
            tool("frame", "Look at the recording at a moment.", ["time": timeProp], required: ["time"]),
            findTextTool(video: true),
            tool("find_faces", "Find faces in the frame at a moment and get their boxes.", ["time": timeProp]),
            tool("zoom", "Look closer at part of a frame, for small details.", ["region": region, "time": timeProp], required: ["region"]),
        ] : [
            findTextTool(video: false),
            tool("find_faces", "Find faces in the image and get their boxes."),
            tool("zoom", "Look closer at part of the image, for small details.", ["region": region], required: ["region"]),
        ]
        return [editTool(video: isVideo)] + look + [undoTool, doneTool]
    }

    /// The system prompt: the job and how to work. The tools explain themselves.
    static func instructions(isVideo: Bool) -> String {
        let thing = isVideo ? "screen recording" : "screenshot"
        return """
        You edit a \(thing) for the user. Make only the changes they ask for. The user is waiting, so do the whole job \
        in a single edit call with a message whenever you can. Only look first (find_text, zoom\(isVideo ? ", frame" : "")) or \
        leave the message out when you can't get it right without seeing more; then check the result, fix or undo \
        anything that's off, and call done.
        """
    }
}
