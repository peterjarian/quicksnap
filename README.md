<p align="center">
  <img src="./apps/macos/Resources/AppIcon.png" width="96" height="96" alt="QuickSnap app icon" />
</p>

<h1 align="center">QuickSnap</h1>

<p align="center">Screenshots and screen recordings for macOS, edited with a sentence.</p>

<p align="center">
  <img src="./.github/readme/popup.png" width="520" alt="The QuickSnap popup after a screenshot" />
</p>

QuickSnap lives in your menu bar. Tap both ⌘ keys and you have a screenshot on your clipboard. Type what you want changed, and your own AI agent does it.

- **Tap ⌘⌘** to take a screenshot. It's saved and copied to your clipboard.
- **Hold ⌘⌘** to record your screen. Tap again to stop.
- **Edit with a sentence**, like "blur the email addresses" or "trim the first 2 seconds".
- **No API key.** It uses an AI agent you already have, like Claude Code, Codex, Gemini CLI or GitHub Copilot.
- **Private.** Blurs, crops and trims happen on your Mac.

## Install

QuickSnap needs macOS 15 or later. There's no download yet, so for now you build it yourself (you'll need Xcode 26 or later):

```sh
git clone https://github.com/peterjarian/quicksnap.git
cd quicksnap
apps/macos/scripts/build.sh --install --run
```

For AI edits, run `apps/macos/scripts/build-ffmpeg.sh` before building to bundle ffmpeg into the app, or install it yourself (`brew install ffmpeg`). QuickSnap walks you through picking an agent the first time.

### Windows

The Windows version is new and still being tested. It needs Windows 10 (version 2004) or later. Download `QuickSnap-Setup-x64.exe` (or `-arm64` for Windows on Arm) from the [latest release](https://github.com/peterjarian/quicksnap/releases/latest). It isn't code signed yet, so SmartScreen asks you to confirm the first time (More info > Run anyway).

To build it yourself you need the [.NET 10 SDK](https://dotnet.microsoft.com/download):

```powershell
git clone https://github.com/peterjarian/quicksnap.git
cd quicksnap
apps\windows\scripts\build.ps1 -Run
```

It lives in the notification area, and the shortcut is both Ctrl keys (or both Shift keys). For AI edits, run `apps/windows/scripts/build-ffmpeg.sh` (on macOS, Linux or in WSL) before building to bundle ffmpeg, or install it yourself (`winget install ffmpeg`).

## License

[MIT](LICENSE)
