# QuickSnap

A tiny macOS menu-bar app for screenshots and screen recordings, with AI edits.

- **Tap both ⌘ keys** to take a screenshot. It's saved and copied to your clipboard.
- **Hold them for a second** to start recording. Recording continues hands-free; tap ⌘⌘ again to stop.
- **Edit with a sentence**, like "blur the email addresses" or "trim the first 2 seconds".

AI edits run through an agent you're already signed into, so there's no API key: the `claude` (Claude Code) or `codex` CLI, or any agent from the [ACP registry](https://agentclientprotocol.com/get-started/registry) (Gemini CLI, GitHub Copilot, Cursor, goose, OpenCode…), spoken to over the Agent Client Protocol. A one-time setup window lets you search the registry, then installs the agent, connects and signs in. QuickSnap gives the model its own MCP tools: on-device text and face detection (Apple Vision) for exact boxes, plus blur, redact, highlight, crop, rotate, scale, arrows and labels, and trim/crop for videos. The model decides where; QuickSnap does the pixel work locally at full resolution.

## Requirements

- macOS 15 or later
- Swift 6 toolchain (Xcode or Command Line Tools)
- For the website: Node 20+ and pnpm
- Optional, for AI edits: [Claude Code](https://docs.claude.com/en/docs/claude-code/setup), [Codex](https://github.com/openai/codex), or an ACP registry agent (QuickSnap downloads binary agents itself; npx/uvx agents need Node.js or uv)

## Build

```sh
apps/macos/scripts/build.sh            # builds apps/macos/build.noindex/QuickSnap.app
apps/macos/scripts/build.sh --install  # copies it to /Applications
apps/macos/scripts/build.sh --install --run   # same as `pnpm mac:install`
```

On first launch QuickSnap asks for **Input Monitoring** (to notice the shortcut) and **Screen Recording**.

## Headless tools

```sh
quicksnap --edit in.png "blur the emails" out.png [claude|codex|acp:<registry-id>] [model]
quicksnap --acp-setup <registry-id>   # install an ACP agent and check it connects
quicksnap --mcp <session-dir>   # the MCP server the agents start for an edit
apps/macos/scripts/update-acp-registry.sh   # refresh the bundled registry snapshot and icons
```

## Website

```sh
pnpm install
pnpm dev     # marketing site on localhost:4321
pnpm build   # static output in apps/marketing/dist
```

## Project layout

```
apps/
  macos/        the app (Swift package): Sources/, Resources/, scripts/build.sh
    Sources/quicksnap/
      App/      entry point, app delegate, settings model, permissions, UI demo mode
      Capture/  hotkey monitor, ScreenCaptureKit capture, capture session state
      Editing/  image and video edit operations
      AI/       claude/codex CLIs, ACP registry + client, and the MCP server they talk to
      UI/       popup, crop editor, settings, AI provider setup, shared components
  marketing/    the website (Astro, static)
```

## License

[MIT](LICENSE)
