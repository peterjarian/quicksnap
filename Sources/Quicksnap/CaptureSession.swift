import AppKit
import UniformTypeIdentifiers

/// One capture shown in the popup: the current image or video, its undo history,
/// and the clipboard / file it is mirrored to.
@MainActor
final class CaptureSession: ObservableObject {
    enum Phase: Equatable {
        /// Screenshot taken; the shortcut is still held and may turn into a recording.
        case holding(since: Date)
        case recording(since: Date)
        case finishingRecording
        case ready
        case failed
    }

    enum Content {
        case image(CGImage)
        case video(URL)
    }

    @Published var phase: Phase
    @Published private(set) var content: Content?
    @Published private(set) var preview: NSImage?
    @Published private(set) var info = ""
    @Published var prompt = ""
    @Published private(set) var busy = false
    @Published var message: String?
    @Published var errorMessage: String?
    @Published private(set) var copied = false

    private var history: [Content] = []
    private(set) var fileURL: URL
    private(set) var previewCG: CGImage?
    private var videoDuration: Double = 0
    private let settings = Settings.shared

    var isVideo: Bool { if case .video = content { return true } else { return false } }
    var canUndo: Bool { !history.isEmpty && !busy }

    init(image: CGImage, holding: Date?) {
        phase = holding.map { .holding(since: $0) } ?? .ready
        fileURL = Self.newFileURL(kind: "Screenshot", ext: "png")
        Task { await self.set(.image(image), recordHistory: false) }
    }

    init(recordingTo url: URL) {
        phase = .recording(since: Date())
        fileURL = url
    }

    static func newFileURL(kind: String, ext: String) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return Settings.shared.capturesFolder.appendingPathComponent("\(kind) \(f.string(from: Date())).\(ext)")
    }

    // MARK: Content changes

    func finishRecording(_ url: URL) async {
        fileURL = url
        await set(.video(url), recordHistory: false)
        phase = .ready
    }

    func fail(_ error: Error) {
        errorMessage = error.localizedDescription
        phase = .failed
    }

    /// Replaces the content, writes it to disk and copies it to the clipboard.
    private func set(_ new: Content, recordHistory: Bool) async {
        if recordHistory, let content { history.append(content) }
        content = new
        copied = false
        switch new {
        case .image(let img):
            previewCG = img
            preview = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
            info = "\(img.width)×\(img.height)"
            let url = fileURL
            let data = await Task.detached(priority: .userInitiated) { ImageOps.encode(img, as: .png) }.value
            guard let data, content.map(isSame(img)) == true else { return }
            try? data.write(to: url)
            copyImage(data)
        case .video(let src):
            if src != fileURL {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.copyItem(at: src, to: fileURL)
            }
            if let i = try? await VideoOps.info(fileURL) {
                videoDuration = i.duration
                info = "\(Int(i.size.width))×\(Int(i.size.height)) · \(String(format: "%.1f", i.duration))s"
            }
            previewCG = await VideoOps.frame(fileURL, at: 0)
            preview = previewCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            copyFile()
        }
    }

    private func isSame(_ img: CGImage) -> (Content) -> Bool {
        { if case .image(let c) = $0 { return c === img } else { return false } }
    }

    func copyToClipboard() {
        switch content {
        case .image(let img):
            if let data = ImageOps.encode(img, as: .png) { copyImage(data) }
        case .video: copyFile()
        case nil: break
        }
    }

    private func copyImage(_ png: Data) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(png, forType: .png)
        copied = true
    }

    private func copyFile() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([fileURL as NSURL])
        copied = true
    }

    func undo() {
        guard let previous = history.popLast() else { return }
        message = "Undone."
        Task { await set(previous, recordHistory: false) }
    }

    // MARK: Editing

    func apply(_ ops: [EditOp]) async throws {
        switch content {
        case .image(let img):
            let out = await Task.detached(priority: .userInitiated) { ImageOps.apply(ops, to: img) }.value
            await set(.image(out), recordHistory: true)
        case .video(let url):
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("Quicksnap/\(UUID().uuidString).mp4")
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Keep the pre-edit version around for undo.
            let backup = dest.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).mp4")
            try FileManager.default.copyItem(at: url, to: backup)
            try await VideoOps.apply(ops, to: backup, dest: dest)
            history.append(.video(backup))
            await set(.video(dest), recordHistory: false)
        case nil: break
        }
    }

    func crop(to rect: CGRect) {
        run(label: "Cropping…") { try await self.apply([.crop(rect)]); return "Cropped." }
    }

    func submitPrompt() {
        let instruction = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !busy, content != nil else { return }
        let provider = settings.providerLabel
        run(label: "Asking \(provider)…") {
            let media = try await self.mediaForModel()
            let plan = try await AIEditor.plan(instruction: instruction, media: media, settings: self.settings)
            if !plan.ops.isEmpty { try await self.apply(plan.ops) }
            self.prompt = ""
            return plan.message.isEmpty ? "Done." : plan.message
        }
    }

    private func run(label: String, _ work: @escaping () async throws -> String) {
        busy = true
        errorMessage = nil
        message = label
        Task {
            do { message = try await work() } catch {
                message = nil
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }

    private func mediaForModel() async throws -> AIEditor.Media {
        switch content {
        case .image(let img):
            guard let jpeg = ImageOps.jpegForModel(img) else { throw AIEditor.AIError.failed("Couldn't encode the image.") }
            return .init(jpegs: [jpeg], description: "Screenshot, \(img.width)x\(img.height) px.", isVideo: false)
        case .video(let url):
            let frames = await VideoOps.sampleFrames(url, duration: videoDuration)
            let jpegs = frames.compactMap { ImageOps.jpegForModel($0.1) }
            let times = frames.map { String(format: "%.1fs", $0.0) }.joined(separator: ", ")
            return .init(jpegs: jpegs,
                         description: "Screen recording, \(info). \(frames.count) frames attached, in order, at \(times).",
                         isVideo: true)
        case nil:
            throw AIEditor.AIError.failed("Nothing to edit yet.")
        }
    }
}
