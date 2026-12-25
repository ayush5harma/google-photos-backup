#!/usr/bin/env bash
# Put the Python the iOS app embeds where its Xcode project expects it:
# iOS/Python/Support/ (git-ignored), holding
#
#   Python.xcframework/  CPython for iOS, from BeeWare's Python-Apple-support
#   app_packages/        the pure-Python wheels of iOS/Python/requirements.txt
#
#   scripts/fetch-ios-python.sh
#
# scripts/build-ios.sh runs it; run it once before opening the project in Xcode.
# The download is kept in IOS_PYTHON_CACHE (default ~/.cache/photos-backup-ios-python)
# and used only when its SHA-256 is the one below. Nothing is done when
# Support already holds these pins. Needs curl, tar and a python3 with pip
# (any version: it only unpacks wheels for 3.13).
set -euo pipefail

# How to move these: iOS/README.md (Build) and docs/dependency-updates.md. The
# hash is the digest GitHub publishes for the release asset.
PYTHON_VERSION=3.13
SUPPORT_BUILD=b20 # CPython 3.13.18, OpenSSL 3.5.10
ARCHIVE="Python-$PYTHON_VERSION-iOS-support.$SUPPORT_BUILD.tar.gz"
URL="https://github.com/beeware/Python-Apple-support/releases/download/$PYTHON_VERSION-$SUPPORT_BUILD/$ARCHIVE"
SHA256=817b564fc4cc89be39ae1b165c8e1840efcbbfa3dfdd4e66dc2937319ce229a5

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REQUIREMENTS="$ROOT/iOS/Python/requirements.txt"
SUPPORT="$ROOT/iOS/Python/Support"
CACHE="${IOS_PYTHON_CACHE:-$HOME/.cache/photos-backup-ios-python}"
STAMP="$SHA256 $(shasum -a 256 "$REQUIREMENTS" | cut -d' ' -f1)"

say() { echo "fetch-ios-python: $*" >&2; }
fail() { say "$*"; exit 1; }
digest() { shasum -a 256 "$1" | cut -d' ' -f1; }

if [ -f "$SUPPORT/stamp" ] && [ "$(cat "$SUPPORT/stamp")" = "$STAMP" ]; then
  exit 0
fi

mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd)"
if [ ! -f "$CACHE/$ARCHIVE" ] || [ "$(digest "$CACHE/$ARCHIVE")" != "$SHA256" ]; then
  say "downloading $URL"
  curl -fsSL --retry 3 -o "$CACHE/$ARCHIVE.part" "$URL"
  actual="$(digest "$CACHE/$ARCHIVE.part")"
  [ "$actual" = "$SHA256" ] || { rm -f "$CACHE/$ARCHIVE.part"; fail "the download is $actual, not the pinned $SHA256"; }
  mv "$CACHE/$ARCHIVE.part" "$CACHE/$ARCHIVE"
fi

python3 -I -m pip --version >/dev/null 2>&1 || fail "python3 has no pip"

# Built aside and moved into place, so a failure leaves no half-made Support
# that the next run, or Xcode, would take for a whole one.
TEMP="$SUPPORT.new"
rm -rf "$TEMP"
mkdir -p "$TEMP/app_packages"
trap 'rm -rf "$TEMP"' EXIT
say "unpacking $ARCHIVE"
tar -xzf "$CACHE/$ARCHIVE" -C "$TEMP" Python.xcframework VERSIONS

say "installing the pinned wheels"
# The platform, implementation and ABI leave only *-none-any wheels eligible:
# PyPI has no wheel of ours built for iOS. --ignore-requires-python because
# Apple's pip 21.2.4 holds a package's Requires-Python against the python3 that
# runs it (3.9), not the 3.13 asked for; the versions are pinned for 3.13.
python3 -I -m pip install --quiet --disable-pip-version-check --cache-dir "$CACHE/pip" \
  --require-hashes --only-binary=:all: --no-compile --ignore-requires-python \
  --platform any --implementation py --abi none --python-version "$PYTHON_VERSION" \
  --target "$TEMP/app_packages" -r "$REQUIREMENTS"
native="$(find "$TEMP/app_packages" -name '*.so' -o -name '*.dylib' -o -name '*.pyd')"
[ -z "$native" ] || fail "a package brought compiled code: $native"

echo "$STAMP" > "$TEMP/stamp"
rm -rf "$SUPPORT"
mv "$TEMP" "$SUPPORT"
say "ready in $SUPPORT"
