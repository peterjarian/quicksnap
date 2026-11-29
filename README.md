<p align="center">
  <img src="./macos/Resources/AppIcon.png" width="96" height="96" alt="QuickSnap app icon" />
</p>

<h1 align="center">QuickSnap</h1>

<p align="center">Screenshots and screen recordings for macOS and Windows, edited with a sentence.</p>

<p align="center">
  <img src="./.github/readme/popup.png" width="760" alt="The QuickSnap popup over a screenshot of a customer list, after blurring the email addresses" />
</p>

QuickSnap sits in your menu bar or system tray. Tap both ⌘ keys (both Ctrl keys on Windows) and you have a screenshot on your clipboard. Type what you want changed, and your own AI agent does it.

- **Tap ⌘⌘** to take a screenshot. It's saved and copied to your clipboard.
- **Hold ⌘⌘** to record your screen. Tap again to stop.
- **Edit with a sentence**, like "blur the email addresses" or "trim the first 2 seconds".
- **No API key.** It works with an AI agent you already use, like Claude Code, Codex, Gemini CLI, GitHub Copilot or Cursor.
- **Private.** Blurs, crops and trims happen on your computer.

## Download

macOS and Windows have their own releases:

- **macOS** (15 or later): `QuickSnap.dmg` from the [latest macOS release](https://github.com/peterjarian/quicksnap/releases/latest)
- **Windows** (10 or later): `QuickSnap-Setup-x64.exe`, or `-arm64` for Windows on Arm, from the [latest Windows release](https://github.com/peterjarian/quicksnap/releases?q=windows-v&expanded=true). The Windows app is new and not code signed yet, so the first time you open it, SmartScreen asks you to confirm (More info > Run anyway).

QuickSnap helps you pick an agent the first time you use it, and keeps itself up to date: it checks for a new version once a day, or whenever you choose Check for Updates in its menu.

## Build from source

On macOS, with Xcode 26 or later:

```sh
git clone https://github.com/peterjarian/quicksnap.git
cd quicksnap
macos/scripts/build.sh --install --run
```

On Windows, with the [.NET 10 SDK](https://dotnet.microsoft.com/download):

```powershell
git clone https://github.com/peterjarian/quicksnap.git
cd quicksnap
windows\scripts\build.ps1 -Run
```

AI edits need [ffmpeg](https://ffmpeg.org) installed (`brew install ffmpeg` or `winget install ffmpeg`). The downloads above already include it.

## License

[MIT](LICENSE). The ffmpeg bundled with the app is LGPL; see [third-party notices](THIRD_PARTY_NOTICES.md).
