# Downloads the ffmpeg that QuickSnap bundles for AI edits into vendor\ffmpeg\<arch>, where the build picks
# it up. Usage: scripts\get-ffmpeg.ps1 [-Arch x64|arm64]
#
# It's an LGPL-only build of FFmpeg 8.1 from the BtbN/FFmpeg-Builds project: one pinned release,
# checked against its SHA-256. GPL-only parts (boxblur, delogo, eq, libx264, ...) aren't in it:
# FFmpeg.DefaultVideoCodec uses Windows' own H.264 encoder when libx264 isn't there, and the blur
# tool uses gblur.
param([ValidateSet("x64", "arm64")][string]$Arch)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"   # the progress bar makes downloads many times slower
Set-Location (Split-Path $PSScriptRoot -Parent)

if (-not $Arch) { $Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" } }

$release = "autobuild-2026-10-31-12-59"
$build = "ffmpeg-n8.1.3-27-g8dca1586f4"
$builds = @{
    x64   = @{ Name = "$build-win64-lgpl-8.1";    Sha256 = "d4c2a42673917b4a97104a3e9f082729a9730796b98664e37c0b7eba6c6c613d" }
    arm64 = @{ Name = "$build-winarm64-lgpl-8.1"; Sha256 = "c918142d3920f6b15282739dd523885be0586cbd8684f400acea9d4a8c97002f" }
}
$name = $builds[$Arch].Name
$url = "https://github.com/BtbN/FFmpeg-Builds/releases/download/$release/$name.zip"

$work = "build\ffmpeg"   # gitignored scratch space
$zip = "$work\$name.zip"
New-Item -ItemType Directory -Force $work | Out-Null
if (-not (Test-Path $zip) -or (Get-FileHash $zip -Algorithm SHA256).Hash -ne $builds[$Arch].Sha256) {
    Write-Host "Downloading $url"
    Invoke-WebRequest $url -OutFile "$zip.part"
    Move-Item "$zip.part" $zip -Force
}
$got = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
if ($got -ne $builds[$Arch].Sha256) {
    throw "SHA-256 mismatch for $zip`n  expected $($builds[$Arch].Sha256)`n  got      $got"
}

if (Test-Path "$work\$name") { Remove-Item "$work\$name" -Recurse -Force }
Expand-Archive $zip -DestinationPath $work
$dest = "vendor\ffmpeg\$Arch"
if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item "$work\$name\bin\ffmpeg.exe" "$dest\ffmpeg.exe"
Copy-Item "$work\$name\LICENSE.txt" "$dest\ffmpeg-LICENSE.txt"
Remove-Item "$work\$name" -Recurse -Force

Write-Host "ffmpeg ($Arch) is in $dest. Build QuickSnap for $Arch to bundle it."
