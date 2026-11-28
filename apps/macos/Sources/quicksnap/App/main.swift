import AppKit

// MCP server the claude / codex CLI starts for an AI edit (see MCPServer).
let args = CommandLine.arguments
if args.count >= 3, args[1] == "--mcp" {
    MCPServer(dir: URL(fileURLWithPath: args[2], isDirectory: true)).run()
}

// Headless AI edit, for testing without the UI:
//   quicksnap --edit <in.png|in.mp4> "<instruction>" <out> [claude|codex|acp:<registry-id>] [model]
if args.count >= 5, args[1] == "--edit" {
    let input = URL(fileURLWithPath: args[2]), instruction = args[3], output = URL(fileURLWithPath: args[4])
    let provider = args.count >= 6 ? AIProvider(rawValue: args[5]) ?? .claude : Settings.shared.provider
    let model = args.count >= 7 ? args[6] : Settings.shared.model(for: provider)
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

// Headless ACP agent setup, for testing: quicksnap --acp-setup <registry-id>
if args.count >= 3, args[1] == "--acp-setup" {
    guard let agent = ACPRegistry.lookup(args[2]) else { print("unknown agent \(args[2])"); exit(1) }
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        if !ACPInstaller.isInstalled(agent) {
            print("installing \(agent.name) \(agent.version)…")
            do { try await ACPInstaller.install(agent) { _ in } } catch { print("install failed:", error.localizedDescription) }
        }
        switch await ACPSession.probe(agent) {
        case .ready(let models, let current, let version):
            print("ready \(version ?? "?"); models: \(models.map(\.id).joined(separator: ", ")); current: \(current ?? "-")")
        case .needsAuth(let methods): print("needs auth:", methods.map { "\($0.id) (\($0.type))" }.joined(separator: ", "))
        case .failed(let m): print("failed:", m)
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
