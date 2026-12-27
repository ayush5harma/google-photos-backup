# Photos Backup for Android

A native Kotlin / Compose app for explicitly selected photos and videos. Connect Google Photos, choose **Select media** (Android's private photo picker, which needs no permission) or **Device folders** (accessible MediaStore folders, mirrored as Google Photos albums; this asks for photo and video access, and with partial access only the media you granted appears), review the list, and tap **Start backup**. [Automatic backups](#automatic-backups) are off until you switch them on; without them nothing uploads that you did not start. There is no scan of the whole camera roll and no iCloud integration. Backup, Activity, Replicate and Settings support light/dark appearance and use the shared app artwork.

The app uses the unofficial [gpmc](https://github.com/xob0t/gpmc) API; Google can change authentication, upload behavior, or storage accounting at any time.

## Install

It needs Android 8 or later on an arm64 or x86_64 device; there is no 32-bit build.

1. Download `Photos-Backup-<version>-Android.apk` from the [latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest) and, if you like, check it against that release's `SHA256SUMS.txt`. It is signed with the same key as every earlier APK, so it installs over them as an update.
2. Open it on the phone. If Android asks, allow your browser or file manager to install apps.
3. Tap **Connect Google Photos** and sign in, choose media, and tap **Start backup**.

APKs from 0.10.0 on can [update themselves](#updating).

## Several Google accounts

**Settings > Google Photos** lists the accounts. **Add account** (or an `auth_data` pasted under Advanced credentials) signs in another; **Sign in again** replaces one account's credential and keeps its records; **Remove account** deletes that account's credential and records and nothing else. The queue is shared: **Start backup** sends each item to every account with **Include in backups** on. The first account starts on. One added next to another starts off until you turn it on, so that a free account with uploads counting against its storage is not filled without your say.

Each account has its own record of every item (media key, status, album link), so nothing is carried from one account to another, and each account gets its own albums for device folders. A batch is read from the phone once and then sent to the accounts one after another, each with its own gpmc client, parallelism and 429 pause (an account being held goes last). A refused sign-in ends that account's part and the others carry on; Cancel ends the whole run. With several accounts each Activity line names the account; the notification, which a lock screen shows, only numbers it ("Account 2 of 3").

Upgrading from 0.6.4 or earlier keeps the account you had, its queue and everything Google had confirmed. Nothing is uploaded again and the stored credential is not moved.

Unlike the Mac: the accounts take turns instead of uploading side by side, there is no one-off "back up to this account only", and no primary account, since Android has no source that only one account may take. **Remove account** also forgets that account's history, where the Mac keeps it; adding it again finds what Google already holds by hash, but creates the device folders' albums a second time.

## Automatic backups

**Settings > Automatic backups > Back up automatically**, off by default. A run is asked for about once an hour (Android picks the moment), when Android reports new or changed photos or videos (after 20 seconds of quiet, at most 2 minutes), when you open the app, and when you switch it on, change a condition, add a folder or sign in.

**What it sends.** Everything listed on the Backup tab that an included account does not have yet, without asking again, plus new items in the folders under **Folders checked for new items**: the ones you added with **Device folders**. **Stop watching** ends the looking and keeps what is listed. Removing an item of a watched folder keeps it off the list until you add the folder again. Items picked with **Select media** are sent, but nothing new is looked for. There is no whole-library choice. With access to selected photos only, Android never shows the app new ones.

**Albums and sharing.** New items in a watched folder go into its Google Photos album, including for anyone that album is shared with. A folder keeps the one album it was given, on manual backups too, even after every photo in it has been moved or removed; a photo moved to another watched folder is added to that folder's album. 0.6.4 could make another album for a folder each time it added to it: after the upgrade new photos go to the one that holds most of them, or on a tie the one of the newest photo listed. As on the Mac, when more than 25 photos would go at once into an album that already exists, an automatic backup adds none of them: the Backup tab shows **Add Them** and **Skip** for them, and they wait whichever way the next backup starts. The 25 are counted for each folder, account and run, so smaller lots over several runs all go in. Skipped photos stay out of the album; photos added to the folder later still go in. A manual **Start backup** adds new photos however many there are. The app cannot tell whether an album is shared.

**When Google refuses a photo or an album.** Google answers one and the same 404 for a deleted album and for a request naming a photo whose upload it cannot find, so album requests ask the shared bridge to search for such photos, as the Mac does. The app forgets that upload, sends the photo again with the next backup without the hash check, and adds it again. After two such uploads, or when the photo is no longer on the phone, it reads **Google Photos did not accept this photo into the album** and waits: **Try adding to the album again** starts it over. The app does not say such a photo is gone from Google Photos, because the bridge does not check each one.

A folder's album is taken for refused only when a request by its id still gets a 404 with nothing added and no such photo found; because the bridge looks up only 16 refused photos, a larger request that gets such a 404 is first asked again with 16. The folder then waits for **Review & retry album**, on the Backup and Activity tabs. Look for the album in Google Photos first, since a refusal can be passing or about one photo. **Try the same album again** keeps it. **Make a new album** forgets that one album, uses another album the folder already has if 0.6.4 left one, and otherwise makes a new one; photos that were in the refused album are not added again.

The request that makes a folder's album is sent once. If it ends without an answer, the folder waits for review in the same place, since Google may have made the album. Google caps an album at 20,000 items: a new folder with more than that is sent to one album (0.6.4 split it into numbered ones), and what Google does with the items past the limit has not been measured.

**When it may run.** **Wi-Fi only** (any unmetered network; on by default), **Only while charging** (off) and **Pause when the battery is low** (on). They are WorkManager constraints and are checked again when the run starts. Settings and the Backup tab name what a run is waiting for, including an app update that has been downloaded and not yet installed (install it, or close and reopen the app). **Start backup** runs anyway.

**What it leaves alone.** It does not start while a backup, a sign-in, an update or Replicate is busy, and it uses the accounts switched into backups, in turn, like **Start backup**. Only a run that writes to Google drops a reviewed Replicate plan. A failed run is retried after a growing wait, three attempts in all, and then left to the next trigger. An account whose sign-in Google refused is skipped until you sign in again, or until a manual backup gets through with it. **Cancel backup** stops a run; the next trigger may start another. Switching automatic backups off lets a run that is already uploading finish. Changing a condition while one uploads restarts it under the new conditions.

**Notifications.** A run that backed something up says how many items (and, where not everything is in Google Photos though nothing is left to do, how many items left the phone before every account had them, wait for their folder to be read again, or were not accepted into an album), one with only failures says so at most once an hour, and a refused sign-in, an album awaiting review or photos held back from an album say that you are needed, and a run Android cut off says so once, until everything is through. None carries an address, an album title or a file name. Android 13 and later asks for the notification permission when you switch automatic backups on; without it runs still happen, silently.

**What Android allows.** A run is an ordinary background job that Android ends after about ten minutes, unless it may show a progress notification as a foreground service. Android 12 and later allows that from the background only if you set the app's battery use to **Unrestricted** (**Open app settings** in the same card; the app does not ask for the exemption itself), or while the app is on screen. Android 15 and later also limits `dataSync` foreground services to 6 hours in 24 while the app stays in the background. A run cut off by any of this is not an error: confirmed items are kept, and the rest continues 15 minutes later at the earliest. What was uploading then goes to the end of the queue, so that a file too long for a background run does not hold up the rest. An upload starts from the beginning each time, so such a file needs the app on screen or battery use set to **Unrestricted**. With battery use set to **Restricted**, Android runs nothing and the card says so. Some phones' own battery savers go further than Android's rules.

**Reboot and update.** WorkManager schedules its jobs again after a reboot, including the watch for new photos, which Android cannot keep itself. After an app update the app re-arms both.

A photo deleted from the phone, or moved out of the watched folders, keeps what Google confirmed and is not waited for by an account that never got it.

**Telling files apart.** Android reuses the numbers it gives files, so a listed item is the same file only if its number and its name or size still agree. When Android reports that it has numbered its library anew (usually after a system update or a reset of its media database; only the phone's own storage is asked), nothing is dropped. Each listed item of a folder waits, unread, until that folder has been listed again, which the next backup does first; files are then found by name and size together. A folder that cannot be read then, or that lists nothing at all, keeps its items as **Waiting for its folder to be read again**. A listing can be partial while Android is still rebuilding its library: an item it misses stays on the list as **No longer in its folder on this phone**, and is found again when the folder is next listed, by an automatic backup of a watched folder or by adding the folder again. A folder no longer watched is listed for what it had and gets nothing new. A file renamed or edited at the same time is listed as new: an unchanged one is recognised by its bytes and not uploaded twice, but it is added to the folder's album again.

Differences from the Mac and iPhone: watched folders in place of a library or album selection; no **Pause** button; each kind of notification is an Android notification channel rather than a switch in the app; and a low battery stands for Low Power Mode.

Known limits: being offline at sign-in, or Google answering the request for a new album with 400 or 403, leaves that album waiting for review although nothing was made. The same bytes listed in two folders whose shared upload an album refused are both sent again without the hash check, within the same two-upload limit.

Not verified: none of this has run on a phone or an emulator. The content trigger, the re-arming, the foreground service rules, MediaStore's version string and the notifications rest on Android's documentation and on reading WorkManager 2.10.1. How Google answers for a deleted album or photo was measured with the Mac app, not from Android, and nothing here measured what an upload without the hash check returns for bytes Google already holds (the Mac app relies on it the same way).

## Replicate

The **Replicate** tab works between Google accounts: pick one as the reference, and the others are brought in line with it, with the same photos, the same albums with the same contents, and the same archive and favourites. The rules are the Mac's, and are written out in [docs/REPLICATE.md](../docs/REPLICATE.md).

- **Preview** only reads. It shows per account what would be copied, which albums would be created or filled (by title), the archive and favourite changes, what is held back and why, and any removals. **Replicate** applies that plan, then reads each account again and shows what is left and what the copies cost in storage.
- Adding photos to an existing album that only has the same title needs your confirmation of that account's list. Removals need their own confirmation, and only move items to the trash.
- A target is every other account with **Include in backups** on and its **Replicate to this account** switch on (the default). An account added next to another starts with **Include in backups** off, so it is not filled until you say so.
- A preview or a run keeps going with the screen off, in a foreground worker whose notification names only the step and counts. **Stop** ends it; preview again to continue. A stopped or failed run shows the trash and archive or favourite counts as unknown, or "At least", where the bridge never reported them.
- Replicate and a backup never run at the same time, and accounts cannot be added, removed or switched while it runs. An app update waits too.
- Originals are downloaded into the app's cache and uploaded from there, at most 2 GB at a time and leaving 1 GB of the volume allocatable; a single larger file goes alone if it fits, and otherwise the run stops and says so. It runs on mobile data too, with the parallel uploads capped as for a backup.
- The plan you reviewed lives only in the running app. If Android ends the process, the next start deletes the plan and account listings, and you preview again. An account change or a backup after a preview drops the plan; an [automatic backup](#automatic-backups) only if it writes something to Google.
- What stays on the phone is one ledger per reference and target pair, which is how a later run knows what was paired and what the reference dropped. It holds content hashes, Google's album ids, a short hash of each address and, until either account is removed, the album titles. **Remove account** keeps that account's ledgers with the titles taken out, so adding it again fills the same albums, and leaves alone one shared since, instead of making second ones. A ledger that cannot be rewritten is deleted. Uninstalling or clearing the app's data deletes them all: without a ledger no removals are proposed, title matches ask again, and an album renamed or shared since is planned a second time.

Different from the Mac: there is no storage check, so **Include in backups** stands for it; Google's own error text is not shown; and Android 15 and later allows a `dataSync` foreground service 6 hours in 24 while the app stays in the background, so a run cut off by that needs a new preview.

Not verified: none of this has run on a phone, an emulator or a real Google account.

## Updating

**Checking.** With **Settings > About your connection > Check for updates automatically** on (the default), Photos Backup asks GitHub for the release list when the app is opened or comes to the front, if the last automatic check that got an answer was more than 24 hours ago. A start of the app (the first opening since Android last ended its process) also asks inside the 24 hours while an earlier check's update is neither installed nor skipped. So GitHub is contacted at most once a day, or at each start while an update you have neither installed nor skipped is waiting. A failed automatic check shows nothing and is tried again no sooner than an hour later; there is no background job. With the switch off, nothing contacts GitHub until you press **Check for updates**, which asks at once either way. Changing the switch takes effect the next time the app is opened.

Both kinds of check look at stable releases only (tags like `v0.6.5`; previews are ignored). Android's version can trail the desktop's, so a check takes the newest release that carries `Photos-Backup-<version>-Android.apk` and offers it only if it is newer than the running version.

**The offer.** A newer version shows as a banner at the top of the main screen, **Photos Backup <version> is available**, with **What's new**, **Update** and **Later**, and blocks nothing. **Later** hides it until the app is next started or until a later automatic check finds a newer version again, whichever comes first; merely leaving the app and coming back keeps it hidden. The automatic check at a start brings the banner back; with the switch off, or if that check fails, it does not. **What's new > Skip this version** wins over both: it hides the offer until a newer one exists, though pressing **Check for updates** still shows it. A check you start that fails leaves a banner already on screen where it was. The app keeps the number of the version it found, not the release list.

**What's new** shows, inside the app, the release notes of what the update brings: the stable releases newer than the running version and no newer than the one offered, newest first, each under its version and date. One in between with no Android APK is included, and the list goes no further back than the 30 newest releases GitHub lists. The notes are drawn as text with headings, bullets, bold and code: HTML is not interpreted, links show only their text and images only their description, so nothing is loaded or opened from them. Past 20,000 characters they are cut, the dialog says so, and **Open release page** then opens the list of all releases, which has the rest.

**Update.** One tap downloads the APK into the app's private cache, checks its SHA-256 against the digest GitHub lists for that file, and hands it to Android's installer, showing progress in the banner. Nothing is downloaded or installed without that tap, and an update will not start while a backup, a sign-in or a Replicate run is going.

The checksum is the one GitHub publishes for the release, so it protects against a damaged or swapped download but is the same trust as downloading the APK from the release page yourself. Android asks you to allow installs from Photos Backup once (Settings > Install unknown apps), and then asks you to confirm every update; the app never installs silently. Android only accepts an APK signed with the key the installed app was signed with, and reports the reason in the app if it refuses. A debug build has a different application id (`com.photosbackup.debug`), so a release APK never replaces it: Android refuses the install and the app says so. Update a debug build by building it again.

`versionCode` is computed from `Android/VERSION` as `major*10000 + minor*100 + patch` (0.6.4 is 604) and the build fails if the file is not three numbers, with minor and patch below 100.

## Preview

<img src="../docs/android-overview-dark.png" alt="Android backup overview in dark mode with a demo account and two selected files" width="320">

This image predates the Replicate tab and automatic backups.

## Build

Requires Java 17, Android SDK platform 36 / build-tools 36.0.0 and a host Python 3.11 (`uv python install 3.11` is one option). Set `ANDROID_HOME` to your SDK. From this directory:

```sh
./gradlew testDebugUnitTest lintDebug assembleDebug assembleRelease assembleDebugAndroidTest
python3 -m unittest discover -s tests -v
```

The Gradle 8.11.1 wrapper verifies its distribution checksum. AGP 8.9.2, Kotlin 2.1.20 and Chaquopy 17.0.0 are pinned. The universal APK includes arm64-v8a and x86_64, embedded Python 3.11 and gpmc 0.9.0. The Gradle `syncSharedBridge` task copies `Bridge/gpmc_bridge.py` and `Bridge/replicate.py` into generated build sources before every Python merge: the engine has one source of truth, no unmanaged fork or desktop test/iCloud modules in the APK. The Android Python adapter suppresses all Python logging so auth responses never reach logcat. At application startup it eagerly imports pinned gpmc while suppressing only `gpmc.client`'s terminal-only `signal.signal(SIGINT, SIG_DFL)` call; Android uses WorkManager/StopSignal cancellation instead and the original Python signal API is immediately restored.

APKs: `app/build/outputs/apk/debug/app-debug.apk` and `app/build/outputs/apk/release/app-release-unsigned.apk`. Release is unsigned unless all signing environment variables are provided: `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`. Do not store signing credentials in this tree. Version reads `Android/VERSION`, not the root `VERSION`: the APK is signed with the maintainer's release key outside CI, so Android moves to a new version only when a signed package is published (the root went to 0.5.1 for a desktop-only fix while Android stayed at 0.5.0).

## Authentication and privacy

This independent app uses **unofficial gpmc/Google Photos authentication**, not a supported Google OAuth integration. Google may reject embedded sign-in, device checks or uploads at any time. Sign-in displays Google's HTTPS EmbeddedSetup page inside an app-owned WebView, allows only exact Google navigation hosts, rejects invalid TLS, has no JavaScript/native bridge, and never reads passwords or page form fields. It exchanges only the completed `oauth_token` cookie through Google's legacy auth endpoint, validates Google Photos access, and clears the WebView's cookies and storage. An obscured advanced `auth_data` field in Settings is a fallback for users already using gpmc.

Credentials are AES-GCM encrypted with a nonexportable Android Keystore key, one file per account, stored only under `noBackupFilesDir`. Each file carries its account's address inside the encryption, so it cannot serve another account, and confirmations are recorded under the account whose request earned them. Every account change also starts a new queue generation, so a callback from before it is ignored. Removing an account deletes its credential and its records and takes the album titles out of its Replicate ledgers, and a credential file a crash left unnamed is deleted at the next start. App cloud backup and device transfer are disabled. Screens containing credentials block screenshots. No credentials are passed in WorkManager input data or logs.

Replicate's account listings and plans name every file and album, so they are owner-only files under `noBackupFilesDir/replicate`, named by hash and deleted when a run ends. Its WorkManager input is a one-time job token. Its notification carries no address, album title or file name.

The durable atomic queue stores selected URI grants and each account's confirmed Google media keys. Each start freezes the selected IDs in the queue file (WorkManager's input is too small for them) and the queue generation, and accounts cannot change until the worker has exited. WorkManager runs a foreground `dataSync` worker with a cancellable notification that shows items backed up and the upload speed in MB/s. SAF URIs are streamed to private temporary cache files and hashed in batches of up to 32 items or 400 MB; while one batch uploads, the next is staged, the two together within 1 GB of cache and leaving 1 GB of the volume allocatable. Staging files are removed once every account has had the batch and on every exit path, and orphaned staging files are removed at process startup. A backup is confirmed only on a nonempty Google `media_key`. Interrupted runs retain confirmations and can be started again for remaining items; gpmc's remote hash lookup handles already committed files.

Cancel prevents later items from starting and propagates into the bridge on progress/event callbacks. Uploads already in flight (as many as go at once) can finish at Google before the next callback or timeout; a confirmation that arrives is saved before cancellation is observed, and gpmc's hash check finds the others on the next run. Android foreground service/time quotas and OEM power controls still apply; this is not an unlimited background uploader. Only media you selected, or that appears in a folder you added while automatic backups are on, is uploaded.

Quality profiles expose the shared gpmc engine's original/Pixel XL, saver/Pixel 2 and original-with-quota options. Google alone decides storage charging. On 2026-10-16, a real selected photo and video appeared in Google Photos as Original quality without account-storage use, and downloaded originals matched their source SHA-256 hashes. That validates those fixtures only; it does not promise unlimited storage. See the [live validation report](https://github.com/ayush5harma/google-photos-backup/releases/download/v0.4.0/live-validation.md).

## Upload speed

Each batch goes to the bridge as one request with several uploads at once. **Settings > Uploads at once** has two modes, as on the Mac: **Automatic** (the default) starts at 4 and adds one per batch while each step is at least 10% faster, measures a step again rather than stopping at one slow batch (phone uplinks are noisy), halves on Google's HTTP 429 (and the run pauses 30 s before the next batch) and takes one off after two retryable failures in a request; a **chosen number** is exactly that many. Both stay within 8 on Wi-Fi and other unmetered networks and 2 on a metered network, rechecked every batch, for battery and heat. All of this is per account: the caps are never exceeded by several accounts together, because they take turns. One gpmc client per account, its bearer token and the bridge's kept connections serve every request of that account in a worker run (`android_bridge.Session`, the bridge's own `ClientCache`), so a run signs in once per account instead of once per item and reuses its TLS connections; they are closed when the worker ends. The quality is sent unchanged at every level: Original is gpmc `saver=False, use_quota=False` (Pixel XL), asserted for every upload at 1 to 8 at once by `tests/test_android_bridge.py`.

## Verification

Host unit tests check the account store (the upgrade from one account, adding, signing in again, removing, what an interrupted write leaves), the credential files, a run over several accounts with a fake bridge (fan-out, one account failing or held, cancel, albums), navigation boundaries, the update checker (version order, which releases and assets are accepted, the checksum check), confirmation requirements, malformed account data, the parallelism controller, the staging window, failure classification and the speed meter, automatic backups (the conditions, when a run may start, retries, watched folders, what a run notifies, and what a cut-off leaves), and Replicate's requests, plan reading, eligibility, confirmations, storage lock, file cleanup, wording and its preview, apply and verify sequence against a scripted bridge. Python adapter tests use mocked bridge execution to check malformed requests and cancellation ordering without network or credentials, and a fake gpmc client to check that a run signs in once and reuses its connections, that uploads really run in parallel, and the Original-quality flags at every thread count, and run Replicate's three commands through the adapter against the fake Google of the bridge tests, including a Stop during an upload, during the removal confirmations and during an album fill, and a 429 that gpmc swallows.

`src/debug` alone contains `DebugBackupWorker` and `debug_backend.py`. The instrumentation smoke tests generate a 2×2 PNG and synthetic credentials, then run the real staging/queue/Keystore/bridge path with a synthetic backend for success, failure and cancellation, and reject stale-account callbacks. No fixture backend, fixture worker, exported test activity, or hidden settings switch is packaged in release.

```sh
./gradlew connectedDebugAndroidTest
```

Run that command only on an explicitly authorized test device: the tests clear this app's local accounts and queue and never use personal media or Google credentials. They do not cover a real Google sign-in or upload, which takes a live check by a person with a Google account.

On 2026-10-16, the release APK installed and launched on a physical Android device (API 37). Eight device tests passed, including the real bundled engine import, synthetic upload/failure/cancellation, account isolation, interrupted persistence, and cancelled sign-in validation. The adaptive launcher icon and a real Google sign-in/upload were checked on-device.

## Credits

See [ACKNOWLEDGEMENTS.md](../ACKNOWLEDGEMENTS.md) for the open-source projects that make this app possible, including gpmc.
