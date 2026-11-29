; The QuickSnap installer, built by scripts\package.ps1 with Inno Setup 6 (https://jrsoftware.org/isinfo.php).
; It installs build\QuickSnap for the current user only, so it never asks for admin rights.
;
;   iscc /DAppVersion=0.2.0 /DAppArch=x64 /DSourceDir=..\build\QuickSnap /DOutputDir=..\build QuickSnap.iss

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef AppArch
  #define AppArch "x64"
#endif
#ifndef SourceDir
  #define SourceDir "..\build\QuickSnap"
#endif
#ifndef OutputDir
  #define OutputDir "..\build"
#endif

[Setup]
; Never change AppId: it's how an installer recognises an earlier install to upgrade.
AppId={{6F1B8C2E-4D7A-4E3B-9C5F-2A8D1E7B3C40}
AppName=QuickSnap
AppVersion={#AppVersion}
AppVerName=QuickSnap {#AppVersion}
AppPublisher=QuickSnap
AppPublisherURL=https://github.com/peterjarian/quicksnap
AppSupportURL=https://github.com/peterjarian/quicksnap/issues
AppUpdatesURL=https://github.com/peterjarian/quicksnap/releases
VersionInfoVersion={#AppVersion}
PrivilegesRequired=lowest
DefaultDirName={autopf}\QuickSnap
DisableProgramGroupPage=yes
DisableDirPage=yes
DisableReadyPage=yes
UninstallDisplayIcon={app}\quicksnap.exe
UninstallDisplayName=QuickSnap
SetupIconFile=..\Resources\AppIcon.ico
OutputDir={#OutputDir}
OutputBaseFilename=QuickSnap-Setup-{#AppArch}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Windows 10 2004, the oldest version the app supports.
MinVersion=10.0.19041
#if AppArch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
; An upgrade closes a running QuickSnap first, and starts it again afterwards.
CloseApplications=force
RestartApplications=no

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[InstallDelete]
; Files a previous version shipped and this one doesn't would otherwise linger.
Type: filesandordirs; Name: "{app}\*"

[Icons]
Name: "{autoprograms}\QuickSnap"; Filename: "{app}\quicksnap.exe"

[Run]
Filename: "{app}\quicksnap.exe"; Description: "Start QuickSnap"; Flags: nowait postinstall

[UninstallRun]
Filename: "{cmd}"; Parameters: "/C taskkill /IM quicksnap.exe /F"; Flags: runhidden; RunOnceId: "StopQuickSnap"

[UninstallDelete]
Type: filesandordirs; Name: "{app}"

[Registry]
; Settings > Open at login writes this; don't leave it pointing at a removed program.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "QuickSnap"; ValueType: none; Flags: uninsdeletevalue dontcreatekey
