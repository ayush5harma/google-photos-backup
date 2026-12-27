[CmdletBinding()]
param(
    [string]$Out = (Join-Path $PSScriptRoot '../build/windows'),
    [string]$PythonVersion = '3.13',
    [ValidateSet('x64', 'arm64')][string]$Architecture = 'x64',
    [string]$InnoCompiler,
    [switch]$SkipSmokeTest
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $IsWindows) { throw 'Build on a native Windows host.' }
if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ine $Architecture) {
    throw "Build $Architecture on a native Windows $Architecture host; cross-architecture runtime verification is required."
}
$Root = Split-Path $PSScriptRoot -Parent
$Version = (Get-Content -Raw (Join-Path $Root 'VERSION')).Trim()
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid release version.' }
$Platform = if ($Architecture -eq 'arm64') { 'ARM64' } else { 'x64' }
$PythonArchitecture = if ($Architecture -eq 'arm64') { 'aarch64' } else { 'x86_64' }
$PythonRequest = "cpython-$PythonVersion-windows-$PythonArchitecture-none"
$Out = [System.IO.Path]::GetFullPath($Out)
$Bundle = Join-Path $Out 'Google Photos Backup'
$Verification = Join-Path $Out 'verification'
New-Item -ItemType Directory -Force -Path $Out, $Verification | Out-Null
if (Test-Path $Bundle) { Remove-Item -Recurse -Force $Bundle }
$Project = Join-Path $Root 'Windows/GooglePhotosBackup.App/GooglePhotosBackup.App.csproj'
& dotnet publish $Project -c Release -r "win-$Architecture" --self-contained true "-p:Platform=$Platform" -p:WindowsAppSDKSelfContained=true -o $Bundle
if ($LASTEXITCODE -ne 0) { throw 'Native WinUI publish failed.' }

$Runtime = Join-Path $Bundle 'runtime'
$PythonRoot = Join-Path $Runtime 'python'
$BridgeRoot = Join-Path $Runtime 'bridge'
New-Item -ItemType Directory -Force -Path $PythonRoot, $BridgeRoot | Out-Null
& uv python install $PythonRequest
if ($LASTEXITCODE -ne 0) { throw "Managed native Python installation failed: $PythonRequest. No emulated runtime fallback is allowed." }
$ManagedPython = (& uv python find --managed-python --no-project $PythonRequest | Select-Object -Last 1).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Managed Python discovery failed.' }
$ManagedRoot = (& $ManagedPython -I -B -c 'import sys; print(sys.base_prefix)').Trim()
if ($LASTEXITCODE -ne 0) { throw 'Managed Python could not start.' }
Copy-Item -Recurse -Force -Path (Join-Path $ManagedRoot '*') -Destination $PythonRoot
$Python = Join-Path $PythonRoot 'python.exe'
if (-not (Test-Path $Python)) { throw 'Managed runtime has no root python.exe.' }
& uv pip install --python $Python --target (Join-Path $BridgeRoot 'site-packages') -r (Join-Path $Root 'Bridge/requirements.txt')
if ($LASTEXITCODE -ne 0) { throw 'Pinned bridge dependency installation failed.' }
Copy-Item (Join-Path $Root 'Bridge/*.py') $BridgeRoot
# Every gpmc call the bridge makes must exist in the gpmc just bundled.
& $Python -I -B (Join-Path $Root 'scripts/check-gpmc-surface.py') (Join-Path $BridgeRoot 'site-packages') $BridgeRoot
if ($LASTEXITCODE -ne 0) { throw 'The bundled gpmc lacks a call the bridge makes.' }
Copy-Item (Join-Path $Root 'LICENSE') $Bundle
# The 20261009 CPython 3.13.16 ARM64 distribution includes an unused x64
# vcruntime140_1.dll. Keep the shipped runtime strictly native; never remove
# it if any bundled binary references it, or if its format changes.
$ExtraRuntime = Join-Path $PythonRoot 'vcruntime140_1.dll'
if ($Architecture -eq 'arm64' -and (Test-Path $ExtraRuntime)) {
    $ExtraRuntime = (Get-Item -LiteralPath $ExtraRuntime).FullName
    $Bytes = [System.IO.File]::ReadAllBytes($ExtraRuntime)
    $PEOffset = [BitConverter]::ToInt32($Bytes, 0x3C)
    if ([BitConverter]::ToUInt32($Bytes, $PEOffset) -ne 0x00004550) { throw 'Invalid extra Python runtime PE header.' }
    $Machine = [BitConverter]::ToUInt16($Bytes, $PEOffset + 4)
    if ($Machine -eq 0x8664) {
        foreach ($Binary in Get-ChildItem $Runtime -Recurse -File | Where-Object { $_.Extension -in @('.exe', '.dll', '.pyd') -and $_.FullName -ne $ExtraRuntime }) {
            $Contents = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($Binary.FullName))
            if ($Contents.IndexOf('vcruntime140_1.dll', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                throw "Cannot remove incompatible Python runtime: $($Binary.FullName) references vcruntime140_1.dll."
            }
        }
        Remove-Item $ExtraRuntime
        Write-Host 'Removed unreferenced x64 vcruntime140_1.dll from the upstream ARM64 Python distribution.'
    } elseif ($Machine -ne 0xAA64) { throw "Unexpected extra Python runtime architecture: $Machine" }
}
& (Join-Path $PSScriptRoot 'verify-windows.ps1') -Bundle $Bundle -Architecture $Architecture -ReportDirectory (Join-Path $Verification 'original')

$Archive = Join-Path $Out "Google-Photos-Backup-$Version-Windows-$Architecture.zip"
if (Test-Path $Archive) { Remove-Item $Archive }
[System.IO.Compression.ZipFile]::CreateFromDirectory($Bundle, $Archive, [System.IO.Compression.CompressionLevel]::Optimal, $true)
$Relocated = Join-Path ([System.IO.Path]::GetTempPath()) ('google-photos-backup-relocation-' + [guid]::NewGuid().ToString('N'))
try {
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Archive, $Relocated)
    & (Join-Path $PSScriptRoot 'verify-windows.ps1') -Bundle (Join-Path $Relocated 'Google Photos Backup') -Architecture $Architecture -ReportDirectory (Join-Path $Verification 'relocated') -SmokeTest:(-not $SkipSmokeTest)
} finally {
    if (Test-Path $Relocated) { Remove-Item -Recurse -Force $Relocated }
}

if (-not $InnoCompiler) {
    $Candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6/ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6/ISCC.exe')
    )
    $Command = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($Command) { $Candidates += $Command.Source }
    $InnoCompiler = $Candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $InnoCompiler -or -not (Test-Path $InnoCompiler)) {
    throw 'Inno Setup 6 is required to build the executable installer; install it or pass -InnoCompiler <ISCC.exe>.'
}
& $InnoCompiler "/DBundleDir=$Bundle" "/DOutputDir=$Out" "/DAppVersion=$Version" "/DTargetArch=$Architecture" (Join-Path $PSScriptRoot 'windows-installer.iss')
if ($LASTEXITCODE -ne 0) { throw 'Executable installer compilation failed.' }
$Installer = Join-Path $Out "Google-Photos-Backup-$Version-Windows-$Architecture-Setup.exe"
if (-not (Test-Path $Installer)) { throw 'Executable installer was not produced.' }

function Invoke-Setup([string]$Executable, [string[]]$Arguments) {
    $Start = [System.Diagnostics.ProcessStartInfo]::new($Executable)
    $Start.UseShellExecute = $false
    foreach ($Argument in $Arguments) { $Start.ArgumentList.Add($Argument) }
    $Process = [System.Diagnostics.Process]::Start($Start)
    try {
        if (-not $Process.WaitForExit(120000)) { $Process.Kill($true); throw 'Installer verification timed out.' }
        if ($Process.ExitCode -ne 0) { throw "Installer process failed with exit code $($Process.ExitCode)." }
    } finally { $Process.Dispose() }
}

function Start-App([string[]]$Arguments) {
    $Start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $Installed 'GooglePhotosBackup.exe'))
    $Start.UseShellExecute = $false
    foreach ($Argument in $Arguments) { $Start.ArgumentList.Add($Argument) }
    [System.Diagnostics.Process]::Start($Start)
}

function Stop-App {
    Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
}

# The task a timed backup makes for this user (ScheduledTask.NameFor); null when there is none.
function Get-BackupTask {
    $Xml = & "$env:SystemRoot/System32/schtasks.exe" /query /tn "Photos Backup\Scheduled backup for $env:USERNAME" /xml 2>$null
    $Found = $LASTEXITCODE -eq 0
    # Not being there is an answer, and must not become the exit code of the build step.
    $global:LASTEXITCODE = 0
    if ($Found) { $Xml -join "`n" }
}

# Presses a button in the app's window the way a screen reader would.
function Invoke-AppButton($Process, [string]$Name) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $Named = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::NameProperty, $Name)
    for ($Attempt = 0; $Attempt -lt 30; $Attempt++) {
        $Process.Refresh()
        if ($Process.MainWindowHandle -ne 0) {
            $Window = [System.Windows.Automation.AutomationElement]::FromHandle($Process.MainWindowHandle)
            $Button = $Window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $Named)
            if ($Button) {
                $Button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                return
            }
        }
        Start-Sleep -Seconds 1
    }
    throw "No button named '$Name' appeared."
}

# On the installed copy: the hidden start at sign-in, one instance, --quit, the scheduled task of a timed backup, and an
# uninstall with the app running that also removes the sign-in entry and the task. No account is signed in and no folder
# chosen, so nothing is uploaded or asked of Google.
function Test-AppLifecycle {
    Stop-App
    # Automatic backups are switched on only where there are no settings yet, so a developer's own are never touched.
    $Settings = Join-Path $env:LOCALAPPDATA 'GooglePhotosBackup/settings.json'
    if (Test-Path $Settings) {
        Write-Warning 'Settings exist for this user: the app lifecycle check was skipped.'
        return
    }
    $RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $Previous = (Get-Item -Path $RunKey).GetValue('GooglePhotosBackup')
    New-Item -ItemType Directory -Force -Path (Split-Path $Settings -Parent) | Out-Null
    '{"AutomaticBackups":true,"BackupEvery":"TwelveHours"}' | Set-Content -Encoding utf8 $Settings
    try {
        $First = Start-App @('--background')
        if ($First.WaitForExit(10000)) { throw "The hidden start ended by itself with exit code $($First.ExitCode)." }
        $Second = Start-App @()
        if (-not $Second.WaitForExit(30000)) { throw 'A second start did not hand over to the first and exit.' }
        if ($First.HasExited) { throw 'The first instance ended when a second one started.' }
        if (@(Get-Process GooglePhotosBackup).Count -ne 1) { throw 'A second start left a second instance running.' }
        $Quit = Start-App @('--quit')
        if (-not $Quit.WaitForExit(30000) -or $Quit.ExitCode -ne 0) { throw 'The running app could not be asked to quit.' }
        if (-not $First.WaitForExit(10000)) { throw 'The app did not quit when asked.' }

        $Task = Get-BackupTask
        if (-not $Task) { throw 'A timed backup left no scheduled task after Quit.' }
        $Command = "<Command>$(Join-Path $Installed 'GooglePhotosBackup.exe')</Command>"
        if (-not $Task.Contains($Command) -or -not $Task.Contains('<Arguments>--background</Arguments>')) {
            throw "The scheduled task does not start this app in the background: $Task"
        }
        # Whether Windows then starts the app is recorded rather than enforced: the task runs only in a session its
        # user is signed in to, which a runner need not have.
        & "$env:SystemRoot/System32/schtasks.exe" /run /tn "Photos Backup\Scheduled backup for $env:USERNAME" | Out-Null
        $global:LASTEXITCODE = 0
        $Scheduled = $null
        for ($Attempt = 0; $Attempt -lt 20 -and -not $Scheduled; $Attempt++) {
            Start-Sleep -Seconds 1
            $Scheduled = Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        $TaskStart = 'not observed within 20 seconds'
        if ($Scheduled) {
            # It renews its own task as it starts, which must not end it.
            Start-Sleep -Seconds 10
            if ($Scheduled.HasExited) { throw 'The app the scheduled task started did not stay running.' }
            $TaskStart = 'observed, and still running 10 seconds later'
            $Quit = Start-App @('--quit')
            if (-not $Quit.WaitForExit(30000) -or $Quit.ExitCode -ne 0) { throw 'The app the task started could not be asked to quit.' }
        }

        # What the installer holds while it runs: a hidden start must leave at once.
        $Setup = [System.Threading.Mutex]::new($false, 'GooglePhotosBackupSetup')
        try {
            $During = Start-App @('--background')
            if (-not $During.WaitForExit(20000)) { throw 'A hidden start stayed running while Setup held its mutex.' }
        } finally { $Setup.Dispose() }

        # Settings that cannot be read load as defaults, which must not be written back or acted on: the file, the
        # sign-in entry and the scheduled task stay as they are through a start and a Quit.
        $Entry = "`"$(Join-Path $Installed 'GooglePhotosBackup.exe')`" --background"
        $Readable = Get-Content -Raw $Settings
        '{ not json' | Set-Content -Encoding utf8 $Settings
        $Before = (Get-FileHash $Settings).Hash
        Set-ItemProperty -Path $RunKey -Name 'GooglePhotosBackup' -Value $Entry
        # Started as Windows starts it, it must stay and show its window, where it says so.
        $Broken = Start-App @('--background')
        if ($Broken.WaitForExit(15000)) { throw 'A hidden start with unreadable settings ended unseen.' }
        $Broken.Refresh()
        if ($Broken.MainWindowHandle -eq 0) { throw 'A hidden start with unreadable settings showed no window.' }
        $Quit = Start-App @('--quit')
        if (-not $Quit.WaitForExit(30000) -or $Quit.ExitCode -ne 0) { throw 'The app with unreadable settings could not be asked to quit.' }
        if (-not $Broken.WaitForExit(30000)) { throw 'The app with unreadable settings did not quit.' }
        if ((Get-FileHash $Settings).Hash -ne $Before) { throw 'Unreadable settings were written over.' }
        if ((Get-Item -Path $RunKey).GetValue('GooglePhotosBackup') -ne $Entry) { throw 'Unreadable settings removed the sign-in entry.' }
        if (-not (Get-BackupTask)) { throw 'Unreadable settings removed the scheduled task.' }

        # The way out, pressed: the file is kept under another name, new settings are written, and only then do the
        # sign-in entry and the task follow them, which are off.
        $Broken = Start-App @()
        Invoke-AppButton $Broken 'Start With New Settings'
        for ($Attempt = 0; $Attempt -lt 20; $Attempt++) {
            if (-not (Get-BackupTask) -and $null -eq (Get-Item -Path $RunKey).GetValue('GooglePhotosBackup')) { break }
            if ($Attempt -eq 19) { throw 'New settings left the sign-in entry or the scheduled task behind.' }
            Start-Sleep -Milliseconds 500
        }
        $Kept = @(Get-ChildItem (Split-Path $Settings -Parent) -Filter 'settings unreadable *.json')
        if ($Kept.Count -ne 1 -or (Get-FileHash $Kept[0].FullName).Hash -ne $Before) {
            throw 'The unreadable settings file was not kept as it was.'
        }
        if ((Get-Content -Raw $Settings | ConvertFrom-Json).AutomaticBackups -ne $false) { throw 'New settings were not written.' }
        $Quit = Start-App @('--quit')
        if (-not $Quit.WaitForExit(30000) -or $Quit.ExitCode -ne 0) { throw 'The app could not be asked to quit after starting over.' }
        if (-not $Broken.WaitForExit(30000)) { throw 'The app did not quit after starting over.' }
        $Kept | Remove-Item
        [System.IO.File]::WriteAllText($Settings, $Readable)

        $Running = Start-App @('--background')
        if ($Running.WaitForExit(10000)) { throw 'The app did not stay running for the uninstall check.' }
        if (-not (Get-BackupTask)) { throw 'No scheduled task for the uninstall check to remove.' }
        Set-ItemProperty -Path $RunKey -Name 'GooglePhotosBackup' -Value "`"$(Join-Path $Installed 'GooglePhotosBackup.exe')`" --background"
        Invoke-Setup (Join-Path $Installed 'unins000.exe') @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART')
        # The cleanup below must not run it again: unins000.exe can still be on disk for a moment.
        $script:Uninstalled = $true
        if (-not $Running.WaitForExit(30000)) { throw 'The uninstaller did not close the running app.' }
        for ($Attempt = 0; $Attempt -lt 20; $Attempt++) {
            if ($null -eq (Get-Item -Path $RunKey).GetValue('GooglePhotosBackup')) { break }
            if ($Attempt -eq 19) { throw 'The uninstaller left the sign-in entry behind.' }
            Start-Sleep -Milliseconds 500
        }
        for ($Attempt = 0; $Attempt -lt 20; $Attempt++) {
            if (-not (Get-BackupTask)) { break }
            if ($Attempt -eq 19) { throw 'The uninstaller left the scheduled task behind.' }
            Start-Sleep -Milliseconds 500
        }
        [ordered]@{
            hiddenStartStaysRunning = $true; secondStartHandsOver = $true; quitSwitch = $true
            uninstallClosesRunningApp = $true; uninstallRemovesSignInEntry = $true
            scheduledTaskOutlivesQuit = $true; uninstallRemovesScheduledTask = $true; scheduledTaskStart = $TaskStart
            hiddenStartLeavesDuringSetup = $true; unreadableSettingsChangeNothing = $true
            startWithNewSettingsKeepsTheOldFile = $true
        } | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $Verification 'lifecycle.json')
    } finally {
        Stop-App
        Remove-Item $Settings -ErrorAction SilentlyContinue
        & "$env:SystemRoot/System32/schtasks.exe" /delete /tn "Photos Backup\Scheduled backup for $env:USERNAME" /f 2>$null | Out-Null
        $global:LASTEXITCODE = 0
        if ($null -ne $Previous) { Set-ItemProperty -Path $RunKey -Name 'GooglePhotosBackup' -Value $Previous }
        else { Remove-ItemProperty -Path $RunKey -Name 'GooglePhotosBackup' -ErrorAction SilentlyContinue }
    }
}

# With spaces, so that every command line naming the installed app is exercised with them.
$Installed = Join-Path ([System.IO.Path]::GetTempPath()) ('google photos backup install ' + [guid]::NewGuid().ToString('N'))
$Uninstalled = $false
try {
    Invoke-Setup $Installer @('/CURRENTUSER', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/NOICONS', "/DIR=$Installed")
    # Scripted installs must stay silent: only the updater's /relaunch=1 may start the app. Nothing else on the
    # runner is the app at this point, so any GooglePhotosBackup process is one the installer started.
    Start-Sleep -Seconds 3
    if (@(Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'A silent install without /relaunch=1 started the app.'
    }
    & (Join-Path $PSScriptRoot 'verify-windows.ps1') -Bundle $Installed -Architecture $Architecture -ReportDirectory (Join-Path $Verification 'installed') -SmokeTest:(-not $SkipSmokeTest)

    # The in-app updater's own flags over the installed copy. The relaunch is recorded rather than enforced:
    # starting the real window on a runner has not been measured, and this must not fail a build for a slow start.
    Invoke-Setup $Installer @('/CURRENTUSER', '/SILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/CLOSEAPPLICATIONS', '/NOICONS', "/DIR=$Installed", '/relaunch=1')
    $Relaunched = $null
    for ($Attempt = 0; $Attempt -lt 30 -and -not $Relaunched; $Attempt++) {
        $Relaunched = Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $Relaunched) { Start-Sleep -Seconds 1 }
    }
    if (-not $Relaunched) { Write-Warning 'The installer did not start the app within 30 seconds of /relaunch=1.' }
    [ordered]@{
        silentInstallWithoutRelaunchStartedApp = $false
        relaunchWithParameter = if ($Relaunched) { 'observed' } else { 'not observed within 30 seconds' }
    } | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $Verification 'relaunch.json')

    if (-not $SkipSmokeTest) { Test-AppLifecycle }
} finally {
    Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process GooglePhotosBackup -ErrorAction SilentlyContinue | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
    $Uninstaller = Join-Path $Installed 'unins000.exe'
    if (-not $Uninstalled -and (Test-Path $Uninstaller)) { Invoke-Setup $Uninstaller @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') }
    # Inno's temporary uninstaller may still be releasing unins000.exe after
    # the launched process exits, especially on ARM64. Retry only cleanup.
    for ($Attempt = 0; $Attempt -lt 20; $Attempt++) {
        try {
            if (Test-Path $Installed) { Remove-Item -Recurse -Force $Installed }
            break
        } catch {
            if ($Attempt -eq 19) { throw }
            Start-Sleep -Milliseconds 500
        }
    }
}
foreach ($Artifact in @($Archive, $Installer)) {
    $Digest = (Get-FileHash -Algorithm SHA256 $Artifact).Hash.ToLowerInvariant()
    "$Digest  $([System.IO.Path]::GetFileName($Artifact))" | Set-Content -Encoding utf8 ("$Artifact.sha256")
}
Write-Host "Packaged unsigned native Windows $Architecture build: $Archive and $Installer"
