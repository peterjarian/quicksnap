# QuickSnap

A tiny macOS menu-bar app for screenshots and screen recordings, with AI edits.

- **Tap both ⌘ keys** to take a screenshot. It's saved and copied to your clipboard.
- **Hold them for a second** to start recording. Recording continues hands-free; tap ⌘⌘ again to stop.
- **Edit with a sentence**, like "blur the email addresses" or "trim the first 2 seconds".

AI edits run through the `claude` (Claude Code) or `codex` CLI you're already signed into, so there's no API key. QuickSnap gives the model its own MCP tools: on-device text and face detection (Apple Vision) for exact boxes, plus blur, redact, highlight, crop, rotate, scale, arrows and labels, and trim/crop for videos. The model decides where; QuickSnap does the pixel work locally at full resolution.

## Requirements

- macOS 15 or later
- Swift 6 toolchain (Xcode or Command Line Tools)
- Optional, for AI edits: [Claude Code](https://docs.claude.com/en/docs/claude-code/setup) or [Codex](https://github.com/openai/codex)

## Build

```sh
scripts/build.sh            # builds build.noindex/QuickSnap.app
scripts/build.sh --install  # copies it to /Applications
scripts/build.sh --install --run
```

On first launch QuickSnap asks for **Input Monitoring** (to notice the shortcut) and **Screen Recording**.

## Headless tools

```sh
quicksnap --edit in.png "blur the emails" out.png [claude|codex] [model]
quicksnap --mcp <session-dir>   # the MCP server the CLIs start for an edit
```

## Project layout

```
Sources/quicksnap/
  App/        entry point, app delegate, settings model, permissions, UI demo mode
  Capture/    hotkey monitor, ScreenCaptureKit capture, capture session state
  Editing/    image and video edit operations
  AI/         claude/codex CLI integration and the MCP server it talks to
  UI/         popup, crop editor, settings window, shared components
Resources/    Info.plist and app icon
scripts/      build script
```

## License

[MIT](LICENSE)
