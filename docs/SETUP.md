# Detailed setup

For downloads and a quick start, see the [README](../README.md).

## Set up on macOS

The Mac app needs macOS 14 or later. Download the DMG for your Mac (arm64 for Apple silicon, x86_64 for Intel) from the [latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest), open it and drag **Photos Backup** to Applications. The app is signed with the project's own certificate, not one from Apple, and is not notarized: if macOS blocks it, choose **System Settings > Privacy & Security > Open Anyway** after checking that you trust the download.

1. Open **Photos Backup.app** and follow the welcome guide. Grant Photos access so the app can read the library and albums you want to back up.
2. Choose **All Photos** for the whole library, or select albums in **Albums**. You can change the selection later. Photos kept only in iCloud are downloaded by Photos when the app exports them.
3. Choose **Sign In with Google**. Sign in on Google's page inside the app and complete the consent step. Photos Backup stores the resulting credential in your macOS login Keychain.
4. Choose **Back Up Now** in the window, or **Back Up Mac** in the menu bar panel. The menu bar shows progress, and **Activity** shows recent runs and failed items. Leave the app running for automatic backups; **Settings > General > Open at login** can start it when you sign in to your Mac.

Automatic backups are on by default after the welcome guide. They run when the library changes, at launch, after wake, and periodically. **Settings > General > When** can instead run them every 3, 6 or 12 hours, or once a day at a time you save; a timed backup starts while the app is running, and one that came due after **Quit** starts when you next open it ([details](REFERENCE.md)). You can pause, stop, or retry failed items. The app reads Apple Photos and uploads copies; a backup never deletes media from your Mac or Google Photos ([Replicate](REPLICATE.md) can move items to the Google Photos trash after you confirm). Edited photos can be uploaded again, so Google Photos may contain both versions.

## Automatic backups on Windows

The [Windows guide](../Windows/README.md#set-up-and-back-up) covers the first
backup. To have the app back up by itself, turn on **Settings > Automatic
backups > Back up automatically**; it is off until you do. Chosen folders then
back up when they change, after the PC wakes and every 30 minutes, or at the
times you choose under **When**, and closing the window keeps the app in the
notification area. Turn on **Open at sign-in**
to have it start with Windows. The same page chooses when uploads wait (metered
network, battery, battery saver) and which notifications you get. Details are in
the [reference](REFERENCE.md#automatic-backups-on-windows).

## iCloud Photos backup

The macOS and Windows apps include an iCloud Photos source. You do not need to be signed in to iCloud in macOS System Settings or have iCloud for Windows installed.

1. Connect your destination Google account in the app.
2. Open **iCloud Photos**, enter your Apple Account, and follow the sign-in prompts. Enter your password in the app and complete Apple's verification code prompt when requested. Use a trusted-device code, or select a masked trusted phone number and choose **Send Text Message** for SMS verification.
3. Once connected, start the iCloud backup. Keep the app open while it downloads originals and uploads them to Google Photos. Use the source's pause/resume controls to continue an interrupted transfer. iCloud backups are started manually; the existing automatic Photos Library schedule does not run this source.
4. If the session expires, return to **iCloud Photos** and sign in again. A previous desktop iCloud or `icloudpd` sign-in does not guarantee that this app has a usable session.

The sign-in flow supports Apple two-factor authentication. Legacy two-step verification accounts are not supported; the app explains this instead of repeatedly asking for a code.

Direct iCloud access depends on Apple's web access being available. Accounts with Advanced Data Protection may not support this provider. The app does not change your account's protection settings. If web access is unavailable, use the macOS Photos Library source or download originals using Apple's tools and back up a local folder on Windows.

The macOS menu bar has a separate **iCloud Photos** card with progress and start/pause/resume controls. **Back Up Mac** remains the action for local Mac sources.

Apple session material is stored in macOS Keychain or encrypted with Windows DPAPI. Passwords and verification codes are passed to the bundled helper through a pipe and are not saved by the form. The helper uses a private temporary cookie directory while running; a forced termination can leave it until the next helper launch cleans it up.

A backup copies media and keeps the iCloud originals; the only exception is the experimental reclaim below. Upload completion alone is not a safe basis for reclaiming iCloud storage.

### Verified iCloud reclaim (experimental, since v0.5.0)

iCloud backup stays copy-only by default, on the Mac and Windows alike. Reclaim is a separate, opt-in action: review a manual preview, or explicitly confirm an automatic run of no more than 100 assets. Before an asset is moved, the app freshly downloads every original component from iCloud, reads the uploaded original back from Google Photos, and compares SHA-256 hashes and byte counts. A changed source, failed verification, or uncertain deletion leaves the source retained.

A successful reclaim moves the item to **Recently Deleted**; it does not permanently purge it, guarantee immediate iCloud storage recovery, or avoid propagation to devices sharing that iCloud Photos library. Review the preview and Recently Deleted consequence carefully. Validation of synthetic iCloud reclaim synchronization is still pending.

### Connected devices (since v0.5.0)

On macOS, an unlocked and trusted iPhone or camera can supply selected originals through Image Capture/DCIM. This imports files that the connected device exposes; it does not browse PhotoKit albums or cloud-only items. The import path copies originals and retains the device source, unless you switch on **Remove verified originals from this device after backup** (off by default, confirmed each time; that removal has not been run on a real device). A disposable iPhone HEIC passed the complete import path and SHA-256 verification against a fresh Google original download on 16 October 2026. The source was retained; companion-file behavior was not validated.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="icloud-setup-dark.png">
  <img src="icloud-setup-light.png" alt="iCloud Photos setup with Apple Account sign-in and backup-only guidance, using synthetic data">
</picture>

The shared provider replaces the earlier iCloud-to-Google-Photos pipeline, using [iCloud Photos Downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader) for iCloud access and this app's existing Google uploader.


## Automatic backups on Android

1. Connect your account and add the folders to keep backed up with **Device folders** on the Backup tab. New items in such a folder go into its Google Photos album, including for anyone you share that album with.
2. In **Settings > Automatic backups**, switch on **Back up automatically** and allow notifications when Android asks.
3. Choose **When** (**Through the day** by default, or every 3, 6 or 12 hours, or once a day at a time you pick) and the conditions. **Wi-Fi only** and **Pause when the battery is low** start on.
4. For long backups in the background, choose **Open app settings** in the same card and set battery use to **Unrestricted**. Without it Android ends each run after about ten minutes and the rest continues later.

See [Automatic backups](../Android/README.md#automatic-backups) for what starts a run and what stops one.

## Updating

The Mac, Windows and Android apps look for a newer version when you open them, at most once a day, and offer it in a banner with **What's New**, **Update** and **Later**. Nothing installs until you press **Update**. **Check for Updates** asks at once, and **Check for updates automatically** beside it turns the daily check off (Mac: **Settings > Advanced** or the app menu; Windows: **Settings > About**; Android: **Settings > About your connection**). Only stable releases are offered. Details, and what an update cannot promise, are in the [reference](REFERENCE.md#updating).

## More help

- [Windows setup](../Windows/README.md#set-up-and-back-up)
- [Android setup and builds](../Android/README.md)
- [iPhone and iPad setup and builds](../iOS/README.md)
- [Messages, automation and settings](REFERENCE.md)
- [Project credits](../ACKNOWLEDGEMENTS.md)
