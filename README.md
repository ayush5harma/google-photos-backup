# Photos Backup

<p align="center"><picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/app-icon-dark.png">
  <img src="docs/app-icon.png" width="112" height="112" alt="Photos Backup app icon">
</picture></p>

Photos Backup is a native app for macOS, Windows, Android and iOS that copies your photos and videos to Google Photos at original quality. It is for people who want a backup they control: you choose the albums, folders or files, and the app never deletes anything from your device or from Google Photos.

It is unofficial. It uploads through [gpmc](https://github.com/xob0t/gpmc), a client for Google Photos' mobile API, which Google never published (the iOS app speaks the same protocol in Swift). Today, original-quality uploads made this way do not count against your Google storage. That works now and may stop: Google can change it at any time, so treat it as a bonus and not a promise. A small check on 16 October 2026 ([report](https://github.com/ayush5harma/google-photos-backup/releases/download/v0.4.0/live-validation.md)) saw a photo and a video from each app upload at original quality without using account storage and download back with matching hashes; to test your own account, see the [FAQ](https://ayush5harma.github.io/google-photos-backup/faq.html#storage).

[Website](https://ayush5harma.github.io/google-photos-backup/) · [Download](https://github.com/ayush5harma/google-photos-backup/releases/latest) · [Setup guide](docs/SETUP.md) · [Reference](docs/REFERENCE.md) · [Changelog](CHANGELOG.md) · [Credits](ACKNOWLEDGEMENTS.md)

## Download

Get the file for your system from the [latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest). `<v>` is the version number.

| Platform | Needs | File |
| --- | --- | --- |
| Mac with Apple silicon | macOS 14 or later | `Photos-Backup-<v>-macOS-arm64.dmg` |
| Mac with an Intel processor | macOS 14 or later | `Photos-Backup-<v>-macOS-x86_64.dmg` |
| Windows PC, Intel or AMD | Windows 10 (1809) or later | `Google-Photos-Backup-<v>-Windows-x64-Setup.exe` |
| Windows PC, ARM | Windows 11 | `Google-Photos-Backup-<v>-Windows-arm64-Setup.exe` |
| Android phone or tablet | Android 8 or later | `Photos-Backup-<v>-Android.apk` |
| iPhone or iPad | iOS 17 or later, and a signing tool such as [Eider](https://github.com/ayush5harma/eider) | `Photos-Backup-<v>-iOS.ipa`, unsigned |

Each release has a `SHA256SUMS.txt` to check your download against. The Android version can trail the desktop one; take the APK from the newest release that has one. Not sure which Windows file you need? See **Settings > System > About > System type**.

## First run

Start with a small backup, then check the result in Google Photos (quality and storage) before you back up everything.

### Mac

1. Open the DMG, drag **Photos Backup** to Applications and open it.
2. The app is not notarized by Apple. If macOS blocks it, go to **System Settings > Privacy & Security** and choose **Open Anyway**.
3. Follow the welcome guide: allow Photos access, sign in with Google, and choose **All Photos** or some albums.
4. Choose **Back Up Now**. Automatic backups are on once the guide is done; turn them off in **Settings > General**.

### Windows

1. Run the `Setup.exe` for your PC. It is unsigned, so SmartScreen warns: choose **More info > Run anyway**. It installs for your Windows account only.
2. In **Settings**, choose **Sign in with Google**. This needs the Microsoft Edge WebView2 Runtime; the [Windows guide](Windows/README.md) lists the requirements.
3. In **Folders**, add the folders you want. Subfolders are included.
4. Choose **Back Up Now** on **Overview** and keep the app open while it runs.
5. Optionally, turn on **Settings > Automatic backups**; the app then stays in the notification area and backs the folders up by itself.

### Android

1. Download the APK on your phone and open it. If Android asks, allow your browser or file manager to install apps.
2. Tap **Connect Google Photos** and sign in.
3. Tap **Select media** to pick photos and videos, or **Device folders** to back up whole folders.
4. Tap **Start backup**. Nothing uploads until you start it, unless you switch on **Settings > Automatic backups** (not in the 0.6.4 APK).

### iPhone and iPad

The app is not in the App Store. The IPA is unsigned, and iOS installs it only after it is signed with a certificate of your own. [Eider](https://github.com/ayush5harma/eider), a sibling project, signs and installs it on the device and then offers each new version.

1. Install [Eider for iOS](https://github.com/ayush5harma/eider#eider-for-ios) and add your signing certificate in it.
2. In Eider, open **Sources** and add this address (or open the [iPhone and iPad page](https://ayush5harma.github.io/google-photos-backup/ios.html#install) on the device and tap the link there):

   ```
   https://ayush5harma.github.io/google-photos-backup/apps.json
   ```
3. Open **Photos Backup** in Eider's **Browse** and tap **Install**.
4. In Photos Backup, follow the welcome guide: allow Photos access, sign in with Google, choose **All Photos** or some albums, then tap **Back Up Now**.

The iOS app is new. It passes its end-to-end test in the iOS Simulator against a fake Google server, but it has not yet been run on a phone or with a real Google account, so start with a small album. Any other signing tool works with the IPA from the release, and the source is in the AltStore format. See the [iOS guide](iOS/README.md).

## What it does

- Uploads at **Original quality** by default; Storage saver, and Original quality that counts against your storage, are options.
- Makes copies only. The one exception is the opt-in, experimental iCloud clean-up described in the [reference](docs/REFERENCE.md).
- Skips anything Google already has, so an interrupted or repeated backup never uploads the same file twice.
- Uploads several files at once, either at a level it finds itself (up to 32 on Mac and Windows, 8 on Android and on iOS for each account) or a number you choose, retries passing errors, and waits when Google asks it to slow down.
- **Mac:** your Photos library or chosen albums, recreated as Google Photos albums with the same names; several Google accounts at once; photos and videos from Messages and an optional readable archive of your conversations; iCloud Photos; connected iPhones and cameras; automatic backups; a menu bar panel; `photosbackup://` links for Shortcuts.
- **Replicate, in every app:** pick one Google account as the reference and the app brings your other signed-in accounts in line with it: the same photos, albums, archive and favourites, copied at Original quality. It previews first and removes nothing without your confirmation. The Mac app has run against real accounts with one reference and three targets (December 2026); the Windows, Android and iOS ones have not been run on a real PC, phone or account yet, and on an iPhone or iPad the app has to stay open while a run is going. See [docs/REPLICATE.md](docs/REPLICATE.md) for what is not measured yet.
- **Windows:** the folders you choose, with an optional album per folder; iCloud Photos; import from connected phones and cameras; opt-in automatic backups with a notification-area icon; pause, resume and stop.
- **Android:** photos and videos you pick with Android's photo picker, or device folders mirrored as albums; opt-in automatic backups that look for new items in those folders and can wait for Wi-Fi and charging (not yet run on a device).
- **iPhone and iPad:** your Photos library or chosen albums, mirrored as Google Photos albums; several Google accounts at once; automatic backups when iOS gives the app time, which can wait for Wi-Fi and charging; a started backup keeps going in the background on iOS 26 and later.
- **Albums are safe:** photos you remove from a Google album are never put back, and the Mac app, like Android's automatic backups, waits for you when more than 25 would be added to an existing one.

Not supported yet: Live Photos upload as their still image only, shared albums are skipped on the Mac, and iCloud may not work with Advanced Data Protection. The [reference](docs/REFERENCE.md#not-done-yet) has the full list.

## Updating

**Check for Updates** is in Settings on the Mac, Windows and Android apps: on the Mac in **Settings > Advanced** or the app menu, on Windows in **Settings > About**, on Android under **Settings > About your connection**. It is manual: nothing contacts GitHub until you ask. Only stable releases are offered, never previews.

The download is taken from this project's GitHub release, checked against the SHA-256 that GitHub lists for it, and then installed:

- **Mac:** the app is swapped and reopened, and the old copy goes to the Trash.
- **Windows:** the installer runs without its wizard pages and the app reopens.
- **Android:** the APK goes to Android's own installer, which asks first. Allow **Install unknown apps** for Photos Backup once.
- **iPhone and iPad:** the app cannot replace itself, so the update comes through Eider: its **Updates** tab shows a new version once this project's source lists it, checks the IPA against the SHA-256 recorded in the source, and signs and installs it over the old one. Not yet run on a device.

An update is refused while a backup runs; on Windows an automatic one is stopped for it. Limits: Mac releases are not signed with an Apple developer certificate, so after an update macOS may ask again for Photos and keychain access, and a Windows portable ZIP copy becomes the per-user install when it updates. The checksum is the one GitHub publishes, so it is the same trust as downloading from the release page yourself. Details: [Updating](docs/REFERENCE.md#updating).

## Privacy and safety

- **Your sign-in stays on your device**, in the macOS or iOS Keychain, encrypted with Windows DPAPI, or encrypted with an Android Keystore key. On Mac and Windows it reaches the uploader through a pipe, never on a command line. It works like a password: never paste it into an issue or a log.
- **Your media goes only to your Google account.** The iCloud source also talks to Apple. GitHub is contacted only when you check for an update. There are no analytics.
- **History and logs stay on your device.** On the Mac they have tokens, email addresses, phone numbers and your user name removed, but read a diagnostic report before you share it.
- **The Messages archive is a private local folder.** The app never uploads it, but if you put it in a synced folder, it syncs.
- Found a security problem? See [SECURITY.md](SECURITY.md) and report it privately.

On sign-in: the app shows Google's own sign-in page, takes the single-use cookie Google sets, and exchanges it for a token, following [gotohp](https://github.com/xob0t/gotohp). [How it works](https://ayush5harma.github.io/google-photos-backup/how-it-works.html) has the steps.

## Screenshots

These show made-up demo data.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/accounts-overview-dark.png">
  <img src="docs/accounts-overview-light.png" alt="Mac app backing up to three Google accounts at once, each with its own count">
</picture>

| Mac | Windows | Android | iPhone |
| --- | --- | --- | --- |
| <img src="docs/menu-bar-panel-light.png" width="200" alt="Mac menu bar panel with everything backed up"> | <img src="docs/windows-overview.png" width="300" alt="Windows overview during a backup, with speed and uploads at a time"> | <img src="docs/android-overview-dark.png" width="130" alt="Android backup screen in dark mode"> | <img src="docs/ios-overview-light.png" width="130" alt="iPhone app backing up to three Google accounts at once"> |

## Build from source

On a Mac with macOS 14 or later, Xcode 26 or later and [uv](https://docs.astral.sh/uv/):

```sh
git clone https://github.com/ayush5harma/google-photos-backup.git
cd google-photos-backup
scripts/build-app.sh                              # builds "build/Photos Backup.app"
swift test                                        # app tests
python3 -B -m unittest discover -s Bridge/tests   # uploader tests, against a fake Google
```

The [Windows guide](Windows/README.md#build-on-windows), the [Android guide](Android/README.md#build) and the [iOS guide](iOS/README.md#build-from-source) cover the other apps. [CONTRIBUTING.md](CONTRIBUTING.md) explains the test layers and how to contribute, and [ARCHITECTURE.md](docs/ARCHITECTURE.md) shows how the pieces fit. The website is built with `python3 scripts/build-site.py`.

## Credits

Made possible by [gpmc](https://github.com/xob0t/gpmc) and [gotohp](https://github.com/xob0t/gotohp) by **xob0t**, [iCloud Photos Downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader), [PhotosBackup](https://github.com/g8row/PhotosBackup) by **g8row** for the iOS techniques, and the projects listed in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).

## Licence

Photos Backup is [MIT licensed](LICENSE). The projects it builds on keep their own licences.
