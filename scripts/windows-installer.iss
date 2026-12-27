; Compile with scripts/build-windows.ps1. The installer carries the complete
; self-contained WinUI/.NET app and its native Python backup providers.
#ifndef BundleDir
  #error BundleDir is required
#endif
#if TargetArch == "arm64"
  #define AllowedArchitecture "arm64"
#else
  #if TargetArch != "x64"
    #error TargetArch must be x64 or arm64
  #endif
  #define AllowedArchitecture "x64compatible"
#endif

[Setup]
AppId={{8EA3B68B-C11F-4A89-93E8-629732DD1EE0}
AppName=Google Photos Backup
AppVersion={#AppVersion}
AppPublisher=Google Photos Backup contributors
AppPublisherURL=https://github.com/ayush5harma/google-photos-backup
DefaultDirName={localappdata}\Programs\Google Photos Backup
DefaultGroupName=Google Photos Backup
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed={#AllowedArchitecture}
ArchitecturesInstallIn64BitMode={#AllowedArchitecture}
MinVersion=10.0.17763
OutputDir={#OutputDir}
OutputBaseFilename=Google-Photos-Backup-{#AppVersion}-Windows-{#TargetArch}-Setup
SetupIconFile={#BundleDir}\Assets\app-icon.ico
UninstallDisplayIcon={app}\GooglePhotosBackup.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile={#BundleDir}\LICENSE
; The in-app updater exits the app and then runs this installer, so a slow exit
; must not fail the copy: Restart Manager closes whatever still holds a file.
; Its own restart of closed apps is off so the only relaunch is the explicit
; [Run] entry below, which happens only when the updater asks.
CloseApplications=yes
RestartApplications=no
; A hidden start (--background) leaves at once while this is held
; (StartupCommand.SetupMutex).
SetupMutex=GooglePhotosBackupSetup

[InstallDelete]
; Replace bundled providers on upgrade, including when switching architectures.
; User preferences and credentials live outside {app} and are preserved.
Type: filesandordirs; Name: "{app}\runtime"

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Registry]
; "Open at sign-in" is written by the app (StartupRegistration.ValueName); the
; uninstaller takes it back out. Nothing is written at install.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "GooglePhotosBackup"; Flags: uninsdeletevalue dontcreatekey

[UninstallRun]
; With automatic backups on, the app may be in the notification area holding its
; files: ask it to quit, and wait, before removing them.
Filename: "{app}\GooglePhotosBackup.exe"; Parameters: "--quit"; RunOnceId: "QuitApp"; Flags: skipifdoesntexist
; The task a timed "When" makes (ScheduledTask.NameFor names it). After the app
; has quit, which may renew it. With no such task schtasks fails, unseen.
Filename: "{sys}\schtasks.exe"; Parameters: "/delete /tn ""Photos Backup\Scheduled backup for {username}"" /f"; RunOnceId: "RemoveScheduledTask"; Flags: runhidden

[Icons]
Name: "{group}\Google Photos Backup"; Filename: "{app}\GooglePhotosBackup.exe"

[Run]
Filename: "{app}\GooglePhotosBackup.exe"; Description: "Open Google Photos Backup"; Flags: nowait postinstall skipifsilent
; Started by the in-app updater with /relaunch=1 so the person lands back in the
; app. A silent install without it (CI, scripted installs) starts nothing.
Filename: "{app}\GooglePhotosBackup.exe"; Flags: nowait; Check: RelaunchRequested

[Code]
function RelaunchRequested: Boolean;
begin
  Result := ExpandConstant('{param:relaunch|0}') = '1';
end;
