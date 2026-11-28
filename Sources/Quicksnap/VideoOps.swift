import AVFoundation
import CoreGraphics

enum VideoOps {
    enum VideoError: LocalizedError {
        case noVideoTrack, exportFailed(String)
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "The recording has no video track."
            case .exportFailed(let m): return "Video export failed: \(m)"
            }
        }
    }

    static func info(_ url: URL) async throws -> (size: CGSize, duration: Double) {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.noVideoTrack }
        let size = try await track.load(.naturalSize)
        let duration = try await asset.load(.duration)
        return (size, duration.seconds)
    }

    static func frame(_ url: URL, at seconds: Double) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        return try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// Evenly spaced frames, with their timestamps, for showing a video to a model.
    static func sampleFrames(_ url: URL, duration: Double, count: Int = 4) async -> [(Double, CGImage)] {
        var frames: [(Double, CGImage)] = []
        for i in 0..<count {
            let t = count == 1 ? 0 : duration * Double(i) / Double(count - 1) * 0.98
            if let img = await frame(url, at: t) { frames.append((t, img)) }
        }
        return frames
    }

    /// Supports crop, trim and scale. Writes an .mp4 to `dest`.
    static func apply(_ ops: [EditOp], to url: URL, dest: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.noVideoTrack }
        let natural = try await track.load(.naturalSize)
        let duration = try await asset.load(.duration)

        var cropRect = CGRect(origin: .zero, size: natural)
        if let c = ops.last(where: { $0.type == "crop" }) {
            let r = CGRect(x: c.x * natural.width, y: c.y * natural.height,
                           width: c.w * natural.width, height: c.h * natural.height)
                .integral.intersection(cropRect)
            if r.width >= 16, r.height >= 16 { cropRect = r }
        }
        let factor = min(max(ops.last(where: { $0.type == "scale" })?.value ?? 1, 0.1), 2)
        let needsComposition = cropRect.size != natural || abs(factor - 1) > 0.001

        var range = CMTimeRange(start: .zero, duration: duration)
        if let t = ops.last(where: { $0.type == "trim" }) {
            let total = duration.seconds
            let start = min(max(t.start, 0), total)
            let end = t.end > start ? min(t.end, total) : total
            if end - start > 0.05 {
                range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    end: CMTime(seconds: end, preferredTimescale: 600))
            }
        }

        let preset = needsComposition ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VideoError.exportFailed("couldn't create export session")
        }
        export.timeRange = range
        if needsComposition {
            let even = { (v: CGFloat) in CGFloat(max(16, Int(v.rounded()) & ~1)) }
            let comp = AVMutableVideoComposition()
            comp.renderSize = CGSize(width: even(cropRect.width * factor), height: even(cropRect.height * factor))
            comp.frameDuration = CMTime(value: 1, timescale: 60)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            // Video composition space has a top-left origin.
            let transform = CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY)
                .concatenating(CGAffineTransform(scaleX: factor, y: factor))
            layer.setTransform(transform, at: .zero)
            instruction.layerInstructions = [layer]
            comp.instructions = [instruction]
            export.videoComposition = comp
        }
        try? FileManager.default.removeItem(at: dest)
        try await export.export(to: dest, as: .mp4)
    }
}
