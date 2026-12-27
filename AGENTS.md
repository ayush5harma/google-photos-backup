# Guide for coding agents

Read this before changing anything. It lists the rules this project learned
the hard way, each with its reason, so that a later change does not undo an
earlier fix. [CONTRIBUTING.md](CONTRIBUTING.md) has the build and test commands;
this file does not repeat them. Keep this file under 200 lines: when you learn
a rule that cost a release or a review round, add it here in two lines, and
remove one that the code no longer needs.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/PhotosBackupCore` | Rules shared by the Mac and iOS apps: planning, state, protocol, Replicate, update rules. Pure and unit-tested. |
| `Sources/PhotosBackup` | The Mac app (SwiftUI). |
| `iOS/` | The iOS app; native upload engine, embedded Python only for Replicate. |
| `Windows/` | `GooglePhotosBackup.Core` (logic, tested anywhere with .NET) and `GooglePhotosBackup.App` (WinUI; compiles only on Windows, so CI is its compiler). |
| `Android/` | Kotlin and Compose; `domain/` is pure and unit-tested, `data/` touches Android. |
| `Bridge/` | The Python uploader the Mac, Windows and Android apps run: `gpmc_bridge.py`, `icloud_bridge.py`, `replicate.py`. |
| `scripts/` | Builds, packaging, end-to-end runs, the iOS source list and the website. |

The four apps follow the same rules. A rule changed on one platform is changed
on the others in the same release, or the difference is written in that
platform's README.

## How to work here

- One task, one branch, one draft pull request. Never push to `main`.
- Test first. The new test must fail before the code exists; say so in the pull
  request. A test that restates the implementation proves nothing.
- Prove a change by its effect (the real app, a real download, a device), and
  write what was not tested in the pull request and the changelog. A changelog
  line never claims more than was measured: "fixed" needs a run that shows it.
- Have a fresh reviewer read the diff before merging; fix medium and above.
- Tests use fixtures and a fake Google. Never use a real account, read a
  keychain or a credential store, or send requests to Google or Apple from a
  test or an agent run. Do not probe Apple's sign-in in bursts: about twenty
  first steps from one address got that address rate-limited (2026-12-23).
- Public text (code, commits, pull requests, release notes, issues) carries no
  account address, host name, personal path or employer name. No emoji.
- Comments say why and what was measured, with the date; not what the code does.

## Secrets and logs

- `auth_data` is a password. It goes only in a request body: never in a URL,
  a log, an event, an issue or a notification.
- Never log a signed download address or a provider's exception text. On a
  failure log the shape of the answer (keys and types), never its values.
- Album titles, file names and addresses stay out of the timeline, the event
  log and notifications. On the Mac everything that reaches the timeline goes
  through `Redactor`.
- No signing credentials in this tree (see `Android/README.md`).

## Uploads

- Success is recorded only after the upload is confirmed. History is bound to
  the account.
- Every upload, including photos for a shared album, goes through
  `upload_flags("original")` (the Pixel XL path), so it does not count against
  storage. "Nothing charged" is said only through
  `ReplicateCharge.confirmsNothingCharged`, never from `bytes == 0` alone.
- A cut transfer is detected by `Content-Length` and by `_is_cut_body` in
  `Bridge/gpmc_bridge.py`, which matches the error by class name so it works
  with both urllib3 1.x and 2.x. Keep both checks.
- Android uploads a staged temporary copy. Its modified time is set to the
  capture time (`domain/CaptureTime.kt`, `data/CaptureStamp.kt`), because the
  uploader sends the file's modified time as the photo's date (issue #118). A
  time before 1971 or more than a day ahead is not believed.
- Automatic runs keep their guards: the 25-photo guard on Android, held
  albums, the busy, Replicate and update holds, accounts that need sign-in
  left out, and a newly added account NOT included in backups until the person
  includes it.

## Replicate

The design and its reasons are in [docs/REPLICATE.md](docs/REPLICATE.md). The
planner and apply code is `Bridge/replicate.py`; the apps only show and confirm.

- Items are matched only by `dedup_key`. Never by name, date or size.
- Removals happen only against the ledger, only with `confirm_removals: true`,
  only to the trash, and stop at the alarm threshold. The Locked Folder is
  left alone.
- A target album is resolved in this order: the ledger, then a title match,
  then create. Filling an album found by title needs `allow_title_fills`.
  Never adopt an album by title alone after a failed create; adoption needs
  `private_record`.
- `create_album` is never retried in place: an unanswered create may have
  succeeded. Use the `retry_create` path.
- Whether an album is shared is read from the collection record's field
  `2.14.1`: private only when it is exactly the integer 1. An untitled album
  has no record. A sharing state that could not be read holds the whole plan
  (`target_incomplete`); it is never treated as private or as shared.
- Withdrawn after review, do not bring back: the "twin" rule, the "own-photo"
  rule, using the count of other people's photos as the main test for
  "shared", pinning protobuf scalar fields as integers.
- Apply re-derives every hold itself (`_check_plan`); a plan from the app is
  not trusted. A previewed plan is discarded when a backup writes.
- A video's original is at field `1.5.3.5`. A download is accepted only when
  the SHA-1 of the bytes gives the item's dedup key; up to four addresses are
  tried.
- When an account is removed, its ledger is kept with the `title` keys removed.
- Stop takes effect at once, not at the bridge's next event.

## iCloud sign-in

- Every sign-in request carries `X-Apple-Frame-Id` (`with_frame_id`,
  `sms_frame_id` in `Bridge/icloud_bridge.py`); without it Apple answers 503.
- The first step is retried up to `SIGN_IN_INIT_ATTEMPTS` only for the answer
  without a salt (Apple's `-900007`); the kind `apple_refused` is final.
- The sign-in canary treats a rate-limit 503 as "not known", not as an outage.

## Updates

Rules shared by the Mac, Windows and Android apps (iOS updates through its
source list, `scripts/ios-source.py`):

- Nothing downloads or installs without the person pressing Update.
- Automatic check: when the app is opened or brought to the front, if the
  switch is on and the last automatic check was over 24 hours ago; at least an
  hour after a failed one; a failed automatic check shows nothing. No check at
  a hidden or login start.
- What's New lists only stable releases newer than the running version and not
  newer than the one offered. Later lasts until the next start or until a
  later check finds a newer version. A skipped version does not come back.
- Settings that could not be read are never overwritten with defaults, and no
  automatic check runs on them.
- A download is accepted only when its SHA-256 equals the digest the release
  lists, and every hop is https. On Android the file is hashed again while it
  is copied into the installer session.
- The Android download (`domain/SegmentedDownload.kt`, `domain/UpdateFiles.kt`,
  `data/UpdateDownloadWorker.kt`) runs in up to eight ranged parts, because the
  release host limits each connection (8 to 45 KB/s measured 2026-12-27, eight
  parts about 224 KB/s). Each part and each retry starts from the original
  github.com address; only a 206 with the matching `Content-Range` is taken; a
  200 falls back to one stream without deleting the kept parts.
- Windows follows the same download rules (`UpdateSegments.cs`,
  `UpdateDownloader.cs`; `UpdateConnection.cs` gives each address of the host
  6 s). Its whole-file SHA-256 runs at every press of Update, also for a file
  kept from before.
- On Android it runs as WorkManager foreground work with a notification. A plain
  in-process coroutine was frozen by Android about ten seconds after the app
  left the screen, and the download was lost.
- A failed download keeps its part and resumes when the release's size and
  digest still match. A verified file is kept until it is installed or another
  release is offered. No state may stay "busy" without a screen open: it would
  block automatic backups.
- The connect timeout is 6 s: the release host has several addresses, one of
  which did not connect at all on the measured link. A JVM on a desktop tries
  only the first address, so a JVM live test is not proof; use
  `UpdateDownloadDeviceTest` on a device.

## Mac app icon

- The icon is the Icon Composer package `docs/AppIcon.icon`, compiled by
  `actool` into `Assets.car` and named by `CFBundleIconName`; see
  [docs/ICON.md](docs/ICON.md). An ICNS file has one appearance, and an
  `.xcassets` icon set with dark entries compiled without its dark form.
- On macOS 26 and later the app does not set its own Dock image
  (`AppIconRule`); doing so made the Dock and Finder disagree.
- A release fails without the dark form (`REQUIRE_APPEARANCE_ICON=1` in
  `release.yml`, and `scripts/verify-app.py`). Keep both.
- Regenerate icons only with `scripts/draw-icon.swift`, and commit only the
  outputs you meant to change.

## Scripts and tests

- Scripts run under `set -euo pipefail`. Never pipe into `grep -q`: the early
  close fails the line with status 141. Write to a file and grep the file.
- `scripts/update-e2e.sh` launches the app with
  `-ApplePersistenceIgnoreState YES`; without it a hidden "reopen windows?"
  alert hangs the run.
- Do not compare whole event lists across threads in a test, and do not
  depend on timing; two such tests were flaky on Windows CI.
- Do not launch an app's test under a locked phone or before its first unlock
  after a restart: encrypted storage is not readable yet.

## Dependencies

- `Bridge/requirements.txt` follows the pins of iCloud Photos Downloader on
  Mac and Windows. iOS and Android pin urllib3 and requests at versions without
  the known advisories. Read [docs/dependency-updates.md](docs/dependency-updates.md)
  before moving any pin.
- The dependency watchers open issues and pull requests. Nothing is published
  automatically.

## Releasing

1. A release commit (`VERSION`, `Android/VERSION`, `CHANGELOG.md` with a
   "Tested" and a "Not tested" line) goes through a pull request and CI.
2. Tag `vX.Y.Z` on `main` only after checking that the tree of `main` equals
   the tree that was tested. The tag starts "Desktop release artifacts".
3. A release has seven files: two Windows installers, two Mac disk images, the
   unsigned IPA, the signed APK and `SHA256SUMS.txt`. The APK is signed with
   the project's one release key, so it installs over every earlier one;
   check the certificate and the version code
   (`major*10000 + minor*100 + patch`) before publishing.
4. After publishing, add the IPA to the iOS source list with
   `scripts/ios-source.py`, run it with `--check`, and rebuild the site with
   `scripts/build-site.py`, in a pull request.
5. Merged branches are deleted automatically, so a pull request stacked on
   another is opened against `main`.
