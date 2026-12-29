# Photos Backup for iOS

A native iPhone and iPad app that backs up the Photos albums you choose to
Google Photos, with the same design, settings and records as the Mac app. It
reuses the shared Swift core (`Sources/PhotosBackupCore`): accounts and their
backup records, the planner, the timeline and history, the diagnostic report,
`photosbackup://` links and the Google sign-in exchange.

<p>
  <img src="../docs/ios-overview-light.png" width="260" alt="Overview during a backup to two accounts">
  <img src="../docs/ios-albums-light.png" width="260" alt="Albums with All Photos and Favorites selected">
  <img src="../docs/ios-settings-dark.png" width="260" alt="Settings with three accounts, in dark mode">
</p>

The screenshots predate the Replicate tab and WhatsApp.

## What it does

- Backs up the albums you choose (All Photos, smart albums, your own albums)
  to one or several Google accounts at the same time, with up to 16 uploads at
  once for each account on Wi-Fi, 4 on mobile data or a hotspot and 8
  otherwise (Low Data Mode included). A change of network moves that limit for a
  backup already running. Each photo is exported from Photos once,
  three at a time, hashed, and sent to every account that needs it; Google is
  asked first whether it already has the bytes, uploads are committed 20 at a
  time, and nothing is recorded as backed up until Google returns a media key
  for it. Photos are prepared ahead while others upload, at most two batches
  or 1 GB, and an account waits for a slower one only once 1 GB is held for
  it. The Mac and Android use their own limits.
- While a run uploads, Overview shows the speed, and says when it is over
  mobile data.
- Recreates your own albums in Google Photos, adding new photos to them on
  later runs. Edited photos are uploaded again as edited (Settings > Backup).
- When more than 25 photos would go at once into a Google album that already
  exists, they are uploaded but not added to it until you answer: the Overview
  and Albums show **Add Them** and **Skip** for each album and account, as the
  Mac does, and the notification about it opens the Overview. Skip keeps those
  photos out of the album for good; photos added to the album later still go in.
- **Choose Photos** on the Overview backs up what you pick, once. It goes to
  the first account and to every account **Back up to** includes, into no
  album, and the album selection stays as it is. An item that is hidden, or
  outside a limited Photos selection (the system picker shows the whole
  library, the app does not), goes to the first account only, from the copy the
  picker hands over. A run started this way uploads the picks alone; picks made
  while a backup runs go first in it. Like Back Up Now, choosing photos goes
  ahead on cellular data or on battery, including for a backup that was waiting
  for those.
- **Replicate** copies photos, albums, archive state and favourites from one of
  your Google accounts (the reference) to the others, as the Mac app does
  ([docs/REPLICATE.md](../docs/REPLICATE.md#on-ios)). **Preview** only reads.
  Nothing is copied until you tap **Replicate**, albums that only match by title
  and removals each need their own confirmation, and each result says what was
  checked and what was not. Photos Backup has to stay open for the whole run,
  which can take 20 minutes or more, and it uses your network for every photo it
  copies, mobile data included. Replicate and backups never run at the same
  time. Its engine starts on a real iPad; no preview or run has been made on
  a device or against a real Google account.
- Pause, Resume, Stop and Retry Failed work as on the Mac. Google's "slow
  down" answers hold the account and the run carries on by itself.
- When to back up: Wi-Fi only, not in Low Data Mode, only while charging, not
  in Low Power Mode. Automatic backups wait while one holds and continue when
  it clears; Back Up Now in the app runs anyway. A `photosbackup://backup`
  link from Shortcuts or another app waits like an automatic backup (unlike
  the Mac, where a link runs at once), so a Shortcut never spends cellular
  data you chose to spare.
- Overview, Albums, Replicate, Activity and Settings, light and dark, iPhone and
  iPad (from iOS 18 an iPad's tab bar can turn into a sidebar). On a wide
  window, such as a full-screen iPad, pages use two columns, albums form a
  grid and Settings shows its list beside the open page. Sign-in on Google's own page; each account's
  sign-in stays in the Keychain on the device. A shareable diagnostic report
  with addresses and tokens removed. Notifications for finished automatic
  backups and for problems that need you, if you allow them: both switches in
  Settings > Notifications start on, and iOS asks when you finish the welcome
  guide, next press Back Up Now or allow it on that page. While iOS refuses,
  the switches show off and the page links to the Settings app.
- With Photos access limited to chosen photos, albums back up only those, and
  the app says so; Choose Photos still reaches the rest.

Backups upload through a native Swift client for Google Photos' mobile interface
(the same protocol as [gpmc](https://github.com/xob0t/gpmc), which the Mac app
uses). Replicate alone runs the Mac app's Replicate engine, which is Python,
inside the app.

## WhatsApp

**Settings > WhatsApp** is for backing up the photos and videos of the chats you
choose, one Google Photos album per chat, named "WhatsApp – <chat name>".
From version 0.14.0, iPhone and iPad only, and so far run only in the simulator
with a made-up folder (see [Tested, and not yet](#tested-and-not-yet)).

- You need a WhatsApp whose data folder shows in the Files app. The App Store
  WhatsApp's does not. Choose that folder, or the one that contains it.
- The app reads WhatsApp's list of chats and files: chat names, which message a
  file came with, its date and type, and whether a chat is hidden, archived or
  removed. It never reads message text. It works on a temporary copy of
  WhatsApp's database and changes nothing in the folder. A chat is remembered
  as a short hash, not by its number.
- Only the files of chats that are on are opened and read. For every other chat
  the app checks that each file is there, to count it, without opening it.
- **Chats** lists every chat with its own switch. All are off until you turn
  them on; **Include New Chats** turns on chats that appear later. Turning a
  chat on reads its files first, so its counts can then drop where the same
  file was there twice. Chat names are shown on that screen, and in the album
  names in Google Photos.
- Backed up: photos, videos and GIFs that are on the device. Skipped: voice
  messages, stickers, other documents, media WhatsApp never downloaded, and
  hidden and removed chats. Archived chats count like any other.
- A file sent in two chats is uploaded once and added to both albums. Turning a
  chat off stops new uploads and removes nothing.
- **Archive after adding to the album** (on unless you turn it off) keeps chat
  photos out of your main Google Photos view: once Google confirms an item is in
  its chat album, the app archives it, including ones filed by an earlier
  backup. An item Google Photos already had when the chat sent it, or one the
  app knows is also one of your Photos items, is left as it is. Turning the
  switch off unarchives nothing. Archiving never holds a backup up: if it is
  paused, stopped or would have to wait (no network, or a **When to back up**
  switch in an automatic run), the next backup archives what is left.
- Known: a chat photo that is archived **before** the same photo is backed up
  from your Photos library (you save it to the camera roll later, or its album
  is turned on later) stays archived. Google Photos keeps one copy of the same
  file, and the app does not unarchive it. Unarchive it in Google Photos.
- Chat albums are made even with **Recreate my albums** off. More than 25 new
  files for an album that already exists wait for **Add Them** or **Skip**, as
  for any album; the Overview calls it "a WhatsApp chat", so two waiting chats
  look alike there.
- A backup sends Photos first and reads WhatsApp after. A background task or the
  **Back Up Photos** action reads it only when the battery and network settings
  allow a backup, and gives the read ten seconds of a short turn.
- A background backup that cannot read the folder, or has no time to, is meant
  to leave WhatsApp for later: Settings says it is waiting for the app to be
  opened, and opening the app starts it.
- Like any backup, it needs access to Photos: without it neither **Back Up
  Now** nor an automatic backup runs, so WhatsApp alone cannot be backed up.

## When backups run

### By itself

- A backup you start keeps going after you leave the app: on iOS 26 and later
  as a continued background task with the system's progress indicator; on
  earlier versions for the short time iOS allows, enough to finish the
  commits in flight and save. While it runs in front, the screen stays awake.
- **Settings > Backup > When** sets how often automatic backups run.
  **Through the day**, the default, backs up when Photos changes while the app
  is open and whenever iOS gives it time. **Every 3, 6 or 12 hours** makes a
  backup due that long after the last automatic one started. **Once a day**
  makes one due at the time you pick (saved when you tap Save This Time), and it
  stays due, past midnight too, until one runs. A due backup runs when iOS gives
  the app time or you open it; a new photo alone starts nothing. Back Up Now, an
  album you turn on and a Shortcuts action run whatever "When" says; the first
  two do not count as the scheduled backup.
- In the background the app asks iOS for a processing task (network, and
  external power if you chose Only while charging), no earlier than the next
  backup is due. It also asks for an app refresh task, which gets about 30
  seconds and so only sends a backlog of 20 items or fewer whose likely size is
  20 MB at most (estimated from dimensions and length; the uplink was not
  measured). A larger backlog is left for a longer turn and stays due.

### What iOS decides

The time asked for is the earliest one, not a promise: iOS picks the moment,
usually later, and how long it lasts. It runs processing tasks only while the
device is idle and ends them when you start using it. After you swipe the app
away in the app switcher, expect no background time until you open it again.
A backup iOS cuts short keeps what Google confirmed. A timed one is still due:
the processing task is asked for at once, and opening the app carries on. A
batch is recorded only once all of it is up, so after a cut-off the app refresh
task sends nothing until a backup has finished. A backup you stop is not owed.
This differs from Android, where a run the system ends waits for the next due
time: iOS gives far shorter and less certain turns.

### When you need the Shortcuts action

Only for a backup at an exact time, or when the charger is connected. iOS lets
no app set either up, so you do: in Shortcuts, **Automation**, add a **Time of
Day** or **Charger** automation, choose **Run Immediately**, and pick the
action **Back Up Photos**. The same steps are in the app under Settings >
Backup > Run at an exact time or when charging.

The action does not open the app. It keeps to Back up automatically and When
to Back Up, and answers with how many items it sent or why it did nothing. It
reads the network afresh, so a remembered Wi-Fi is not believed on mobile data.
iOS gives it about 30 seconds: a longer backup answers with how far it got, then
goes on for as long as iOS allows, and a processing task is asked for. With the
app not in front, a backlog too large for that time (the same limit as the app
refresh task's) is not started: the action says so and asks for the longer task.

Neither way needs an entitlement: both rest on keys in `Info.plist`.

## Build from source

Needs macOS with Xcode 26 or later and a `python3` with pip (the one Xcode
brings is enough). From the repository root:

```sh
scripts/build-ios.sh --simulator   # Debug build for the iOS Simulator; prints the .app path
scripts/build-ios.sh               # unsigned build/Photos-Backup-<version>-iOS.ipa (+ .sha256)
```

The second command checks the IPA it made: an arm64 app, the version from
`VERSION`, iOS 17.0 or later, the bundle identifier, and no signature or
provisioning profile; and for the embedded Python, that the standard library
and the engine are there, that `Python.framework` and every binary module is a
framework under `Frameworks/`, that there is no other code outside them and
that all of it is built for devices. `--out DIR` writes elsewhere and
`BUILD_NUMBER` sets the build number.

Both commands first run `scripts/fetch-ios-python.sh`, which downloads about
35 MB the first time (kept in `~/.cache/photos-backup-ios-python`, or
`IOS_PYTHON_CACHE`), checks it against the pinned SHA-256 and unpacks it into
`iOS/Python/Support/`, which git ignores. You can also open
`iOS/PhotosBackup.xcodeproj` in Xcode: run that script once first, and choose
your own team under Signing to run it on a device.

### The embedded Python

Replicate's engine is `Bridge/replicate.py`, driven by
`Bridge/gpmc_bridge.py`: the files the Mac and Windows apps run as a process
and the Android app runs inside itself. An iOS app cannot start a process, so
CPython runs inside this one. `Engine/PythonReplicateBridge.swift` starts it on
a thread of its own, and `iOS/Python/ios_bridge.py` answers there what the
bridge process answers elsewhere. The engine is copied from `Bridge/` at build
time and never changed for iOS. The backup uploader does not use it.

| What | From | In the app |
| --- | --- | --- |
| CPython 3.13.18 with OpenSSL 3.5.10 | [Python-Apple-support](https://github.com/beeware/Python-Apple-support) `3.13-b20`, pinned in `scripts/fetch-ios-python.sh` | `Frameworks/Python.framework` and 53 frameworks of binary modules (20 MB together), the standard library in `python/` (10 MB) |
| gpmc 0.9.0 and the packages it needs | PyPI wheels of pure Python, each held by its hash in `iOS/Python/requirements.txt` | `app_packages/` (9 MB, mostly Pygments and Rich, which gpmc's logging imports) |
| The engine and the adapter | `Bridge/`, `iOS/Python/ios_bridge.py` | `app/` |

With it the IPA is 15.7 MB, where it was 4.2 MB, and the unpacked app 48 MB
(measured on 26 December 2026). Left out of the standard library: its test
suite and test modules, tkinter, IDLE, turtle, `venv`, `ensurepip` and the
`pydoc` topic data.

The engine keeps a log in the file the app names, with credentials, signed
addresses and email addresses masked as it is written. Python's stdout and
stderr, which CPython 3.13 on iOS would send to the device's system log, are
redirected into that file too. Stop takes effect at the engine's next check or
upload progress report; unlike the signal the Mac sends, it cannot cut short a
request already waiting on Google.

To move a pin:

- **Python**: set `SUPPORT_BUILD` (and `PYTHON_VERSION`) and `SHA256` in
  `scripts/fetch-ios-python.sh`. The hash is the digest of the iOS archive on
  the release:
  `gh api repos/beeware/Python-Apple-support/releases/tags/3.13-b20 --jq '.assets[] | [.name, .digest]'`.
  A new minor version also changes the `3.13.` that `scripts/tests/ios_e2e_check.py` expects.
- **A package**: change its version and hash in `iOS/Python/requirements.txt`
  (PyPI shows each wheel's SHA-256 on its download page). Only `*-none-any`
  wheels are accepted. For gpmc, see
  [docs/dependency-updates.md](../docs/dependency-updates.md).

Then run `python3 -B -m unittest discover -s iOS/Python/tests`,
`scripts/build-ios.sh` and `scripts/ios-e2e.sh`. The end-to-end run has the app
answer `version`, plan over two made-up libraries and stop part-way through a
second plan, in the simulator, without asking any server for anything.

On a physical device, 0.13.1, signed with a development certificate and
installed from a Mac, opened on an iPad and this engine started. Not verified
on one: installing through a signing app, including whether it signs all 54
frameworks so the app loads them, how much memory a plan over a large
library takes, how long the first start takes (the standard library is
compiled at each launch), and what becomes of a run when iOS suspends the app
in the background. Nothing has asked a real Google account for anything
through this engine on iOS.

## Install

The IPA is unsigned, so iOS installs it only after a signing tool signs it
with a certificate of your own. The suggested one is
[Eider](https://github.com/ayush5harma/eider), a sibling project:

1. Install [Eider for iOS](https://github.com/ayush5harma/eider#eider-for-ios)
   and add your signing certificate under Certificates.
2. Add this project's source in Eider's Sources. On the device, the
   [iPhone and iPad page](https://ayush5harma.github.io/google-photos-backup/ios.html#install)
   has a link that does it; or paste the address:
   `https://ayush5harma.github.io/google-photos-backup/apps.json`
3. Install Photos Backup from Browse. Eider checks the download against the
   SHA-256 in the source, signs it and installs it.

Eider's Updates tab then shows each new version the source lists. The iOS app
has no update button of its own: iOS only lets a signed build replace it. Sign
each update with the same certificate: the Keychain items that hold the Google
sign-ins belong to the signing team, so a build signed by a different one
cannot read them and you sign in again. Installing and updating through Eider
has not yet been run on a device with this app.

The source is `site/src/apps.json`, in the AltStore format, so
[AltStore](https://altstore.io), [SideStore](https://sidestore.io),
[Feather](https://github.com/khcrysalis/Feather) and similar tools can follow
it or install the IPA from the release directly. Apps signed with a free Apple
ID stop opening after 7 days until they are signed again; a paid developer
certificate lasts a year.

### Recording a release in the source

CI builds the IPA on the release tag, so the source is updated after the
release is published: download the IPA from the release and run

```sh
scripts/ios-source.py --ipa Photos-Backup-<version>-iOS.ipa --notes "What changed"
```

then merge the change to `site/src/apps.json`. The site build refuses a source
whose download is not one of this project's release files or lacks a SHA-256.

## Not on iOS

- Messages media and the Messages archive, iCloud Photos as a separate
  source, and connected devices are Mac-only.
- Photos limited to "selected photos" back up only what you shared with the
  app; All Photos then means those. Choose Photos is the exception.

## Tested, and not yet

`scripts/ios-e2e.sh` (needs `ffmpeg` for its test media) runs the app in a
throwaway iOS simulator against the fake Google in `Tests/E2E`: a first backup
of generated photos and a video into an album, a second run that uploads
nothing new, a launch that hands the background-task handler a stand-in task
before any scene exists (as a cold launch for a background task does) and
must upload one new photo in that task's own run, the same with a stand-in app
refresh task, a timed "When" holding a new photo back from both the task and
the launch while the request asked for is that far out, the "Back Up Photos"
intent's perform then sending it; an app refresh task leaving a 30 second video
alone; a timed backup whose stand-in task expires part-way, still due at the
next launch and not sent again by a refresh task; the intent waking with a
remembered network that is no longer the current one; the intent outlasted by
a run it joined (then Stop) and by its own; a run with no usable sign-in
leaving the backup due; a fresh run against a
fake that refuses batched commits and answers 429 twice, an album that gains
more than 25 photos after it exists (held, then Skip, then held again and Add
Them), and Choose Photos with two library photos and one item PhotoKit cannot
see. The answers and the picks are made by debug hooks that call what the
buttons call: no test taps the banners or the system photo picker. Every check
compares the fake's library and albums with the app's own records. The simulator
cannot submit a real background task request ("BGTaskScheduler is not
available on this platform"), hence the stand-in. `swift test` covers the upload and album decisions
(`Sources/PhotosBackupCore/NativeUpload`). A WhatsApp scenario uses a made-up
data folder that a debug hook picks: two chats on, one off and one hidden, a
file sent in both, a later photo after a rename, and an unreadable folder.

Run on one iPhone (iOS 27.4) on 29 December 2026 with test builds and a real
Google account: the Files picker and a real WhatsApp folder (2,644 photos and
videos in 54 chats, counted in about six seconds), the folder kept after a
relaunch, four chats into four albums dated by message, the archive step, and
about 700 Photos items sent first.

Not verified for WhatsApp: reading the folder in the background or after the
phone restarts, the All On and All Off buttons on a device, an iPad, and the
last fixes to the archive step on a device.

Not verified: a real Google sign-in made with this version, real
background tasks (processing, app refresh and, on iOS 26, continued
processing) on a physical device, how long iOS lets the Back Up Photos action
run, how much a refresh task's time really sends, an app suspended with a run
going, the network read after a real suspension, a Shortcuts automation, whether a re-signed build still offers the action
and keeps its task identifiers, tapping a held
album's notification, and Choose Photos with a real picker under limited access or
with a hidden photo.

Photos Backup is not made by Google. It uses Google Photos' unofficial mobile
interface, as an Android phone would; Google can change or end that at any
time. See [ACKNOWLEDGEMENTS.md](../ACKNOWLEDGEMENTS.md) for the projects it
builds on.
