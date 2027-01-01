#!/usr/bin/env bash
# The signing step of a release: signs an app that an earlier job built, with
# the project's Mac signing certificate, from a keychain that exists only while
# this script runs.
#
#   scripts/ci-sign-app.sh <app>
#
# The certificate is self-made, not an Apple developer certificate: it does not
# make macOS trust the app, it only gives every release the same signer, so a
# permission granted once should still fit the next version. Its private half
# exists only as the secrets MAC_SIGNING_P12 (base64) and MAC_SIGNING_PASSWORD
# of the "mac-signing" environment, which only release tags may use and only
# once the owner approved the run; its public half is
# scripts/mac-signing-certificate.pem. Without the secret (a fork, a branch)
# the app keeps the ad hoc signature it was built with.
#
# This runs in a job of its own that installs nothing and starts nothing from
# the app: the job before it builds with packages from PyPI and the job after
# it runs the bundled Python, and neither may run in a job that holds the key.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:?usage: ci-sign-app.sh <app>}"
: "${RUNNER_TEMP:?runs in a GitHub Actions job}"

if [ -z "${MAC_SIGNING_P12:-}" ]; then
  if [ "${GITHUB_REPOSITORY:-}" = "ayush5harma/google-photos-backup" ] && [[ "${GITHUB_REF:-}" == refs/tags/* ]]; then
    echo "A release of this project is signed with its certificate, and the secret is missing." >&2
    exit 1
  fi
  echo "No signing secret here: the app keeps its ad hoc signature."
  exit 0
fi

KEYCHAIN="$RUNNER_TEMP/signing.keychain-db"
P12="$RUNNER_TEMP/signing.p12"
# Into a file first, so a list that cannot be read stops the run: put back
# empty, it would drop every keychain from the search list.
security list-keychains -d user > "$RUNNER_TEMP/keychain-search-list.txt"
SEARCH_LIST=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line#\"}"
  SEARCH_LIST+=("${line%\"}")
done < "$RUNNER_TEMP/keychain-search-list.txt"
cleanup() {
  rm -f "$P12"
  security list-keychains -d user -s ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"} > /dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" > /dev/null 2>&1 || true
}
trap cleanup EXIT
KEYCHAIN_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
printf '%s' "$MAC_SIGNING_P12" | base64 --decode > "$P12"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "${MAC_SIGNING_PASSWORD:-}" -T /usr/bin/codesign > /dev/null
rm -f "$P12"
# Without this codesign waits for a person to allow the key.
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null
# 2027-01-01: on GitHub's macOS 15 codesign finds an identity only in a
# keychain on the search list, whatever --keychain says (macOS 27 does not
# need this). The list is put back when this script ends.
security list-keychains -d user -s "$KEYCHAIN" ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"}

# The identity is named by the pinned certificate's own hash, so a secret that
# holds any other certificate signs nothing.
IDENTITY="$(/usr/bin/openssl x509 -in "$ROOT/scripts/mac-signing-certificate.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
security find-identity -p codesigning "$KEYCHAIN" > "$RUNNER_TEMP/signing-identities.txt"
grep -c "$IDENTITY" "$RUNNER_TEMP/signing-identities.txt" > /dev/null \
  || { echo "The secret does not hold the certificate pinned in scripts/mac-signing-certificate.pem." >&2; exit 1; }
SIGNING_KEYCHAIN="$KEYCHAIN" "$ROOT/scripts/sign-app.sh" "$APP" "$IDENTITY"
# Reads signatures only; the packaging job makes the same check again.
python3 "$ROOT/scripts/verify-app.py" --signer "$APP"
echo "Signed with the project's certificate; its keychain goes when this script ends."
