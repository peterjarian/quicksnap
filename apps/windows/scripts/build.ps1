# Builds QuickSnap for Windows into build\QuickSnap. Usage: scripts\build.ps1 [options]
#
#   -Run                 start it afterwards (a QuickSnap from this folder that's still running is closed first)
#   -Arch x64|arm64      what to build for (default: this PC's)
#   -Version X.Y.Z       the version to stamp (default: the one in quicksnap.csproj)
#   -RequireFFmpeg       fail instead of building without a bundled ffmpeg (releases)
#
# Needs the .NET 10 SDK (winget install Microsoft.DotNet.SDK.10). The result is self-contained:
# it runs on a PC without .NET installed. ffmpeg from scripts/build-ffmpeg.sh is bundled when present.
param(
    [switch]$Run,
    [ValidateSet("x64", "arm64")][string]$Arch,
    [string]$Version,
    [switch]$RequireFFmpeg
)
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

if (-not $Arch) { $Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" } }
$out = "build\QuickSnap"

if (Test-Path "vendor\ffmpeg\$Arch\ffmpeg.exe") {
    Write-Host "Bundling vendor\ffmpeg\$Arch\ffmpeg.exe"
} elseif ($RequireFFmpeg) {
    throw "No vendor\ffmpeg\$Arch\ffmpeg.exe. Run scripts/build-ffmpeg.sh $Arch first (on macOS, Linux or WSL)."
} else {
    Write-Host "No bundled ffmpeg (scripts/build-ffmpeg.sh builds one): AI edits will use ffmpeg from PATH."
}

# A running QuickSnap keeps its files locked. Only -Run closes it: it might be in the middle of a recording.
$running = Get-Process quicksnap -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$((Resolve-Path .).Path)\*" }
if ($running -and -not $Run) { throw "QuickSnap from $out is running. Quit it from its tray icon first, or pass -Run to restart it." }
$running | Stop-Process -Force
if (Test-Path $out) { Remove-Item $out -Recurse -Force }

$publish = @("publish", "quicksnap.csproj", "-c", "Release", "-r", "win-$Arch", "--self-contained", "true", "-o", $out, "--nologo")
if ($Version) { $publish += "-p:Version=$Version" }
dotnet @publish
if ($LASTEXITCODE -ne 0) { throw "Build failed." }

Write-Host "Built $out\quicksnap.exe"
if ($Run) { Start-Process "$out\quicksnap.exe" }
