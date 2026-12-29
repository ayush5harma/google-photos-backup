# Google Photos Backup for Windows

A native WinUI 3 app for backing up selected photo and video folders to Google Photos. It uses Windows App SDK, .NET, and the shared pinned [gpmc](https://github.com/xob0t/gpmc) uploader.

It is an unsigned preview release. Google Photos access uses an unofficial API, so Google can change authentication, uploads, or storage accounting at any time.

## Download

The installers are on the [latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest). Choose your native architecture under **Settings > System > About > System type**:

| System | Per-user installer |
| --- | --- |
| ARM64 | `Google-Photos-Backup-<version>-Windows-arm64-Setup.exe` |
| Intel or AMD x64 | `Google-Photos-Backup-<version>-Windows-x64-Setup.exe` |

The installer is unsigned, so SmartScreen may warn: choose **More info > Run anyway**. Run `Setup.exe` to install under your account's `%LOCALAPPDATA%\Programs\Google Photos Backup`; uninstall through Windows Settings. Uninstalling keeps settings, history and the encrypted sign-ins in `%LOCALAPPDATA%\GooglePhotosBackup`; **Remove** each account first to delete its sign-in. The installer includes .NET, Windows App SDK, native Python, and backup providers. Verify downloads with the release's `SHA256SUMS.txt`.

The x64 build targets Windows 10 version 1809 or later; for ARM64 use Windows 11, the only Windows the ARM64 build has been run on. Windows 11 also gives the native Mica appearance. ARM64 packages contain native ARM64 app and provider binaries. Google sign-in requires Microsoft Edge WebView2 Runtime. Follow Microsoft's [Windows App SDK runtime prerequisites](https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/deployment-architecture), including the Visual C++ Redistributable for your package's architecture (x64 or ARM64). A clean installation without that redistributable has not been tested. The app and installer are unsigned, so Windows may warn when opening them; inspect the source and build provenance before trusting a preview.

## Updating

**Settings > About** shows the version you are running. When the app is opened or its window is activated, it asks GitHub for the newest stable release if the last automatic check was more than 24 hours ago (an hour after a failed one, which shows nothing). Turn off **Check for updates automatically** there and nothing contacts GitHub until you press **Check for Updates**. The app also makes no automatic check when its settings file exists but cannot be read, because it cannot know whether you had turned it off. A start into the notification area checks nothing until you open the window.

A newer version is offered in a banner at the top of the window. **What's new** shows, as plain formatted text, the notes of every stable release the update brings, with **Open release page**, and offers **Skip this version**, which hides the offer until there is a newer one (**Check for Updates** still shows it). Long notes are cut after 20,000 characters or 2,000 lines; the releases page has the rest, and **Open release page** then opens that list. **Later** hides the banner until you next start the app, or until a daily check finds the update again, whichever comes first. Skipping wins over both. **Update** (or **Update and Restart** in Settings) downloads the installer for your architecture, checks it, runs it, and opens the app again when it finishes. Nothing is downloaded or installed until you press it. Previews and drafts are never offered.

The installer is downloaded over up to eight connections, because GitHub's download host limits how fast each one is. An interrupted download continues where it stopped the next time you press **Update**; what it received stays in your temporary folder, and after a week the next update check removes it.

While a newer version is known and not skipped, starting the app looks it up again even within the 24 hours, so that the banner comes back.

The update is refused while a backup or another long job is running: wait for it to finish, or stop it, then update. An automatic backup is stopped for the update instead. Your settings, history and sign-in are kept.

The installer is unsigned, so SmartScreen may ask before it runs. Before running it the app compares the download's SHA-256 with the checksum GitHub lists for that release asset; if they differ it deletes the file and installs nothing. That is the same trust as downloading the installer from the release page yourself and comparing the checksum by hand, with no separate signature behind it. If a release has no installer the app can verify, it offers only the release page.

## A look at the preview

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../docs/windows-overview-dark.png">
  <img src="../docs/windows-overview.png" alt="Native WinUI 3 backup overview">
</picture>

This is the actual WinUI window with synthetic data, rendered by the 0.6.4 ARM64 build in a Windows 11 virtual machine, so it predates the Replicate page. The fixture uses an opaque theme background so Mica transparency is readable in a PNG; the normal app retains its system backdrop.

## Compact navigation

![Collapsed Windows navigation with labeled tooltips and native icons](../docs/windows-navigation-collapsed.png)

The hamburger button switches between labeled navigation and a compact icon rail. Hover an icon for its label; reopening restores the full labels. This screenshot uses synthetic data from the fixed preview build.

## Set up and back up

1. Open **Settings** and choose **Sign in with Google**. Complete Google's sign-in in the embedded window. The app checks the resulting credential before saving it, encrypted with Windows DPAPI for your Windows account. **Add account** repeats this for [another account](#several-google-accounts).
2. Open **Folders** and add the photo or video folders you want to back up. Subfolders are scanned too. It takes JPEG, PNG, HEIC, HEIF, GIF, WebP, TIFF, BMP and AVIF pictures and MP4, MOV, M4V, AVI, MKV and 3GP videos. Nested symbolic links and reparse points are skipped; select a real folder as the root. An unreadable source stops the scan rather than reporting a successful backup.
3. Choose your upload quality in **Settings**. Original quality uses gpmc's Pixel XL mode. Google determines storage accounting; verify your account after a small initial backup. A finite test is not a guarantee of unlimited storage.
4. **Create Google Photos albums for folders** in **Settings** is on by default: each selected root folder becomes an album in Google Photos. Turn it off if you do not want that.
5. Open **Overview** and start a backup. Keep the app open. You can pause between batches, resume, or stop the run. **Activity** shows completed runs and failure counts.
6. Optionally, turn on [automatic backups](#automatic-backups).

### Automatic backups

**Settings > Automatic backups > Back up automatically** is off until you turn it on. Chosen folders then back up when they change, after your PC wakes and every 30 minutes, by the same run as **Back Up Now**. Closing the window keeps the app in the notification area (next to the clock), whose menu has **Back up now**, **Pause**, **Open** and **Quit**. **Open at sign-in**, also off by default, starts it there when you sign in to Windows; the uninstaller removes that entry.

**When** chooses the times. **Through the day**, the default, is what is described above. With **Every 3 hours**, **Every 6 hours**, **Every 12 hours** or **Once a day at** a time you confirm, a backup starts only when one is due. New photos wait for it, a time that passes while the PC is off, asleep or paused is made up once, and **Back Up Now** never waits. A backup cut off by shutting down continues at the next time.

For these timed choices only, the app adds a task to Windows Task Scheduler, in a folder named **Photos Backup**, so that a backup also happens after **Quit**, or when you have not opened the app since signing in: it starts the app next to the clock. You have to be signed in to Windows for it to run, and Windows may start it a little late. The task is removed when you choose **Through the day** or turn automatic backups off, and by the uninstaller; do one of the first two before deleting a copy you run from a build ZIP. Windows cannot schedule a start of a copy whose folder path holds two `%` signs, and the app says so.

If `settings.json` cannot be read, the app opens its window (also when Windows started it), says where the file is and writes nothing over it: changes last until you quit, device media cannot be added, and opening at sign-in and the scheduled task stay as they were. Open the app again. If it still cannot read the file, repair it, or press **Start With New Settings**: the old file is kept beside the new one under a dated name, device media that was waiting is set aside in the same way, and everything starts off, as on a new install, with nothing uploaded by the press.

Uploads wait on a metered network or with battery saver on, and, if you choose, on battery; the page says which is holding them. A backup that has to wait finishes its current batch first, and keeps accounts, Replicate and iCloud locked until it goes on or you cancel it. Notifications tell you what an automatic run backed up and when something needs you, without account names or file names. The rules are in the [reference](../docs/REFERENCE.md#automatic-backups-on-windows). Automatic backups have been compiled and checked by CI on synthetic data only; they have not yet run on a real PC with a real account.

### Several Google accounts

**Settings > Google accounts** lists every account with its connection status, **Check connection**, **Sign in again** and **Remove**. Adding an account never replaces one: signing in to a known address refreshes its sign-in, any other address is added after the ones there are, including one picked by mistake under **Sign in again**.

A folder backup goes to every included account at the same time, each with its own uploader, parallel uploads, retries, albums and record of what it has, so one account failing does not lose another's progress. **Overview** shows a line per account and **Activity** records each account's part of a run. **Pause**, **Resume** and **Cancel** act on the whole run.

An account you add next to another is not sent anything yet: turn on its **Include in backups** switch. A free Google account has 15 GB and there is no storage check, so with a quality that counts against storage, check the account's space first.

**Back up to** is **All accounts** (every one signed in now) or **Only the accounts I choose**. Turning a switch off while backups go to all of them switches to choosing, with the others kept, and so does adding an account, with the new one off. A removed account that signs in again comes back as it was when it was removed.

Media imported from a connected device and iCloud Photos go to the **primary** account only, the first one added, whether or not it is included. When the primary account is removed or another takes its place, device imports still waiting are dropped (import them again; the originals stay on the device) and iCloud Photos goes to the new primary. An earlier account that signs in again takes its old place, so it can become the primary again.

**Remove** stops backups to the account and deletes its sign-in from this PC. Photos already in Google Photos stay there, and its backup history is kept for when you sign in again; Replicate's pairing record between that account and the others is kept without album titles (content hashes, album ids and a short hash of each address), so adding the account again does not create its albums a second time. Accounts cannot be changed while a backup or Replicate is running.

### Replicate

The **Replicate** page works between Google accounts instead of from this PC: pick one account as the reference, and every other account that is included in backups and switched on is brought in line with it, with the same photos, albums, archive and favourite marks. **Preview** only reads. It shows per account what would be copied and changed; adding to an existing album of the same title and moving anything to the trash each need their own confirmation. **Replicate** then applies the plan and reads each account again to show what is left and any storage Google charged. Removals go to the Google Photos trash only.

Replicate and a backup never run at the same time. It has not yet run on Windows against a real account, so try it on one target first. The rules are in the [reference](../docs/REFERENCE.md#replicate-on-windows) and the [design](../docs/REPLICATE.md).

Only confirmed uploads enter the local resume state. A later run skips unchanged, confirmed files and retries pending files and album updates; edited files may upload again. Overlapping folder selections are deduplicated. A backup uploads copies and does not delete source files or Google Photos media. The exceptions are ones you confirm: [Replicate](#replicate) removals, and the opt-in [iCloud clean-up](#icloud-photos).

### Upload speed

A backup runs one uploader process per account for the whole run, so Python's start-up, the Google sign-in, and connections to Google are paid once rather than for every batch. In **Settings**, **Choose parallel uploads automatically** starts with 4 uploads at once and adds one each time a measurement (at least 24 MB and 4 seconds of uploads) shows that is at least 10% faster, never more than 32; if every upload adds the same speed, one more adds less than 10% past 10 at once, so expect the climb to stop around there unless the line is the limit sooner. One slower measurement is repeated before it ends the climb. When Google asks the app to slow down, it halves the number, and repeated server errors take one off; either holds for the rest of the backup. Turn it off to use exactly the number you choose for every batch; iCloud backups always choose automatically. **Items per batch** (5-100, default 50) sets how many files go in one request to the uploader. The run view shows the upload speed, the estimated time left, and how many uploads are going at once. Upload quality is never changed by these settings: Original quality always uses gpmc's Pixel XL mode.

This preview does not yet provide Windows Photos library integration or the macOS Messages features, and it adds new files to a folder's album without the review the Mac asks for above 25 photos.

## Windows verification

Both v0.4.0 installers passed native architecture CI. ARM64 was also installed and exercised in a Windows 11 ARM64 virtual machine. On 2026-10-16, a real Google sign-in and selected photo/video upload were checked against Google Photos: items reported Original quality and no account-storage use, downloaded originals matched source SHA-256 hashes, and mirrored albums kept their source name and contents. This is evidence for those fixtures, not a promise that future uploads have unlimited storage. See the [live validation report](https://github.com/ayush5harma/google-photos-backup/releases/download/v0.4.0/live-validation.md).

CI also verifies PE architecture, application version, provider imports, package relocation, and a silent installer installation with synthetic UI checks. It cannot cover every Windows configuration.

## Local data

Settings, history, and account-specific resume state are stored in `%LOCALAPPDATA%\GooglePhotosBackup`. **Open at sign-in** also adds one value, `GooglePhotosBackup`, to your account's `Run` registry key. `accounts.json` lists the account addresses and which ones backups go to. Each account's credential is a file of its own, encrypted with DPAPI `CurrentUser` and sent to the uploader through standard input, not command-line arguments. Removing an account deletes its credential. `Replicate\` holds one record per reference and target pair of what Replicate copied: content hashes, album ids and titles, and a short hash of each address; the titles are stripped when an account is removed. Account snapshots and plans, which include file names and album titles, are there only from Preview until the run ends. Deleting resume state can cause files to be reconsidered on the next run.

An install from before several accounts keeps its account: at the first start its `credential.bin` is moved to the account's own file, and its resume state is already filed by account, so nothing is uploaded again. An older version of the app no longer finds that sign-in and asks for it again.

Selected media and optional album names are sent to Google Photos using an unofficial API. Google may change authentication, upload behavior, and storage accounting. Read the repository's [privacy notes](../README.md#privacy-and-safety) and [credits](../ACKNOWLEDGEMENTS.md).

## Build on Windows

Use a native Windows x64 or ARM64 host with PowerShell 7, .NET 10 SDK, the Windows SDK and C++ build tools required by WinUI 3, [uv](https://docs.astral.sh/uv/), and [Inno Setup 6](https://jrsoftware.org/isinfo.php). Visual Studio with the WinUI application development workload supplies the native build tools. Build on the target architecture: the script refuses a mismatched host, and a missing native Python distribution or provider dependency fails the build. Run from the repository root:

```powershell
git clone https://github.com/ayush5harma/google-photos-backup.git
cd google-photos-backup
./scripts/build-windows.ps1 -Architecture x64
# On a native Windows ARM64 host:
./scripts/build-windows.ps1 -Architecture arm64
```

The script reads the release version from the root `VERSION` file, publishes the self-contained app, bundles native Python 3.13 and the backup providers, verifies native binaries and imports, and tests ZIP relocation and a silent installer installation. Output is the matching versioned `.zip` and `-Setup.exe` under `build/windows/`, with SHA-256 checksums and reports under `build/windows/verification/`. It finds `ISCC.exe` on `PATH` or in the standard Inno Setup 6 installation directories; pass `-InnoCompiler 'C:\path\to\ISCC.exe'` for another location. The smoke test uses synthetic content, checks an encrypted credential round trip, and captures the actual WinUI window without signing in or uploading anything.

Run the core and bridge tests separately:

```powershell
dotnet test Windows/GooglePhotosBackup.Core.Tests/GooglePhotosBackup.Core.Tests.csproj -c Release
uv run --no-project --python 3.13 python -B -m unittest discover -s Bridge/tests
```

## Connected phones and cameras

**Connected devices** lists the media of a phone or camera that Windows exposes as portable storage (DCIM), and of an Android phone you have paired with adb yourself (`adb.exe` must be on `PATH`; it is not bundled). You choose the files; a private copy is staged, 2 GB at most, and sent to the primary account. The originals stay on the device. A list shows at most 2,000 files. Importing through the window on physical Windows hardware has not been verified.

## iCloud Photos

The Windows preview includes an iCloud Photos source. Connect Google first, then open **iCloud Photos** and follow the Apple Account password and verification-code prompts. An iCloud for Windows installation or existing Windows iCloud sign-in is not required. Expired sessions return you to sign-in rather than silently reporting success.

With several Google accounts, iCloud Photos goes to the primary one. It is started by hand, always uploads at Original quality, and sends the motion part of a Live Photo as a separate video. A backup keeps the iCloud originals. An experimental clean-up, off by default, can move up to 100 items at a time to iCloud Recently Deleted after checking the Google copy byte for byte, once you have confirmed it. See [iCloud setup and limitations](../docs/SETUP.md#icloud-photos-backup).
