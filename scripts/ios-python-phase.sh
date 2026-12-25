#!/usr/bin/env bash
# The "Install Python" build phase of iOS/PhotosBackup.xcodeproj; not run by
# hand. Puts into the app bundle
#
#   python/lib/python3.13/   the standard library, less what an app cannot use
#   app/                     ios_bridge.py and the engine from Bridge/
#   app_packages/            the pinned wheels
#   Frameworks/              one framework for each binary module
#
# from what scripts/fetch-ios-python.sh unpacked. iOS loads no loose .so: each
# binary module must be a framework of its own, with a .fwork file where the
# module was. The layout is step 9 of "Adding Python to an iOS project"
# (https://docs.python.org/3.13/using/ios.html); the support package's own
# helper for it signs unconditionally, which the unsigned IPA cannot.
set -euo pipefail

APP="$CODESIGNING_FOLDER_PATH"
SUPPORT="$SRCROOT/Python/Support"
XCFRAMEWORK="$SUPPORT/Python.xcframework"
[ -f "$SUPPORT/stamp" ] || { echo "error: run scripts/fetch-ios-python.sh first" >&2; exit 1; }
# A build started from Xcode after a pin changed would otherwise embed the
# packages of the old pins: the stamp's second word is the hash of the
# requirements file they were installed from.
if [ "$(cut -d' ' -f2 "$SUPPORT/stamp")" != "$(shasum -a 256 "$SRCROOT/Python/requirements.txt" | cut -d' ' -f1)" ]; then
  echo "error: iOS/Python/requirements.txt changed since the packages were fetched; run scripts/fetch-ios-python.sh" >&2
  exit 1
fi
if [ "$PLATFORM_NAME" = iphonesimulator ]; then
  SLICE="$XCFRAMEWORK/ios-arm64_x86_64-simulator"
else
  SLICE="$XCFRAMEWORK/ios-arm64"
fi

# Test suites, GUI and packaging tools, and the modules that exist to test the
# interpreter. Every one left in is more for a sideloading tool to sign.
EXCLUDE=(--exclude __pycache__ --exclude 'test/' --exclude 'idlelib/' --exclude 'tkinter/' --exclude 'turtledemo/'
  --exclude 'turtle.py' --exclude 'ensurepip/' --exclude 'venv/' --exclude 'pydoc_data/'
  --exclude '_test*.so' --exclude '_ctypes_test*.so' --exclude '_xxtestfuzz*.so' --exclude 'xxlimited*.so' --exclude 'xxsubtype*.so')

# Rebuilt whole each time, so nothing a previous build put there stays behind.
rm -rf "$APP/python" "$APP/app" "$APP/app_packages"
for origin in "$APP/Frameworks"/*.framework/*.origin; do
  [ -e "$origin" ] && rm -rf "$(dirname "$origin")"
done

mkdir -p "$APP/python/lib" "$APP/app" "$APP/app_packages" "$APP/Frameworks"
rsync -a "${EXCLUDE[@]}" "$XCFRAMEWORK/lib/" "$APP/python/lib/"
read -r -a ARCHITECTURES <<< "$ARCHS"
rsync -a "${EXCLUDE[@]}" "$SLICE/lib-${ARCHITECTURES[0]}/" "$APP/python/lib/"
STDLIB="$(cd "$APP/python/lib" && echo python3.*)"
# A simulator build for both architectures: join each module's two halves.
for arch in "${ARCHITECTURES[@]:1}"; do
  rsync -a --ignore-existing "${EXCLUDE[@]}" "$SLICE/lib-$arch/" "$APP/python/lib/"
  for module in "$APP/python/lib/$STDLIB/lib-dynload"/*.so; do
    lipo -create "$module" "$SLICE/lib-$arch/$STDLIB/lib-dynload/$(basename "$module")" -output "$module.fat"
    mv "$module.fat" "$module"
  done
done

cp "$SRCROOT/../Bridge/gpmc_bridge.py" "$SRCROOT/../Bridge/replicate.py" "$SRCROOT/Python/ios_bridge.py" "$APP/app/"
# bin/ holds console scripts for a shell the app does not have.
rsync -a --exclude __pycache__ --exclude '/bin/' "$SUPPORT/app_packages/" "$APP/app_packages/"

# fetch-ios-python.sh refuses packages with compiled code, so the standard
# library's modules are all there are.
TEMPLATE="$XCFRAMEWORK/build/iOS-dylib-Info-template.plist"
for module in "$APP/python/lib/$STDLIB/lib-dynload"/*.so; do
  name="$(basename "$module")"
  name="${name%%.*}"
  framework="$APP/Frameworks/$name.framework"
  mkdir -p "$framework"
  cp "$TEMPLATE" "$framework/Info.plist"
  plutil -replace CFBundleExecutable -string "$name" "$framework/Info.plist"
  plutil -replace CFBundleIdentifier -string "$(echo "$PRODUCT_BUNDLE_IDENTIFIER.$name" | tr _ -)" "$framework/Info.plist"
  mv "$module" "$framework/$name"
  # Where the interpreter looks finds where the binary is, and back.
  echo "Frameworks/$name.framework/$name" > "${module%.so}.fwork"
  marker="${module%.so}.fwork"
  echo "${marker#"$APP"/}" > "$framework/$name.origin"
  # The unsigned IPA build signs nothing; otherwise each framework is signed
  # before Xcode signs the app around it.
  if [ "${CODE_SIGNING_ALLOWED:-NO}" != NO ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    # shellcheck disable=SC2086 # OTHER_CODE_SIGN_FLAGS is a list of flags
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" ${OTHER_CODE_SIGN_FLAGS:-} --timestamp=none \
      --preserve-metadata=identifier,entitlements,flags --generate-entitlement-der "$framework"
  fi
done
