import AppKit
import AVFoundation
import ScreenCaptureKit

/// Full-screen screenshots and screen recordings of the display under the mouse,
/// excluding Quicksnap's own windows.
@MainActor
final class CaptureService: NSObject {
    struct Target {
        let filter: SCContentFilter
        let pixelWidth: Int
        let pixelHeight: Int
        /// Visible frame (minus menu bar / Dock) of the captured screen, in AppKit coordinates.
        let visibleFrame: NSRect
    }

    enum CaptureError: LocalizedError {
        case noDisplay, notRecording
        var errorDescription: String? {
            switch self {
            case .noDisplay: return "Couldn't find the display to capture."
            case .notRecording: return "No recording in progress."
            }
        }
    }

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var recordingURL: URL?
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private let sampleQueue = DispatchQueue(label: "quicksnap.samples")

    func makeTarget() async throws -> Target {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { throw CaptureError.noDisplay }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let displayID = (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        let mine = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        return Target(
            filter: filter,
            pixelWidth: Int(CGFloat(display.width) * scale),
            pixelHeight: Int(CGFloat(display.height) * scale),
            visibleFrame: screen.visibleFrame
        )
    }

    func screenshot(_ target: Target) async throws -> CGImage {
        let config = SCStreamConfiguration()
        config.width = target.pixelWidth
        config.height = target.pixelHeight
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: config)
    }

    // MARK: Recording

    var isRecording: Bool { stream != nil }

    func startRecording(_ target: Target, to url: URL, showCursor: Bool) async throws {
        let config = SCStreamConfiguration()
        // Cap at 4K-ish on the long edge to keep files small and encoding smooth.
        let maxEdge = 3840.0
        let longEdge = Double(max(target.pixelWidth, target.pixelHeight))
        let scale = min(1, maxEdge / longEdge)
        config.width = Int(Double(target.pixelWidth) * scale) & ~1
        config.height = Int(Double(target.pixelHeight) * scale) & ~1
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = showCursor
        config.queueDepth = 6
        config.capturesAudio = false

        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = url
        recordingConfig.outputFileType = .mp4
        recordingConfig.videoCodecType = .h264

        let stream = SCStream(filter: target.filter, configuration: config, delegate: self)
        let output = SCRecordingOutput(configuration: recordingConfig, delegate: self)
        // A screen output keeps frames flowing; the recording output writes the file.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        self.stream = stream
        self.recordingOutput = output
        self.recordingURL = url
    }

    func stopRecording() async throws -> URL {
        guard let stream, let url = recordingURL else { throw CaptureError.notRecording }
        defer {
            self.stream = nil
            self.recordingOutput = nil
            self.recordingURL = nil
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            finishContinuation = c
            Task {
                do { try await stream.stopCapture() } catch { self.finish(with: error) }
                // Fallback in case the finish callback never arrives.
                try? await Task.sleep(for: .seconds(4))
                self.finish(with: nil)
            }
        }
        return url
    }

    private func finish(with error: Error?) {
        guard let c = finishContinuation else { return }
        finishContinuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }
}

extension CaptureService: SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.finish(with: error) }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finish(with: nil) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.finish(with: error) }
    }
}
