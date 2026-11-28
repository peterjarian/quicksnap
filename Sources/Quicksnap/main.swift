import AppKit

// Headless mode for testing the AI edit pipeline without the UI:
//   Quicksnap --edit <in.png|in.mp4> "<instruction>" <out> [claude|codex]
let args = CommandLine.arguments
if args.count >= 5, args[1] == "--edit" {
    let input = URL(fileURLWithPath: args[2]), instruction = args[3], output = URL(fileURLWithPath: args[4])
    let settings = Settings.shared
    if args.count >= 6, let p = AIProvider(rawValue: args[5]) { settings.provider = p }
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            let start = Date()
            if input.pathExtension.lowercased() == "mp4" || input.pathExtension.lowercased() == "mov" {
                let info = try await VideoOps.info(input)
                let frames = await VideoOps.sampleFrames(input, duration: info.duration)
                let media = AIEditor.Media(
                    jpegs: frames.compactMap { ImageOps.jpegForModel($0.1) },
                    description: "Screen recording, \(Int(info.size.width))x\(Int(info.size.height)), \(String(format: "%.1f", info.duration))s. Frames at \(frames.map { String(format: "%.1fs", $0.0) }.joined(separator: ", ")).",
                    isVideo: true)
                let plan = try await AIEditor.plan(instruction: instruction, media: media, settings: settings)
                print("plan:", plan)
                try await VideoOps.apply(plan.ops, to: input, dest: output)
            } else {
                guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw AIEditor.AIError.failed("can't read image") }
                let media = AIEditor.Media(jpegs: [ImageOps.jpegForModel(image)!],
                                           description: "Screenshot, \(image.width)x\(image.height) px.", isVideo: false)
                let plan = try await AIEditor.plan(instruction: instruction, media: media, settings: settings)
                print("plan:", plan)
                let out = ImageOps.apply(plan.ops, to: image)
                try ImageOps.encode(out, as: .png)!.write(to: output)
                print("output: \(out.width)x\(out.height)")
            }
            print(String(format: "took %.1fs via %@", Date().timeIntervalSince(start), settings.providerLabel))
        } catch {
            print("error:", error.localizedDescription)
        }
        semaphore.signal()
    }
    semaphore.wait()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
