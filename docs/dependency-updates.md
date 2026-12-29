# Dependency updates: gpmc and icloudpd

The apps depend on two unofficial clients, each pinned: `gpmc` for Google Photos and `icloudpd` for iCloud.

## gpmc

`gpmc` is the shared, unofficial Google Photos client used by the desktop uploader, the Android app and the iOS app's Replicate engine. It is pinned independently where each platform packages or validates it:

| Location | Purpose |
| --- | --- |
| `Bridge/requirements.txt` | Desktop uploader dependency |
| `Android/app/build.gradle.kts` | Android's embedded Python dependency |
| `Android/app/src/main/python/android_bridge.py` | Android compatibility guard |
| `scripts/verify-windows.ps1` | Windows package verification expectation |
| `iOS/Python/requirements.txt` | iOS's embedded Python dependency, with its hash |
| `iOS/Python/ios_bridge.py` | iOS compatibility guard |

Dependabot checks `Bridge/requirements.txt` daily and opens at most one `gpmc` pull request. It does not update the Android or iOS pins or compatibility checks automatically.

The `Monitor gpmc updates` workflow also runs daily. It reads only release metadata from PyPI and the upstream GitHub releases API. When a stable version is newer than the oldest platform pin, it creates one review issue marked with that version. Existing open or closed review issues suppress duplicates. The workflow has read-only repository access except for its issue-creation job; it never installs, imports, or executes a newly released package.

Use **Run workflow** with `dry_run` enabled to inspect what would be reported. When reviewing an update, keep every affected pin and compatibility check in sync, run the platform checks named in the issue, and validate sign-in and upload behaviour when the upstream change could affect it. Closing the review issue intentionally acknowledges that version, including when its update is deferred.

## The Python inside the iOS app

`iOS/Python/requirements.txt` pins every package the iOS app embeds, each with the SHA-256 of its wheel, and `scripts/fetch-ios-python.sh` pins the CPython build it embeds. `iOS/README.md` (Build) says how to move them. Dependabot is not set to send version updates for either: a `gpmc` pull request for iOS alone would leave the other platforms behind, and nothing watches for a new CPython or OpenSSL, so look for a newer [Python-Apple-support release](https://github.com/beeware/Python-Apple-support/releases) when preparing a release.

Dependabot does read `iOS/Python/requirements.txt` for security advisories, and opens a pull request for each package an advisory names (it did for `urllib3` and `requests` on 26 December 2026, the day the file landed). Such a pull request runs the iOS job, which runs the bridge tests against the new packages and the Simulator run, so it can be merged when that passes. Then give Android the same version: `requests`, `rich`, `bbpb` and `urllib3` are named in `Android/app/build.gradle.kts`, which Dependabot does not read.

`urllib3` is 2.x on iOS and Android and 1.26.20 on the Mac and Windows, because `icloudpd` pins `urllib3` and `requests` exactly and those two apps install them with it. The 1.26 line has published advisories (about decompression, proxies and redirects) that are fixed only in 2.x; they stay in the Mac and Windows bundles until the `icloudpd` pin moves or is overridden, and Dependabot does not show them, because it does not resolve what a git dependency pulls in. The two lines differ in how a download cut short arrives: 1.26 hands the engine a short read, 2.x raises `ChunkedEncodingError`. The engine reports both as a transfer to try again, and `Bridge/tests/test_cut_download_real_requests.py` asks that of the real `requests` against a local server. CI runs it against the Mac's packages (`test.yml`) and against iOS's (`ios.yml`).

## icloudpd (iCloud)

The iCloud sign-in and download code comes from `pyicloud_ipd`, part of [icloud-photos-downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader), pinned to one commit in `Bridge/requirements.txt`. `Bridge/icloud_bridge.py` also patches its sign-in (`with_frame_id`, `sms_frame_id`, and two later upstream fixes the pin lacks, `srp_keeps_salt` and `with_sms_answer`; upstream 1.37.0 refuses to build its service without a password or saved session, so the text-message tests in `test_icloud_pinned_sign_in.py` need a new setup when the pin moves there). Apple can change its sign-in at any time. In December 2026 it did, and new sign-ins failed for 11 days before anyone here noticed, because people already signed in were not affected.

### Sign-in canary

The `iCloud sign-in canary` workflow runs daily. It installs the pinned requirements and has the bridge sign in a made-up `example.com` account with a made-up password. No real account is used. It prints one line with a verdict, the exception class and the status of every `signin/init` (the first sign-in step) it sent, so a rising refusal rate is visible in the log:

| Verdict | Meaning | Scheduled run | Pull request |
| --- | --- | --- | --- |
| `healthy` | The first sign-in step was accepted and the made-up account was then turned down | passes | passes |
| `refused` | Apple answered with 503 or another 5xx, or still answered 400 (code `-900007`) after every repeat | asks again from a second runner | fails |
| `unexpected` | Any other answer or error, including a successful sign-in | asks again from a second runner | fails |
| `network` | Apple could not be reached, so nothing was checked | warns | warns |

**A 503 cannot tell an outage from a rate limit.** On 23 December 2026, after about twenty first steps in a few minutes from one connection, Apple answered 503 to every request, which is also how the December outage looked. Apple also turns down some first steps at random with 400 (5 of 8 in one measurement). So the canary is sparing:

- The bridge repeats a refused first step up to four times. The canary signs in twice at most, so one job sends at most eight first steps, and two when a single refusal is followed by an accepted step. It stops at the first 503.
- A scheduled or manual run opens an issue only when a second job, on a fresh runner ten minutes later, is refused or unexpected too. That is at most sixteen first steps in a run.
- On a pull request, a refusal may be the runner being rate-limited. Re-run the job later before blaming the change. Do not re-run it repeatedly, and do not probe Apple from your own connection in a loop.
- A step that fails to import the library fails the job. It is a broken install, not an answer from Apple.

It also runs on pull requests that change the pin or the bridge, so a change is tried against Apple before it merges.

An open issue titled `iCloud sign-in canary: ...` means new iCloud sign-ins in the released apps are probably failing. First try one new sign-in in the released app. If it fails too, follow the checklist in the issue: look for an upstream fix, bump the pin or patch the bridge, check the canary on the pull request, and release. No second issue is opened while one opened by the workflow is open; close it once sign-in works again.

On 22 December 2026 a GitHub-hosted runner got the same `healthy` verdict as a home connection, so Apple was not refusing the runner for where it is. That was one day. If the canary keeps reporting `refused` while signing in works from home, Apple has started treating runners differently: close the issue and stop the schedule until the check can run somewhere else.

A healthy run shows only that Apple still accepts the start of a sign-in. It does not test two-factor codes, saved sessions, or listing and downloading photos.

To run it by hand, with the requirements installed into a directory (this asks Apple, so not more than once or twice in a row):

```sh
python3 -I -B scripts/icloud-sign-in-canary.py --site-packages <directory>
```

The unit tests also run the pinned library against a stubbed transport, without network access, when `CANARY_SITE_PACKAGES` names that directory.

**Run workflow** with `dry_run` enabled says what issue would be opened without opening it.

### Upstream releases

The `Monitor icloudpd updates` workflow runs daily and reads GitHub metadata only. When the latest stable upstream release has commits the pin does not, it opens one issue per version with the release date, how far behind the pin is, and the commit titles that mention signing in. An open or closed issue that the workflow opened suppresses duplicates.

The issue is a prompt to read, not an order to update. The pin also carries the download and clean-up code, which can only be tested with a real iCloud library. Look for a sign-in change that the bridge needs, decide whether to patch the bridge or move the pin, and close the issue either way. Dependabot does not update this pin.
