<p align="center">
  <img src="./apps/macos/Resources/AppIcon.png" width="96" height="96" alt="QuickSnap app icon" />
</p>

<h1 align="center">QuickSnap</h1>

<p align="center">Screenshots and screen recordings for macOS, edited with a sentence.</p>

<p align="center">
  <a href="#install"><strong>Install</strong></a> ·
  <a href="#how-ai-edits-work">How AI edits work</a> ·
  <a href="#headless-tools">CLI</a> ·
  <a href="#website">Website</a> ·
  <a href="LICENSE">MIT License</a>
</p>

<p align="center">
  <img src="./.github/readme/popup.png" width="520" alt="The QuickSnap popup after a screenshot, showing 'Copied to clipboard' and the prompt 'blur the email addresses'" />
</p>

QuickSnap is a tiny menu-bar app. Tap both ⌘ keys and you have a screenshot on your clipboard. Type what you want changed, and your own AI agent does it.

## What you get

- **Tap both ⌘ keys** to take a screenshot. It's saved and copied to your clipboard.
- **Hold them for a second** to start recording. Recording continues hands-free; tap ⌘⌘ again to stop.
- **Edit with a sentence**, like "blur the email addresses" or "trim the first 2 seconds".
- **No API key.** Edits run through an agent you're already signed into: Claude Code, Codex, or any agent from the [ACP registry](https://agentclientprotocol.com/get-started/registry) (Gemini CLI, GitHub Copilot, Cursor, goose, OpenCode and more).
- **Local pixel work.** The model decides where; blurs, crops and trims happen on your Mac at full resolution.
- **Stays out of your way.** Lives in the menu bar, no Dock icon, no windows until you need one.

## Install

QuickSnap is built from source for now.

**Requirements**

- macOS 15 or later
- Swift 6 toolchain (Xcode or Command Line Tools)
- For AI edits: ffmpeg (`brew install ffmpeg`) and one agent, such as [Claude Code](https://docs.claude.com/en/docs/claude-code/setup), [Codex](https://github.com/openai/codex), or an ACP registry agent (QuickSnap downloads binary agents itself; npx/uvx agents need Node.js or uv)

**Build**

```sh
apps/macos/scripts/build.sh                  # builds apps/macos/build.noindex/QuickSnap.app
apps/macos/scripts/build.sh --install        # copies it to /Applications
apps/macos/scripts/build.sh --install --run  # same as `pnpm mac:install`
```

On first launch QuickSnap asks for **Input Monitoring** (to notice the shortcut) and **Screen Recording**. A one-time setup window then lets you pick an agent; it installs it, connects and signs in.

**Bundling ffmpeg** (optional)

QuickSnap uses the ffmpeg in the app bundle if there is one, otherwise the one on your `PATH`. To bundle it, point the build at a binary, or put one at `apps/macos/vendor/ffmpeg/ffmpeg` (git ignores it). Prefer a static build; a Homebrew one links Homebrew's libraries. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for its license.

```sh
FFMPEG_PATH=/path/to/ffmpeg apps/macos/scripts/build.sh
```

## How AI edits work

QuickSnap talks to the `claude` or `codex` CLI directly, or to any ACP registry agent over the [Agent Client Protocol](https://agentclientprotocol.com). It gives the model its own MCP tools:

| Tool                          | What it does                                                                                       |
| ----------------------------- | -------------------------------------------------------------------------------------------------- |
| Blur, redact, highlight, crop | ffmpeg commands QuickSnap builds, optionally for part of a recording                               |
| Trim                          | Cuts recordings with ffmpeg                                                                        |
| `ffmpeg`                      | Everything else (rotate, resize, speed up, colours), with a filtergraph and output options only    |
| Text and face detection       | On-device Apple Vision, so boxes land exactly where they should                                    |
| Frames, arrows and labels     | Shows frames to the model and draws annotations on screenshots                                     |

The model gets no shell. The `ffmpeg` tool runs on the current file only and never accepts paths or URLs. Without ffmpeg, an AI edit stops with a message saying so.

## Headless tools

```sh
quicksnap --edit in.png "blur the emails" out.png [claude|codex|acp:<registry-id>] [model]
quicksnap --acp-setup <registry-id>                    # install an ACP agent and check it connects
quicksnap --mcp <session-dir> [--ffmpeg <path|none>]   # the MCP server the agents start for an edit
apps/macos/scripts/update-acp-registry.sh              # refresh the bundled registry snapshot and icons
```

## Website

The marketing site needs Node 20+ and pnpm.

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

## License

[MIT](LICENSE). Bundled third-party software (ffmpeg) keeps its own license; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
