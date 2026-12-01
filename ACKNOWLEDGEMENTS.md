# Acknowledgements

Photos Backup builds on these projects and their contributors. Thank you for making this app possible.

Each row names a project, what this repository uses it for and its licence. A licence marked "see project" was not confirmed from this repository's own files, so read the project's own licence text. Exact versions are pinned in the files named under each heading, not repeated here.

## Upload and sign-in

| Project | Used for | Licence |
| --- | --- | --- |
| [gpmc](https://github.com/xob0t/gpmc), by xob0t | The Google Photos upload engine, used by all three apps (`Bridge/requirements.txt`, `Android/app/build.gradle.kts`) | MIT |
| [gotohp](https://github.com/xob0t/gotohp), by xob0t | The Google sign-in approach: Embedded Setup page, then a token exchange | MIT |
| [iCloud Photos Downloader](https://github.com/icloud-photos-downloader/icloud_photos_downloader) (`icloudpd`) | iCloud authentication and media access on Mac and Windows, pinned to a commit in `Bridge/requirements.txt` | MIT |
| [Requests](https://requests.readthedocs.io/) | HTTP in the Python uploader; a direct pin on Android | Apache-2.0 |
| [Rich](https://github.com/Textualize/rich) | A gpmc dependency; a direct pin on Android | MIT |
| [Blackbox Protobuf](https://github.com/nccgroup/blackboxprotobuf) (`bbpb`) | Protocol buffer handling for gpmc; a direct pin on Android | see project |

`icloudpd` and `gpmc` bring further Python packages with them. They are installed from the pins in `Bridge/requirements.txt` and keep their own licences and notices, which ship inside the installed packages.

## macOS app

| Project | Used for | Licence |
| --- | --- | --- |
| [Swift](https://www.swift.org/) and its standard libraries | The app and its tests (`Package.swift`), including the Swift Testing framework | Apache-2.0 with runtime exception |
| Apple SwiftUI, PhotoKit and other system frameworks | The interface and access to Apple Photos | Apple's SDK terms |
| [python-build-standalone](https://github.com/astral-sh/python-build-standalone) | The relocatable CPython 3.13 that `scripts/build-app.sh` copies into the app bundle | Build scripts under MPL-2.0; the distribution bundles components that carry their own licences |
| [Python](https://www.python.org/) | The language runtime of the uploader; its own tests use the standard `unittest` module | PSF License |
| [uv](https://github.com/astral-sh/uv) | Installs the bundled Python and the pinned packages at build time; not shipped | Apache-2.0 or MIT |

## Windows app

| Project | Used for | Licence |
| --- | --- | --- |
| [.NET](https://github.com/dotnet/runtime) | The runtime and libraries of the app (`net10.0`), bundled with the installer | MIT |
| [WinUI](https://github.com/microsoft/microsoft-ui-xaml) | The interface | MIT |
| [Windows App SDK](https://github.com/microsoft/WindowsAppSDK) (`Microsoft.WindowsAppSDK`) | Windows APIs and the packaged runtime | see project |
| [System.Security.Cryptography.ProtectedData](https://www.nuget.org/packages/System.Security.Cryptography.ProtectedData) | Encrypts the saved Google credential with the Windows account's DPAPI key | MIT |
| [Microsoft Edge WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/) | Shows Google's sign-in page; installed separately by the user | see project |
| [Inno Setup](https://jrsoftware.org/isinfo.php) | Builds the installer (`scripts/windows-installer.iss`); not shipped | see project |
| [python-build-standalone](https://github.com/astral-sh/python-build-standalone) and [uv](https://github.com/astral-sh/uv) | The native CPython 3.13 bundled with the installer, fetched at build time (`scripts/build-windows.ps1`) | as above |
| [xUnit.net](https://xunit.net/), [xunit.runner.visualstudio](https://github.com/xunit/visualstudio.xunit) and [Microsoft.NET.Test.Sdk](https://github.com/microsoft/vstest) | The core tests (`Windows/GooglePhotosBackup.Core.Tests`); test only | Apache-2.0, Apache-2.0 and MIT |

## Android app

| Project | Used for | Licence |
| --- | --- | --- |
| [Kotlin](https://kotlinlang.org/) and [kotlinx.coroutines](https://github.com/Kotlin/kotlinx.coroutines) | The language and its asynchronous code | Apache-2.0 |
| [Jetpack Compose](https://developer.android.com/compose), [Material 3](https://m3.material.io/) and the Compose material icons | The interface | Apache-2.0 |
| [AndroidX](https://developer.android.com/jetpack/androidx) Activity, Lifecycle and [WorkManager](https://developer.android.com/topic/libraries/architecture/workmanager) | Activity integration, lifecycle-aware state and the background upload job | Apache-2.0 |
| [Chaquopy](https://chaquo.com/chaquopy/) | Runs Python 3.11 and gpmc inside the app | MIT |
| [Android Gradle Plugin](https://developer.android.com/build) and [Gradle](https://gradle.org/) | Build tooling; not shipped | Apache-2.0 |
| [JUnit 4](https://junit.org/junit4/) | Host unit tests; test only | EPL-1.0 |
| [JSON-java](https://github.com/stleary/JSON-java) (`org.json:json`) | Lets the host unit tests run code that uses Android's `org.json`; test only | see project |
| AndroidX Test (runner, JUnit extension, Espresso, WorkManager testing and Compose UI test) | Tests on a device; test only | Apache-2.0 |

## iOS app

| Project | Used for | Licence |
| --- | --- | --- |
| [PhotosBackup](https://github.com/g8row/PhotosBackup), by g8row | iOS techniques: the sign-in web view's Safari user agent and cookie polling, the native Swift Google Photos client's token refresh and error handling, background tasks on iOS, and unsigned IPA packaging | MIT |
| [gpmc](https://github.com/xob0t/gpmc), by xob0t | The protocol the native Swift client speaks; its requests are checked byte for byte against gpmc 0.9.0 (`scripts/tests/make_gpmc_golden.py`) | MIT |
| [Swift](https://www.swift.org/), Apple SwiftUI, PhotoKit and BackgroundTasks | The app, built from the same core as the Mac app (`iOS/PhotosBackup.xcodeproj`) | Apache-2.0 with runtime exception; Apple's SDK terms |
| [Eider](https://github.com/ayush5harma/eider) | The suggested way to sign and install the unsigned IPA, and to get its updates through this project's source; not shipped | MIT |

## Build and release tooling

[GitHub Actions](https://github.com/features/actions) and GitHub Pages run the checks, build the releases and publish the website. The website is plain HTML and CSS generated by `scripts/build-site.py`, with no third-party code, fonts or analytics.

## Licence of this repository

This repository's original code is [MIT licensed](LICENSE). Dependencies keep their own licences and notices; the links above lead to each project's authoritative licence text. Attribution does not imply endorsement by these projects, Apple, Microsoft or Google.

When you add a dependency, add it here in the same change. Keep these credits linked from the README, and mention them in every release announcement even when shortening the copy.
