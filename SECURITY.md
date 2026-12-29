# Security reports

Report suspected vulnerabilities privately through
[GitHub private vulnerability reporting](https://github.com/ayush5harma/google-photos-backup/security/advisories/new).
Do not post tokens, account credentials, private page content, photographs,
Messages attachments, Messages archives, or unredacted logs in public issues.

Include the affected version or commit, the steps to reproduce with synthetic
data, and the expected impact. Share only the minimum information needed to
understand the issue. There is no guaranteed response time. Please check the
latest release first, because a problem may already be fixed there.

The apps talk to Google through an unofficial API that this project does not
control. A change on Google's side is not a vulnerability in this repository,
but a way to leak or misuse the credential on your device is.

## What the app holds

- **The Google credential.** `auth_data` contains a long-lived Google master
  token. It is stored in the login Keychain and handed to the uploader over a
  pipe, never in arguments or the environment. Treat a leaked token as a leaked password and sign out of the
  device in your Google account.
- **The Windows and Android credential.** On Windows it is encrypted with the
  Windows account's DPAPI key and sent to the uploader on standard input. On
  Android it is encrypted with a non-exportable Android Keystore key, kept
  where Android does not back it up, and the screens that show it block
  screenshots.
- **The iPhone and iPad credential.** It is stored in the iOS Keychain on the
  device only. Backups use it from a Swift client inside the app; Replicate
  passes it to the Python engine running inside the same process.
- **Replicate's files.** On every platform, account listings and plans, which
  name files and albums, are kept on the device and removed when a run ends.
  The record of what was paired stays, with album titles until either account
  of a pair is removed.
- **The Messages archive.** When you turn it on, the app writes private message
  text, attachments and dated copies of Messages' own database to a folder you
  choose (default `~/Messages Archive`). Folders are created 0700 and
  files 0600, but the folder is a normal folder: if you point it at a synced or
  shared location, whoever can read that location can read your messages. It is
  never uploaded by this app. The Messages features need Full Disk Access.
- **WhatsApp data (Mac, iPhone and iPad).** When you choose a WhatsApp data
  folder, the app keeps a bookmark to it and reads from its database the chats'
  names and each media message's type, date and file path; it never reads
  message text and writes nothing there. It opens and reads only the files of
  chats that are on (with **Include New Chats**, also chats that appear later);
  of other chats it checks that each file is there, to count it, without opening
  it. The database is copied to a private temporary folder first, and the copy,
  which holds every message, is deleted after reading (one left by a killed app,
  at the next launch or read). The Mac app also copies each file it sends into
  its upload staging folder, to date the copy, and deletes it once sent. The
  app's own records hold hashes of chat addresses, file paths and bytes, not the
  addresses or names. Chat names are shown only on the Chats list and leave the
  device only as album titles in your Google Photos; they are kept out of the
  timeline, logs and notifications. The chat hashes are not salted: someone who
  holds the app's files and guesses a phone number can confirm it. The Mac app
  is not sandboxed; it looks at a WhatsApp folder only after you choose it.
- **Logs and reports.** The timeline and the diagnostic report redact tokens,
  addresses, phone numbers, staging paths and your home folder's name, but read a
  report before you attach it.

## Updates

The Mac, Windows and Android apps look for an update only on GitHub: when you
choose Check for Updates, and, unless you turn off **Check for updates
automatically**, when you open the app (at most once a day, or at each start
while an update is waiting). That request carries no account or device
detail. Release notes are shown as plain text: no web view, no images, no
links that open by themselves. Nothing is downloaded or installed until you
press Update. The download
is taken from this project's GitHub release over HTTPS and compared with the
SHA-256 that GitHub lists for the file before anything is installed. That
protects against a damaged or swapped download; it is the same trust as
downloading the file from the release page yourself, because Mac and Windows
releases carry no developer-certificate signature. Android accepts only an APK
signed with the key the installed app already has. The iOS IPA is unsigned and is
updated by the tool that signs it; see
[iOS install](iOS/README.md#install). See [Updating](docs/REFERENCE.md#updating).

The uploader is an unofficial Google Photos client; see the README.
