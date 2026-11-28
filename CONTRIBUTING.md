# Contributing

## Requirements

- macOS 15 or later
- Swift 6 toolchain (Xcode or Command Line Tools)
- For AI edits: ffmpeg (`brew install ffmpeg`) and one agent, such as [Claude Code](https://docs.claude.com/en/docs/claude-code/setup), [Codex](https://github.com/openai/codex), or an [ACP registry](https://agentclientprotocol.com/get-started/registry) agent (QuickSnap downloads binary agents itself; npx/uvx agents need Node.js or uv)
- For the website: Node 20+ and pnpm

## Build

```sh
apps/macos/scripts/build.sh                  # builds apps/macos/build.noindex/QuickSnap.app
apps/macos/scripts/build.sh --install        # copies it to /Applications
apps/macos/scripts/build.sh --install --run  # same as `pnpm mac:install`
```

On first launch QuickSnap asks for **Input Monitoring** (to notice the shortcut) and **Screen Recording**.

QuickSnap uses the ffmpeg in the app bundle if there is one, otherwise the one on your `PATH`. To bundle it, point the build at a binary, or put one at `apps/macos/vendor/ffmpeg/ffmpeg` (git ignores it). Prefer a static build; a Homebrew one links Homebrew's libraries. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for its license.

```sh
FFMPEG_PATH=/path/to/ffmpeg apps/macos/scripts/build.sh
```

## How AI edits work

QuickSnap talks to the `claude` or `codex` CLI directly, or to any ACP registry agent over the [Agent Client Protocol](https://agentclientprotocol.com), and gives the model its own MCP tools. Blur, redact, highlight, crop and trim are ffmpeg commands QuickSnap builds (in recordings optionally for part of the time), and a raw `ffmpeg` tool covers everything else (rotate, resize, speed up, colours). QuickSnap's own code only does what ffmpeg can't: on-device text and face detection (Apple Vision) for exact boxes, showing frames, and drawing arrows and labels on screenshots.

The model gets no shell. The `ffmpeg` tool runs ffmpeg directly on the current file and only accepts a filtergraph and output options, never paths or URLs. Without ffmpeg, an AI edit stops with a message saying so.

## Headless tools

```sh
quicksnap --edit in.png "blur the emails" out.png [claude|codex|acp:<registry-id>] [model]
quicksnap --acp-setup <registry-id>                    # install an ACP agent and check it connects
quicksnap --mcp <session-dir> [--ffmpeg <path|none>]   # the MCP server the agents start for an edit
apps/macos/scripts/update-acp-registry.sh              # refresh the bundled registry snapshot and icons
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
      App/      entry point, app delegate, settings model, permissions
      Capture/  hotkey monitor, ScreenCaptureKit capture, capture session state
      Editing/  image and video edit operations
      AI/       claude/codex CLIs, ACP registry + client, and the MCP server they talk to
      UI/       popup, crop editor, settings, AI provider setup, shared components
  marketing/    the website (Astro, static)
```
