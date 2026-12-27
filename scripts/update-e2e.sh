#!/bin/bash
# The in-app update, proved by effect on a copy that cannot touch real data.
#
#   scripts/update-e2e.sh [--base <Photos Backup.app>] [--skip-github] [--keep]
#
# Two runs, both through the same code as Check for Updates followed by
# Update and Relaunch (the debug-only --update-now hook):
#
#   1. Fixture run. A debug copy stamped 0.0.1 is pointed at a release list
#      served on loopback that offers a debug copy stamped 9.9.9. It must
#      replace itself, quit, and come back as 9.9.9 from the same path, with
#      the old copy in the Trash.
#   2. GitHub run. A debug copy stamped 0.0.1 checks the project's real
#      release list and must become the real newest release. That release
#      build ignores the sandbox, so it is never started: the run stops after
#      the swap and the copy is deleted.
#
# Every copy carries the real bundle id, so each one is a debug build with the
# PhotosBackupE2ECopy mark (it quits unless PHOTOS_BACKUP_SANDBOX is set) and
# runs in a sandbox folder of its own. The base bundle is the newest release's
# disk image unless --base names one; it is never started as it is.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="io.github.ayush5harma.PhotosBackup"
APP_NAME="Photos Backup.app"
LIST="https://api.github.com/repos/ayush5harma/google-photos-backup/releases?per_page=30"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

BASE=""; SKIP_GITHUB=0; KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE="$2"; shift 2 ;;
    --skip-github) SKIP_GITHUB=1; shift ;;
    --keep) KEEP=1; shift ;;
    *) echo "usage: $0 [--base <Photos Backup.app>] [--skip-github] [--keep]" >&2; exit 64 ;;
  esac
done

case "$(uname -m)" in arm64) ARCH=arm64 ;; *) ARCH=x86_64 ;; esac
# The physical path: processes are listed under /private/var, not /var.
WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER_PID=""; MOUNT=""
PASSED=0; FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "ok    $1"; }
fail() { FAILED=$((FAILED + 1)); echo "FAIL  $1"; }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

pids_of() { pgrep -f "$1/Contents/MacOS/PhotosBackup" || true; }

cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  for copy in "$WORK"/*/"$APP_NAME"; do
    [ -d "$copy" ] || continue
    for pid in $(pids_of "$copy"); do kill -9 "$pid" 2>/dev/null || true; done
    "$LSREGISTER" -u "$copy" >/dev/null 2>&1 || true
  done
  [ -n "$MOUNT" ] && hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  if [ "$KEEP" = 1 ]; then echo "kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

version_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$1/Contents/Info.plist"; }

# What this run put in the Trash, and nothing else: the names there before.
ls -1 ~/.Trash 2>/dev/null | sort > "$WORK/trash-before" || : > "$WORK/trash-before"
new_in_trash() { ls -1 ~/.Trash 2>/dev/null | sort | comm -13 "$WORK/trash-before" - | grep "^Photos Backup" || true; }
empty_our_trash() {
  new_in_trash | while IFS= read -r name; do
    # Only a copy this script made: a debug copy says so in its Info.plist.
    if /usr/libexec/PlistBuddy -c "Print :PhotosBackupE2ECopy" "$HOME/.Trash/$name/Contents/Info.plist" 2>/dev/null | grep -q true; then
      rm -rf "$HOME/.Trash/$name"
    fi
  done
}

echo "== build the debug binary"
(cd "$REPO" && swift build --product PhotosBackup 2>&1 | tail -1)
BINARY="$(cd "$REPO" && swift build --show-bin-path)/PhotosBackup"

if [ -z "$BASE" ]; then
  echo "== fetch the newest release's disk image as the base bundle"
  mkdir -p "$WORK/base"
  curl -fsSL -H "Accept: application/vnd.github+json" "$LIST" -o "$WORK/base/releases.json"
  read -r BASE_URL BASE_SHA < <(python3 -I - "$WORK/base/releases.json" "$ARCH" <<'PY'
import json, re, sys
releases = [r for r in json.load(open(sys.argv[1])) if not r["draft"] and not r["prerelease"] and re.fullmatch(r"v\d+\.\d+\.\d+", r["tag_name"])]
newest = max(releases, key=lambda r: tuple(int(p) for p in r["tag_name"][1:].split(".")))
name = f"Photos-Backup-{newest['tag_name'][1:]}-macOS-{sys.argv[2]}.dmg"
asset = next(a for a in newest["assets"] if a["name"] == name)
print(asset["browser_download_url"], asset["digest"].removeprefix("sha256:"))
PY
  )
  curl -fsSL "$BASE_URL" -o "$WORK/base/base.dmg"
  [ "$(shasum -a 256 "$WORK/base/base.dmg" | cut -d' ' -f1)" = "$BASE_SHA" ] || { echo "the base image does not match its checksum" >&2; exit 1; }
  MOUNT="$WORK/base/mount"; mkdir -p "$MOUNT"
  hdiutil attach "$WORK/base/base.dmg" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" >/dev/null 2>&1
  ditto "$MOUNT/$APP_NAME" "$WORK/base/$APP_NAME"
  hdiutil detach "$MOUNT" -force >/dev/null 2>&1; MOUNT=""
  BASE="$WORK/base/$APP_NAME"
fi
[ -d "$BASE/Contents/MacOS" ] || { echo "no app bundle at $BASE" >&2; exit 1; }
RELEASED="$(version_of "$BASE")"
echo "   base bundle: $RELEASED"

# A debug copy of the base bundle at <folder>/Photos Backup.app, stamped <version>.
make_copy() {
  local folder="$1" version="$2" copy="$1/$APP_NAME"
  mkdir -p "$folder"
  ditto "$BASE" "$copy"
  cp "$BINARY" "$copy/Contents/MacOS/PhotosBackup"
  /usr/libexec/PlistBuddy -c "Delete :PhotosBackupE2ECopy" "$copy/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :PhotosBackupE2ECopy bool true" \
    -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $version" "$copy/Contents/Info.plist"
  codesign --force --sign - --identifier "$BUNDLE_ID" "$copy" 2>/dev/null
  codesign --verify --deep --strict "$copy"
}

# Starts <copy> on --update-now with the given --env pairs and waits for its
# one status line. Sets OLD_PID and STATUS.
run_update() {
  local copy="$1" sandbox="$2" status="$3"; shift 3
  local env_args=(--env "PHOTOS_BACKUP_SANDBOX=$sandbox")
  for pair in "$@"; do env_args+=(--env "$pair"); done
  mkdir -p "$sandbox"; rm -f "$status"
  # -ApplePersistenceIgnoreState: a copy killed at an earlier run leaves macOS
  # asking, in a modal alert nobody sees, whether to reopen its windows; the
  # copy then never reaches the hook (every check failed with "no status
  # after 180 s", on main as well, 2026-12-27).
  open -n -g "${env_args[@]}" "$copy" --args --update-now "$status" -ApplePersistenceIgnoreState YES
  OLD_PID=""
  for _ in $(seq 1 50); do
    OLD_PID="$(pids_of "$copy" | head -1)"
    [ -n "$OLD_PID" ] || [ -f "$status" ] && break
    sleep 0.1
  done
  for _ in $(seq 1 180); do [ -f "$status" ] && break; sleep 1; done
  STATUS="$(cat "$status" 2>/dev/null || echo "no status after 180 s")"
}

echo "== run 1: a release list on loopback offers 9.9.9"
INSTALLED="$WORK/installed/$APP_NAME"
make_copy "$WORK/installed" 0.0.1
make_copy "$WORK/next" 9.9.9
mkdir -p "$WORK/feed"
IMAGE="Photos-Backup-9.9.9-macOS-$ARCH.dmg"
ln -s /Applications "$WORK/next/Applications"
hdiutil create -quiet -ov -volname "Photos Backup" -srcfolder "$WORK/next" -fs HFS+ -format UDZO "$WORK/feed/$IMAGE"
PORT="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
cat > "$WORK/feed/releases.json" <<JSON
[{"tag_name": "v9.9.9", "draft": false, "prerelease": false,
  "html_url": "https://github.com/ayush5harma/google-photos-backup/releases/tag/v9.9.9",
  "assets": [{"name": "$IMAGE", "size": $(stat -f %z "$WORK/feed/$IMAGE"),
              "digest": "sha256:$(shasum -a 256 "$WORK/feed/$IMAGE" | cut -d' ' -f1)",
              "browser_download_url": "http://127.0.0.1:$PORT/$IMAGE"}]}]
JSON
python3 -I -m http.server "$PORT" --bind 127.0.0.1 -d "$WORK/feed" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/releases.json" >/dev/null && break; sleep 0.1; done

run_update "$INSTALLED" "$WORK/sandbox-1" "$WORK/status-1" "PHOTOS_BACKUP_UPDATE_FEED=http://127.0.0.1:$PORT/releases.json"
echo "   status: $STATUS"
check "the copy reports the update (0.0.1 -> 9.9.9)" '[ "$STATUS" = "updated 0.0.1 -> 9.9.9" ]'
check "the bundle at the same path is 9.9.9" '[ "$(version_of "$INSTALLED")" = "9.9.9" ]'
check "its signature verifies" 'codesign --verify --deep --strict "$INSTALLED" 2>/dev/null'
check "the old copy is in the Trash" '[ -n "$(new_in_trash)" ]'
check "no work folder is left beside the app" '[ "$(ls -A "$WORK/installed" | grep -cv "^Photos Backup.app$")" = 0 ]'
check "no image of this run is still mounted" '! hdiutil info | grep -q "$WORK"'
NEW_PID=""
for _ in $(seq 1 60); do
  NEW_PID="$(pids_of "$INSTALLED" | grep -vx "${OLD_PID:-none}" | head -1 || true)"
  if [ -n "$NEW_PID" ] && { [ -z "$OLD_PID" ] || ! kill -0 "$OLD_PID" 2>/dev/null; }; then break; fi
  sleep 0.5
done
check "the old process ended (pid ${OLD_PID:-unknown})" '[ -n "$OLD_PID" ] && ! kill -0 "$OLD_PID" 2>/dev/null'
check "a new process runs from the same path (pid ${NEW_PID:-none})" '[ -n "$NEW_PID" ]'
if [ -n "$NEW_PID" ]; then
  check "the new process is inside the same sandbox" 'ps eww -p "$NEW_PID" | grep -q "PHOTOS_BACKUP_SANDBOX=$WORK/sandbox-1"'
  kill "$NEW_PID" 2>/dev/null || true
  for _ in $(seq 1 40); do kill -0 "$NEW_PID" 2>/dev/null || break; sleep 0.5; done
  kill -9 "$NEW_PID" 2>/dev/null || true
fi
check "nothing is left running from the copy" '[ -z "$(pids_of "$INSTALLED")" ]'

echo "== run 1b: the same copy, now 9.9.9, finds nothing newer"
run_update "$INSTALLED" "$WORK/sandbox-1" "$WORK/status-1b" "PHOTOS_BACKUP_UPDATE_FEED=http://127.0.0.1:$PORT/releases.json"
echo "   status: $STATUS"
check "an up-to-date copy says so and changes nothing" '[ "$STATUS" = "up to date at 9.9.9" ] && [ "$(version_of "$INSTALLED")" = "9.9.9" ]'
sleep 1
check "and it quits" '[ -z "$(pids_of "$INSTALLED")" ]'

echo "== run 1c: an image that does not match the listed checksum"
make_copy "$WORK/tampered" 0.0.1
python3 -I - "$WORK/feed/releases.json" <<'PY'
import json, sys
releases = json.load(open(sys.argv[1]))
releases[0]["assets"][0]["digest"] = "sha256:" + "0" * 64
json.dump(releases, open(sys.argv[1], "w"))
PY
run_update "$WORK/tampered/$APP_NAME" "$WORK/sandbox-1c" "$WORK/status-1c" "PHOTOS_BACKUP_UPDATE_FEED=http://127.0.0.1:$PORT/releases.json"
echo "   status: $STATUS"
check "the copy refuses it and stays 0.0.1" 'case "$STATUS" in failed:*) [ "$(version_of "$WORK/tampered/$APP_NAME")" = "0.0.1" ] ;; *) false ;; esac'
kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""

if [ "$SKIP_GITHUB" = 0 ]; then
  echo "== run 2: the project's real release list on GitHub"
  REAL="$WORK/real/$APP_NAME"
  make_copy "$WORK/real" 0.0.1
  run_update "$REAL" "$WORK/sandbox-2" "$WORK/status-2" "PHOTOS_BACKUP_UPDATE_NO_RELAUNCH=1"
  echo "   status: $STATUS"
  FOUND="$(version_of "$REAL")"
  check "the copy reports an update to a release" 'echo "$STATUS" | grep -Eq "^updated 0\.0\.1 -> [0-9]+\.[0-9]+\.[0-9]+$"'
  check "the bundle is the version it reported ($FOUND)" '[ "$STATUS" = "updated 0.0.1 -> $FOUND" ]'
  check "it is the published release build, not a test copy" '! /usr/libexec/PlistBuddy -c "Print :PhotosBackupE2ECopy" "$REAL/Contents/Info.plist" >/dev/null 2>&1'
  check "its signature verifies" 'codesign --verify --deep --strict "$REAL" 2>/dev/null'
  sleep 1
  check "it was not started" '[ -z "$(pids_of "$REAL")" ]'
  rm -rf "$REAL"
fi

empty_our_trash
check "the Trash holds none of this run's copies" '[ -z "$(new_in_trash)" ]'

echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" = 0 ]
