# Photos Backup

<p align="center"><picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/app-icon-dark.png">
  <img src="docs/app-icon.png" width="112" height="112" alt="Photos Backup app icon">
</picture></p>

Native apps for macOS, Windows, Android and iOS that copy your photos and videos to Google Photos, at original quality by default. You choose what goes up.

**Unofficial.** The apps upload through Google Photos' mobile API, which Google never published, using [gpmc](https://github.com/xob0t/gpmc) (the iOS app speaks the same protocol in Swift for backups). Original-quality uploads made this way currently do not count against your Google storage, and Google can change that or stop accepting them at any time. A [16 October 2026 check](https://github.com/ayush5harma/google-photos-backup/releases/download/v0.4.0/live-validation.md) saw this with a few files; [test your own account](https://ayush5harma.github.io/google-photos-backup/faq.html#storage).

[Website](https://ayush5harma.github.io/google-photos-backup/) · [Features by platform](https://ayush5harma.github.io/google-photos-backup/#compare) · [Download](https://github.com/ayush5harma/google-photos-backup/releases/latest) · [Reference](docs/REFERENCE.md) · [Changelog](CHANGELOG.md)

## Platforms

Files are on the [latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest), with `SHA256SUMS.txt` to check them; `<v>` is the version.

| | macOS | Windows | Android | iPhone and iPad |
| --- | --- | --- | --- | --- |
| Needs | macOS 14+, Apple silicon or Intel | x64: Windows 10 1809+; ARM64: Windows 11 | Android 8+, arm64 or x86_64 | iOS or iPadOS 17+, and a signing tool |
| Download | `Photos-Backup-<v>-macOS-arm64.dmg` or `-x86_64.dmg` | `Google-Photos-Backup-<v>-Windows-x64-Setup.exe` or `-arm64-` | `Photos-Backup-<v>-Android.apk` | `Photos-Backup-<v>-iOS.ipa` (unsigned) |
| Backs up | Photos library or albums, picked photos, iCloud Photos, Messages media, connected iPhone or camera | Folders, iCloud Photos, connected phone or camera | Picked photos and videos, device folders | Photos library or albums, picked photos |
| WhatsApp chats, one album each | No | No | No | From 0.14.0, from a [data folder that shows in Files](iOS/README.md#whatsapp); archived once in the album, unless turned off |
| Google Photos albums | From your albums | Optional, one per folder | One per device folder | From your albums |
| Several Google accounts | Yes, side by side | Yes, side by side | Yes, in turn | Yes, side by side |
| Replicate | Yes | Yes | Yes | Yes, with the app kept open |
| Automatic backups | On after the welcome guide | Opt-in | Opt-in | On after the welcome guide, when iOS allows |
| Asks before adding more than 25 photos to an existing album | Yes | No | Automatic backups only | Yes |
| Messages archive | Yes | No | No | No |
| Timed backup with the app closed | No, runs when next opened | Yes, while signed in to Windows | Yes | When iOS allows |
| Shortcuts | `photosbackup://` links | No | No | **Back Up Photos** action and links |
| Diagnostic report | Yes | No | No | Yes |
| Updates | In the app | In the app | In the app | Through [Eider](https://github.com/ayush5harma/eider) or your signing tool |
| Run against a real account | Backup and Replicate | Backup, 16 October 2026 | Backup, 16 October 2026 | Backup, 29 December 2026 |

The Windows app is installed as **Google Photos Backup**. Several accounts, Replicate and automatic backups on Windows and Android are tested on synthetic data only, and no Android version since 0.10.0 has been taken through a backup, Replicate or an automatic backup on a phone. The iOS app, WhatsApp included, is tested in the iOS Simulator against a fake Google, and has not read a real WhatsApp folder on a device; 0.13.1, signed with a development certificate and installed from a Mac, opened on one iPad and Replicate's engine started there; no device has run it with a real Google account.

## Install

Back up a little first and check it in Google Photos.

**Mac** ([setup guide](docs/SETUP.md))

1. Open the DMG and drag **Photos Backup** to Applications.
2. The app is not notarized. If macOS blocks it, choose **System Settings > Privacy & Security > Open Anyway**.
3. Follow the welcome guide, then choose **Back Up Now**.

**Windows** ([Windows guide](Windows/README.md), with requirements)

1. Run the `Setup.exe` for your PC. It is unsigned: choose **More info > Run anyway**.
2. In **Settings**, choose **Sign in with Google**.
3. Add folders under **Folders**, then choose **Back Up Now** on **Overview**.

**Android** ([Android guide](Android/README.md))

1. Open the APK on the phone and allow that app to install it.
2. Tap **Connect Google Photos** and sign in.
3. Use **Select media** or **Device folders**, then tap **Start backup**.

**iPhone and iPad** ([iOS guide](iOS/README.md))

1. Install [Eider for iOS](https://github.com/ayush5harma/eider#eider-for-ios) and add your signing certificate.
2. Add this source in Eider's **Sources**, then install **Photos Backup** from **Browse**:

   ```
   https://ayush5harma.github.io/google-photos-backup/apps.json
   ```

Other signing tools can be used. Installing through Eider or any other signing app has not yet been run on a device with this app.

## What it does

- Uploads at **Original quality** by default. Storage saver, and Original quality that counts against your storage, are options.
- Asks Google for each file's hash first, so a repeated or interrupted backup does not upload the same bytes twice.
- Uploads several files at once (up to 32 on Mac and Windows; 8 per account on Android and iOS), retries passing errors (on Android a failed upload goes again on the next run) and eases off when Google asks it to slow down.
- Automatic backups run through the day, every 3, 6 or 12 hours, or once a day at a time you pick (**When**), and can wait for a suitable network and power. On iPhone and iPad the system decides the actual moment; there is also a **Back Up Photos** action for Shortcuts.
- A backup does not put back photos you remove from a Google album.
- **[Replicate](docs/REPLICATE.md)** makes your other Google accounts match one reference account (photos, albums, archive and favourites), after a preview.

A backup never deletes from your device or from Google Photos. Three features can remove things, and all ask first: Replicate can move photos on a target account to the Google Photos trash; the experimental iCloud clean-up (Mac and Windows, off by default) can move items to iCloud Recently Deleted; and on the Mac, **Remove verified originals from this device after backup** (Connected device, off by default) deletes them from a plugged-in iPhone or camera; that removal has not been run on a real device.

From the Photos library, Live Photos upload as their still image only (the iCloud source also sends the motion, as a separate video), the Mac and iOS apps skip shared albums, and the iCloud source may not work with Advanced Data Protection. See [what is not done yet](docs/REFERENCE.md#not-done-yet).

[Updates](docs/REFERENCE.md#updating) install only when you press **Update**. The Mac, Windows and Android apps look for a newer version when you open them, at most once a day, and show what's new in it; one switch turns that off. The apps, and Eider, check each download against its published SHA-256 before installing it.

### By app

- **[Mac](https://ayush5harma.github.io/google-photos-backup/mac.html#features):** window and menu bar panel, smart and own albums, **Choose Photos**, iCloud Photos, Messages media, an album for each Messages conversation you choose, a local Messages archive, connected-device import, open at login, shortcuts and links, welcome guide, diagnostic report.
- **[Windows](https://ayush5harma.github.io/google-photos-backup/windows.html#features):** folders with an optional album each, iCloud Photos, connected phones and cameras (and Android over adb), a notification-area icon, a scheduled task for timed backups, open at sign-in.
- **[Android](https://ayush5harma.github.io/google-photos-backup/android.html#features):** picked media and watched device folders, background backups that survive a restart, progress notification, sends each photo's capture time.
- **[iPhone and iPad](https://ayush5harma.github.io/google-photos-backup/ios.html#features):** smart and own albums, **Choose Photos**, [WhatsApp chats](iOS/README.md#whatsapp), background backup, a Shortcuts action, history and diagnostic report, a two-column iPad layout.

The apps are in English only, and none has a Home Screen widget.

## Screenshots

Made-up demo data. The Windows, Android and iPhone images predate the Replicate tab, and the Android one also the floating bottom bar.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/accounts-overview-dark.png">
  <img src="docs/accounts-overview-light.png" alt="Mac app backing up to three Google accounts at once, each with its own count">
</picture>

| Mac | Windows | Android | iPhone |
| --- | --- | --- | --- |
| <img src="docs/menu-bar-panel-light.png" width="200" alt="Mac menu bar panel with everything backed up"> | <img src="docs/windows-overview.png" width="300" alt="Windows overview during a backup, with speed and uploads at a time"> | <img src="docs/android-overview-dark.png" width="130" alt="Android backup screen in dark mode"> | <img src="docs/ios-overview-light.png" width="130" alt="iPhone app backing up to two Google accounts while a third waits"> |

## Build from source

The Mac app needs macOS 14+, Xcode 26+ and [uv](https://docs.astral.sh/uv/):

```sh
git clone https://github.com/ayush5harma/google-photos-backup.git
cd google-photos-backup
scripts/build-app.sh                              # builds "build/Photos Backup.app"
swift test                                        # app tests
python3 -B -m unittest discover -s Bridge/tests   # uploader tests, against a fake Google
```

For the other apps see the [Windows](Windows/README.md#build-on-windows), [Android](Android/README.md#build) and [iOS](iOS/README.md#build-from-source) guides. [CONTRIBUTING.md](CONTRIBUTING.md) covers tests and pull requests, [ARCHITECTURE.md](docs/ARCHITECTURE.md) how the pieces fit, and the [code of conduct](CODE_OF_CONDUCT.md) applies to everyone taking part.

## Privacy and safety

- Your Google sign-in stays on your device (macOS or iOS Keychain, Windows DPAPI, or an Android Keystore key). It works like a password: never paste it into an issue or a log.
- There is no project server and no analytics. Your media goes to the Google accounts you sign in to. The iCloud source also talks to Apple, and GitHub is contacted to look for an update: when you ask, and, unless you turn off **Check for updates automatically**, when you open the app (at most once a day, or at each start while an update is waiting).
- History, logs and the Messages archive stay on your device; a synced folder would sync the archive. Read a diagnostic report before you share it.

[What leaves your device](https://ayush5harma.github.io/google-photos-backup/privacy.html) has the details. Report security problems privately, as [SECURITY.md](SECURITY.md) describes.

## Licence and credits

[MIT licensed](LICENSE); the projects it builds on keep their own licences. Photos Backup exists because of [gpmc](https://github.com/xob0t/gpmc) and [gotohp](https://github.com/xob0t/gotohp) by **xob0t**, [iCloud Photos Downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader), [PhotosBackup](https://github.com/g8row/PhotosBackup) by **g8row** for the iOS techniques, and everything listed in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).
