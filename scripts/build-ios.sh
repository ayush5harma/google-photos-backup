#!/usr/bin/env bash
# Build the iOS app (iOS/PhotosBackup.xcodeproj).
#
#   scripts/build-ios.sh --simulator      Debug build for the iOS Simulator; prints the .app path
#   scripts/build-ios.sh [--out DIR]      Release build for devices, packaged as an UNSIGNED
#                                         Photos-Backup-<VERSION>-iOS.ipa (+ .sha256) in DIR
#                                         (default build/), then checked
#
# The IPA is deliberately unsigned: AltStore, SideStore, Feather or a signing
# service re-sign it with the installer's own Apple ID. The version comes from
# VERSION; BUILD_NUMBER (default 1) becomes CFBundleVersion. xcodebuild uses
# DEVELOPER_DIR when it is set, as CI does to pick its Xcode. Both builds first
# fetch the Python the app embeds (scripts/fetch-ios-python.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT/iOS/PhotosBackup.xcodeproj"
SCHEME=PhotosBackup
BUNDLE_ID=io.github.ayush5harma.PhotosBackup
MINIMUM_OS=17.0

usage() {
  echo "usage: build-ios.sh [--simulator] [--out DIR]" >&2
  exit 2
}

SIMULATOR=0
OUT="$ROOT/build"
while [ $# -gt 0 ]; do
  case "$1" in
    --simulator) SIMULATOR=1 ;;
    --out) [ $# -ge 2 ] || usage; OUT="$2"; shift ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
  shift
done

VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'build-ios: invalid release version in VERSION' >&2; exit 2; }
BUILD_NUMBER="${BUILD_NUMBER:-1}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo 'build-ios: BUILD_NUMBER must be numeric' >&2; exit 2; }
DERIVED="${IOS_DERIVED_DATA:-$ROOT/build/ios-derived}"
echo "build-ios: $(xcodebuild -version | head -n 1) at $(xcode-select -p)${DEVELOPER_DIR:+ (DEVELOPER_DIR)}" >&2

"$ROOT/scripts/fetch-ios-python.sh"

if [ "$SIMULATOR" = 1 ]; then
  xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    -quiet build >&2
  APP="$DERIVED/Build/Products/Debug-iphonesimulator/PhotosBackup.app"
  [ -d "$APP" ] || { echo "build-ios: no app at $APP" >&2; exit 1; }
  echo "$APP"
  exit 0
fi

xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  -quiet build >&2
APP="$DERIVED/Build/Products/Release-iphoneos/PhotosBackup.app"
[ -d "$APP" ] || { echo "build-ios: no app at $APP" >&2; exit 1; }

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
IPA="Photos-Backup-$VERSION-iOS.ipa"
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT
mkdir -p "$TEMP/stage/Payload"
ditto "$APP" "$TEMP/stage/Payload/PhotosBackup.app"
rm -f "$OUT/$IPA" "$OUT/$IPA.sha256"
(cd "$TEMP/stage" && zip -qry -X "$OUT/$IPA" Payload)

# Check what was packaged, not what was built: unpack the IPA and read it.
fail() { echo "build-ios: $*" >&2; exit 1; }
mkdir -p "$TEMP/check"
ditto -x -k "$OUT/$IPA" "$TEMP/check"
CHECKED="$TEMP/check/Payload/PhotosBackup.app"
[ -d "$CHECKED" ] || fail "the IPA has no Payload/PhotosBackup.app"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$CHECKED/Info.plist" 2>/dev/null || true; }
EXECUTABLE="$(plist CFBundleExecutable)"
[ -f "$CHECKED/$EXECUTABLE" ] || fail "the executable '$EXECUTABLE' is missing"
ARCHS="$(lipo -archs "$CHECKED/$EXECUTABLE")"
[ "$ARCHS" = arm64 ] || fail "the executable is '$ARCHS', not arm64"
file "$CHECKED/$EXECUTABLE" | grep -q 'Mach-O 64-bit executable arm64' || fail "the executable is not an arm64 Mach-O"
[ "$(plist CFBundleShortVersionString)" = "$VERSION" ] || fail "CFBundleShortVersionString is '$(plist CFBundleShortVersionString)', not $VERSION"
[ "$(plist CFBundleVersion)" = "$BUILD_NUMBER" ] || fail "CFBundleVersion is '$(plist CFBundleVersion)', not $BUILD_NUMBER"
[ "$(plist MinimumOSVersion)" = "$MINIMUM_OS" ] || fail "MinimumOSVersion is '$(plist MinimumOSVersion)', not $MINIMUM_OS"
[ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "CFBundleIdentifier is '$(plist CFBundleIdentifier)', not $BUNDLE_ID"
[ -z "$(find "$CHECKED" -name _CodeSignature)" ] || fail "the app is signed (_CodeSignature present)"
[ ! -e "$CHECKED/embedded.mobileprovision" ] || fail "the app carries a provisioning profile"
# The debug hooks (fixture, sandbox, the E2E account and fake Google) are
# compiled out of Release; their names in the binary would mean one is not.
# Not grep -q: it stops at the first match, strings then dies of SIGPIPE, and
# under pipefail that 141 made the test false on exactly the binaries it is
# for (measured on a large strings output with the name near its start).
if strings -a "$CHECKED/$EXECUTABLE" | grep -E 'PHOTOS_BACKUP_|e2e-synthetic' >/dev/null; then
  fail "the Release binary carries a debug hook's name"
fi

# Python: the standard library, the packages and the engine are there, the
# engine as it is in Bridge/.
STDLIB="$(cd "$CHECKED/python/lib" && echo python3.*)"
for file in "python/lib/$STDLIB/os.py" "python/lib/$STDLIB/encodings/__init__.py" "python/lib/$STDLIB/ssl.py" \
  app_packages/gpmc/client.py app_packages/certifi/cacert.pem app_packages/requests/__init__.py \
  app_packages/urllib3/__init__.py app_packages/idna/__init__.py app_packages/charset_normalizer/__init__.py \
  app_packages/blackboxprotobuf/__init__.py app_packages/six.py app_packages/rich/__init__.py \
  app_packages/markdown_it/__init__.py app_packages/mdurl/__init__.py app_packages/pygments/__init__.py; do
  [ -f "$CHECKED/$file" ] || fail "$file is missing"
done
for source in Bridge/gpmc_bridge.py Bridge/replicate.py iOS/Python/ios_bridge.py; do
  cmp -s "$ROOT/$source" "$CHECKED/app/$(basename "$source")" || fail "app/$(basename "$source") is not $source"
done

# Every binary module of the support package is a framework of its own, found
# through its .fwork marker.
framework() {
  local name="$1" folder="$CHECKED/Frameworks/$1.framework"
  [ -f "$folder/$name" ] && [ -f "$folder/Info.plist" ] || fail "Frameworks/$name.framework is missing or incomplete"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$folder/Info.plist")" = "$name" ] \
    || fail "$name.framework names another executable"
}
framework Python
MODULES=0
for module in "$ROOT"/iOS/Python/Support/Python.xcframework/ios-arm64/lib-arm64/python3.*/lib-dynload/*.so; do
  name="$(basename "$module")"
  name="${name%%.*}"
  case "$name" in _test* | _ctypes_test | _xxtestfuzz | xxlimited* | xxsubtype) continue ;; esac
  framework "$name"
  marker="python/lib/$STDLIB/lib-dynload/$(basename "${module%.so}").fwork"
  [ "$(cat "$CHECKED/$marker")" = "Frameworks/$name.framework/$name" ] || fail "$marker does not name $name.framework"
  [ "$(cat "$CHECKED/Frameworks/$name.framework/$name.origin")" = "$marker" ] || fail "$name.framework does not name $marker"
  MODULES=$((MODULES + 1))
done
[ "$MODULES" -gt 0 ] || fail "the support package has no binary module"

# Tools that re-sign a sideloaded app sign the executable and the frameworks: a
# loose .so or .dylib would not load on a device. Every Mach-O must be one of
# those, and built for devices.
while IFS= read -r -d '' path; do
  relative="${path#"$CHECKED"/}"
  case "$relative" in
    *.so | *.dylib) fail "$relative is a loose library" ;;
  esac
  file -b "$path" | grep -q 'Mach-O' || continue
  name="${relative#Frameworks/}"
  name="${name%%.framework/*}"
  [ "$relative" = "$EXECUTABLE" ] || [ "$relative" = "Frameworks/$name.framework/$name" ] \
    || fail "$relative is code outside Frameworks/, or not its framework's binary"
  [ "$(lipo -archs "$path")" = arm64 ] || fail "$relative is not arm64 alone"
  [ "$(xcrun vtool -show-build "$path" | awk '$1 == "platform" { print $2 }')" = IOS ] \
    || fail "$relative is not built for iOS devices"
done < <(find "$CHECKED" -type f -print0)

(cd "$OUT" && shasum -a 256 "$IPA" > "$IPA.sha256")
echo "build-ios: checked arm64, version $VERSION ($BUILD_NUMBER), iOS $MINIMUM_OS+, $BUNDLE_ID, unsigned, no debug hooks" >&2
echo "build-ios: checked Python.framework and $MODULES binary modules as frameworks, no code outside them" >&2
echo "build-ios: the IPA is $(wc -c < "$OUT/$IPA" | tr -d ' ') bytes" >&2
printf 'Packaged %s\n' "$OUT/$IPA"
