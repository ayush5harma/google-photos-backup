#!/usr/bin/env bash
# Puts the project's Mac signing certificate into a keychain of its own for one
# CI job, and tells the later steps to sign with it and to check the result.
#
# The certificate is self-made, not an Apple developer certificate: it does not
# make macOS trust the app, it only gives every release the same signer, so a
# permission granted once survives an update. Its private half exists only as
# the secrets MAC_SIGNING_P12 (base64) and MAC_SIGNING_PASSWORD; its public half
# is scripts/mac-signing-certificate.pem. A fork has no secret and builds ad hoc.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${GITHUB_ENV:?runs in a GitHub Actions job}" "${RUNNER_TEMP:?}"

if [ -z "${MAC_SIGNING_P12:-}" ]; then
  if [ "${GITHUB_REPOSITORY:-}" = "ayush5harma/google-photos-backup" ] && [[ "${GITHUB_REF:-}" == refs/tags/* ]]; then
    echo "A release of this project is signed with its certificate, and the secret is missing." >&2
    exit 1
  fi
  echo "SIGNING_IDENTITY=-" >> "$GITHUB_ENV"
  echo "No signing secret here: this build is signed ad hoc."
  exit 0
fi

KEYCHAIN="$RUNNER_TEMP/signing.keychain-db"
P12="$RUNNER_TEMP/signing.p12"
trap 'rm -f "$P12"' EXIT
KEYCHAIN_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
printf '%s' "$MAC_SIGNING_P12" | base64 --decode > "$P12"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
# No lock timeout: the build signs some minutes after this step.
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "${MAC_SIGNING_PASSWORD:-}" -T /usr/bin/codesign > /dev/null
# Without this codesign waits for a person to allow the key.
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null

# The identity is named by the pinned certificate's own hash, so a secret that
# holds any other certificate signs nothing.
IDENTITY="$(/usr/bin/openssl x509 -in "$ROOT/scripts/mac-signing-certificate.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
security find-identity -p codesigning "$KEYCHAIN" > "$RUNNER_TEMP/signing-identities.txt"
grep -c "$IDENTITY" "$RUNNER_TEMP/signing-identities.txt" > /dev/null \
  || { echo "The secret does not hold the certificate pinned in scripts/mac-signing-certificate.pem." >&2; exit 1; }
{
  echo "SIGNING_IDENTITY=$IDENTITY"
  echo "SIGNING_KEYCHAIN=$KEYCHAIN"
  echo "EXPECT_CERTIFICATE=scripts/mac-signing-certificate.pem"
} >> "$GITHUB_ENV"
echo "The project's signing certificate is ready."
