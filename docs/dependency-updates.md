# Dependency updates: gpmc and icloudpd

The apps depend on two unofficial clients, each pinned: `gpmc` for Google Photos and `icloudpd` for iCloud.

## gpmc

`gpmc` is the shared, unofficial Google Photos client used by the desktop uploader and the Android app. It is pinned independently where each platform packages or validates it:

| Location | Purpose |
| --- | --- |
| `Bridge/requirements.txt` | Desktop uploader dependency |
| `Android/app/build.gradle.kts` | Android's embedded Python dependency |
| `Android/app/src/main/python/android_bridge.py` | Android compatibility guard |
| `scripts/verify-windows.ps1` | Windows package verification expectation |

Dependabot checks `Bridge/requirements.txt` daily and opens at most one `gpmc` pull request. It does not update the Android pin or compatibility checks automatically.

The `Monitor gpmc updates` workflow also runs daily. It reads only release metadata from PyPI and the upstream GitHub releases API. When a stable version is newer than the oldest platform pin, it creates one review issue marked with that version. Existing open or closed review issues suppress duplicates. The workflow has read-only repository access except for its issue-creation job; it never installs, imports, or executes a newly released package.

Use **Run workflow** with `dry_run` enabled to inspect what would be reported. When reviewing an update, keep every affected pin and compatibility check in sync, run the platform checks named in the issue, and validate sign-in and upload behaviour when the upstream change could affect it. Closing the review issue intentionally acknowledges that version, including when its update is deferred.

## icloudpd (iCloud)

The iCloud sign-in and download code comes from `pyicloud_ipd`, part of [icloud-photos-downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader), pinned to one commit in `Bridge/requirements.txt`. `Bridge/icloud_bridge.py` also patches its sign-in (`with_frame_id`, `sms_frame_id`). Apple can change its sign-in at any time. In December 2026 it did, and new sign-ins failed for 11 days before anyone here noticed, because people already signed in were not affected.

### Sign-in canary

The `iCloud sign-in canary` workflow runs daily. It installs the pinned requirements and has the bridge sign in a made-up `example.com` account with a made-up password. No real account is used. It tries up to three times, because Apple can turn down one attempt and accept the next, and prints one line with a verdict, the exception class and the status of `signin/init` for each attempt:

| Verdict | Meaning | Scheduled run | Pull request |
| --- | --- | --- | --- |
| `healthy` | The first sign-in step was accepted and the made-up account was then turned down | passes | passes |
| `refused` | Apple answered with 503 or another 5xx | opens an issue | fails |
| `unexpected` | Any other answer or error, including a successful sign-in | opens an issue | fails |
| `network` | Apple could not be reached, so nothing was checked | warns | warns |

It also runs on pull requests that change the pin or the bridge, so a change is tried against Apple before it merges.

On 22 December 2026 a GitHub-hosted runner got the same `healthy` verdict as a home connection, so Apple was not refusing the runner for where it is. That was one address on one day. If the canary reports `refused` while signing in works from home, Apple has started treating runners differently: close the issue and stop the schedule until the check can run somewhere else.

An open issue titled `iCloud sign-in canary: ...` means new iCloud sign-ins in the released apps are probably failing. Follow the checklist in it: look for an upstream fix, bump the pin or patch the bridge, check the canary on the pull request, and release. No second issue is opened while one is open; close it once sign-in works again.

A healthy run shows only that Apple still accepts the start of a sign-in. It does not test two-factor codes, saved sessions, or listing and downloading photos.

To run it by hand, with the requirements installed into a directory:

```sh
python3 -I -B scripts/icloud-sign-in-canary.py --site-packages <directory>
```

**Run workflow** with `dry_run` enabled says what issue would be opened without opening it.

### Upstream releases

The `Monitor icloudpd updates` workflow runs daily and reads GitHub metadata only. When the latest stable upstream release has commits the pin does not, it opens one issue per version with the release date, how far behind the pin is, and the commit titles that mention signing in. Open or closed issues suppress duplicates.

The issue is a prompt to read, not an order to update. The pin also carries the download and clean-up code, which can only be tested with a real iCloud library. Look for a sign-in change that the bridge needs, decide whether to patch the bridge or move the pin, and close the issue either way. Dependabot does not update this pin.
