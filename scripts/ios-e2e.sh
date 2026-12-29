#!/usr/bin/env bash
# The iOS app end to end in the simulator, against the fake Google
# (Tests/E2E/fake_google_photos.py), with the app's debug E2E hooks:
#
#   scripts/ios-e2e.sh            (needs Xcode, python3 and ffmpeg)
#
# It creates a throwaway iPhone simulator (deleted at the end), adds six
# generated photos and a short video, grants Photos access, installs the
# Debug build and runs these scenarios, each asserted from the fake's
# GET /_state and its request log, and from the app's own files in the
# simulator container:
#
#   1. first run: every asset uploaded once, with the key the fake issued
#      recorded for it, an album holding them all, the run in events.json;
#      an Activity screenshot is kept in the work folder;
#   2. second launch: nothing new is uploaded;
#   background: one more photo, and a launch that hands the background-task
#      handler a stand-in task from App.init, before any scene (the cold
#      launch a BGProcessingTask makes; the simulator cannot submit a real
#      request): the handler's own run uploads the new photo and the task
#      completes when that run ends;
#   3. fresh app and fresh fake with --fail-batch --rate-limit-first 2:
#      everything still ends committed (single commits after the refused
#      batch, Google's holds waited out);
#   4. held album additions: a fresh app backs the album up, then 27 photos
#      are added to it: they are uploaded but held out of the Google album
#      until answered. Skip leaves them out for good; 26 more are held again
#      and Add Them puts them in;
#   5. Choose Photos on a fresh app with automatic backups off: two library
#      photos and one item PhotoKit cannot see go up, with no album;
#   5a. WhatsApp, on a fresh app with a made-up data folder: two chats on go
#      to one album each (a file sent in both uploads once), a chat that is off
#      and a hidden one send nothing, a later photo joins the remembered album
#      after a rename, and an unreadable folder does not fail the run; no chat
#      name, number or file name is in the app's records or the system log;
#   6. the other ways a backup starts, on a fresh app: a stand-in app
#      refresh task uploads one new photo; with "Every 12 hours" chosen,
#      neither the processing task nor the launch uploads the next one, and
#      the request asked for is about 12 hours out; the "Back Up Photos"
#      intent's perform then uploads it and says so; a refresh task leaves a
#      30 second video alone; a run cut off by iOS is asked for again at
#      once, sent by the next launch and not by a refresh task; a wake that
#      remembers Wi-Fi starts nothing on mobile data, and the reverse sends;
#      the action joining a person's run, or outlasted by its own, leaves
#      nothing owed after Stop or completion; a run with no usable sign-in
#      leaves the backup due;
#   overlap: a fresh app over the library the scenarios above filled (several
#      batches): the next batch's uploads begin while the first is not yet
#      committed (the fake holds that commit), one album is made, no staged
#      file stays and the timing lines hold numbers only;
#   7. Replicate's engine inside the app: `version`, a plan over two made-up
#      libraries and a stop part-way through another, with the system log
#      read for any file name or album title. It asks nothing of any server.
#
# Nothing reaches Google: the fake binds 127.0.0.1, and the account is a
# synthetic credential built by the app's own GoogleSignIn.credential.
set -euo pipefail
trap 'echo "ios-e2e: failed at line $LINENO" >&2' ERR

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE_ID=io.github.ayush5harma.PhotosBackup
EMAIL=e2e.account@example.com
ALBUM="E2E Album"
PHOTOS=6
WORK="${IOS_E2E_WORK:-$(mktemp -d)}"
# The third scenario waits out two of Google's holds (RateLimiter: 60 s,
# then 120 s) on top of the uploads.
RUN_TIMEOUT="${IOS_E2E_TIMEOUT:-600}"
mkdir -p "$WORK"
command -v ffmpeg >/dev/null || { echo "ios-e2e: ffmpeg is needed to make the test media" >&2; exit 2; }

UDID=""
SERVER_PID=""
# On a failure, keep what explains it before the simulator goes: the app's
# own records, its log, a screenshot, whether it is still running, and any
# crash report. CI keeps the work folder as an artifact.
diagnose() {
  local out="$WORK/diagnostics" data
  mkdir -p "$out"
  data="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null)" || data=""
  if [ -n "$data" ]; then
    cp -R "$data/Library/Application Support/$BUNDLE_ID" "$out/support" 2>/dev/null || true
    cp "$data/Library/Preferences/$BUNDLE_ID.plist" "$out/" 2>/dev/null || true
  fi
  xcrun simctl io "$UDID" screenshot --type=png "$out/screen.png" >/dev/null 2>&1 || true
  xcrun simctl spawn "$UDID" launchctl list 2>/dev/null | grep -i "$BUNDLE_ID" > "$out/running.txt" || true
  xcrun simctl spawn "$UDID" log show --last 30m --style compact \
    --predicate "subsystem == \"$BUNDLE_ID\" OR process == \"PhotosBackup\"" > "$out/app.log" 2>&1 || true
  sqlite3 -readonly "$(tcc_db)" "SELECT service, client, client_type, auth_value, auth_reason, auth_version FROM access WHERE client = '$BUNDLE_ID';" \
    > "$out/tcc.txt" 2>&1 || true
  find "$HOME/Library/Logs/DiagnosticReports" -name 'PhotosBackup*' -mmin -60 -exec cp {} "$out/" \; 2>/dev/null || true
  say "diagnostics kept in $out"
}

cleanup() {
  local status=$?
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ -n "$UDID" ] && [ "$status" -ne 0 ]; then diagnose; fi
  if [ -n "$UDID" ]; then
    xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
    xcrun simctl delete "$UDID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

say() { printf 'ios-e2e: %s\n' "$*" >&2; }

APP="$("$ROOT/scripts/build-ios.sh" --simulator)"

# A simulator of our own, on the newest iOS runtime with a regular iPhone.
read -r DEVICE_TYPE RUNTIME < <(xcrun simctl list devices available -j | python3 -I -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
def version(runtime):
    tail = runtime.rsplit(".", 1)[-1]
    return [int(part) for part in tail.split("-")[1:] if part.isdigit()] if tail.startswith("iOS") else []
for runtime in sorted((r for r in devices if version(r)), key=version, reverse=True):
    phones = [d for d in devices[runtime] if d["name"].startswith("iPhone") and "Duo" not in d["name"]]
    if phones:
        print(phones[0]["deviceTypeIdentifier"], runtime)
        break
')
UDID="$(xcrun simctl create "Photos Backup E2E" "$DEVICE_TYPE" "$RUNTIME")"
say "simulator $UDID ($RUNTIME), work folder $WORK"
xcrun simctl bootstatus "$UDID" -b >/dev/null

# Distinct pictures (each colour hashes differently) and one short video.
mkdir -p "$WORK/media"
colours=(red green blue orange purple teal)
for index in $(seq 0 $((PHOTOS - 1))); do
  ffmpeg -loglevel error -y -f lavfi -i "color=c=${colours[$index]}:s=640x480" -frames:v 1 "$WORK/media/photo-$index.jpg"
done
ffmpeg -loglevel error -y -f lavfi -i "testsrc=duration=1:size=320x240:rate=15" -pix_fmt yuv420p "$WORK/media/clip.mp4"
xcrun simctl addmedia "$UDID" "$WORK"/media/*
EXPECTED=$((PHOTOS + 1))

install_app() {
  xcrun simctl install "$UDID" "$APP"
  xcrun simctl privacy "$UDID" grant photos "$BUNDLE_ID"
}

start_server() {
  local name="$1"; shift
  python3 -I "$ROOT/Tests/E2E/fake_google_photos.py" --port 0 --log "$WORK/$name.jsonl" "$@" > "$WORK/$name.out" 2>&1 &
  SERVER_PID=$!
  # 2026-12-28: 30 s, not 10. Late in a CI run, right after an uninstall and a
  # keychain reset, Python once took longer than 10 s to print its port.
  PORT=""
  for _ in $(seq 1 300); do
    PORT="$(sed -n 's/^listening on http:\/\/127\.0\.0\.1:\([0-9]*\)$/\1/p' "$WORK/$name.out")"
    [ -n "$PORT" ] && break
    sleep 0.1
  done
  [ -n "$PORT" ] || { say "the fake server did not start"; cat "$WORK/$name.out" >&2; exit 1; }
  say "fake Google ($name) on port $PORT"
}

stop_server() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

# What the next launch asks of the app's hooks (see E2EHooks.swift); an
# empty value is no request.
HOOK_ALBUM="$ALBUM"
HOOK_RUN=1
HOOK_ALBUM_ADD=""
HOOK_HELD=""
HOOK_PICK=""
HOOK_WHATSAPP=""
HOOK_WHATSAPP_ARCHIVE=""

launch() {
  SIMCTL_CHILD_PHOTOS_BACKUP_GOOGLE_ENDPOINT="http://127.0.0.1:$PORT" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_ACCOUNT="$EMAIL" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_ALBUM="$HOOK_ALBUM" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_RUN="$HOOK_RUN" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_ALBUM_ADD="$HOOK_ALBUM_ADD" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_HELD="$HOOK_HELD" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_PICK="$HOOK_PICK" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_WHATSAPP="$HOOK_WHATSAPP" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_WHATSAPP_ARCHIVE="$HOOK_WHATSAPP_ARCHIVE" \
  SIMCTL_CHILD_PHOTOS_BACKUP_TAB=activity \
    xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" >/dev/null
}

# How many "E2E: Photos access" lines the app has written, and the last one.
access_lines() {
  python3 -I - "$(support_dir)/events.json" "$1" <<'PY' 2>/dev/null || echo 0
import json, sys
events = json.load(open(sys.argv[1]))
events = events["events"] if isinstance(events, dict) else events
# events.json keeps the newest first; sort by date rather than trust either order.
lines = sorted((e.get("date", ""), e["message"]) for e in events if e.get("message", "").startswith("E2E: Photos access"))
print(len(lines) if sys.argv[2] == "count" else (lines[-1][1] if lines else ""))
PY
}

tcc_db() { echo "$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data/Library/TCC/TCC.db"; }

# The row `simctl privacy grant photos` writes on the iOS 27.0 simulator
# (read back from its TCC.db, 2026-11-26), written by hand where that
# command does not take, then a reboot so tccd reads it.
grant_photos_in_tcc_db() {
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
  sqlite3 "$(tcc_db)" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, flags) VALUES ('kTCCServicePhotos', '$BUNDLE_ID', 0, 2, 4, 2, NULL, NULL, 0, 'UNUSED', 0);"
  xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$UDID" -b >/dev/null
}

# A launch whose hooks run only once the app can read Photos. A fresh
# simulator can ignore `simctl privacy grant photos` (iOS 26.2 on CI,
# 2026-11-26: three grants, access still "not determined"); the hook then
# reports the access it sees and waits for nothing, so the script writes the
# grant into TCC.db itself, reboots the simulator and relaunches.
launch_with_photos() {
  local attempt before waited last
  for attempt in 1 2 3; do
    before="$(access_lines count)"
    launch
    waited=0
    while [ "$waited" -lt 60 ] && [ "$(access_lines count)" -le "$before" ]; do
      sleep 1; waited=$((waited + 1))
    done
    last="$(access_lines last)"
    [ "$last" = "E2E: Photos access authorized" ] && return 0
    say "attempt $attempt: ${last:-no access line after 60 s}; writing the Photos grant into TCC.db"
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    sqlite3 -readonly "$(tcc_db)" "SELECT service, client, client_type, auth_value, auth_reason, auth_version FROM access WHERE client = '$BUNDLE_ID';" \
      > "$WORK/tcc-attempt-$attempt.txt" 2>&1 || true
    grant_photos_in_tcc_db
  done
  say "the app never got Photos access"
  exit 1
}

support_dir() {
  echo "$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)/Library/Application Support/$BUNDLE_ID"
}

# Waits until history.json holds `runs` finished runs.
wait_for_runs() {
  local runs="$1" waited=0
  while [ "$waited" -lt "$RUN_TIMEOUT" ]; do
    if python3 -I - "$(support_dir)/history.json" "$runs" <<'PY' 2>/dev/null; then
import json, sys
history = json.load(open(sys.argv[1]))
runs = history["runs"] if isinstance(history, dict) else history
# An empty "New in Photos" run is the simulator's library settling, and the
# check does not count it either (scripts/tests/ios_e2e_check.py says why).
def counted(run):
    settling = run.get("trigger") == "libraryChange" and not any(run.get(key) for key in ("uploaded", "existing", "failed"))
    return bool(run.get("finishedAt")) and not settling
sys.exit(0 if sum(1 for run in runs if counted(run)) >= int(sys.argv[2]) else 1)
PY
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  say "no finished run $runs after ${RUN_TIMEOUT}s"
  exit 1
}

check() {
  local scenario="$1" log="$2"
  shift 2
  curl -fsS "http://127.0.0.1:$PORT/_state" > "$WORK/state-$scenario.json"
  python3 -I "$ROOT/scripts/tests/ios_e2e_check.py" --scenario "$scenario" --at-least "$EXPECTED" --album "$ALBUM" \
    --server-state "$WORK/state-$scenario.json" --server-log "$WORK/$log.jsonl" --support "$(support_dir)" "$@"
}

# Waits until a check passes, then prints it; for states that no count of
# runs marks (an answer to a hold may start no run, or join one).
wait_for_check() {
  local waited=0
  while [ "$waited" -lt "$RUN_TIMEOUT" ] && ! check "$@" >/dev/null 2>&1; do
    sleep 2
    waited=$((waited + 2))
  done
  check "$@"
}

# `count` more distinct photos; `from` keeps one call's apart from another's
# (the width differs, so no two are the same bytes).
add_photos() {
  local from="$1" count="$2" index
  local folder="$WORK/more-$from"
  mkdir -p "$folder"
  for index in $(seq "$from" $((from + count - 1))); do
    ffmpeg -loglevel error -y -f lavfi -i "color=c=gray:s=$((200 + 2 * index))x150" -frames:v 1 "$folder/more-$index.jpg"
  done
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl addmedia "$UDID" "$folder"/*.jpg
}

# A fresh app, Keychain and fake Google.
fresh() {
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID"
  xcrun simctl keychain "$UDID" reset
  install_app
  start_server "$@"
}

# 1. The first run.
xcrun simctl keychain "$UDID" reset
install_app
start_server first
launch_with_photos
wait_for_runs 1
sleep 2
xcrun simctl io "$UDID" screenshot --type=png "$WORK/activity-after-first-run.png" >/dev/null 2>&1
check first first

# 2. Again: nothing new goes up.
launch_with_photos
wait_for_runs 2
check second first

# Background: a cold launch for the background task, with one new photo.
ffmpeg -loglevel error -y -f lavfi -i "color=c=yellow:s=640x480" -frames:v 1 "$WORK/media/late.jpg"
xcrun simctl addmedia "$UDID" "$WORK/media/late.jpg"
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
SIMCTL_CHILD_PHOTOS_BACKUP_GOOGLE_ENDPOINT="http://127.0.0.1:$PORT" \
SIMCTL_CHILD_PHOTOS_BACKUP_E2E_BACKGROUND_TASK=1 \
  xcrun simctl launch "$UDID" "$BUNDLE_ID" >/dev/null
wait_for_runs 3
sleep 2
check background first
stop_server

# 3. A fresh app and a fake that refuses batches and starts with two 429s.
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl uninstall "$UDID" "$BUNDLE_ID"
xcrun simctl keychain "$UDID" reset
install_app
start_server third --fail-batch --rate-limit-first 2
launch_with_photos
wait_for_runs 1
check third third
stop_server

# 4. Held album additions, and both answers. The library holds what the runs
# above used; the album is missing the background scenario's photo.
fresh albums
launch_with_photos
wait_for_runs 1
total="$(curl -fsS "http://127.0.0.1:$PORT/_state" | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)["library"]))')"
linked=$((total - 1))

add_photos 0 26
HOOK_ALBUM_ADD=1
launch_with_photos
wait_for_check albums albums --library $((total + 26)) --in-album "$linked" --held 27 --skipped 0

HOOK_ALBUM_ADD=""
HOOK_RUN=""
HOOK_HELD=skip
launch_with_photos
wait_for_check albums albums --library $((total + 26)) --in-album "$linked" --held 0 --skipped 27

add_photos 26 26
HOOK_ALBUM_ADD=1
HOOK_RUN=1
HOOK_HELD=""
launch_with_photos
wait_for_check albums albums --library $((total + 52)) --in-album "$linked" --held 26 --skipped 27

HOOK_ALBUM_ADD=""
HOOK_RUN=""
HOOK_HELD=add
launch_with_photos
wait_for_check albums albums --library $((total + 52)) --in-album $((linked + 26)) --held 0 --skipped 27
stop_server

# 5. Choose Photos, with nothing else allowed to start a run.
HOOK_ALBUM=""
HOOK_HELD=""
HOOK_PICK=2
fresh picked
launch_with_photos
wait_for_runs 1
sleep 2
check picked picked
stop_server

# WhatsApp: a made-up data folder, two chats turned on. The system log is read
# for chat names, numbers and file names as in the Replicate scenario.
whatsapp_check() {
  xcrun simctl spawn "$UDID" log show --last 3m --style compact --info --debug \
    --predicate 'process == "PhotosBackup"' > "$WORK/whatsapp-system.log"
  check "$1" whatsapp --whatsapp "$WORK/whatsapp" --system-log "$WORK/whatsapp-system.log" --archive "${2:-on}"
}
HOOK_PICK=""
HOOK_ALBUM=""
HOOK_RUN=1
python3 -I "$ROOT/scripts/tests/ios_e2e_whatsapp.py" make "$WORK/whatsapp" "$WORK/media/photo-1.jpg"
HOOK_WHATSAPP="$WORK/whatsapp"
# Off first, so that the second run has items filed by an earlier one to catch up.
HOOK_WHATSAPP_ARCHIVE=off
# Its own server name: the log is appended to, and another scenario's uploads
# would count against this one's.
fresh whatsapp --existing-sha1 "$(python3 -I "$ROOT/scripts/tests/ios_e2e_whatsapp.py" existing "$WORK/whatsapp")"
launch_with_photos
wait_for_runs 1
sleep 2
whatsapp_check whatsapp off
# A later photo and a new name for the first chat: the same album takes it.
# The folder and the switches are remembered, so the hook is not asked again.
HOOK_WHATSAPP=""
HOOK_WHATSAPP_ARCHIVE=on
python3 -I "$ROOT/scripts/tests/ios_e2e_whatsapp.py" grow "$WORK/whatsapp"
launch_with_photos
wait_for_runs 2
sleep 2
whatsapp_check whatsapp
# A folder that cannot be read leaves WhatsApp out and does not fail the run.
HOOK_WHATSAPP_ARCHIVE=""
chmod 000 "$WORK/whatsapp"
launch_with_photos
wait_for_runs 3
sleep 2
chmod 700 "$WORK/whatsapp"
whatsapp_check whatsapp-locked
stop_server

# 6. What starts a backup besides a launch and the processing task, on a fresh
# app with no album of the script's. The hooks call what iOS would call: the
# simulator cannot submit a task request or run a Shortcuts automation.
HOOK_PICK=""
HOOK_RUN=1
fresh schedule
launch_with_photos
wait_for_runs 1
sleep 2
uploads="$(curl -fsS "http://127.0.0.1:$PORT/_state" | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)["library"]))')"

# A cold launch with no scene's hooks: $1 is the stand-in task (1, refresh or
# empty), $2 the schedule to set first, $3 runs the intent. The other hooks
# are set by name around the call.
QUIET="" EXPIRE="" JOIN="" STOP="" NETWORK="" NO_CREDENTIAL=""
launch_quietly() {
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  SIMCTL_CHILD_PHOTOS_BACKUP_GOOGLE_ENDPOINT="http://127.0.0.1:$PORT" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_BACKGROUND_TASK="$1" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_SCHEDULE="$2" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_SHORTCUT="$3" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_QUIET="$QUIET" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_EXPIRE_AFTER="$EXPIRE" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_JOIN="$JOIN" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_STOP="$STOP" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_NETWORK="$NETWORK" \
  SIMCTL_CHILD_PHOTOS_BACKUP_E2E_NO_CREDENTIAL="$NO_CREDENTIAL" \
    xcrun simctl launch "$UDID" "$BUNDLE_ID" >/dev/null
}

# Waits until the timeline has more than `before` lines containing `text`.
event_count() {
  python3 -I - "$(support_dir)/events.json" "$1" <<'PY' 2>/dev/null || echo 0
import json, sys
events = json.load(open(sys.argv[1]))
events = events["events"] if isinstance(events, dict) else events
print(sum(1 for event in events if sys.argv[2] in event.get("message", "")))
PY
}

wait_for_event() {
  local text="$1" before="$2" waited=0
  while [ "$(event_count "$text")" -le "$before" ]; do
    [ "$waited" -lt "$RUN_TIMEOUT" ] || { say "no new '$text' line after ${RUN_TIMEOUT}s"; exit 1; }
    sleep 1
    waited=$((waited + 1))
  done
}

add_photos 60 1
launch_quietly refresh "" ""
wait_for_runs 2
sleep 2
check refresh schedule --uploads $((uploads + 1)) --runs 2

add_photos 61 1
completed="$(event_count "background task completed")"
launch_quietly 1 "every-12" ""
wait_for_event "background task completed" "$completed"
# The launch's own automatic run comes after the task's; give it time to be
# held before reading that nothing ran.
sleep 8
check held schedule --uploads $((uploads + 1)) --runs 2

launch_quietly "" "" 1
wait_for_event "E2E: shortcut answered" 0
sleep 2
check shortcut schedule --uploads $((uploads + 2)) --runs 3

# Uploads the app has begun, answered or not; the library's size; and the
# app's last line that holds a given text.
upload_starts() {
  python3 -I - "$WORK/$1.jsonl" <<'PY'
import json, sys
entries = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
print(sum(1 for e in entries if e.get("method") == "POST" and e.get("path") == "/data/upload/uploadmedia/interactive"))
PY
}

library_size() {
  curl -fsS "http://127.0.0.1:$PORT/_state" | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)["library"]))'
}

last_event() {
  python3 -I - "$(support_dir)/events.json" "$1" <<'PY' 2>/dev/null || true
import json, sys
events = json.load(open(sys.argv[1]))
events = events["events"] if isinstance(events, dict) else events
# Newest first in the file; a stable sort of the reverse keeps ties in order.
found = sorted((e for e in reversed(events) if sys.argv[2] in e.get("message", "")), key=lambda e: e.get("date", 0))
print(found[-1]["message"] if found else "")
PY
}

expect() {
  if [ "$2" = "$3" ]; then echo "  ok   $1 ($2)"; else echo "  FAIL $1: $2, not $3"; exit 1; fi
}

# The last processing request is for hours from now, not for now or soon.
expect_later() {
  local asked minutes
  asked="$(last_event "E2E: processing asked for")"
  minutes="$(printf '%s' "$asked" | sed -n 's/.* in \([0-9]*\) min$/\1/p')"
  if [ -n "$minutes" ] && [ "$minutes" -gt 600 ]; then
    echo "  ok   $1 ($asked)"
  else
    echo "  FAIL $1: ${asked:-nothing asked}"
    exit 1
  fi
}

put_delay() { curl -fsS "http://127.0.0.1:$PORT/_set?put_delay=$1" >/dev/null; }

# Waits, up to 90 s, for the fake's library to reach $1 items.
wait_for_library() {
  local waited=0
  while [ "$(library_size)" != "$1" ] && [ "$waited" -lt 90 ]; do
    sleep 2
    waited=$((waited + 2))
  done
}

# A cold wake for the task $1 with "When" set to $2, until the task is done.
quiet_wake() {
  local completed
  completed="$(event_count "background task completed")"
  QUIET=1 launch_quietly "$1" "$2" ""
  wait_for_event "background task completed" "$completed"
  sleep 6
}

# The intent, on a cold launch; prints what it answered.
ask_intent() {
  local before
  before="$(event_count "E2E: shortcut answered")"
  launch_quietly "" "" 1
  wait_for_event "E2E: shortcut answered" "$before"
  sleep 3
  last_event "E2E: shortcut answered"
}

carries_on() {
  case "$1" in
    *"carries on"*) echo "  ok   the action answers that the run goes on" ;;
    *) echo "  FAIL the action answered: $1"; exit 1 ;;
  esac
}

# The person opening the app: a launch with no hook of its own.
open_app() {
  launch_quietly "" "" ""
}

echo "scenario too large for a refresh task:"
mkdir -p "$WORK/long"
ffmpeg -loglevel error -y -f lavfi -i "color=c=black:s=1920x1080:r=5:d=30" -pix_fmt yuv420p "$WORK/long/long.mp4"
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl addmedia "$UDID" "$WORK/long/long.mp4"
starts="$(upload_starts schedule)"
quiet_wake refresh throughTheDay
expect "the refresh task leaves a 30 second video to a longer turn" "$(upload_starts schedule)" "$starts"
stop_server

# A run iOS cuts off, on a fresh app with "Every 12 hours".
echo "scenario a timed run cut off:"
HOOK_RUN=1
fresh cut
launch_with_photos
wait_for_runs 1
sleep 2
held="$(library_size)"
add_photos 70 1
starts="$(upload_starts cut)"
put_delay 90
EXPIRE=8 quiet_wake 1 every-12
expect "the processing task's run began the upload" "$(upload_starts cut)" "$((starts + 1))"
expect "and was cut off before it was recorded" "$(library_size)" "$held"
expect "a request for now follows" "$(last_event "E2E: processing asked for")" "E2E: processing asked for now"
starts="$(upload_starts cut)"
quiet_wake refresh ""
expect "a refresh task sends nothing of it again" "$(upload_starts cut)" "$starts"
put_delay 0
open_app
wait_for_library "$((held + 1))"
expect "opening the app sends what is owed, long before 12 hours" "$(library_size)" "$((held + 1))"
sleep 3

# The same in "Through the day", where a refresh task is due at any time.
echo "scenario a cut-off batch and the refresh task:"
add_photos 74 1
put_delay 90
starts="$(upload_starts cut)"
EXPIRE=8 quiet_wake 1 throughTheDay
expect "the processing task's run began the upload" "$(upload_starts cut)" "$((starts + 1))"
starts="$(upload_starts cut)"
quiet_wake refresh ""
expect "a refresh task does not send the cut-off batch again" "$(upload_starts cut)" "$starts"
put_delay 0
held="$(library_size)"
open_app
wait_for_library "$((held + 1))"
expect "opening the app sends it" "$(library_size)" "$((held + 1))"
sleep 3
quiet_wake refresh every-12

# The app wakes remembering another network than the one it is on.
echo "scenario a wake on a changed network:"
add_photos 71 1
starts="$(upload_starts cut)"
answer="$(NETWORK=stale-wifi ask_intent)"
expect "Wi-Fi remembered, mobile data now: nothing starts" "$answer" \
  "E2E: shortcut answered: Nothing was backed up: Paused on a metered network."
expect "nothing went up" "$(upload_starts cut)" "$starts"
expect "mobile data remembered, Wi-Fi now: it sends" "$(NETWORK=stale-cellular ask_intent)" \
  "E2E: shortcut answered: Sent 1 item to Google Photos."

# The action joins a run a person started, which outlasts it; then Stop.
echo "scenario the action joins a person's run, then Stop:"
add_photos 72 1
put_delay 90
carries_on "$(JOIN=1 STOP=1 ask_intent)"
expect_later "after Stop nothing is owed"
put_delay 0
starts="$(upload_starts cut)"
open_app
sleep 15
expect "opening the app does not start it again" "$(upload_starts cut)" "$starts"

# The action's own run outlasts it and completes.
echo "scenario the action's run outlasts it:"
held="$(library_size)"
put_delay 35
carries_on "$(ask_intent)"
wait_for_library "$((held + 1))"
sleep 5
expect "the run completed" "$(library_size)" "$((held + 1))"
expect_later "once complete nothing is owed"
stop_server

# A run with no usable sign-in must not use up the time that is due.
echo "scenario no usable sign-in:"
HOOK_RUN=1
fresh signin
launch_with_photos
wait_for_runs 1
sleep 2
held="$(library_size)"
add_photos 73 1
NO_CREDENTIAL=1 launch_quietly "" every-12 ""
wait_for_runs 2
sleep 2
open_app
wait_for_library "$((held + 1))"
expect "the backup is still due" "$(library_size)" "$((held + 1))"
stop_server

# Batches overlap, on a fresh app with the album selected: the fake holds the
# first commit until an upload of the next batch begins, and answers uploads
# slowly. The order of the log is read, never a clock.
echo "scenario overlapping batches:"
HOOK_ALBUM="$ALBUM"
HOOK_RUN=1
HOOK_WHATSAPP=""
fresh overlap
put_delay 0.2
curl -fsS "http://127.0.0.1:$PORT/_set?hold_commit=60" >/dev/null
launch_with_photos
wait_for_runs 1
sleep 3
xcrun simctl spawn "$UDID" log show --last 5m --style compact --info \
  --predicate "subsystem == \"$BUNDLE_ID\" AND category == \"engine\"" > "$WORK/overlap-system.log"
check overlap overlap --system-log "$WORK/overlap-system.log"
stop_server

# 7. Replicate: CPython, the standard library with ssl, gpmc with requests and
# blackboxprotobuf, and replicate.py all load inside the app. The snapshot
# files come from the fake library the bridge tests use.
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
folder="$(support_dir)/e2e-replicate"
rm -rf "$folder"
mkdir -p "$folder"
python3 -I -B - "$ROOT" "$folder" <<'PY'
import json, sys
root, folder = sys.argv[1:]
sys.path[:0] = [root + "/Bridge", root + "/Bridge/tests"]
from replicate_world import Account
source, target = Account("e2e-source@example.com"), Account("e2e-target@example.com")
keys = [source.add_item("private-holiday-1.jpg", archived=True), source.add_item("private-holiday-2.jpg", favourite=True)]
source.add_album("Private Trip Title", keys[:1])
for name, account in (("source", source), ("target", target)):
    with open(f"{folder}/{name}.json", "w") as out:
        json.dump(account.snapshot(), out)
PY
SIMCTL_CHILD_PHOTOS_BACKUP_E2E_REPLICATE=1 \
  xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" >/dev/null
waited=0
while [ ! -f "$folder/result.json" ]; do
  [ "$waited" -lt 120 ] || { say "Replicate wrote no result after 120 s"; exit 1; }
  sleep 1
  waited=$((waited + 1))
done
sleep 2
xcrun simctl spawn "$UDID" log show --last 3m --style compact --info --debug \
  --predicate 'process == "PhotosBackup"' > "$WORK/replicate-system.log"
python3 -I "$ROOT/scripts/tests/ios_e2e_check.py" --scenario replicate --support "$(support_dir)" \
  --system-log "$WORK/replicate-system.log"
say "all scenarios passed; Activity screenshot: $WORK/activity-after-first-run.png"
