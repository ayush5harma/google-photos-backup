#!/usr/bin/env bash
# Build "Photos Backup.app": the Swift app, a private Python with gpmc, and
# the bridge between them, signed so macOS keeps its Photos and keychain
# grants across rebuilds.
#
#   scripts/build-app.sh                      build into ./build
#   scripts/build-app.sh --install            ...and copy it to /Applications
#   scripts/build-app.sh --identity -         sign ad hoc (grants reset per build)
#   SIGNING_KEYCHAIN=<file> scripts/build-app.sh --identity <sha1>
#                                             sign with an identity in that keychain
#                                             (a release: scripts/ci-signing-keychain.sh)
#   CODESIGN_IDENTITY="Apple Development: ..." scripts/build-app.sh
#
# Needs Xcode (or its Command Line Tools) for swift, and uv for the Python
# runtime: uv installs a relocatable python-build-standalone CPython, which is
# copied into the bundle whole, so the app depends on nothing on the Mac.

set -euo pipefail

# 2026-10-15: CI hosts run newer macOS; artifacts retain the macOS 14 floor.
export MACOSX_DEPLOYMENT_TARGET=14.0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Photos Backup"
BUNDLE_ID="io.github.ayush5harma.PhotosBackup"
VERSION="$(cat "$ROOT/VERSION")"
PYTHON_VERSION="${PYTHON_VERSION:-3.13}"
OUT="$ROOT/build"
IDENTITY="${CODESIGN_IDENTITY:-auto}"
INSTALL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --install) INSTALL=1 ;;
    --identity) shift; IDENTITY="${1:?--identity needs a name or -}" ;;
    --out) shift; OUT="${1:?--out needs a directory}" ;;
    *) echo "usage: ${0##*/} [--install] [--identity <name>|-] [--out <dir>]" >&2; exit 2 ;;
  esac
  shift
done

say() { printf '==> %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "$1 is required: $2" >&2; exit 1; }; }
need swift "install Xcode or run xcode-select --install"
need uv "https://docs.astral.sh/uv/"

APP="$OUT/$APP_NAME.app"
CONTENTS="$APP/Contents"
RESOURCES="$CONTENTS/Resources"

say "Compiling the app"
swift build --package-path "$ROOT" -c release --product PhotosBackup
BIN="$(swift build --package-path "$ROOT" -c release --show-bin-path)/PhotosBackup"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$RESOURCES/bridge"
cp "$BIN" "$CONTENTS/MacOS/PhotosBackup"
# The agent that opens the app for a due backup when it is not running
# (SMAppService looks for it here; signed with the bundle).
mkdir -p "$CONTENTS/Library/LaunchAgents"
cp "$ROOT/scripts/$BUNDLE_ID.schedule.plist" "$CONTENTS/Library/LaunchAgents/"

say "Bundling Python $PYTHON_VERSION"
uv python install --quiet "$PYTHON_VERSION"
PY_BIN="$(uv python find --managed-python "$PYTHON_VERSION")"
# .../cpython-3.13-macos-aarch64-none/bin/python3.13 -> the installation root
PY_HOME="$(cd "$(dirname "$(realpath "$PY_BIN")")/.." && pwd)"
ditto "$PY_HOME" "$RESOURCES/python"
PY_LIB="$(ls -d "$RESOURCES"/python/lib/python3.*)"
# What a headless uploader never loads: Tk, the test suite, IDLE, headers.
rm -rf "$PY_LIB"/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3} "$PY_LIB"/config-3.* \
       "$RESOURCES"/python/{include,share} "$RESOURCES"/python/lib/{tcl*,tk*,itcl*,thread*,libtcl*,libtk*}
rm -rf "$PY_LIB"/site-packages/pip* "$PY_LIB"/lib-dynload/_tkinter.* "$PY_LIB"/lib-dynload/_curses*
find "$RESOURCES/python/bin" -mindepth 1 ! -name 'python3' ! -name 'python3.[0-9]*[0-9]' -exec rm -f {} +
find "$RESOURCES/python" -name __pycache__ -type d -prune -exec rm -rf {} +
PY="$RESOURCES/python/bin/python3"
"$PY" -I -c 'import ssl, sqlite3, json' # the modules gpmc and requests need

say "Installing backup providers"
uv pip install --quiet --python "$PY" --target "$RESOURCES/bridge/site-packages" -r "$ROOT/Bridge/requirements.txt"
cp "$ROOT/Bridge/"*.py "$RESOURCES/bridge/"
# The app runs Python with -B (no __pycache__ writes into a signed bundle),
# so compile now; unchecked-hash pycs stay valid whatever the copy did to mtimes.
"$PY" -I -m compileall -q -j 0 --invalidation-mode unchecked-hash "$RESOURCES/python/lib" "$RESOURCES/bridge" >/dev/null
echo '{"command":"version"}' | "$PY" -I -B "$RESOURCES/bridge/gpmc_bridge.py" | grep -q '"gpmc":"' \
  || { echo "the bundled bridge cannot find gpmc" >&2; exit 1; }
# The version answer reads package metadata only; import the whole client so
# a dependency with a broken compiled module fails the build, not a backup.
"$PY" -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); from gpmc import Client; from pyicloud_ipd import PyiCloudService' "$RESOURCES/bridge/site-packages" \
  || { echo "the bundled bridge cannot import gpmc" >&2; exit 1; }
# Every gpmc call the bridge makes must exist in the gpmc just bundled.
"$PY" -I -B "$ROOT/scripts/check-gpmc-surface.py" "$RESOURCES/bridge/site-packages" "$RESOURCES/bridge" || exit 1

"$PY" -I -B "$ROOT/scripts/verify-icloud.py" "$PY" "$RESOURCES/bridge/icloud_bridge.py"

say "Packaging the canonical icon"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
swift "$ROOT/scripts/make-icon.swift" "$RESOURCES/AppIcon-light.png" light
swift "$ROOT/scripts/make-icon.swift" "$RESOURCES/AppIcon-dark.png" dark
cp "$RESOURCES/AppIcon-light.png" "$ICONSET/icon_512x512@2x.png"
for size in 16 32 128 256 512; do
  sips -z $size $size "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  [ $double -le 1024 ] && sips -z $double $double "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

# An ICNS carries one appearance, so with it alone Finder, Stage Manager and
# the Dock tile of an app that is not running showed the white tile while the
# system's icons were dark (reported 2026-12-27). macOS 26 and later read the
# icon from Assets.car instead, where the Icon Composer package gives it a
# light and a dark form. The catalog also holds light bitmaps that actool
# renders for older systems, which may prefer them to the ICNS: not looked at
# on macOS 14 or 15. actool comes with Xcode, not with the Command Line Tools,
# so without it the build keeps the ICNS alone and says so.
# REQUIRE_APPEARANCE_ICON=1 turns that into a failure with the reason shown; a
# release is also stopped by scripts/verify-app.py, which wants the dark form.
ICON_NAME_ENTRY=""
CAR="$(mktemp -d)"
trap 'rm -rf "$CAR"' EXIT
icon_catalog() {
  xcrun --find actool >/dev/null 2>&1 || { echo "actool not found (it comes with Xcode)"; return 1; }
  xcrun actool "$ROOT/docs/AppIcon.icon" --compile "$CAR" \
    --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon \
    --output-partial-info-plist "$CAR/partial.plist" \
    --output-format human-readable-text --errors >"$CAR/actool.log" 2>&1 \
    || { echo "actool could not compile docs/AppIcon.icon:"; tail -n 20 "$CAR/actool.log"; return 1; }
  [ -s "$CAR/Assets.car" ] || { echo "actool wrote no Assets.car"; return 1; }
  # Not a pipe into grep -q: under pipefail the early close fails the line.
  xcrun assetutil --info "$CAR/Assets.car" >"$CAR/info.json" 2>/dev/null \
    || { echo "assetutil could not read the compiled catalog"; return 1; }
  grep -q NSAppearanceNameDarkAqua "$CAR/info.json" \
    || { echo "the compiled catalog has no dark form"; return 1; }
}
if ICON_REASON="$(icon_catalog)"; then
  cp "$CAR/Assets.car" "$RESOURCES/Assets.car"
  ICON_NAME_ENTRY="<key>CFBundleIconName</key><string>AppIcon</string>"
  say "Icon follows the system's icon style (Assets.car)"
elif [ "${REQUIRE_APPEARANCE_ICON:-0}" = 1 ]; then
  printf 'build-app: no icon with a dark form: %s\n' "$ICON_REASON" >&2
  exit 1
else
  say "The icon stays light in Finder: $ICON_REASON"
fi

cat >"$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleExecutable</key><string>PhotosBackup</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>$ICON_NAME_ENTRY
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPhotoLibraryUsageDescription</key><string>Photos Backup reads the albums you select and uploads their photos and videos to your Google Photos account.</string>
  <key>NSContactsUsageDescription</key><string>Photos Backup shows contact names in your Messages archive and in the list of conversations. A name leaves this Mac only as the title of the Google Photos album of a conversation you turn on.</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
      <key>CFBundleURLSchemes</key><array><string>photosbackup</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# A real identity keeps the designated requirement stable from build to
# build; TCC (Photos access) and the keychain item's ACL both key on it. Ad
# hoc signing works too, but each rebuild then asks for both again.
if [ "$IDENTITY" = auto ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -oE '"(Apple Development|iPhone Developer|Developer ID Application): [^"]+"' | head -n 1 | tr -d '"' || true)"
  IDENTITY="${IDENTITY:--}"
fi
say "Signing with ${IDENTITY/#-/ad hoc}"
# A keychain named here need not be on the search list (a release's own one).
KEYCHAIN=()
if [ -n "${SIGNING_KEYCHAIN:-}" ]; then KEYCHAIN=(--keychain "$SIGNING_KEYCHAIN"); fi
# Inside out: every Mach-O in Resources, then the bundle itself.
find "$RESOURCES" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' \) -print0 \
  | while IFS= read -r -d '' file; do
      if file -b "$file" | grep -q Mach-O; then codesign --force --sign "$IDENTITY" ${KEYCHAIN[@]+"${KEYCHAIN[@]}"} "$file" 2>/dev/null; fi
    done
codesign --force --sign "$IDENTITY" ${KEYCHAIN[@]+"${KEYCHAIN[@]}"} --identifier "$BUNDLE_ID" "$APP" 2>/dev/null \
  || { echo "codesign could not sign the app with ${IDENTITY/#-/ad hoc}" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

say "Built $APP ($(du -sh "$APP" | cut -f1))"
if [ "$INSTALL" -eq 1 ]; then
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  say "Installed /Applications/$APP_NAME.app"
fi
