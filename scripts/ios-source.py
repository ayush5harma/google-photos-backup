#!/usr/bin/env python3
"""Records one release of the iOS app in this project's Eider source.

The source is site/src/apps.json, published by the site as
https://ayush5harma.github.io/google-photos-backup/apps.json. It is an
AltStore-format source: Eider (https://github.com/ayush5harma/eider) and other
sideloading apps that read the format list Photos Backup from it, sign the
unsigned IPA with the person's own certificate, install it, and offer the next
version when one is recorded here.

The IPA is built by CI on the release tag, so this runs after the release is
published: download the IPA from the release, run this on it, and merge the
change. The entry carries the size and SHA-256 of that exact file. Running it
again for the same version replaces that entry. Standard library only.

    scripts/ios-source.py --ipa Photos-Backup-0.8.0-iOS.ipa \\
        [--tag v0.8.0] [--notes "What changed"] [--date 2026-12-02]
"""

import argparse
import datetime
import hashlib
import json
import plistlib
import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "site" / "src" / "apps.json"
BUNDLE_ID = "io.github.ayush5harma.PhotosBackup"
RELEASES = "https://github.com/ayush5harma/google-photos-backup/releases/download"


def fail(message: str) -> None:
    sys.exit(f"ios-source.py: {message}")


def info_plist(ipa: Path) -> dict:
    with zipfile.ZipFile(ipa) as archive:
        names = [n for n in archive.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist")]
        if len(names) != 1:
            fail(f"expected one Payload/<name>.app/Info.plist in {ipa.name}, found {len(names)}")
        return plistlib.loads(archive.read(names[0]))


def check(source: dict) -> None:
    """What the site build also checks before publishing the file."""
    apps = source.get("apps", [])
    if [app.get("bundleIdentifier") for app in apps] != [BUNDLE_ID]:
        fail(f"{SOURCE.name} must list {BUNDLE_ID} and nothing else")
    versions = apps[0].get("versions", [])
    if not versions:
        fail(f"{SOURCE.name} lists no version")
    for entry in versions:
        if not entry["downloadURL"].startswith(RELEASES + "/v"):
            fail(f"{entry['downloadURL']} is not one of this project's release files")
        if not re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]) or entry["size"] <= 0:
            fail(f"version {entry['version']} needs a SHA-256 and a size")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--ipa", type=Path, help="the IPA attached to the release")
    parser.add_argument("--tag", help="the release tag, when it is not v<version>")
    parser.add_argument("--notes", default="")
    parser.add_argument("--date", default=datetime.date.today().isoformat())
    parser.add_argument("--check", action="store_true", help="only check the source file")
    args = parser.parse_args()

    source = json.loads(SOURCE.read_text())
    if args.check:
        check(source)
        print(f"{SOURCE.relative_to(ROOT)}: {len(source['apps'][0]['versions'])} version(s), newest {source['apps'][0]['versions'][0]['version']}")
        return
    if not args.ipa:
        parser.error("--ipa is required unless --check is given")

    info = info_plist(args.ipa)
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        fail(f"the IPA is {info.get('CFBundleIdentifier')}, not {BUNDLE_ID}")
    version = info.get("CFBundleShortVersionString", "")
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        fail(f"the IPA's version is '{version}'")
    if args.ipa.name != f"Photos-Backup-{version}-iOS.ipa":
        fail(f"the IPA holds version {version} but is named {args.ipa.name}")
    tag = args.tag or f"v{version}"

    entry = {
        "version": version,
        "buildVersion": str(info.get("CFBundleVersion", "1")),
        "date": args.date,
        "localizedDescription": args.notes or f"Photos Backup {version}.",
        "downloadURL": f"{RELEASES}/{tag}/{args.ipa.name}",
        "size": args.ipa.stat().st_size,
        "sha256": hashlib.sha256(args.ipa.read_bytes()).hexdigest(),
        "minOSVersion": str(info.get("MinimumOSVersion", "17.0")),
    }
    app = source["apps"][0]
    app["versions"] = [entry] + [v for v in app.get("versions", []) if v["version"] != version]
    check(source)
    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n")
    print(f"updated {SOURCE.relative_to(ROOT)}: {version} ({entry['size']} bytes, sha256 {entry['sha256']})")


if __name__ == "__main__":
    main()
