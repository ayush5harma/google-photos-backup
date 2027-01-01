#!/usr/bin/env bash
# Signs "Photos Backup.app" inside out: every Mach-O under Resources (the
# bundled Python and its packages), then the bundle itself.
#
#   scripts/sign-app.sh <app> <identity>    "-" signs ad hoc
#
# SIGNING_KEYCHAIN=<file> names a keychain that need not be on the search list
# (a release's own one, see scripts/ci-sign-app.sh). A file codesign refuses
# stops the run with codesign's own words: before 2027-01-01 they were thrown
# away, and a release build that failed here said nothing at all.
set -euo pipefail
APP="${1:?usage: sign-app.sh <app> <identity>}"
IDENTITY="${2:?identity required (- for ad hoc)}"
BUNDLE_ID="io.github.ayush5harma.PhotosBackup"
KEYCHAIN=()
if [ -n "${SIGNING_KEYCHAIN:-}" ]; then KEYCHAIN=(--keychain "$SIGNING_KEYCHAIN"); fi

sign() {
  local out
  if ! out="$(codesign --force --sign "$IDENTITY" ${KEYCHAIN[@]+"${KEYCHAIN[@]}"} "$@" 2>&1)"; then
    printf 'codesign refused %s:\n%s\n' "${*: -1}" "$out" >&2
    return 1
  fi
}

# Listed into a file first: a find that fails (no Resources folder) must stop
# the run, and inside "< <(...)" its status is lost.
LIST="$(mktemp)"
trap 'rm -f "$LIST"' EXIT
find "$APP/Contents/Resources" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' \) -print0 > "$LIST"
count=0
while IFS= read -r -d '' file; do
  case "$(file -b "$file")" in
    *Mach-O*) sign "$file"; count=$((count + 1)) ;;
  esac
done < "$LIST"
sign --identifier "$BUNDLE_ID" "$APP"
codesign --verify --deep --strict "$APP"
printf 'Signed %s nested files and the bundle\n' "$count"
