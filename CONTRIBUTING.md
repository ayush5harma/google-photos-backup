# Contributing

Start with a focused issue for substantial changes. Include your operating system version,
app commit, reproduction steps using sample media, and expected behavior. Never
attach credentials, personal photos, Messages databases, or unredacted logs.
Report vulnerabilities through [SECURITY.md](SECURITY.md). Everyone taking part
follows the [code of conduct](CODE_OF_CONDUCT.md).

## Development

Each app builds and tests on its own platform. Use the one you are changing.

| App | You need | Build | Test |
| --- | --- | --- | --- |
| macOS | macOS 14+, Xcode 26 or later (CI uses 26.3), [uv](https://docs.astral.sh/uv/) | `swift build`, or `scripts/build-app.sh --identity -` for a complete app | `swift test` and `python3 -B -m unittest discover -s Bridge/tests` |
| Windows | Windows x64 or ARM64, PowerShell 7, .NET 10 SDK, WinUI build tools, uv, Inno Setup 6 | `./scripts/build-windows.ps1 -Architecture x64` | `dotnet test Windows/GooglePhotosBackup.Core.Tests/GooglePhotosBackup.Core.Tests.csproj -c Release` (also runs on macOS and Linux) |
| Android | Java 17, Android SDK platform 36, a host Python 3.11 | `./gradlew assembleDebug` in `Android/` | `./gradlew testDebugUnitTest lintDebug` and `python3 -m unittest discover -s tests -v` in `Android/` |
| iOS | macOS with Xcode 26 or later and a `python3` with pip; `ffmpeg` for the end-to-end run | `scripts/build-ios.sh --simulator`, or `scripts/build-ios.sh` for the unsigned IPA | `scripts/fetch-ios-python.sh`, `python3 -B -m unittest discover -s iOS/Python/tests`, `swift test`, then `scripts/ios-e2e.sh` |

The Python dependencies of the desktop uploader are pinned in
`Bridge/requirements.txt`; a complete Mac app also needs uv to fetch them. The
full steps are in [Windows development](Windows/README.md#build-on-windows),
[Android build](Android/README.md#build) and
[iOS build](iOS/README.md#build-from-source).

Some bridge tests are skipped unless the real `gpmc` is installed. CI runs the
suite a second time against the pinned packages; to do the same:

```sh
dir="$(mktemp -d)"
uv python install 3.13
uv pip install --python 3.13 --target "$dir" -r Bridge/requirements.txt
GPMC_SITE_PACKAGES="$dir" uv run --python 3.13 --no-project python -m unittest discover -s Bridge/tests
```

For changes to `scripts/` or the website, also run
`python3 -B -m unittest discover -s scripts/tests` and
`python3 scripts/build-site.py`.

`scripts/build-app.sh --identity -` builds an ad-hoc-signed app under `build/`;
it does not install it. Only a release build carries the project's signing
certificate, and only GitHub holds its private half. Do not run an installer or a real backup merely to
verify a documentation change. The automated tests use fixture data, not a real
Google account, and none of them needs one.

## Test layers

| Layer | Command | What it covers |
| --- | --- | --- |
| Swift tests | `swift test` | Core rules: retry, rate limit, conditions, edit detection, history, timeline, report, links, status line, the Messages archive writer and decoding, the planner, the bridge protocol |
| Bridge tests | `python3 -B -m unittest discover -s Bridge/tests` | The line protocol against a fake gpmc client, and real bridge runs against `Tests/E2E/fake_gpmc` |
| .NET tests | `dotnet test Windows/GooglePhotosBackup.Core.Tests/...` | The Windows core library, including the update checker and downloader; the Replicate tests also run the real bridge against the fake Google, with `python3` (`python` on Windows) from `PATH` |
| Android tests | `./gradlew testDebugUnitTest` in `Android/` | Accounts, the queue, automatic backups, Replicate, the update checker and parallelism; the instrumented tests (`connectedDebugAndroidTest`) need a device you are happy to wipe the app's data on |
| Fixture screenshots | `SNAPSHOT_FIXTURE=1 scripts/snapshots.sh <out> [groups]` | Renders every screen from made-up data; groups are `sections`, `settings`, `accounts`, `onboarding`, `menubar`, `links` and `replicate` |
| End-to-end | `scripts/e2e.py --app <bundle>` | The real app and the real bridge against a fake Google |
| iOS end-to-end | `scripts/ios-e2e.sh` | The iOS app in a throwaway simulator, through its native client, against `Tests/E2E/fake_google_photos.py` (needs `ffmpeg`) |

### The end-to-end run

```sh
scripts/build-app.sh --identity "Apple Development: ..."   # the identity you use for the real app
scripts/e2e.py --app "build/Photos Backup.app" [--only launch,photos] [--keep]
```

What it needs:

- A bundle built by `scripts/build-app.sh`. The run copies it, swaps in a debug
  binary and signs the copy with the same identity, so the copy keeps the
  bundle identifier and the Photos permission the real app has. Ad hoc signing
  works but loses that grant.
- The real app quit. A second copy with the same bundle identifier would receive
  the `photosbackup://` links, and the script refuses to start otherwise.
- Photos access already granted to the app, and a small user album (3 to 25
  items) in your Photos library for the upload scenario. The library is only read.
- For the Messages scenarios, the terminal you run it from needs Full Disk
  Access, because those scenarios start the binary from the shell so it inherits
  that access. Without it, only the no-access scenario is meaningful.

How it stays safe: everything the app writes goes under `<work>/sandbox`
(`PHOTOS_BACKUP_SANDBOX`, default work folder `~/.cache/photos-backup-e2e`), so the
real app's history, settings and Keychain item are untouched. Google is a fake
(`Tests/E2E/fake_gpmc`), so no byte leaves the Mac. The Messages archive it
writes holds private text, lands in `<work>/archive` and is deleted at the end
unless you pass `--keep`. The report, `<work>/report.md`, lists pass or fail per
check and contains no album title, file name, message text or contact detail.
Read the docstring at the top of `scripts/e2e.py` before changing it.

## Screenshots

Published screenshots come from fixture mode only. They show made-up data and
never a real library, account, conversation or contact. Render them with
`SNAPSHOT_FIXTURE=1 scripts/snapshots.sh <out>` and look at every image before
copying it into `docs/`: skip any with rendering artefacts, such as greyed
controls from an inactive window. Do not capture your own desktop, do not grant
the fixture Photos, Messages or Contacts access, and never publish sign-in
screens, account addresses, real logs or attachment names. Downscale to at most
1400 px wide (`sips --resampleWidth 1400`). See [docs/SCREENSHOTS.md](docs/SCREENSHOTS.md).

## Code and review

Coding agents, and people who want the short list of rules that earlier fixes
depend on, start with [AGENTS.md](AGENTS.md). When a fix teaches a rule worth
keeping, add it there in the same pull request.

Keep changes focused and explain the problem, resulting behavior, and checks in
your pull request. Add meaningful regression tests for backup-state, deduplication,
permissions, or uploader changes. Update docs and provide synthetic screenshots
for visible UI changes. State which real-device or account checks you did not run.

- `Sources/PhotosBackupCore`: planning, persisted state, bridge protocol, retry,
  rate-limit and conditions rules, history, report, links, Messages archive.
- `Sources/PhotosBackup`: SwiftUI app, menu bar, Settings, media sources, export,
  and upload execution.
- `Bridge`: uploader protocol and Python tests.
- `Tests`: Swift tests using synthetic data, and the fake gpmc for the end-to-end run.

Preserve upload confirmation before recording success, account-bound history,
and source files. Avoid logging tokens, message text, attachment paths, or
personal identifiers; anything that reaches the timeline goes through `Redactor`.
Keep Messages archive files 0600 and its folders 0700. Check changed shell scripts with `bash -n` and
`shellcheck -S warning -x`.

Contributions are distributed under the repository's [MIT license](LICENSE).

## Release documentation

Keep the README and release notes concise and focused on what a new user needs: supported sources, actual downloads, setup, and material limitations. Use [.github/RELEASE_TEMPLATE.md](.github/RELEASE_TEMPLATE.md) for each release. Always retain linked upstream credits; update [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md) when adding a project. Describe completed checks and their scope, never a profile name as proof of unlimited storage.

## Project website

The site is plain HTML and CSS with no scripts, fonts or third-party requests.
Pages live in `site/src/pages/*.html` as a title, a description and the page body;
`scripts/build-site.py` wraps them in the shared header and footer, fills in
`__VERSION__` and `__ANDROID_VERSION__` from `VERSION` and `Android/VERSION`,
copies the approved screenshots from `docs/` and fails on any broken local link,
image or anchor. Run `python3 scripts/build-site.py` and read the pages under
`build/site`. GitHub Pages deploys from `main` through `.github/workflows/pages.yml`.
Keep downloads, limitations and upstream credits consistent with the README.
