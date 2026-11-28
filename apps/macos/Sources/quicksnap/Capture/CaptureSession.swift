import AppKit
import UniformTypeIdentifiers

/// One capture shown in the popup: the current image or video, its undo history,
/// and the clipboard / file it is mirrored to.
@MainActor
final class CaptureSession: ObservableObject {
    enum Phase: Equatable {
        /// The shortcut is still held and may turn into a recording.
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
    /// The error behind `errorMessage`, so the popup can offer the right fix.
    @Published private(set) var lastError: Error?
    @Published private(set) var copied = false
    /// Set after an AI edit finishes (success or not), so the popup lingers a little longer.
    @Published private(set) var editCount = 0

    private var history: [Content] = []
    private(set) var fileURL: URL
    private(set) var previewCG: CGImage?
    private var videoDuration: Double = 0
    private var lastInstruction = ""
    var lastInstructionText: String { lastInstruction }
    /// Demo sessions (for screenshots) never write files or touch the clipboard.
    private var persists = true
    private let settings = Settings.shared

    /// Bumped whenever the content is replaced, so views (like the video player) reload.
    @Published private(set) var contentVersion = 0

    var videoURL: URL? { if case .video(let u) = content { return u } else { return nil } }
    var isVideo: Bool { if case .video = content { return true } else { return false } }
    var canUndo: Bool { !history.isEmpty && !busy }

    init(image: CGImage, persist: Bool = true) {
        phase = .ready
        persists = persist
        fileURL = Self.newFileURL(kind: "Screenshot", ext: "png")
        // Show the preview right away; encoding and saving follow.
        preview = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        previewCG = image
        content = .image(image)
        Task { await self.set(.image(image), recordHistory: false) }
    }

    init(holdingSince since: Date) {
        phase = .holding(since: since)
        fileURL = Self.newFileURL(kind: "Recording", ext: "mp4")
    }

    /// For `--demo`: shows an existing video without copying it anywhere.
    init(demoVideo url: URL) {
        phase = .ready
        persists = false
        fileURL = url
        Task { await self.set(.video(url), recordHistory: false) }
    }

    init(recordingTo url: URL) {
        phase = .recording(since: Date())
        fileURL = url
    }

    /// Turns a holding session into a recording one.
    func beginRecording(to url: URL) {
        fileURL = url
        phase = .recording(since: Date())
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
        lastError = error
        phase = .failed
    }

    func dismissError() {
        errorMessage = nil
        lastError = nil
    }

    /// For `--demo` screenshots.
    func setDemoState(prompt: String = "", busy: Bool = false, message: String? = nil, error: Error? = nil, edited: Bool = false) {
        self.prompt = prompt
        self.busy = busy
        self.message = message
        self.errorMessage = error?.localizedDescription
        self.lastError = error
        if edited { history.append(content!) }
    }

    /// Replaces the content, writes it to disk and copies it to the clipboard.
    private func set(_ new: Content, recordHistory: Bool) async {
        if recordHistory, let content { history.append(content) }
        content = new
        contentVersion += 1
        copied = false
        switch new {
        case .image(let img):
            previewCG = img
            preview = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
            info = "\(img.width)×\(img.height)"
            guard persists else { copied = true; return }
            let url = fileURL
            let data = await Task.detached(priority: .userInitiated) { ImageOps.encode(img, as: .png) }.value
            guard let data, content.map(isSame(img)) == true else { return }
            try? data.write(to: url)
            copyImage(data)
        case .video(let src):
            if src != fileURL {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.copyItem(at: src, to: fileURL)
                content = .video(fileURL) // `src` may be a temporary file
            }
            if let i = try? await VideoOps.info(fileURL) {
                videoDuration = i.duration
                info = "\(Int(i.size.width))×\(Int(i.size.height)) · \(String(format: "%.1f", i.duration))s"
            }
            previewCG = await VideoOps.frame(fileURL, at: 0)
            preview = previewCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            if persists { copyFile() } else { copied = true }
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
                .appendingPathComponent("quicksnap/\(UUID().uuidString).mp4")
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
        lastInstruction = instruction
        let s = settings
        let (provider, model, path) = (s.provider, s.model, s.path)
        run(label: "Editing…") {
            let input = try await self.currentFile()
            let result = try await AIEditor.edit(instruction: instruction, input: input,
                                                 provider: provider, model: model, pathOverride: path)
            if let output = result.output { try await self.adopt(output) }
            result.cleanUp()
            if !self.isVideo { try? FileManager.default.removeItem(at: input) }
            self.prompt = ""
            return result.message
        }
    }

    func retry() {
        guard !lastInstruction.isEmpty else { return }
        prompt = lastInstruction
        submitPrompt()
    }

    private func run(label: String, _ work: @escaping () async throws -> String) {
        busy = true
        dismissError()
        message = label
        Task {
            do { message = try await work() } catch {
                message = nil
                errorMessage = error.localizedDescription
                lastError = error
            }
            busy = false
            editCount += 1
        }
    }

    /// The current content as a file the AI edit can read.
    private func currentFile() async throws -> URL {
        switch content {
        case .image(let img):
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap/\(UUID().uuidString).png")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let data = await Task.detached(priority: .userInitiated, operation: { ImageOps.encode(img, as: .png) }).value else {
                throw AIEditor.AIError.failed("Couldn't encode the image.")
            }
            try data.write(to: url)
            return url
        case .video(let url):
            return url
        case nil:
            throw AIEditor.AIError.failed("Nothing to edit yet.")
        }
    }

    /// Takes the AI's edited file as the new content (the old one stays in undo history).
    private func adopt(_ output: URL) async throws {
        switch content {
        case .image:
            // Decode now: the edit's temporary folder is deleted right after this, and ImageIO
            // otherwise reads the file lazily when the preview first draws.
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let src = CGImageSourceCreateWithURL(output as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, options) else { throw AIEditor.AIError.failed("Couldn't read the edited image.") }
            await set(.image(img), recordHistory: true)
        case .video(let url):
            let backup = FileManager.default.temporaryDirectory.appendingPathComponent("quicksnap/\(UUID().uuidString).mp4")
            try FileManager.default.copyItem(at: url, to: backup)
            history.append(.video(backup))
            await set(.video(output), recordHistory: false)
        case nil: break
        }
    }

}
