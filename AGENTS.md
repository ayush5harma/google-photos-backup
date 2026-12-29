# Guide for coding agents

Read this before changing anything: the rules this project learned the hard
way, each with its reason, so a later change does not undo an earlier fix.
Build and test commands are in [CONTRIBUTING.md](CONTRIBUTING.md). Keep this
under 200 lines: add a rule that cost a release or a review round in two
lines, and remove one the code outgrew.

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

The four apps follow the same rules. A rule changed on one platform changes on
the others in the same release, or that platform's README says how it differs.

## How to work here

- One task, one branch, one draft pull request. Never push to `main`.
- Test first. The new test must fail before the code exists; say so in the pull
  request. A test that restates the implementation proves nothing.
- Prove a change by its effect (the real app, a real download, a device), and
  write what was not tested in the pull request and the changelog. A changelog
  line never claims more than was measured: "fixed" needs a run that shows it.
- Have a fresh reviewer read the diff before merging; fix medium and above.
- Tests use fixtures and a fake Google. Never use a real account, read a
  keychain or credential store, or send requests to Google or Apple from a
  test or an agent run. About twenty sign-in first steps from one address got
  that address rate-limited by Apple (2026-12-23): do not probe in bursts.
- Public text (code, commits, pull requests, release notes, issues) carries no
  account address, host name, personal path or employer name. No emoji.
- Comments say why and what was measured, with the date; not what the code does.

## Secrets and logs

- `auth_data` is a password. It goes only in a request body: never in a URL,
  a log, an event, an issue or a notification.
- Never log a signed download address or a provider's exception text. On a
  failure log the shape of the answer (keys and types), never its values.
- Album titles, file names and addresses stay out of the timeline, the event
  log and notifications (on the Mac the timeline goes through `Redactor`).
- No signing credentials in this tree (see `Android/README.md`).

## Uploads

- Success is recorded only after the upload is confirmed, per account.
- Every upload, including photos for a shared album, goes through
  `upload_flags("original")` (the Pixel XL path), so it does not count against
  storage. "Nothing charged" is said only through
  `ReplicateCharge.confirmsNothingCharged`, never from `bytes == 0` alone.
- A cut transfer is detected by `Content-Length` and by `_is_cut_body` in
  `Bridge/gpmc_bridge.py`, which matches the error by class name so it works
  with both urllib3 1.x and 2.x. Keep both checks.
- Android uploads a staged copy whose modified time is set to the capture
  time (`domain/CaptureTime.kt`, `data/CaptureStamp.kt`): the uploader sends
  that as the photo's date (#118). Before 1971 or a day ahead is not believed.
- Automatic runs keep their guards: Android's 25-photo guard, held albums,
  the busy, Replicate and update holds, accounts that need sign-in left out,
  and a newly added account NOT included until the person includes it.
- WhatsApp: never read message text or open a file of a chat that is off; a
  chat is a hash of its address, its name only on Chats and as album title.
- Chat albums ignore "Mirror albums", ask for a create once per step, and are
  never matched by title.

## Replicate

Design and reasons: [docs/REPLICATE.md](docs/REPLICATE.md). The planner and
apply code is `Bridge/replicate.py`; the apps only show and confirm.

- Items are matched only by `dedup_key`. Never by name, date or size.
- Removals: only against the ledger, only with `confirm_removals: true`, only
  to the trash, stopping at the alarm threshold. Never the Locked Folder.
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
- Two upstream fixes the pin lacks are patched in the bridge: `srp_keeps_salt`
  (OpenSSL SRP drops leading zero salt bytes) and `with_sms_answer` (a right
  code can come back as 409). Keep both until the pin has them.

## Updates

Mac, Windows and Android (iOS updates through `scripts/ios-source.py`):

- Nothing downloads or installs without the person pressing Update.
- Automatic check: when the app is opened or brought to the front, if the
  switch is on and the last one was over 24 hours ago (an hour after a failed
  one, which shows nothing). No check at a hidden or login start.
- What's New lists only stable releases newer than the running version and not
  newer than the one offered. Later lasts until the next start or a later
  check that finds a newer version. A skipped version does not come back.
- Settings that could not be read are never overwritten with defaults, and no
  automatic check runs on them.
- A download is accepted only when its SHA-256 equals the digest the release
  lists (checked at every press of Update, also for a kept file), and every
  hop is https. Android hashes the file again while copying it into the
  installer session.
- A download runs in up to eight ranged parts (Android
  `domain/SegmentedDownload.kt`, `data/UpdateDownloadWorker.kt`; Windows
  `UpdateSegments.cs`, `UpdateDownloader.cs`; Mac `SegmentedDownload.swift`,
  `AppUpdateDownload.swift`), because the release host limits each connection
  (8 to 45 KB/s measured 2026-12-27, eight parts about 224 KB/s). Each part
  and retry starts from the original github.com address; only a 206 with the
  matching `Content-Range` is taken; a 200 falls back to one stream without
  deleting kept parts. The connect timeout is 6 s per address: one address of
  that host never connected. A desktop JVM tries only the first address, so
  prove the Android path with `UpdateDownloadDeviceTest` on a device.
- On Android the download is WorkManager foreground work with a notification:
  a plain coroutine was frozen ten seconds after the app left the screen.
- A failed download keeps its part and resumes when the release's size and
  digest still match; a verified file is kept until installed. No state may
  stay "busy" without a screen open: it would block automatic backups.

## Automatic backups and "When"

- The schedule rule is written three times and must stay the same:
  `BackupSchedule.kt`, `BackupSchedule.swift` and `BackupSchedule.cs`. A timed
  choice keeps ONE next-run time. An automatic start moves it on; a time that
  passed with no automatic start stays due, also after midnight; missed times
  never pile up; a person's run neither waits nor counts; changing "When" lets
  a running backup finish. "Due today at T" was tried and skipped whole days.
- "Through the day" is the default and behaves as before "When" existed. On
  iOS a run the system cut off leaves the time owed and asks again.
- After Quit: Windows uses a per-user scheduled task (`ScheduledTask.cs`:
  XML, `schtasks.exe` with an argument list, least privilege), for timed
  choices only. The Mac's agent (`ScheduleAgent.swift`) stays off (#141).
- Unreadable settings: nothing is written or removed, and only a person's
  press of Start With New Settings moves the file aside under a dated name.
- Android's pill: the page scrolls behind it, hides with the keyboard, and
  sizes tabs by name length (`PillNavigationTest` on a device).
- iPad: pages fill the width they are given (`AdaptiveLayout`, never a device
  check); check portrait and landscape on a real iPad with fixture data.

## Mac app icon

- The icon is the Icon Composer package `docs/AppIcon.icon`, compiled by
  `actool` into `Assets.car` ([docs/ICON.md](docs/ICON.md)). An ICNS has one
  appearance, and an `.xcassets` set with dark entries compiled without them.
- On macOS 26 and later the app does not set its own Dock image
  (`AppIconRule`); doing so made the Dock and Finder disagree.
- A release fails without the dark form (`REQUIRE_APPEARANCE_ICON=1` in
  `release.yml`, and `scripts/verify-app.py`). Keep both. Regenerate icons
  only with `scripts/draw-icon.swift`.

## Scripts and tests

- Scripts run under `set -euo pipefail`. Never pipe into `grep -q`: the early
  close fails the line with status 141. Write to a file and grep the file.
- `scripts/update-e2e.sh` launches the app with `-ApplePersistenceIgnoreState
  YES`; without it a hidden "reopen windows?" alert hangs the run.
- No test compares whole event lists across threads or depends on timing; two
  such tests were flaky on Windows CI.
- A phone must be unlocked once after a restart before a device test. Never
  reopen the app over Android's install dialog: the install is then rejected.

## Dependencies

- `Bridge/requirements.txt` follows iCloud Photos Downloader's pins on Mac and
  Windows; iOS and Android pin urllib3 and requests at versions without the
  known advisories. Read [docs/dependency-updates.md](docs/dependency-updates.md)
  before moving a pin. The watchers open issues; nothing publishes by itself.

## Releasing

1. A release commit (`VERSION`, `Android/VERSION`, `CHANGELOG.md` with what
   was tested and what was not) goes through a pull request and CI.
2. Tag `vX.Y.Z` on `main` only after checking that the tree of `main` equals
   the tested tree. The tag starts "Desktop release artifacts".
3. A release has seven files: two Windows installers, two Mac disk images, the
   unsigned IPA, the signed APK and `SHA256SUMS.txt`. The APK is signed with
   the project's one release key; check the certificate and the version code
   (`major*10000 + minor*100 + patch`) before publishing.
4. Then add the IPA to the iOS source list (`scripts/ios-source.py`, then
   `--check`) and rebuild the site (`scripts/build-site.py`), by pull request.
5. Merged branches are deleted: open a stacked pull request against `main`.
