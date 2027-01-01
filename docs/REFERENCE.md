# Photos Backup technical reference

[Back to the quick start](../README.md)

A native macOS app that backs up selected Apple Photos albums to Google Photos,
optionally uploads the photos and videos from Messages, and optionally keeps a
readable archive of your Messages on this Mac. A menu bar panel keeps backups
visible and running after the window is closed.

This reference is mostly about the Mac app; where Windows and Android differ,
it says so. The [Windows](../Windows/README.md), [Android](../Android/README.md)
and [iOS](../iOS/README.md) guides cover the other apps.

The uploading is done by [gpmc](https://github.com/xob0t/gpmc) (xob0t, MIT),
a client for Google Photos' reverse-engineered mobile API. Google determines
storage accounting and can change it. See [ACKNOWLEDGEMENTS.md](../ACKNOWLEDGEMENTS.md)
for all upstream projects.

<p align="center">
  <img src="menu-bar-panel-light.png" width="32%" alt="The menu bar panel: everything backed up, Photos and Messages archive status, Back Up Mac">
  <img src="menu-bar-panel-backing-up-dark.png" width="32%" alt="The menu bar panel in dark mode while a backup runs">
  <img src="welcome-guide-light.png" width="32%" alt="The first page of the welcome guide">
</p>

## Read this first

- **The API is unofficial.** gpmc talks to an API Google never published. Google
  can change it or its Pixel XL storage behavior at any time. Uploads may fail
  or count against your storage. Photos on the Mac is never changed either way:
  the app only reads it.
- **`auth_data` is a password.** It contains a long-lived Google master token
  (`Token=aas_et/...`). The app stores it in your login keychain and gives it
  to the uploader over a pipe, never in argv or the environment, where other
  processes of yours could read it. Treat it like a password: never paste it
  into an issue or a log.
- **A backup is one way, upload only.** Deleting a photo on the Mac does not
  delete it from Google Photos, and nothing comes back down to the Mac.
  [Replicate](#replicate) is different: it copies between your Google accounts
  and, when you confirm, moves items to a target account's trash.

## Media sources added in v0.5.0

**Android device folders.** The app can enumerate accessible image and video folders through Android MediaStore, then mirror a selected device-folder name as a Google Photos album. A MediaStore folder is a device storage grouping, not a logical Google album. With Android's partial-media permission, the list contains only media the person granted this app access to. With [automatic backups](#automatic-backups-on-android) on, new items in an added folder are picked up by themselves.

**Connected devices.** macOS imports selected originals from an unlocked, trusted iPhone or camera exposed through Image Capture; Windows imports selected media exposed through Windows portable storage/DCIM. These sources are file imports, not access to PhotoKit albums or cloud-only items. Windows also offers an optional ADB source for an Android phone paired with adb, over USB or wirelessly; wireless pairing has not been validated. A single disposable iPhone HEIC passed import and independent Google-original SHA-256 readback on 16 October 2026, with the source retained. The one exception to imports keeping their source is on the Mac: **Remove verified originals from this device after backup** (off by default, confirmed each time) deletes the selected items from the device once each matches a fresh Google original download. iCloud Photos can pass that deletion on to other devices. The removal has not been run on a real device. Both iPhone and iPad catalogs and explicit device selection were checked; physical Windows import remains unverified.

**Verified iCloud reclaim.** iCloud transfer remains copy-only unless reclaim is explicitly requested. A manual preview or an explicitly confirmed automatic run (maximum 100 assets) is required. For each asset and every component, the app freshly obtains the iCloud original, reads back the destination original from Google Photos, and checks SHA-256 and byte count before requesting a move to Recently Deleted. Source changes or incomplete verification retain the asset. An uncertain deletion is reported as unconfirmed and is never automatically retried. Recently Deleted is not a permanent purge, can synchronize to devices on the iCloud Photos library, and does not imply immediate reclaimed space. Synthetic iCloud reclaim synchronization validation remains pending.

## How it works

```
Apple Photos ──PhotoKit──▶ Photos Backup.app ──JSON over a pipe──▶ gpmc_bridge.py ──▶ gpmc ──▶ Google Photos
 (albums you pick)          plan, export a batch,                   (bundled Python)      mobile API,
                            record media keys                                             "Pixel XL"
```

1. **Plan.** The app reads the selected albums through PhotoKit. Each asset
   Google has not confirmed yet is uploaded once, even if it sits in several
   albums. Your own albums go first, so a photo lands straight in its Google
   album; then smart albums; then everything else in All Photos.
2. **Export.** For each batch (20 by default), the app writes the version Photos
   shows into a staging folder: the edited rendition if there is one,
   otherwise the original. Originals still in iCloud ("Optimize Mac Storage")
   are downloaded first. Each file's modification date is set to its capture
   date, because gpmc sends that as the timestamp. While one batch uploads, the
   next two are exported ("Ready to upload"), one at a time, and the next export
   starts only while less than 2 GB waits, so the network does not wait on
   Photos. An export ahead stops whenever the run waits or a pause setting
   applies; its batch exports the rest on its turn.
3. **Upload.** One `Bridge/gpmc_bridge.py` process per account serves the
   whole run and hands each batch to gpmc one file at a time, the largest first, several at
   once (see Parallel uploads). gpmc hashes each file and asks Google whether
   it already has those bytes ("Already backed up"), uploads the rest, and
   returns a media key for every item. The bridge keeps its connections to
   Google open between files and batches. The app records each key as soon as
   Google confirms it. That hash check is also why resetting the history
   never uploads anything twice. Every upload, whatever the parallelism, goes
   to gpmc with the same two flags for the chosen quality; Original is the
   Pixel XL commit.
4. **Albums.** If "Recreate my albums" is on, each of your own albums gets a
   Google Photos album of the same name. It is created by its first batch, and
   later batches and later runs append to it. Smart albums and All Photos only
   upload their items.
   A Google album that existed before the run takes at most 25 new photos at
   once by itself. More than that are backed up but wait to be added: **Add
   Them** or **Skip**, per album and account, on the Mac's Overview and on the
   iPhone and iPad Overview and Albums.
5. **Record.** Media keys and album links go to the account's record in
   `~/Library/Application Support/io.github.ayush5harma.PhotosBackup/`
   (`state.json` for the first account, `state-<hash>.json` for each one added)
   after every batch, and the staging copies are deleted.

With **Back up automatically** on, a run starts at launch, 30 seconds after the
Mac wakes, every 30 minutes, when Photos reports a change (after it settles for
20 seconds) and when a blocking condition clears. Nothing runs by itself until
the welcome guide has been finished or skipped. **Pause** finishes the current
batch first. **Stop** abandons the files still uploading and keeps every one
already confirmed. Anything Google committed in the last instant is found by the
hash check on the next run. An album that is being created is always allowed to
finish first, so a stop cannot leave a duplicate album behind. Quitting the app
mid-batch stops the same way before it exits. While a run is uploading, the app
holds off idle sleep; it lets the Mac sleep again while a run waits.

**When**, under that switch in **Settings > General**, chooses the times on the
Mac. **Through the day**, the default, is what is described above. With **Every
3 hours**, **Every 6 hours**, **Every 12 hours** or **Once a day at** a time you
save, an automatic backup starts only when one is due: new photos, a wake, a
launch or a cleared condition start nothing earlier, a time that passed is made up once,
and **Back Up Now** never waits and does not count. A choice that is already
due when you make it starts then.

A timed backup starts while Photos Backup is running, which it is whenever its
icon is in the menu bar; with **Open at login** on, that is from the moment you
log in. If the Mac was asleep at the time, the backup starts shortly after it
wakes. After **Quit** nothing runs: the backup that came due starts when you
next open the app. Turning on an album or signing in still starts a backup at
once. A backup cut short by Quit or a shutdown leaves the rest for the next due
time (a day later for a daily choice) or for **Back Up Now**; on iOS, by
contrast, a backup the system cut off stays due.

The app also carries an agent that could open it for a due backup after
**Quit**. It is switched off in this release, so nothing is registered with
macOS: it has not yet been tried with macOS's launch service, and it does not
yet know to wait for the network and power conditions.

### Automatic backups on Android

Off by default, under **Settings > Automatic backups**. A run is asked for about
once an hour, when new or changed photos or videos appear (after 20 seconds of
quiet), when the app is opened, and after you switch it on, change a condition,
add a folder or sign in. That is **When: Through the day**, the default; it can
instead be every 3, 6 or 12 hours, or once a day at a chosen time, and then a
run starts only when one is due. It sends what is listed on the Backup tab and
new items in the added device folders to the included accounts.

New items in a watched folder go into its Google Photos album, including for
anyone that album is shared with. More than 25 at once into an album that
already exists, counted for each folder, account and run, wait for **Add Them**
or **Skip**, as on the Mac. A photo an album will not take is uploaded again
without the hash check, as the Mac does, twice at most, and then waits with a
retry button. A refused album waits for **Review & retry album**: look for it in
Google Photos, then try the same album again or make a new one.

It waits for an unmetered network (**Wi-Fi only**, on by default), for power
(**Only while charging**, off) and for a battery that is not low (on). It does
not start while a backup, a sign-in, an update or Replicate is busy. Android ends
a background run after about ten minutes unless the app's battery use is
**Unrestricted** or the app is on screen, and limits foreground uploads on
Android 15 and later; an interrupted run continues later, with what was
uploading then at the end of the queue. See
[Automatic backups on Android](../Android/README.md#automatic-backups). Not yet
run on a device.

## Retries, rate limits and conditions

These rules apply to every run.

**Retries.** A failed item is classified from Google's answer. HTTP 408 and 5xx
and network failures are retryable; other 4xx answers and anything unrecognised
are permanent. A retryable item is sent again within the same run: three
attempts in all, after 1 s, then 2 s, capped at 30 s. After the last attempt the
item stays failed for the run and the next run releases it again. A permanent
failure is not retried. **Retry Failed** and the per-item **Retry** give an item
fresh attempts.

**Google's 429.** An HTTP 429 holds every upload, not only the item that hit it,
and does not use up an attempt. The hold is 60 s, doubles while Google keeps
refusing, and is at most 600 s; it returns to 60 s after a batch gets through.
A run sits through at most five holds with nothing getting through in between
(1, 2, 4, 8 and 10 minutes); the next 429 ends the run as failed, so a run cannot
hold forever and keep automatic runs from starting.

**Parallel uploads.** With "Choose parallel uploads automatically" on, a run
starts with 4 uploads at once and steps up (4, 5, 6, 8, 10, 13, 16, 20, 25, 32)
after each batch that was at least 10% faster in bytes a second than the best so
far. One step that is not faster climbs on; a second in a row goes back to the
best level, which is tried one step higher again after about ten batches. With
it off, a run uses the number chosen from its first batch. In either mode a 429
halves the level for the rest of the run. Retryable failures lower it in
proportion: two or more that are also at least a tenth of the batch take one
off, and half the batch or more failing halves it. Automatically, a level
lowered that way is tried one step higher again after about ten batches without
a retryable failure; a chosen number stays lowered for the run. A batch smaller than the level uploads at most its own
size at once. The Activity section and the menu
bar panel show the speed and the time left, and the diagnostic report adds the
average speed, the current level and why, and each past run's MB/s.

**Conditions.** Four settings pause uploads (see Backup settings). They apply to
automatic runs only: launch, timer, library change, wake, a cleared condition,
turning an album on and signing in. Back Up Now, chosen photos, Retry and
`photosbackup://` links go ahead on a metered network, in Low Data Mode, on
battery and in Low Power Mode. No network at all holds every run. A run someone
started gives up after two minutes without a network; an automatic run waits as
long as it takes. When several conditions apply, one reason is shown, in this
order: offline, metered network, Low Data Mode, Low Power Mode, battery.

**Edited photos.** Each upload records an edit stamp: the asset's modification
date, whether the uploaded version was the edited one, and, for an edited
version, a SHA-256 of Photos' adjustment data. With **Back up edits again** on,
a photo whose edit changed since its backup is uploaded again as edited. A
favourite, keyword or re-render does not change the stamp's edit identity and
sends nothing; items backed up before stamps existed only get a stamp.

### Automatic backups on Windows

**Settings > Automatic backups > Back up automatically** is off until you turn it
on. While it is on, the app backs up the chosen folders by itself, with the same
run as **Back Up Now**: the same included accounts, record of what each has,
album rules, upload settings and **Activity**.

A run starts when the switch is turned on and when the app starts, every 30
minutes, 20 seconds after photos or videos in a chosen folder stop changing, 30
seconds after the PC wakes, 10 seconds after a blocking condition has cleared and
stayed clear, after a sign-in, and after a folder is added or an account
included. It never starts while something else is going on: a backup, a device
import, an iCloud backup or reclaim, a sign-in or connection check, Replicate, an
update being installed, or a question waiting on screen. It starts when that
ends.

**When** (**Through the day** by default, which is the above) can instead be
every 3, 6 or 12 hours, or once a day at a chosen time. Then each of those
triggers starts a run only if one is due. The time is set when you choose and
moved on each time an automatic run starts, and one that has passed stays due,
also past midnight, until a run starts. A run that fails is tried twice more
before it waits for the next time. For these choices the app registers a task in
Task Scheduler under **Photos Backup** that starts it in the notification area,
as the signed-in user and only while that user is signed in; the task is removed
with the choice, with automatic backups and by the uninstaller.

**The notification area.** While automatic backups are on, closing the window
leaves the app running as an icon next to the clock. Its menu shows what it is
doing and has **Back up now**, **Pause** or **Resume**, **Open** and **Quit**.
**Pause** finishes the current batch and holds automatic runs until **Resume**,
from the menu or the window, or until the app is started again. Starting the app
a second time brings the window up instead of starting a second one. With the
switch off, closing the window quits the app. Switching automatic backups off
lets a backup that is uploading finish; one that is paused or waiting is
cancelled.

**Open at sign-in** (off by default, and off whenever automatic backups are)
starts the app in the notification area when you sign in to Windows. It is an
entry in your account's `Run` registry key, removed when you turn the switch off
and by the uninstaller. Turning the entry off under **Settings > Apps >
Startup** or in Task Manager is recorded by Windows separately, so the switch in
the app still shows on. A copy run from a build ZIP registers its own path.

**Pause uploads when** holds automatic runs. A run that is already uploading
finishes its current batch first, then waits. A run that is waiting is still a
running backup: accounts, Replicate and iCloud stay locked until it goes on or
you **Cancel** it. **Back Up Now** ignores these settings and lets a waiting run
go on, and so does **Resume** while one of them holds it. Neither runs without a
network.

| Setting | Default | What Windows is asked |
| --- | --- | --- |
| On a metered network, like a phone hotspot | on | The connection's cost is fixed or variable, or it is roaming. |
| On battery power | off | The PC is not on AC power. |
| With battery saver on | on | Battery saver is on. |

No network at all always holds. The page shows one reason, in this order:
offline, metered, battery saver, battery. If Windows cannot say what the network
is, it is treated as online and not metered.

**Folders.** Folders on removable drives are not watched, because a watched
folder cannot be ejected; the half-hourly run covers them, and network shares
that send no change notices. Many USB hard disks report themselves as fixed
drives, so they are watched; whether that keeps one from being ejected has not
been measured. An unavailable folder is left out of automatic runs and the rest
are backed up; you are told once. **Back Up Now** still refuses until it is back
or removed. A device import stops being a chosen folder once the primary account
has all of it. A file that is still being written, open in another program or not
readable is left for a later run; after an hour of that it is counted among those
that could not be backed up, and **Activity** says so. An automatic run reads a
file again only if its size or modification time changed since the app started;
**Back Up Now** reads every file.

**Failures.** After a run that did not finish, or in which every upload failed,
the next automatic run waits 1 minute, then 5, 15, 30, an hour and then two
hours. A folder change does not shorten the wait; **Back Up Now** runs at once.
A file that fails is sent once more at the next run; after a second failure in a
row it waits an hour, then six, then a day each time, for as long as the app
runs. A changed file, and **Back Up Now**, send it at once. An account whose
sign-in Google refuses is left out of automatic runs, also after a restart, and
marked in **Settings**, until you sign in to it again; the others carry on.

**Notifications** come from the icon, as Windows banners, for automatic runs
only: how many photos were backed up, how many could not be, a sign-in that
needs you, or why runs are stopping. They name no account, album or file, and say
everything you selected is in Google Photos only when no folder, account or file
was left out. **When an automatic backup finishes** and **About problems that
need you** turn them off. A kind of problem is said at most once an hour, and a
count of failed items that repeats is said once. **Activity** lists an automatic
run only when it uploaded, found or failed something, and adds a line when which
files are being left out changes.

**Replicate and updates.** An automatic run drops a Replicate preview only when
it is about to upload or change an album, so a run with nothing to do leaves
your review alone. **Update and Restart** stops an automatic run, keeping what
it confirmed, instead of being refused for it.

Windows differs from the Mac in these ways: there is no Low Data Mode; the app
does not keep the PC awake during a run (what was confirmed is kept, and the
next run takes the rest); a manual run does not give up after two minutes
offline; and automatic backups are off until you turn them on, where the Mac's
welcome guide turns them on.

## Connect your Google account

Use the welcome guide's account page, or open **Settings > Account > Sign In with Google** (or **Sign In** on the Overview banner).
Google's own sign-in page opens inside the app. Sign in, then choose
**I agree**. The page may keep loading after that; the app has already
noticed the sign-in and closes the window once Google Photos accepts the
account.

What happens underneath follows [gotohp](https://github.com/xob0t/gotohp)
(xob0t's GUI client, MIT):

1. The page is Google's Embedded Setup, the one Android's setup wizard shows.
   After "I agree", Google leaves a single-use `oauth_token` cookie.
2. The app posts that cookie to Google's Android auth endpoint, as Google Play
   services would, for a newly generated Android device ID. Google returns a
   master token for that device.
3. The app builds the request Google Photos for Android would make with that
   token; that is gpmc's `auth_data`. It checks it with Google Photos before
   storing it.

The sign-in page runs in a web view with a throwaway session; the web view
identifies itself as Safari, whose engine it is, because Google turns away
sign-ins from web views it takes for embedded browsers. Only the resulting
`auth_data` is kept, in your login keychain.

### Several Google accounts

**Add Account** in Settings > Account runs the same sign-in for another
account, and the selected albums are backed up to every account at the same
time. Each account has its own uploader, parallel uploads, retries, album work
and wait when Google asks it to slow down, all at the chosen quality (Original
quality is the free Pixel XL path for each of them). A batch is exported from
Photos once and kept until every account has finished with it, so each account
goes at its own pace; the accounts wait for each other only when the staging
space is full. Each account has a record
of its own, so media keys and Google album links never move between accounts:
switching, removing and signing in again never recreate an album. An account
added next to another waits for its storage check: Settings shows how many
selected items it lacks and roughly how large they are, whether the quality
counts against its storage, and a link to its Google One storage page (Google
does not tell the app an account's free space). **Remove** signs one account
out and deletes its keychain item; the others are not touched and its record is
kept for a later sign-in, as is Replicate's pairing record, without album titles
(content hashes, album ids and a short hash of each address). Messages media,
chosen photos, connected-device imports and iCloud go to the first (primary)
account only (chosen photos on iPhone and iPad differ, below). One keychain item per
account: the app's service with the account's address as the account name; the
single item from before (account name `gpmc`) moves to its account at launch.

**Back up to** (Settings > Account, shown with more than one account) decides
where Back Up Now, automatic backups and `photosbackup://backup` go:

- **All accounts**: every signed-in account, an account added later included.
  This is the default, and what an upgrade from one account or from an earlier
  multi-account build starts with.
- **Only the accounts I choose**: the accounts whose **Include in backups** is
  ticked (in Settings and as a switch on the Overview's Google accounts card).
  Choosing starts with every account ticked; unticking an account while backups
  go to all of them switches to choosing, with the others kept. An account added
  later is not ticked until its storage check's **Start Backing Up**, or a tick.

An account left out reads "Not included", and the ring, "To back up" and the
status count only the accounts a run goes to; with every account left out the
status says so. The arrow next to **Back Up Now** (also the menu bar panel's
accounts button and **Backup > Back Up To**) backs up once to all accounts or to
one, whatever the choice, without changing it. The primary account keeps taking
Messages media, chosen photos, device imports and iCloud even when it is left
out of photo backups: then its turn in a backup carries Messages media alone,
and a pick or device import uploads only what was picked, never the selected
albums. The choice is stored in `accounts.json` next to the shared selection.

On iPhone and iPad, **Choose Photos** goes to the primary account and also to
every account **Back up to** includes. Items hidden in Photos, and items the app
is not allowed to see (outside a limited Photos selection), go to the primary
account only. A run started by Choose Photos takes no albums. See
[iOS/README.md](../iOS/README.md).

**Android** keeps several accounts too, under **Settings > Google Photos**, with
a shared queue, an **Include in backups** switch for each account (off for one
added next to another), and a record of each item per account. It differs from
the above: the accounts take turns on each staged batch rather than uploading
side by side, there is no primary account and no one-off destination, and
**Remove account** deletes that account's records as well as its credential;
Replicate's record of what it paired is kept without album titles (content
hashes, album ids and a short hash of each address).
See [Several Google accounts](../Android/README.md#several-google-accounts).

#### Several Google accounts on Windows

Windows keeps the same accounts, the same **Back up to** choice and **Include in
backups** switch (**Settings > Google accounts**), and backs up the chosen
folders to every included account at the same time, each with its own uploader
and state file; Pause, Resume and Cancel act on all of them. Device imports and
iCloud Photos go to the primary account, the first one added, whether or not it
is included. An account added next to another starts left out until its switch
is turned on, which also moves **Back up to** to the chosen accounts. When the
primary account is removed or another takes its place, device imports still
waiting are dropped and iCloud Photos goes to the new primary. Each credential is a file of its own, encrypted with DPAPI for your
Windows account, and `accounts.json` lists the addresses and the choice. The
sign-in saved by an earlier version moves to its account at the first start; its
backup history is already filed by account, so nothing is uploaded again.
Windows differs from the Mac in four ways: an added account has no storage check
(it waits for its switch instead), there is no one-off backup to a chosen account,
accounts cannot be changed while a backup is running, and there is no **Re-check
Backups** or **Forget Album Links**.

### Replicate

A backup sends this Mac's Photos albums to Google. **Replicate** works between
Google accounts instead: pick one signed-in account as the reference, and every
other account whose storage check is done is brought in line with it, with the
same photos, the same albums holding the same photos, and the same archive and
favourite marks. It is how what you organised in Google Photos itself (albums
made there, the archive, photos other people added to a shared album) reaches
the other accounts.

- **Preview** reads the reference and each target and shows, per account, what
  would be copied, which albums would be created and which existing albums
  would get photos added (both listed by title), and how many archive and
  favourite marks would change. Nothing is changed by a preview.
- **Replicate** then applies it, one account after the other, and reads each
  account again afterwards: the page shows what is still left to do and any
  storage Google charged for the copies. It says nothing was charged only when
  every copy was found again in a complete read; otherwise it says how many
  have an unknown charge.
- A copy is the original, downloaded from the reference and uploaded through
  the Original-quality path (see [Read this first](#read-this-first)); a photo
  is never copied inside Google. Downloads and uploads run side by side, each
  with the parallel uploads chosen in Settings, or the automatic limit.
- Photos are matched by their content, never by name, so a photo an account
  already holds is not sent again.
- **Removals need you.** When a photo has left the reference since the last
  Replicate, the account's card lists it; **Review** shows the names, and only
  your confirmation moves them to that account's trash, where Google keeps
  them for 60 days. Before each one the reference is asked again, and a photo
  it still holds stays. Without your confirmation the list is offered again
  next time. When the reference could not be read completely, no removals are
  proposed at all.
- Photos in the Locked Folder are left alone on every account.
- A shared album arrives on the other accounts as a private album.
- Nothing is added to an album that Google's record marks as shared, or
  that holds other people's photos: it is left alone. That mark was measured
  on seven shared albums of one account and on test albums shared by a link
  and by an invitation and made private again; an album shared after the
  preview is not noticed until the next one, so the titles you confirm are
  still the last check.
  An existing album that only has the same title as one on the reference
  gets photos added after you confirm that account's list of titles, once;
  an album you have shared from that account shares whatever is added to it,
  and the app cannot tell that such an album is shared while it holds only
  your own photos.
- An account left out of backups is not a target, and each target has its own
  switch, so you can try Replicate on one account first.
- A preview is discarded when a backup or an import uploads or changes an
  album after it, automatic ones included, and when an iCloud backup starts:
  preview again. A run with nothing to upload leaves it.
- Replicate does not start while a backup, an iCloud import or a Messages
  scan is running, and they do not start while it runs. Stop ends the run,
  abandoning transfers in progress (an album call already sent is left to
  finish; on iPhone and iPad a request already waiting on Google is not cut
  short, which can take minutes), and the next preview continues from what is
  there.

**Android** has Replicate too, in its own **Replicate** tab, with the same
preview, confirmations and rules. There a target is every other account with
**Include in backups** on, so an account added next to another is not one until
you switch it on, and each target has its own **Replicate to this account**
switch (on by default). The run goes on with the screen off, under a
notification that names only the step and counts. Copies are downloaded to the
phone and uploaded again, on any network. A reviewed plan is kept only while
the app's process lives: if Android ends it, preview again. See
[Replicate on Android](../Android/README.md#replicate).

The bridge commands, the files and the planning rules are in
[REPLICATE.md](REPLICATE.md).

If the in-app page will not work, **Other ways to connect** accepts the
`oauth_token` cookie copied from Safari's Web Inspector, or a whole `auth_data`
line from gpmc's own methods: [ReVanced (no root)](https://github.com/xob0t/gpmc#option-1---revanced-no-root-required)
or [the official app on a rooted phone or emulator, via HTTP Toolkit](https://github.com/xob0t/gpmc#option-2---official-apk-root-required).

#### Replicate on Windows

The **Replicate** page does the same work through the same bridge commands: the
reference account, a switch per target, **Preview**, the per-account plan, the
two confirmations, **Replicate** and the result with what Google charged to
storage. It differs from the Mac in these ways:

- There is no storage check, so a target is any other signed-in account that is
  included in backups. A newly added account is left out of backups until you
  turn on **Include in backups**; its Replicate switch then starts on.
- Replicate does not start while a backup, an iCloud import or reclaim, a
  sign-in or connection check, or an update is running, and none of those start
  while it runs. There is no Messages archive to wait for.
- **Remove** on an account keeps Replicate's pairing record between that account
  and the others, without the album titles: content hashes, album ids and a
  short hash of each address. Adding the account again picks the record up, so
  an album renamed or shared since does not get a second one. If the record
  cannot be rewritten it is deleted, and if it cannot be deleted either, the app
  says so. Snapshots and plans are deleted.
- A confirmation covers only the plan its dialog listed, and Replicate refuses
  a plan whose reference account is no longer the chosen one. A backup, device
  import or iCloud run you start after a preview drops the plan; an automatic
  backup drops it only when it is about to upload or change an album.
- The result says nothing was charged to storage only when every copy was found
  in a complete read of the account. After a stop or a cut-short try, counts the
  uploader did not report read as not known.
- The page shows its own wording for a failed run, never the uploader's error
  text. Lines about an applied run go to **Activity**, with account addresses
  masked and no album titles or file names; a preview writes one only if it
  fails or is stopped.
- **Stop** asks the uploader to finish recording the albums Google has already
  made, and ends it after 90 seconds if it has not. Closing the window waits up
  to 15 seconds for the same.
- Files are under `%LOCALAPPDATA%\GooglePhotosBackup\Replicate\`, private to
  your Windows account through the folder's permissions. The pairing record of
  a signed-in account holds its album titles in plain text.

The Windows page has run only against fixtures and a fake Google: not on a real
account.

## Build and run

For most users, download the macOS arm64 or x86_64 DMG from the
[latest release](https://github.com/ayush5harma/google-photos-backup/releases/latest).
The prebuilt app requires macOS 14 or later and needs no developer tools.
Open the DMG, drag **Photos Backup.app** to Applications, eject the image, and
open the app. Each release publishes Apple silicon and Intel DMGs, two Windows
installers, an unsigned iOS IPA and `SHA256SUMS.txt`, and an Android APK when
Android has a new signed version; source builds also create ZIP archives. The macOS app is signed with the project's own certificate (from 0.15.1; ad hoc before) and is not notarized. If macOS blocks it, use **System Settings
> Privacy & Security > Open Anyway** after checking that you trust the download.

Building from source requires macOS 14 or later, Xcode 26 or later (Xcode or
Command Line Tools), and [uv](https://docs.astral.sh/uv/).

```sh
scripts/build-app.sh             # -> build/Photos Backup.app
scripts/build-app.sh --install   # ...and copy it to /Applications
open "build/Photos Backup.app"
```

The script compiles the app and copies a relocatable CPython 3.13 into the
bundle. That CPython is the python-build-standalone build uv installs. The
script then installs gpmc beside the bridge, precompiles the Python, draws
the icon, and signs everything from the inside out. The bundle is about 96 MB
and needs nothing else installed on the Mac.

The release version comes from the root `VERSION` file. On a native build host,
`scripts/package-release.sh 'build/Photos Backup.app' arm64` (or `x86_64` on
Intel) produces versioned ZIP and DMG files plus SHA-256 checksums under `dist/`.
It verifies the original bundle, extracted ZIP, and a copy from the mounted DMG.
The DMG includes an Applications shortcut. Windows has separate native x64 and
ARM64 executable installers and portable ZIPs; see the [Windows build guide](../Windows/README.md#build-on-windows).

Signing uses the first Apple Development / iPhone Developer / Developer ID
identity in your keychain; `--identity -` (or `CODESIGN_IDENTITY`) overrides
it. A real identity matters because macOS ties Full Disk Access and the Photos
permission to the signer. With ad hoc signing, every rebuild asks for them
again.

Releases are signed with the project's own certificate, a self-made one whose
public half is `scripts/mac-signing-certificate.pem` (valid to 2051). It does
not make macOS trust the app and is no substitute for notarization: it gives
every release the same signer, so Full Disk Access and Photos access granted
once should still fit the next version. The keychain item is tied to each
build by another rule in macOS and may still ask after an update.

The private half is only in the secrets `MAC_SIGNING_P12` (base64 of a PKCS#12
file) and `MAC_SIGNING_PASSWORD` of the GitHub environment `mac-signing`. Only
tags that start with `v` may use it, each run waits there for the owner's
approval, and a repository rule lets only administrators create, move or
delete such tags. The release workflow has three Mac jobs. `build` makes the
app with an ad hoc signature; it runs packages from PyPI. `sign` holds the
key: it installs nothing and starts nothing from the app, and
`scripts/ci-sign-app.sh` imports the key into a keychain that lasts as long as
that script and signs with `scripts/sign-app.sh`. `package` has no key; it
runs the bundled Python for its checks and makes the disk image.
`scripts/verify-app.py` refuses a release bundle unless its signature
verifies and the bundle and every program in it are signed with exactly that
certificate, each program's own signature included (`verify-app.py --signer
<app>` checks any copy). A fork, a branch or a pull request has no secret and
builds ad hoc.

If the private half is lost, make a new certificate, replace the `.pem` and
the secrets, and say in the changelog that the next update asks for the
permissions once more. If it leaks, do the same at once and tell users to
remove Photos Backup from Full Disk Access and Photos in System Settings before
they install the release signed with the new one: a stolen key keeps fitting
the permissions given to the old.

On first launch the seven-page welcome guide walks through Photos access,
choosing albums (All Photos starts selected), Google sign-in, Messages, and menu bar and
startup choices. **Settings > General > Show Welcome Guide** reopens it.

## Updating

The Mac, Windows and Android apps update themselves (the
[iOS app](../iOS/README.md#install) updates through the tool that signed it).
Nothing is downloaded or installed until you press **Update**.

- **When the app looks.** When you open it or bring it to the front, if the
  last automatic check was more than 24 hours ago (at least an hour after one
  that failed, which shows nothing). At a fresh start it also looks while an
  update you have neither installed nor skipped is waiting. There is no
  background job: an app nobody opens asks nothing, and that includes a Mac
  app started at login and a Windows app started hidden in the notification
  area, until you bring it up.
- **Turning it off.** **Check for updates automatically**, beside **Check for
  Updates**, is on by default. With it off, nothing contacts GitHub until you
  press **Check for Updates**.
- **The offer.** A newer version appears in a banner at the top of the window
  with **What's New**, **Update** and **Later**. **Later** hides it until the
  app is next started, or until a later daily check finds the update again. **Skip This Version**, in
  What's New, hides it until a newer version exists; Check for Updates still
  shows it.
- **What's New.** The notes of every stable release the update brings, newest
  first, shown inside the app as plain text: no web view, no images, no links
  that open by themselves. Past 20,000 characters (on Mac and Windows also 2,000 lines) the oldest
  notes are left out and the releases page has the rest.
- **If the app's settings cannot be read**, it makes no automatic check, and a
  check you ask for records nothing, so a damaged file is never replaced by
  defaults on its own.

| Platform | Where | What an update does |
| --- | --- | --- |
| macOS | The banner; **Settings > Advanced**; **Check for Updates...** in the app menu | **Update** in the banner, or **Update and Relaunch** in Settings, downloads the disk image for this Mac's architecture, checks it, copies the app out, moves the running copy to the Trash, puts the new one in its place and reopens it. |
| Windows | The banner; **Settings > About** | **Update** in the banner, or **Update and Restart** in Settings, downloads the installer for your architecture, checks it, runs it without its wizard pages (Inno Setup's `/SILENT`) and reopens the app when it finishes. Settings, history and sign-in are kept. |
| Android | The banner; **Settings > About your connection** | **Update** downloads the APK into the app's private cache, checks it and hands it to Android's own installer, which asks you before it installs. |

All three apps download over up to eight connections, because GitHub's download
host limits each one. A download that is interrupted goes on from where it
stopped at the next **Update**, unless it is more than a week old or a newer
release is offered (on the Mac, also if macOS has cleared its temporary folder).

In those three apps:

- Only stable releases are offered, tagged exactly `v<major>.<minor>.<patch>`.
  Drafts, pre-releases and previews (such as `v0.6.1-preview.2`) are ignored,
  and a release is offered only if it is newer than the running version.
- The file comes from this project's GitHub release over HTTPS. Before it is
  installed, its SHA-256 is compared with the digest GitHub lists for that
  file. A mismatch deletes the download and installs nothing. If a release has
  no file the app can check, it offers only the release page.
- An update is refused while a backup runs, because replacing the app would pull
  the bundled uploader out from under it. Stop or finish the backup first.
  Windows stops an automatic run for the update instead. Android also refuses
  while a sign-in or Replicate is in progress.

Platform details:

- **macOS.** The new bundle is also checked: it must be Photos Backup, at the
  expected version, built for this Mac, with a valid signature. If any check
  fails nothing is changed, and if the swap itself fails the old copy is put
  back. The app must live somewhere you can write to; macOS runs a freshly
  downloaded app from a temporary read-only copy until you move it, so move it
  to Applications first.
- **Windows.** The installer is the same per-user installer you would download
  yourself and is unsigned. A copy run from a build ZIP therefore becomes the per-user
  installation under `%LOCALAPPDATA%\Programs\Google Photos Backup` after an
  update.
- **Android.** The first time, Android asks you to allow installs from Photos
  Backup (**Install unknown apps**); it then asks you to confirm every update.
  The app never installs silently, and Android refuses an APK signed with a
  different key than the installed app. A debug build has a different
  application id, so a release APK never replaces it.

Honest limits. The checksum is the one GitHub publishes, so it guards against a
damaged or swapped download but is no stronger than fetching the file from the
release page yourself. Mac releases are not signed with an Apple developer
certificate. From 0.15.1 they carry the project's own certificate, so macOS
should keep Full Disk Access and Photos access across updates; the update from
0.15.0 or earlier asks once more, and the keychain item may still ask
after any update. Windows releases are unsigned too, so SmartScreen may ask.
Android's version can trail the desktop's: it offers the newest release that
carries an Android APK.

## Settings

These are the Mac app's settings, stored as one JSON value under the key
`settings` in its preferences. The names below are the UI labels, then the stored key. A value
outside its range is clamped when settings load.

### General

| Setting (UI) | Key | Default | Notes |
|---|---|---|---|
| Open at login | none (macOS Login Items) | off | Needs the app installed as an app. |
| Show in Dock | `showInDock` | on | Off gives menu-bar-only mode; the app always stays in the menu bar. |
| Show progress in the menu bar | `menuBarShowsProgress` | on | |
| Back up automatically | `automatic` | on | Triggers are listed under How it works. |
| When | `schedule` | Through the day | Or every 3, 6 or 12 hours, or once a day at a saved time. |
| When an automatic backup finishes | `notifyWhenFinished` | on | Turning it on asks macOS for permission once. |
| About problems that need you | `notifyAboutProblems` | on | At most one notification per category per hour. |
| Show Welcome Guide | `onboardingCompleted` | false on a fresh install | Settings saved before the guide existed count as completed. |

### Backup

| Setting (UI) | Key | Default | Range |
|---|---|---|---|
| Upload quality | `quality` | Original, free (`original`, sent as a Pixel XL) | `original`, `saver` (Storage saver), `quota` (Original, counts against storage). Google controls actual storage accounting. |
| Choose parallel uploads automatically | `threadsAutomatic` | on | Starts at 4 uploads at once and steps up while that is at least 10% faster, up to 32; a 429 halves it for the rest of the run; server errors lower it in proportion to the share of a batch that failed, and it is tried one step higher again after about ten clean batches. Settings saved before it existed decode as on when Parallel uploads was the old default of 2, and keep the chosen number otherwise. |
| Uploads at once | `threads` | 2 | 1 to 32; used when automatic is off, from a run's first batch, fewer only after a 429 or repeated server errors |
| Items per batch | `batchSize` | 20 | 5 to 100, in steps of 5 |
| Recreate my albums in Google Photos | `mirrorAlbums` | on | |
| Back up edits again | `reuploadEdits` | on | |
| On a metered network, like an iPhone hotspot | `pauseOnExpensiveNetwork` | on | |
| In Low Data Mode | `pauseInLowDataMode` | on | |
| On battery power | `pauseOnBattery` | off | |
| In Low Power Mode | `pauseInLowPowerMode` | on | |

Google controls upload availability and storage accounting; no free or unlimited
storage is guaranteed. The tab also shows the conditions right now, such as
"Wi-Fi, on power".

### Messages

| Setting (UI) | Key | Default | Range |
|---|---|---|---|
| Back up photos and videos from Messages | `messagesMedia` | off | |
| Keep an archive of my messages | `messagesArchive` | off | |
| Folder | `archiveFolder` | `~/Messages Archive` (stored as none) | An existing archive at the former `~/Documents/Messages Archive` default stays there. Choose a new folder in Settings to move future output. |
| Archive automatically every day | `archiveAutomatically` | on | |
| Include attachments | `archiveAttachments` | on | |
| Show contact names | `archiveContactNames` | on | Names appear only after you allow Contacts access. |
| Database copies to keep | `archiveSnapshotsToKeep` | 7 | 0 to 30; 0 keeps none |

The cursor of the last bounded Messages media scan is kept as `messagesCursor`.
The conversations chosen for **Conversation albums** are kept as `messagesChats`
(a short hash of each conversation's identifier, never a name, number or
address) and **Archive after adding to the album** as `messagesChatsArchive`
(on by default).

### Account

No stored settings. Sign in, check or remove a Google account; the other
connection methods; the backup history counts; **Forget Album Links** makes the
next run create fresh Google albums (use it after deleting the mirrored albums
in Google Photos); **Re-check Backups** forgets which items are backed up but
keeps the album links, and the next run re-checks every item by hash.

### Advanced

**Check for updates automatically** (on by default) is stored under its own key,
`updates`. Also here: storage use (upload copies, logs, backup history, run history
and timeline) with **Clean Up**, which removes staging leftovers when no run is
active, rotated logs and an oversized gpmc failure log. **Export Report** and
**Copy Report** produce the diagnostic report, **Show Logs in Finder** and
**View Timeline** open the logs and Activity, and About shows the
version and the uploader.

## Messages media

With Messages media on, locally available image and video attachments are
staged and uploaded like any other item. Each pass reads attachment metadata from
a temporary database snapshot, checks that local files stay inside the
attachment directory, and identifies media by SHA-256. Messages needs Full Disk
Access for Photos Backup. Back Up Messages Media Now and
`photosbackup://backup/messages-media` run only this source.

### Conversation albums

**Settings > Messages > Conversations…** lists every conversation that has a
photo or video, with a switch each; none is on until you turn it on. The photos
and videos of a conversation that is on go into one Google Photos album, in the
primary account only, titled with the conversation's name and "– iMessage". It
works with or without **Back up photos and videos from Messages**, which sends
every conversation's media without albums; the same file found both ways is
uploaded once.

- The name comes from the group's own name, else from Contacts when you allow
  it (**Show Contact Names…** on the list), else it is the number or address
  Messages shows. It is used on that list and as the album's title, and nowhere
  else: settings, the backup record, the timeline, logs and reports carry only
  the hash and counts, and the timeline says "a conversation's album". Two
  conversations with the same name get a short mark after the title. With
  Contacts access a contact's name therefore reaches Google Photos, as the
  title of that conversation's album; the list says so.
- Each item is dated by the message that carried it. The file on disk is dated
  when Messages downloaded it to this Mac, so the copy that is uploaded gets
  the message's date instead. A date before 1971 or more than a day ahead is
  not believed, and the file keeps its own. An item that **Back up photos and
  videos from Messages** uploaded earlier keeps the date it was uploaded with:
  nothing is uploaded twice to change a date.
- An SMS thread and an iMessage thread with the same person are one
  conversation. A file sent in two conversations is uploaded once and added to
  both albums.
- Only the files of conversations that are on are opened. For the others the
  list counts attachment rows and opens nothing. Message text is never
  selected from the database.
- Stickers, hidden attachments, link previews, audio and documents are skipped.
  A photo or video that Messages has not downloaded to this Mac is counted as
  "not on this Mac": it is not sent, not a failure, and is found by a later run
  once it is here.
  Media of messages in Recently Deleted is not read.
- With **Archive after adding to the album** on, an item leaves the main Google
  Photos view once its album confirmed it. An item Google Photos already had,
  and one the app also backed up from your Photos library, is added to the
  album and stays in the main view. Turning the switch off unarchives nothing.
- The archive step is the last thing a backup does, after the photos of your
  Photos library, so a photo that is in a conversation and in an album you back
  up from Photos has its Photos record by then and stays in the main view,
  unless its upload from Photos failed in that backup.
  Known limit: a photo archived from a conversation and backed up from your
  Photos library only by a later backup stays archived, because Google Photos
  keeps one copy of it; unarchive it in Google Photos to see it in the main
  view again.
- What an album holds is archived by the hash the upload record kept, so it is
  still archived after its file has left Messages. An item uploaded by a
  version before 0.15.0 has no kept hash: it is archived while its file is
  still in Messages, and left in the main view once a whole read of its
  conversation no longer finds the file.
- Items that **Back up photos and videos from Messages** uploaded before their
  conversation was chosen are added to its album from the record, without a
  second upload, and are then archived like the rest.
- An album is created once and found again by the id the app recorded, never by
  its title. Items are added 500 at a time and the id is recorded after each
  step, so a backup cut short goes on with the same album. If the answer to
  the create itself is lost, the next run may create a second album with the
  same title; the first, with up to 500 items, can be deleted in Google Photos.
- Turning a conversation off stops new uploads from it: in a backup that is
  running, paused or waiting (offline, on battery, held by Google), for what
  Retry would put back, and in a read in progress, which opens no more of its
  files. Only a batch already on its way to Google finishes (20 items by
  default). Turning a conversation on or off, also the last one, never stops a
  backup that is running. Its album and what was archived stay.
- The choices belong to the primary account. Changing it, or removing the only
  account, clears them; choose them again for the new account.
- Reading the chosen conversations has no five-minute budget, unlike the scan
  for all Messages media: the first read hashes every file of a chosen
  conversation once (the hashes are cached), and a backup of the Photos library
  started with it waits for the read.
- Nothing is ever removed from Messages or from Google Photos.

Windows, Android, iPhone and iPad have no Messages source.

## Messages archive

The archive is a private, readable copy of every conversation. The first run
writes everything; later runs touch only conversations that changed, because
`archive.json` records a signature per chat. It runs automatically once a day
(an automatic run that failed is not retried for six hours) and on demand with
**Archive Now**, Shift-Command-A in the Messages section, the Backup menu or
`photosbackup://archive`. It reads a temporary copy of Messages' database, so
Messages itself is never changed.

```text
<archive folder>/
  index.html                 every conversation with its last message date
  style.css
  archive.json               manifest: per-chat signature, last message id, snapshot names
  Conversations/
    <name>-<hash>/           from the chat identifier and a hash of the chat guid
      index.html             the conversation styled like Messages
      messages.json          the same messages as data
      Attachments/           <hash>-<file name>, only when Include attachments is on
  Database/
    chat-YYYY-MM-DD.db       dated copies of Messages' database
```

- A conversation's folder name derives from its guid, so renaming a group or a
  contact never moves it.
- Messages deleted from Messages stay in the archive. If the database goes
  backwards (a restored Mac), every conversation is rewritten.
- On a later run, the current edited text replaces the displayed text, and an
  unsend marks the message as unsent. The archive can also retain text it saw
  before either change; it cannot recover earlier versions or unsent text it
  never read.
- Folders the archive creates are 0700 and every file is 0600; files are written
  whole and only when their bytes changed.
- The default folder is outside Documents to avoid common cloud sync setups.
  A folder you choose may sync to iCloud Drive or another provider; in that
  case the archive is stored with that provider too. Settings shows a sync note
  when the app detects one.
- Attachments are copied only when they are on this Mac. Attachments that
  Messages keeps in iCloud only are counted as not on this Mac.
- Message text is read from the attributed body when the plain text column is
  empty, so newer messages are not blank.
- Contact names come from Contacts only after you allow access, using the
  button in the Messages section; a background run never raises that prompt and
  falls back to phone numbers and addresses.
- The Database copies setting keeps the newest N dated copies, one per day.

The app mirrors the last archive result in `messages-archive.json` in
Application Support so the menu bar and Settings can show it without reading the
folder.

## WhatsApp (iPhone and iPad)

What it backs up and how to set it up: [iOS README](../iOS/README.md#whatsapp).
The app copies `ChatStorage.sqlite` (with its `-wal` and `-shm`) to a private
temporary folder, again if either file moved during the copy, reads it there and
deletes the copy; one left by a killed app is deleted at the next launch or
read. It selects each chat's address (kept only as a hash), name and hidden,
archived and removed flags, and each media message's type, date and file path;
never message text. It needs a WhatsApp whose data folder shows in Files, with
its `Message` folder. Skipped: voice messages, stickers, other documents, files
not on the device, and hidden and removed chats (an address is left out only
when every one of its sessions is).

Only the files of chats that are on are opened and hashed. Other chats are
counted by file, from what is there, without opening any. The hashes are kept in
`whatsapp-hashes.json`, saved about every ten seconds of hashing and when a read is cut off, so the
next one carries on. A run sends Photos first, then reads WhatsApp.

Each chat that is on goes through the same plan, record and more-than-25 hold as
a Photos album, to the accounts a backup goes to, whether or not **Recreate my
albums** is on. An item is its bytes: it is dated by its earliest message, or
the file's time, and is uploaded once however many chats carry it. The app
remembers the album it made for a chat and keeps using it after a rename, and
never takes over an album by its title. It does not ask for an album twice in
one step, but when Google does not answer a create, the next backup creates the
album again, so Google Photos can end up with a second, empty or partial one.

With **Archive after adding to the album** on (the default), a run ends by
archiving, per account, each chat item Google confirmed in every chat album on
that holds it. Never archived: an item Google already had when the chat sent it,
and one that a Photos record there (by SHA-1, or by media key) or a Photos item
of the run also is, or once was: editing the photo later changes nothing. Records keep the SHA-1 that was sent, so no file is read
again and one deleted from WhatsApp since is still archived; an older record's
file is read once, 50 at a time, and one already gone is marked and left.

One call a chat, up to 500 items. A refused call is halved down to single items,
and an item refused alone is asked again after a week, marked only if another
call of that attempt went through. Two wholly refused batches in a row end that
account's attempt. A network,
sign-in, rate limit or server failure ends that account's attempt. The step
never waits: Pause, Stop, the switch turned off, no network, a condition or
Google's hold leave the rest to the next run, and none of it changes the run's
result.

Known limit: Google Photos keeps one item per file content. A chat item archived
first and backed up from the Photos library later is taken as already there and
stays archived; the app makes no unarchive call.

## History, timeline and report

| File (Application Support) | Holds | Limit |
|---|---|---|
| `state.json` | the first account's media keys, album links, edit stamps | none |
| `state-<hash>.json` | the same for each added account | none |
| `accounts.json` | the accounts in run order, the shared album selection, "Back up to" and each account's tick, storage checks | none |
| `history.json` | run history: trigger, counts, bytes, outcome, conditions | 40 runs |
| `events.json` | event timeline | 400 events, none older than 14 days |
| `messages-archive.json` | summary of the last archive run | one |
| `Logs/` | `bridge.log`, rotated | cleaned by Clean Up |

- When history passes 40 runs, the oldest run that found nothing to do goes
  first, then the oldest run a person started, then the oldest. The newest run
  always stays.
- When the timeline passes 400 events, ordinary events go before problems. Each
  message is redacted when recorded and cut to 500 characters.
- A history or timeline file that cannot be read is moved aside as
  `<name>.unreadable` and the value starts empty.
- Redaction removes tokens, email addresses (including percent-encoded ones),
  phone numbers, staging paths and the home folder's name.
- The diagnostic report starts with "What stands out", then lists app, macOS and
  uploader versions, account and permissions (the address masked), settings,
  backup counts, storage, the last 20 runs and the last 30 problems. The findings
  cover a refused account, a full Google account, limited or denied Photos access,
  a Messages feature without Full Disk Access, no completed run in 24 hours,
  three of the last five runs with failures, Google slowing the app down in the
  last day, an hour-long hold, five or more failures with one cause, and staging
  leftovers.

## Links

| Link | Action |
| --- | --- |
| `photosbackup://backup` | Back Up Now, including Messages media when it is on |
| `photosbackup://backup/photos` | Back up Photos only |
| `photosbackup://backup/messages-media` | Back up Messages media only |
| `photosbackup://archive` | Archive Messages now, when the archive is on |
| `photosbackup://pause`, `resume`, `stop` | Control the current run |
| `photosbackup://retry-failed` | Retry failed items |
| `photosbackup://open`, `open/<section>` | Open the window, or one of `overview`, `albums`, `messages`, `activity` |
| `photosbackup://settings`, `settings/<tab>` | Open Settings, or one of `general`, `backup`, `messages`, `account`, `advanced` |

A link runs the same code as the matching button.
`photosbackup://open/home` still works and means `overview`. Backing up needs a
signed-in account; `backup/photos` also needs Photos access; `archive` needs the
archive turned on. `backup` and `backup/photos` go where **Back up to** says;
`?account=<address>` (for example `photosbackup://backup?account=me@example.com`)
sends either one to that account only, once, without changing the choice, and
compares the address as Google does (case, and Gmail's dots and
`googlemail.com`, do not matter). A link whose `account` is empty, is not one
address, is given twice, or is on `backup/messages-media` (only the primary takes
Messages media) is not followed; an address no signed-in account has is logged
and ignored, never matched to another account. A link that cannot run is
recorded in the timeline. Every run
a link starts is recorded with the trigger "Shortcut or link". The table lives in
`Sources/PhotosBackupCore/AutomationCommand.swift` and the actions in
`Sources/PhotosBackup/Automation.swift`.

## Keyboard shortcuts

| Shortcut | Action | Where |
|---|---|---|
| Command-B | Back Up Now (**Back Up Mac** in the menu bar panel) | Backup menu, menu bar panel |
| Shift-Command-P | Pause after current uploads, or Resume | Backup menu |
| Command-. | Stop | Backup menu |
| Shift-Command-A | Archive Messages now | Messages section |
| Command-, | Settings | menu bar panel, app menu |
| Command-Q | Quit | menu bar panel |

Retry Failed Items and Archive Messages Now are also in the Backup menu, without
shortcuts.

## Not done yet

- From the Photos library, Live Photos upload as their still image; the motion
  part is not sent, because gpmc cannot attach it. The iCloud Photos source
  sends the still and the motion as two separate files.
- Google storage-full detection: gpmc 0.9.0 drops the response that tells a
  full account from any other refusal, so the bridge cannot report
  `storage_full`. The app has the wording and an Overview banner ready for it; for
  now a full account shows up as failed items.
- Shared albums and other people's items are skipped, since PhotoKit does not
  hand out their originals.
- The Mac app has no App Intents or Shortcuts actions: a SwiftPM build cannot
  emit their metadata, so `photosbackup://` links are its automation surface
  (the iOS app has a **Back Up Photos** action).
- Messages attachments that exist only in iCloud cannot be archived or uploaded
  until Messages has downloaded them to this Mac.
- Google caps an album at 20,000 items. gpmc splits a larger new album into
  "Name 1", "Name 2" and so on, but the app only remembers the first.
- macOS release builds are not notarized, and the update from 0.15.0 or earlier
  to a release signed with the project's certificate asks for the permissions
  once more (see [Updating](#updating)). Windows remains an unsigned preview.
- If the response to creating a Google album is lost (a timeout, a crash, or
  a quit that outlasts the 15-second stop), the album exists but the app never
  learned its id, and the next run creates another. gpmc cannot list albums,
  so the orphan cannot be found again automatically.
- Deleting an item from Google Photos does not send it again, unless it is
  still in a backed-up Photos album that is updated later (since v0.5.4);
  Re-check Backups does. Edits are sent again only while Back up edits again is on.
- Messages deleted from the Mac stay in the archive, and there is no restore
  tool: the dated database copies are for a manual restore.
- The in-app conversation preview reads a conversation's whole `messages.json`
  before showing its last 200 messages. Very large conversations may use
  substantial memory; the browser page remains available for the full archive.
- Replicate on the Mac has run against real accounts with one reference and
  three targets (December 2026). Not measured: an album joined from someone
  else, partner sharing, and downloading another person's photo from a shared
  album. [REPLICATE.md](REPLICATE.md) has the full list.
- Replicate cannot take a photo out of an album, delete an album or restore
  from the trash (gpmc has no call for the first two); it lists what you
  would do by hand. Whether an album is shared is read from Google's record
  of the album; one whose state cannot be read stops album creation on that
  account.
- Replicate has a page in every app. The Windows, Android and iOS ones have not
  been run against a real account; on a device, only the iOS engine has been
  started, on an iPad. On iOS the app has to stay
  open for the length of a run ([REPLICATE.md](REPLICATE.md#on-ios)).
- Automated tests do not cover real Google services. A 2026-10-16 live check
  on macOS, Windows, and Android confirmed selected fixtures as Original
  quality, no account-storage use in Google Photos, and matching downloaded
  SHA-256 hashes. This finite check does not promise unlimited storage; see the
  [live validation report](https://github.com/ayush5harma/google-photos-backup/releases/download/v0.4.0/live-validation.md).

## Development

```sh
swift test                                                # Swift Testing
python3 -B -m unittest discover -s Bridge/tests           # bridge tests against a fake gpmc
SNAPSHOT_FIXTURE=1 scripts/snapshots.sh /tmp/shots        # fixture screenshots
scripts/e2e.py --app "build/Photos Backup.app"            # end-to-end run
git show v0.5.7:Bridge/gpmc_bridge.py > /tmp/gpmc_bridge_0.5.7.py
PHOTOS_BACKUP_BENCH=1 PHOTOS_BACKUP_BENCH_BASELINE_BRIDGE=/tmp/gpmc_bridge_0.5.7.py \
  swift test --filter UplinkBenchmarkTests                # ~500 items over a simulated link
```

**Release check: Original stays free.** Every upload path sends Original as
gpmc's `saver=False, use_quota=False` (tests in `Bridge/tests/test_uplink.py`,
`test_original_real_gpmc.py` with `GPMC_SITE_PACKAGES` set), but only Google
decides what counts against storage. Before a release, note the account's
storage figure at one.google.com/storage, back up one new video of a few
hundred MB at Original quality, and check the next day that the figure has not
grown by that much.

See [CONTRIBUTING.md](../CONTRIBUTING.md) for what each layer covers and what the
end-to-end run needs.

- `Sources/PhotosBackupCore`: everything that needs neither PhotoKit nor a
  process: the bridge protocol, persisted state, the planner, retry, rate-limit
  and conditions rules, history, timeline and report, the links, and the Messages
  archive.
- `Sources/PhotosBackup`: the app: PhotoKit library and exporter, the bridge
  runner, the engine, Keychain, SwiftUI views, the menu bar panel and the
  Settings tabs.
- `Bridge/gpmc_bridge.py`: the line protocol. Its docstring is the
  specification: one JSON request on stdin (or, from the Mac app, a serve
  session of one request per line), NDJSON events on stdout, logs on stderr.
  The pinned gpmc version is in `Bridge/requirements.txt`.
- The bridge log is `~/Library/Application Support/io.github.ayush5harma.PhotosBackup/Logs/bridge.log`
  (Settings > Advanced > Show Logs in Finder).

## Credits

This project is possible because of [gpmc](https://github.com/xob0t/gpmc) and
the other projects listed in [ACKNOWLEDGEMENTS.md](../ACKNOWLEDGEMENTS.md).
This app is MIT too; see [LICENSE](../LICENSE).
