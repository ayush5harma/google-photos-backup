# Changelog

What changed in each release, newest first. Downloads and full notes are on the [releases page](https://github.com/ayush5harma/google-photos-backup/releases). Numbers like #49 are GitHub issues.

## 0.15.1 (2027-01-01)

- Mac: every release is now signed with the project's own certificate, the same one each time, instead of a new throwaway signature per build. macOS ties Full Disk Access and Photos access to the app's signer, and until now each release had an identity of its own (measured 2027-01-01 on 0.14.1 and 0.15.0), so an update was a new app to it. **This update asks once more**: turn Full Disk Access on again and allow Photos. The keychain item follows another rule in macOS and may still ask after an update: choose **Always Allow**. The certificate is self-made, not from Apple: the app is still not notarized, and macOS still asks before the first open of a downloaded copy.
- Mac, how a release is built: the app is built in one job, signed in a second that installs nothing and starts nothing from the app, and checked and packaged in a third that has no key. The key is in a GitHub environment that only release tags may use, after the owner's approval. The release fails unless the signature verifies and the bundle and every program in it are signed with exactly the pinned certificate. The Mac build jobs no longer repeat the test suites; those run on the release commit before it is tagged.
- Tested: a throwaway certificate signs two different builds, and macOS's own check (`codesign --verify -R`) accepts the second build against the first one's recorded identity and refuses an ad hoc build; an app changed after signing, a program inside it changed after it was signed, and a program inside signed by anyone else are refused (`scripts/tests/test_mac_signing.py`, also in CI).
- Tested on GitHub before this release: two trial builds went through the signing jobs on Apple silicon and Intel. Downloaded to a Mac, each is signed with the certificate on the app and the 66 programs in it, the builds count as one app to `codesign --verify -R`, and the ad hoc 0.15.0 does not.
- Not tested: a real update from one signed release to the next with the permissions watched on a Mac; the first chance is the update after this one. Whether the keychain item asks again between two signed releases.

## 0.15.0 (2026-12-31)

- Mac, new: **Conversation albums**. In **Settings > Messages**, press **Conversations…** and turn on the conversations you want. The photos and videos of each one are backed up into its own Google Photos album in your primary account, named after the conversation with "– iMessage", each dated by its message. By default each one is archived once it is in its album, so it shows there and not in the main Google Photos view (**Archive after adding to the album**); a photo Google Photos already had, or one that is also backed up from your Photos library, is left in the main view. A photo sent in two conversations is uploaded once and added to both albums. Photos that Messages has not downloaded to this Mac are counted as "not on this Mac" and are not sent. Stickers, link previews, audio and documents are skipped. Message text is never read, and nothing is removed from Messages or from Google Photos. It needs Full Disk Access, as Messages media does. Windows, Android, iPhone and iPad have no Messages source.
- Mac: a conversation's name is shown on that list and used as its album's title in Google Photos, and nowhere else. It is the group's own name, else the contact's name if you allow Contacts access (**Show Contact Names…**), else the number or address. The Contacts permission text and the privacy page now say that a contact's name reaches Google Photos this way.
- Mac: media that **Back up photos and videos from Messages** uploaded earlier is added to its conversation's album when that conversation is turned on, without a second upload, and is then archived like the rest. It keeps the date it was uploaded with.
- Mac: the archive step is the last thing a backup does, after the photos of your Photos library. What an album already holds is archived even after its file has left Messages.
- Mac: turning a conversation off stops new uploads from it, also in a paused or waiting backup and for what **Retry** would put back; only a batch already on its way finishes. Turning one on or off, also the last one, never stops a backup that is running. The choices belong to the primary account and are cleared when it changes or the only account is removed.
- Tested: in unit tests on made-up Messages databases, and end to end with the app's real engine and uploader against a stand-in for Google Photos: a conversation chosen in a made-up library, its files uploaded dated by their messages, filed into one album and archived; a second run sends nothing; what Google already had and what is also a Photos item stay in the main view; 501 items are filed in two steps; what an album holds is archived after its files are gone; a conversation turned off before, during or after the read is not sent; turning the last one off leaves the rest of a backup; an item whose conversation was not read is not written off; a refused album names no conversation. Three fresh reviews were made and their findings of medium and above fixed. The uploader's archive command was run as a real process against the stand-in with each kind of failure. The Settings list was rendered with made-up conversations in light and dark. Counts only were read from one real Messages library (seven conversations) to check the reader; nothing was uploaded from it.
- Not tested: a real Google account with this build, Contacts names and the Contacts prompt on a real Mac, a library with thousands of conversations, Pause and Resume or Stop during the album or archive step on a real run, a rate limit or a sign-in failure during the archive step in the app, an album whose create went unanswered, and two Google accounts. That the archive step comes after the Photos library's photos is reasoned from the code, not shown by a test: a test process cannot export from Photos. That the choice is asked again after a wait (offline, on battery, held by Google) is tested for the rule only, not with a real wait, and that a scan ended by turning the last conversation off still starts the Photos backup is not tested. The earlier run that this feature was modelled on (one conversation, 4,037 items, by script on 2026-12-30) did not use this code.
- Known: a conversation's album is made in the primary account only. A photo archived from a conversation and backed up from your Photos library only by a later backup stays archived, because Google Photos keeps one copy; unarchive it in Google Photos to see it in the main view. If Google does not answer when an album is created, the next backup creates it again and the first is left with up to 500 items. A date that Messages recorded wrongly but plausibly (after 1971, not in the future) is believed.

## 0.14.1 (2026-12-30)

- iPhone and iPad, **faster uploads** (#152): photos are now prepared while others upload, instead of a batch of 20 being exported, checked and sent before the next one starts. Three originals are exported at a time. An account begins its next batch once the files of the one before are up, without waiting for its filing, or for a slower account until 1 GB is held for it. Uploads at once were 8 per account everywhere; they are now 16 on Wi-Fi, 4 on mobile data or a hotspot and 8 otherwise. What is prepared ahead stays within two batches or 1 GB and leaves the free-space margin alone.
- iPhone and iPad: **Overview** shows the upload speed while a backup runs, and says **Backing up over mobile data** when it is.
- iPhone and iPad, fixed: the two notification switches start on, but the app asked iOS for permission only when one was turned on by hand, so a new install was never asked and never notified. It is now asked when the welcome guide ends, at the next **Back Up Now**, or from **Settings > Notifications**; never at launch or by a run iOS starts. Someone already set up who uses only automatic runs is asked at their next **Back Up Now**. While iOS refuses, the switches show off.
- iPhone and iPad: the system log now has one line of numbers per batch and per run (items, bytes, time spent exporting, hashing, uploading, committing and waiting), with no names.
- On an iPhone over Wi-Fi a chat's 451 photos and videos uploaded in about four and a half minutes, about 100 items a minute; the same kind of files went at about 56 a minute before. Not tested: Pause, Stop and a change from Wi-Fi to mobile data during a run on a device.
- Tested: that run used a build from before the last review's fixes; none of its items failed, **Overview** read "Up to date" afterwards and the speed line was shown. The new rules are tested in unit tests with a made-up Google client (what overlaps what, what is held ahead, the caps, the speed line, the timing sums, a cancelled send, when the notification question is put); the app compiles for iOS. Not tested: the mobile-data wording on a screen; the network-change and end-of-run waiting fixes, which are in the app and have no automated test; an iPad; two Google accounts.

- iPhone and iPad, small fixes to the archive step from its last review: turning a chat off or forgetting the folder now stops a running archive step for that chat, and forgetting unreadable choices no longer turns archiving back on. Tested in unit tests only.
- Mac, Windows and Android: no change beyond the version number.

## 0.14.0 (2026-12-29)

- iPhone and iPad, new: **WhatsApp chats as a source** (#148). In **Settings**, choose a WhatsApp data folder in the Files picker, then turn on the chats you want on the **Chats** page. Their photos and videos are backed up into one album per chat, named "WhatsApp – " and the chat's name, each dated by its message. A photo sent in two chats is uploaded once and added to both albums. By default each one is archived once it is in its album, so it shows there and not in the main Google Photos view (**Archive after adding to the album**); a photo Google Photos already had, or one the app knows is also in your Photos library, is left as it is. Stickers, voice notes and documents are skipped, hidden and removed chats are left out, and nothing is ever removed from WhatsApp or from Google Photos. The app never reads message text. This needs a WhatsApp whose folder shows in the Files app; the App Store WhatsApp's does not. Mac, Windows and Android do not have this yet.
- Tested on an iPhone (iOS 27.4) with a real WhatsApp folder and a real Google account, with test builds of this change: the folder was chosen in the Files picker and was still readable after the app was closed and opened again; four chats were turned on and their 284 photos and videos, 50 of them videos, went into four albums named after the chats, every item at original quality and dated by its message; Photos items were sent before chat items; a later run archived the 229 items that only the chats had added and left alone every item Google already had, including 47 that are also in the phone's Photos library; Google's storage page showed the same figure before the uploads, after them and 25 minutes later. With a later test build two more chats (83 items) were uploaded and the 54 that only the chats had added were archived in that same run, the 29 that Google already had were left alone, and **Overview** read "Up to date" afterwards. Also tested on made-up folders in unit tests, in the Simulator and end to end against a stand-in for Google Photos.
- Not tested: Pause during the archive step, a refused item and a hold at the end of a run on a device, and the fixes from the last review (a chat copy that later becomes a Photos item, stopping when every call is refused), which ran only in unit tests and against the stand-in; a background run; access to the folder after the phone restarts; an iPad; a chat added to an album that already holds its photos (the over-25 question); two Google accounts.
- Known: a chat photo archived before the same photo is backed up from your Photos library (saved to the camera roll later, or its album turned on later) stays archived, because Google Photos keeps one copy of the same file and the app does not unarchive it.
- iPhone and iPad: **Overview** could show "Backing up" with a run's counts after it had ended, or "0 of 0". The line is now shown only during a run, and work with no count says what it is: "Checking for new items", "Reading WhatsApp" or "Archiving". Tested in unit tests; not seen on a screen.
- Mac and Windows, iCloud sign-in with a text-message code: Apple can answer a correct code with an HTTP 409 status, which the app read as a wrong code. It now accepts that answer when Apple's reply also says the code was right. This fix is from iCloud Photos Downloader, whose authors saw the answer with a real account; here it was tested only against a stand-in for Apple.
- Windows, iCloud sign-in: the sign-in library can use an old OpenSSL library from the Windows system folder, and with it about 1 account in 256 would be told its correct password was wrong. The app now always uses the sign-in code that does not have this fault. Found upstream and by reading the code; not seen on a Windows PC. The Mac app already used that code.
- Tested: without a connection to Apple, on the pinned sign-in library with made-up accounts. Not tested: a real iCloud sign-in, and anything on a Windows PC.

## 0.13.1 (2026-12-28)

- iPad: the app now uses the whole screen in portrait and landscape. Before, every page was the iPhone's single column, either narrow in the middle or stretched from edge to edge. **Overview** shows the four counts in one row, with the status and accounts beside the selected albums and recent activity. **Albums** is a grid, **Activity** shows the current run beside the history, **Replicate** has two columns, and **Settings** shows its list with the chosen page beside it. The welcome guide and the sign-in and removal sheets are sized for the larger screen. A narrow iPad window keeps the iPhone layout, and turning or resizing keeps the page that was open, an unsaved time and an open confirmation.
- iPhone and iPad: with no account, **Overview** shows one **Sign In with Google** button and a sentence that holds with nothing selected. It said "back up 0 items" and showed two sign-in buttons.
- iPad: messages name the iPad. They said "iPhone".
- Mac, Windows and Android: no change beyond the version number.
- Tested: on an iPad Pro 11-inch (iPadOS 27) every tab in portrait, upside down and both landscapes, with made-up accounts and albums, and the signed-out **Overview**. The published 0.13.0 file, signed for that iPad, installs and opens, and the part that runs Replicate starts there, which had not been tried on a real device. iPhone layouts were compared with 0.13.0 in the simulator.
- Not tested: a real Google account or photo library on the iPad, Split View and Stage Manager, larger text sizes, the light appearance, other iPad sizes, and removing an account in the new Settings layout.

## 0.13.0 (2026-12-28)

- Every app: **When**, a new choice under automatic backups. **Through the day** is the default and is what each app did before. **Every 3 hours**, **Every 6 hours**, **Every 12 hours** and **Once a day at** a time you pick make an automatic backup run only when one is due. In those choices new photos, a wake or opening the app start nothing earlier, a backup you start yourself never waits and does not count, and a time that passed (the device was off, asleep or the conditions did not hold) stays due, also past midnight, and is made up once, not once per missed time. Changing **When** lets a running backup finish.
- Android: timed backups use the same background work as before, so they run with the app closed. Android may run them later than the time, especially in battery saver.
- Windows: for the timed choices the app adds a task to Windows Task Scheduler, in a folder named **Photos Backup**, so that a backup also starts after **Quit**. It runs as you, without administrator rights, only while you are signed in to Windows; it is removed when you choose **Through the day** or turn automatic backups off, and by the uninstaller.
- Mac: a timed backup starts while the app is running, which it is whenever its icon is in the menu bar, and shortly after a wake when the Mac slept through the time. After **Quit**, the backup that came due starts when you next open the app. A background item that would open the app for it is built but switched off in this release (#141): it has not been tried on a Mac, and it does not yet wait for the network and power conditions.
- iPhone and iPad: iOS decides when an app may work in the background, so the time you choose is the earliest moment, not a promise. The app now also asks for the short app refresh turns (about 30 seconds), in which it sends only a small backlog (20 items or fewer and about 20 MB at most) and leaves a larger one for a longer turn. A timed backup that iOS cuts short stays due.
- iPhone and iPad: a **Back Up Photos** action for the Shortcuts app, for the two things iOS lets no app arrange by itself: a backup at an exact time, or when the charger is connected. The steps are in **Settings > Backup**. The action does not open the app, keeps to your Wi-Fi and charging conditions, and answers with what it sent or why it sent nothing.
- Android: the four destinations are now a floating pill at the bottom, with the page scrolling behind it. It hides while the keyboard is up, and no name is cut off at the largest text size.
- Android: the line under the selection count is now true. It counted every photo you picked, including ones already in the list, and still said "1 selected" after you removed the item.
- Mac and Windows: an update now downloads in up to eight parts at once and goes on from where it stopped, as on Android since 0.12.1. GitHub's download host limits each connection, so one connection gave 8 to 45 KB/s on the link this was measured on.
- Windows: when `settings.json` cannot be read, the app no longer writes anything over it or removes the sign-in entry or the scheduled task. A new **Start With New Settings** button, which only acts when you press it, keeps the old file under a dated name and starts from defaults.
- Tested: unit tests on every platform. On a Pixel 9 Pro (Android 17): the pill's tests, including the largest text size on a narrow screen, and **Select media** and **Device folders** by hand, with no upload. Windows CI, on real Windows runners as a standard user: the scheduled task is registered, survives Quit, starts the app when run by hand, and is removed by the uninstaller; the Start With New Settings button was pressed on the installed app. The iOS Simulator run covers the schedule, a cut-off run, the refresh turn and the Shortcuts action against a fake Google. The Mac and Windows downloads each fetched a published release with the checksum matching (222 and 132 KB/s).
- Not tested: no timed backup has yet been seen starting at its own time on any real device. The Windows task and the Windows download have not run on a real PC, and nothing new on iOS has run on a real iPhone or iPad, where only iOS decides how often the app gets time. The pill was looked at in the dark theme only.

## 0.12.1 (2026-12-27)

- Mac: the app's icon now follows the icon style chosen in System Settings. With the style set to Dark, Finder, Stage Manager and the Dock tile of the app when it was not running showed the white tile; only the running app's Dock tile was dark, because the app drew that one itself. On macOS 26 and later the bundle now carries a light and a dark icon that the system draws, and the app no longer sets its own Dock image there: the running app's Dock tile follows the icon style, where before it followed the light or dark appearance.
- Android: updating the app is faster and survives leaving it. GitHub's download host limits each connection (8 to 45 KB/s on the connection this was measured on), so the update now downloads in up to eight parts at once, each retrying by itself. It runs as background work with a notification, where before Android froze the app seconds after you switched away and the download started again from nothing. A download that was interrupted goes on from where it stopped when you tap Update again, and one that finished while you were elsewhere waits, with a notification, for you to come back and tap Update.
- Android: a downloaded update is no longer thrown away when Android cannot show its install screen or you dismiss it; it is checked again and installed at the next tap.
- Windows and iOS: no change beyond the version number.
- Tested: on macOS 27.4 with the icon style set to Dark, the icon the system hands out for the app (what Finder draws) is the dark tile for the new build, built locally and by the release workflow, and the white tile for 0.11.1. On a Pixel 9 Pro (Android 17) a copy of this code downloaded the 49 MB 0.12.0 release in 412 s (120 KB/s) with the checksum matching, where one connection gave about 30 KB/s; in the app it went on downloading for two minutes with the app in the background, announced the finished download, and the update installed from that file after the tap. Not tested: an interrupted download resuming on a phone, and a refused background start. Not looked at: the Dock and Stage Manager themselves, the Clear and Tinted styles, and macOS 14, 15 and 26, where Finder may now show the system's rendering of the light tile in place of the old file.

## 0.12.0 (2026-12-27)

- Mac, Windows and Android: the app now looks for a newer version when you open it or bring it to the front (a Mac app started at login, or a Windows app started hidden, waits until you bring it up), at most once a day, and offers it in a banner with **What's New**, **Update** and **Later**. Nothing is downloaded or installed until you press **Update**, and the download is checked against GitHub's SHA-256 as before.
- **What's New** opens inside the app and shows the notes of every release the update brings, newest first, so someone two versions behind sees both. The notes are shown as plain text: no web view, no images, no links that open by themselves.
- **Later** hides the offer until the app is next started, or until a later daily check finds the update again. **Skip This Version**, in What's New, hides it until a newer version exists; **Check for Updates** still shows it.
- **This changes what the app contacts.** Until now nothing reached GitHub unless you pressed Check for Updates. Now the release list is asked for when you open the app: at most once a day, or at each start while an update you have neither installed nor skipped is waiting, and an hour after a check that failed. The request carries no account or device detail. **Check for updates automatically**, beside Check for Updates, turns it off (Mac: **Settings > Advanced**; Windows: **Settings > About**; Android: **Settings > About your connection**).
- If the app's settings cannot be read, it makes no automatic check, and a check you ask for records nothing, so a damaged settings file is never replaced by defaults on its own.
- Android: an update is also refused while a sign-in is in progress.
- Copies up to 0.11.2 do not check by themselves: update them once with **Check for Updates**, and later versions will offer themselves.
- iPhone and iPad: no change beyond the version number. The iOS app updates through Eider or your signing tool.
- Tested by unit tests on all three platforms, by Windows CI drawing the banner and the What's New dialog, and on a Mac by the update end-to-end run (a sandboxed copy replaces itself from a release list on loopback, relaunches, and refuses a download with the wrong checksum). The banner and What's New were not exercised by hand on a Mac, a Windows PC or a phone before release.

## 0.11.2 (2026-12-27)

- Android: every upload is now sent with the time the photo was taken, or, when the phone knows none, the time the file last changed. Before, it was sent with the time of the backup, so a photo with no capture time inside it (a screenshot, a picture saved from a chat, some videos) was filed under the day of the backup (#118). Google Photos is expected to use the capture time inside a photo when there is one, so those should not have been affected. Photos already uploaded keep the date they were given: a second backup does not send them again. You can change a photo's date in Google Photos itself.
- Windows: the iCloud Photos page no longer says "no source photo is deleted" above the switch that moves backed-up items to Recently Deleted. It now says the backup itself deletes nothing unless that option is on.
- Mac, iPhone and iPad: no change beyond the version number.
- Tested on a Pixel 9 Pro with Android 17, against the phone's own photo library: the copy the app uploads carries the old picture's time. No upload to a real Google account was made in this test, so the date Google Photos then shows was not looked at.

## 0.11.1 (2026-12-26)

- iPhone and iPad: the Replicate engine's network libraries move to urllib3 2.8.1 and requests 2.33.0. The versions 0.11.0 carried (urllib3 1.26.20 and requests 2.32.5) have eight published security advisories between them, about decompression, proxies, redirects and temporary files. None is known to be reachable from the app, which talks only to Google.
- Android: requests moves to 2.33.0, and urllib3 is now fixed at 2.8.1 at build time. Before, each build took whatever urllib3 was newest; the 0.11.0 APK already carried 2.8.1.
- Replicate, every app: a download cut off part-way now says "the download ended before the whole file arrived", whichever way the network library reports the cut. Before, every such cut on Android, and on the other apps a cut in an answer sent in chunks, was listed as "original download failed". Then as now, the next run copies the file. An answer from Google that is cut short elsewhere is now reported as a network failure, not an internal error.
- Mac and Windows: still bundle urllib3 1.26.20 and requests 2.32.3, because the iCloud library requires exactly those. They get the clearer message, not the newer libraries.
- Tested with the real network libraries against a local server that cuts the transfer, on both urllib3 lines, and in the iOS Simulator. Not run on a phone or against a real account, like 0.11.0.

## 0.11.0 (2026-12-26)

- iPhone and iPad: **Replicate**, in a new tab. Pick one Google account as the reference and the app brings the others in line with it, after a preview, with separate confirmations for albums matched by title and for anything moved to the trash. It is the Mac's engine, run inside the app, and the Mac's controller, so it follows the same rules. Keep the app open for the whole run: iOS suspends an app that is not in front. Backups and Replicate never run at the same time.
- Replicate is now in every app: Mac, Windows, Android, iPhone and iPad.
- iPhone and iPad: the download is about 16 MB, up from about 4 MB, because it now carries the Replicate engine (Python 3.13 and gpmc).
- Android: a signed APK ships with this release. It is the same app as 0.10.0's APK with the new version number.
- Mac: "1 items still to take out of albums by hand" now reads "1 item".
- Not yet run on real hardware: Replicate on iOS was tested in the Simulator with synthetic data and has not touched a real account or a real iPhone. Whether a signing tool keeps all of the app's embedded frameworks loadable is untested; if the Replicate tab reports that the engine could not start, that is the likely cause, and backups are unaffected. Windows and Android Replicate also still await a first run on a real account. Please look at the preview before pressing Replicate.

## 0.10.0 (2026-12-24)

- Windows: several Google accounts. **Settings > Google accounts** holds more than one; chosen folders back up to every account whose **Include in backups** switch is on, at the same time. An account added next to another starts left out until you turn its switch on. Device imports and iCloud Photos go to the first account.
- Windows: **Replicate**, as on the Mac. Pick one account as the reference and the app brings the others in line with it, after a preview, with separate confirmations for albums matched by title and for anything moved to the trash.
- Windows: opt-in automatic backups. With **Settings > Automatic backups > Back up automatically** on, chosen folders back up when they change, after the PC wakes and every 30 minutes; the app stays in the notification area and can open at sign-in. Uploads wait on a metered network, with battery saver on and, if you choose, on battery.
- iPhone and iPad: an album addition the app held back can be answered (add or skip), and **Choose Photos** backs up photos you pick, to the primary account and every account **Back up to** includes.
- Mac, Replicate: the page no longer says nothing was charged to storage unless every copy was found again in a complete read and read as 0 bytes. Before, a copy that was not found again, or an account that was not read completely, still got the line.
- Mac, Replicate: a previewed plan is dropped as soon as a backup uploads or changes an album, and you are asked to preview again. Before, a plan made before a backup could create a second album beside one the backup had just made.
- Mac, Replicate: a run that was stopped or failed is no longer shown as done with counts of 0; counts the app never received are not shown at all.
- Mac, Replicate: removing an account keeps the record of which albums were paired, without album titles. Before, the record was deleted, and after signing in again a renamed or since-shared album could get a second album.
- Mac, Replicate: when the list of held albums cannot be read, the page says so instead of showing none.
- A daily check now tries the first iCloud sign-in step with a made-up account and opens an issue when Apple starts refusing it, and another watches for new iCloud Photos Downloader releases, so a break like the one fixed in 0.9.3 is seen before you meet it. Neither publishes anything by itself.
- Not yet run on real hardware: the Windows features above were checked by automated tests against the real uploader and a stand-in for Google, and the iOS ones in the Simulator. Replicate on Windows has not touched a real account. Please look at the preview before pressing Replicate.
- Android: several Google accounts, Replicate and opt-in automatic backups (#97, #102, #105). The signed APK was added to the release on 26 December 2026, the first Android update since 0.6.4. Its unit tests pass and it is signed with the same key, so it installs over 0.6.4; it has not been run on a phone.

## 0.9.4 (2026-12-23)

- iCloud sign-in, second fix. Apple refuses the first sign-in step for some attempts (HTTP 400, code -900007). The app's iCloud library gave up on the first refusal, so 0.9.3 could still end with "iCloud sign-in failed". iCloud Photos Downloader repeats this step; the app now does too, up to four times. Measured against Apple with one account name and a new session each time: 5 of 8 first steps were refused. Only this step is repeated; it carries no password.
- When Apple refuses or rate-limits sign-in, Windows and the Mac now say so ("Apple is refusing sign-in attempts from this app right now. Wait a few minutes, then try again.") instead of the generic failure that asks you to check your account. Windows also shows the "iCloud Photos is unavailable or still indexing" message on the sign-in page, which was hidden behind the generic one.
- Not yet measured before release: the repeat against Apple (after about twenty sign-in steps in a few minutes Apple answered 503 to every step from the test connection, so the measurement has to wait), and a full sign-in with a verification code.
- iOS: no change in behaviour; rebuilt at this version. Android: still 0.6.4; there is no new APK.

## 0.9.3 (2026-12-22)

- iCloud sign-in works again on Windows and the Mac. Apple began refusing the first sign-in step from this app's iCloud library in December 2026 unless one more header is sent, so a new sign-in ended with "iCloud sign-in failed. Check your account, connection, and Apple verification settings." (Windows) or "The iCloud source could not finish" (Mac); accounts already signed in kept working. The app now sends the header. Measured against Apple with a made-up account: refused before, an ordinary wrong-password answer after. Not yet measured before release: a full sign-in with a verification code on a real account.
- The same header is sent when a verification code is requested by text message. Whether Apple needs it there is not measured.
- iOS: no change in behaviour; rebuilt at this version. Android: still 0.6.4; there is no new APK.

## 0.9.2 (2026-12-21)

- Replicate: whether an album on another account is shared is now read from Google's record of the album, not guessed from whose photos are in it. Two things change. An album whose record says it is shared is never filled, even when every photo in it is your own; before, it was offered as a title match. And a private album is no longer taken for a shared one because a few of its entries have no photo in that account's library: 0.9.1 made a second album beside it (#89), now it is paired by title and filled after you confirm. Measured on reads of three real accounts: the field is 2 on the seven albums known to be shared and 1 on the other 1,031. On the saved read of the account where the duplicates were found, the plan creates 3 albums where 0.9.1 planned 9. Not yet run against that account.
- Replicate, what was measured and what was not: the field read 2 on the seven albums known to be shared and 1 on 1,031 others, on three accounts. On three test albums it read 2 after sharing by a link, 2 after inviting a person, and 1 again after each was made private, as on the one that was never shared. Not measured: an album you joined from someone else (none has appeared with a record of its own; it has no title in the read and is never matched), partner sharing, and how soon after a change the read shows it. Nothing re-reads an album between the preview and the run, so the list of titles you confirm is still the last check: do not confirm an account if you know one of the listed albums is shared. If a joined album did come with a record saying private, it would be held only while a tenth or more of its photos are not in your library; for the same reason a private album of ten photos or fewer with one such entry is still left alone and gets a second album.
- Replicate: if the sharing state of any album on an account cannot be read, or is a value never seen before (anything but 1 and 2), no album is created on that account and the preview says its albums could not all be read. Without this, a change on Google's side would have given every album of a matching title a duplicate.
- Replicate: when creating an album fails and an album of that title turns up, it is taken for the one just made only if its record says private. An empty shared album could be taken before.
- Replicate: the line "N shared albums" for the reference account now counts the albums that are shared. It counted albums with an entry that matched nothing in the library, which read 2 for an account with 7.
- Windows and iOS: no change in behaviour; they are rebuilt at this version. Android: still 0.6.4; there is no new APK.

## 0.9.1 (2026-12-21)

- Replicate: videos are now copied. On the first run against real accounts 0.9.0 failed six videos with "Google gave no original download for this item": gpmc documents one download address and a video's original is at another. The copy now tries the other addresses in Google's answer and accepts only a file whose content hash is the item's, so a wrong file is never uploaded. Measured on real accounts: all six videos (up to 131 MB) were copied, with nothing charged to storage.
- Replicate: a copy that Google Photos itself made of a photo (a "remix") is still not copied, because Google serves no file that matches its content hash. It is listed under the files that failed, with "Google's download for this item is not the original file".
- Replicate: an album without a title on an account no longer stops every album from being created there. Only an album that the untitled one could be a copy of (at least half of the untitled album's photos are in it) is held back, and it is listed with the reason.
- Replicate, known defect: an album on another account that reads as shared (it has entries that match no photo in that account's library) is never filled, and the reference album of the same title gets a second, private album there. A read of one real account showed six private albums read this way. Look at "Albums to create" in the preview before running Replicate on an account, and leave the account off if it lists albums that already exist there.
- Replicate: every failed copy leaves a line in the bridge log; a failed download also logs the layout of Google's answer, without any address.
- Replicate: when a run starts, the plan is checked again against the reads it was made from. A plan that would add to an album holding other people's photos, or create an album the reads say to hold back, is refused.
- Windows and iOS: no change in behaviour; they are rebuilt at this version. Android: still 0.6.4; there is no new APK.

## 0.9.0 (2026-12-20)

- Mac: **Replicate**, a new section. Pick one Google account as the reference and the app brings every other signed-in account in line with it: the same photos, the same albums with the same contents, the same archive and favourites. It copies what was done in Google Photos itself, which a backup from this Mac's library does not (#85).
- Replicate previews first. It reads the accounts, shows what it would copy, create, fill and change on each, and changes nothing until **Replicate** is pressed.
- Every copy is downloaded as the original and uploaded the way an Original-quality backup is, the Pixel XL path. Nothing is copied inside Google, and after a run each account is read again and any storage charged for the copies is shown.
- Removals are never automatic. A photo that has left the reference since the last Replicate is listed by name, and it is moved to another account's trash only after you confirm that account's list and the reference confirms it no longer holds the photo. Taking a photo out of an album is listed for you to do by hand.
- Photos in the Locked Folder are left alone on every account.
- Shared albums are replicated as private albums, with the other people's photos in them. Nothing is added to an album on another account that holds other people's photos, and an existing album matched only by its title gets photos added after you confirm that account's list.
- An account left out of backups is not a target, and each target has its own switch.
- Replicate has only been tested against a fake Google. See [docs/REPLICATE.md](docs/REPLICATE.md) for what is not measured yet.
- Windows and iOS: no change in behaviour; they are rebuilt at this version. Android: still 0.6.4; there is no new APK.

## 0.8.0 (2026-12-02)

- iOS: a native iPhone and iPad app (iOS 17 or later), released as an unsigned IPA. It backs up the albums you choose to one or several Google accounts at once, mirrors your albums, and keeps the Mac app's design, settings and records (#79).
- iOS: uploads go through a native Swift client for the same Google Photos protocol gpmc uses, with up to 20 uploads confirmed per request. Its requests are checked byte for byte against gpmc 0.9.0.
- iOS: a backup you start keeps going after you leave the app on iOS 26 and later; automatic backups run when iOS gives the app time.
- iOS: tested in the iOS Simulator against a fake Google server; not yet on a phone or with a real Google account.
- iOS: install and update through [Eider](https://github.com/ayush5harma/eider). The website publishes a source, `apps.json`, that lists each release's IPA with its SHA-256; `scripts/ios-source.py` records a release in it.
- The icon has new colours, a dawn sky from peach to morning blue, and sits on a white tile in light mode and a black one in dark mode (#83).
- Mac: no change in behaviour. The keychain and Google sign-in exchange moved into the shared core so the iOS app uses the same code.
- Android: still 0.6.4; there is no new APK.

## 0.7.0 (2026-12-01)

- Check for Updates inside the app. Mac: **Settings > Advanced** or the app menu. Windows: **Settings > About**. Android: **Settings**. It is manual, offers only stable releases, and checks the download against the SHA-256 GitHub lists before installing (#80).
- Mac: the update swaps the app and reopens it; the old copy goes to the Trash. Releases are not signed with an Apple developer certificate, so macOS may ask again for Photos and keychain access afterwards.
- Windows: the update runs the installer without its wizard pages and reopens the app.
- Android: the update is in the code but there is no 0.7.0 APK yet; 0.6.4 stays the current Android release.
- A new icon: a folded-paper camera aperture on a black tile, drawn by `scripts/draw-icon.swift` (#81).
- A rewritten README and a nine-page website, complete acknowledgements, and updated contributor and security guides.

## 0.6.4 (2026-11-06)

- Mac: uploads are confirmed with Google up to 20 at a time instead of one by one. One account went from about 1.1 to 2.2 photos a second (#72).
- Mac: if Google refuses a batch, its photos are confirmed one at a time, as before.
- Android: a new signed APK, the first since 0.5.0. It installs over 0.5.0 and brings parallel uploads (see 0.6.2) and the uploader fixes from 0.5.2 and 0.5.3.
- Windows and Android still confirm uploads one at a time.

## 0.6.3 (2026-11-05)

- Mac: each Google account uploads at its own pace. A fast account no longer waits for a slow one at the end of each batch (#70).
- Mac: each account row shows its own progress while it backs up.
- Mac: picks, Messages media and device imports go to the first account without holding the others back.

## 0.6.2 (2026-11-05)

- Mac: several Google accounts back up at the same time instead of one after another. Each photo is exported once and sent to every account that needs it (#66).
- Mac: every album safeguard still holds for each account.
- Mac: when Google has trouble keeping up, parallel uploads step down in proportion to how much of a batch failed, and try higher again after a long clean stretch.
- Windows: one uploader for the whole run, up to 32 parallel uploads (automatic or a number you choose), and the speed and time left (#58).
- iCloud backups on Mac and Windows: one Google sign-in per run, up to 8 iCloud downloads and 32 uploads at once (#60).
- Android: one Google sign-in per run and parallel uploads, up to 8 on Wi-Fi and 2 on a metered network (#59). Released in the 0.6.4 APK.

## 0.6.1-preview.2 (2026-11-05, Windows test build)

- A Windows-only test build: 0.6.1 plus the Windows upload and iCloud speed work that shipped in 0.6.2. It was never run on a Windows PC.

## 0.6.1-preview.1 (2026-11-05, Windows test build)

- A Windows-only test build: 0.6.1 plus the Windows upload speed work that shipped in 0.6.2. It was never run on a Windows PC.

## 0.6.1 (2026-11-05)

- Mac: with automatic parallel uploads off, the number you choose is used from the first batch. Before, runs started at 4 and crept up.
- Mac: up to 32 uploads can run at once, up from 16.
- Mac: automatic mode climbs in bigger steps, no longer stops after one slow batch, and tries a higher level again later in a long run.

## 0.6.0 (2026-11-05)

- Mac: back up the same albums to several Google accounts. Each account has its own sign-in and its own record (#49).
- Mac: send backups to all accounts or only the ones you tick, or back up once to a single account.
- Mac: faster uploads. The next batch is prepared while one uploads, one uploader serves the whole run, and parallel uploads adapt to your connection (#50).
- Mac: album safeguards. Hidden photos never go into an album or to any account but the first. More than 25 photos for an existing album wait for you. Photos you removed from a Google album are not put back.
- Upgrading: macOS may ask once whether the app may use its keychain item. Choose Always Allow.

## 0.5.7 (2026-10-27)

- Mac: photos chosen with Choose Photos from the Hidden album now back up. macOS keeps hidden photos from apps, so the app uploads the file the photo picker hands over (#46).
- Mac: such photos keep their capture date, read from the file itself.

## 0.5.6 (2026-10-27)

- Mac: a first fix for photos picked from the Hidden album failing as "No longer in the Photos library" (#46). It did not cover every case; 0.5.7 finished it.

## 0.5.5 (2026-10-27)

- Adding photos to an album no longer gives up on a passing "500" or "503" error from Google. The app waits a few seconds and tries again (#44).
- On Windows this covers adding to existing albums; creating a new album there is unchanged.

## 0.5.4 (2026-10-27)

- Mac: albums no longer stop filling with "404 Not Found" when one photo in a batch has gone from Google Photos. The other photos are added and the missing ones uploaded again (#42).
- Mac: burst photos added to an album one by one now back up.
- Mac: a photo deleted in Google Photos but still in a backed-up album is uploaded again the next time that album is updated.

## 0.5.3 (2026-10-26)

- Large backups no longer stall with "The uploader stopped unexpectedly (exit 0)". About one Google media key in 14,000 was misread (#40). Use Retry Failed for items that failed this way.
- Uploader output the app cannot read is now written to the log instead of being dropped.

## 0.5.2 (2026-10-26)

- Albums fill completely. Since 0.2.0, an existing Google album only ever got its first batch of photos (#38).
- Photos that were backed up but left out of their album are added on the next backup.

## 0.5.1 (2026-10-25)

- Mac: opening the Connected device page no longer leaves the window blank (#36).

## 0.5.0 (2026-10-16)

- Mac: import photos from a connected iPhone or camera.
- Windows: import from connected phones and cameras, and optionally from an Android phone over wireless ADB.
- Android: choose device folders and mirror their names as Google albums.
- Experimental iCloud clean-up: after checking the Google copy byte for byte, move iCloud items to Recently Deleted. Off by default.
- Fixes for Android layout and large text, and for Windows folders it could not read, repeated devices and long paths.

## 0.4.0 (2026-10-15)

- The first Android app: back up the photos and videos you select.
- Windows installers for ARM64 and x64, a fix for the collapsed navigation bar on Windows, and a new icon on every platform.
- A live test on all three platforms showed Original quality without using account storage, and the downloaded originals matched.

## 0.3.0 (2026-10-14)

- Back up straight from iCloud Photos, with two-factor sign-in and its own menu bar controls on the Mac.
- The first Windows preview, as an x64 ZIP.

## 0.2.0 (2026-10-14)

- The first release, for the Mac: back up Apple Photos albums to Google Photos, recreate the albums, resume interrupted uploads, and control it all from the menu bar or Shortcuts links.
- Optional backup of Messages photos and videos, and a readable local archive of your conversations.
