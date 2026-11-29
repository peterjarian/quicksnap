# Packages build\QuickSnap (from scripts\build.ps1) for release. Usage: scripts\package.ps1 -Arch x64|arm64 [-Version X.Y.Z]
#
# Makes, in build\:
#   QuickSnap-Setup-<arch>.exe   installer for the current user (no admin), from installer\QuickSnap.iss
#   QuickSnap-<arch>.zip         the same files, to run from any folder
#
# The installer needs Inno Setup 6 (winget install JRSoftware.InnoSetup). -Version defaults to the
# version stamped into build\QuickSnap\quicksnap.exe.
param(
    [Parameter(Mandatory)][ValidateSet("x64", "arm64")][string]$Arch,
    [string]$Version
)
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

$app = "build\QuickSnap"
if (-not (Test-Path "$app\quicksnap.exe")) { throw "No $app\quicksnap.exe. Run scripts\build.ps1 -Arch $Arch first." }
if (-not $Version) {
    $info = (Get-Item "$app\quicksnap.exe").VersionInfo
    $Version = "$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart)"
}

$zip = "build\QuickSnap-$Arch.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
# The zip holds a QuickSnap folder, so unzipping it doesn't scatter files.
Compress-Archive -Path $app -DestinationPath $zip -CompressionLevel Optimal
Write-Host "Packaged $zip"

$iscc = (Get-Command iscc.exe -ErrorAction SilentlyContinue).Source
if (-not $iscc) {
    $iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $iscc) { throw "Inno Setup 6 isn't installed (winget install JRSoftware.InnoSetup)." }

$root = (Resolve-Path .).Path
& $iscc /Qp "/DAppVersion=$Version" "/DAppArch=$Arch" "/DSourceDir=$root\$app" "/DOutputDir=$root\build" "installer\QuickSnap.iss"
if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed." }
Write-Host "Packaged build\QuickSnap-Setup-$Arch.exe ($Version)"
