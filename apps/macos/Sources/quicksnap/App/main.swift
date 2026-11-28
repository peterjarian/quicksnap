import AppKit

// MCP server the claude / codex CLI starts for an AI edit (see MCPServer).
let args = CommandLine.arguments
//   quicksnap --mcp <session-dir> [--ffmpeg <path|none>]   (without --ffmpeg it's looked up)
if args.count >= 3, args[1] == "--mcp" {
    var ffmpeg = FFmpeg.locate()
    if let i = args.firstIndex(of: "--ffmpeg"), i + 1 < args.count {
        ffmpeg = args[i + 1] == "none" ? nil : args[i + 1]
    }
    MCPServer(dir: URL(fileURLWithPath: args[2], isDirectory: true), ffmpeg: ffmpeg).run()
}

// Headless AI edit, for testing without the UI:
//   quicksnap --edit <in.png|in.mp4> "<instruction>" <out> [claude|codex] [model]
if args.count >= 5, args[1] == "--edit" {
    let input = URL(fileURLWithPath: args[2]), instruction = args[3], output = URL(fileURLWithPath: args[4])
    let provider = args.count >= 6 ? AIProvider(rawValue: args[5]) ?? .claude : Settings.shared.provider
    let model = args.count >= 7 ? args[6] : (provider == .claude ? Settings.shared.claudeModel : Settings.shared.codexModel)
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let start = Date()
        do {
            let r = try await AIEditor.edit(instruction: instruction, input: input, provider: provider, model: model,
                                            pathOverride: Settings.shared.pathOverride(for: provider))
            if let out = r.output {
                try? FileManager.default.removeItem(at: output)
                try FileManager.default.copyItem(at: out, to: output)
            }
            print("message:", r.message)
            print("output:", r.output == nil ? "unchanged" : output.path)
            r.cleanUp()
        } catch {
            print("error:", error.localizedDescription)
        }
        print(String(format: "took %.1fs via %@ · %@", Date().timeIntervalSince(start), provider.name, model))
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
