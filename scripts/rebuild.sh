#!/bin/bash
# Rebuild quill, re-sign it, and restart the daemon.
#
# ALWAYS use this instead of a bare `swift build`.
#
# Swift ad-hoc signs the binary it produces, and an ad-hoc signature pins
# macOS's permission grant to the exact bytes of the executable:
#
#   designated => cdhash H"74a98b..."
#
# So every rebuild looks like a different program to TCC, the Screen Recording
# grant is discarded, and you get asked for permission again — forever. Signing
# with a stable certificate changes the requirement to:
#
#   designated => identifier "com.digimata.quill" and certificate leaf = H"2a66..."
#
# ...which survives rebuilds, so the grant is given once and sticks.
#
# The certificate is self-signed and untrusted; that's fine. Nothing here needs
# it to be trusted — only to be the SAME one every time.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY="$REPO/.build/release/quill"
IDENTITY="Jarvis Codesign"
KEYCHAIN="$HOME/Library/Keychains/jarvis-signing.keychain-db"

echo "building…"
swift build -c release --package-path "$REPO"

if [ ! -f "$BINARY" ]; then
  echo "error: no binary at $BINARY" >&2
  exit 1
fi

if security find-certificate -c "$IDENTITY" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "signing as \"$IDENTITY\"…"
  codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" "$BINARY"
  codesign -d -r- "$BINARY" 2>&1 | grep -i designated || true
else
  # Better a loud warning than a silent return to the permission loop.
  echo "WARNING: \"$IDENTITY\" not found in $KEYCHAIN." >&2
  echo "         The binary is ad-hoc signed, so macOS will ask for Screen" >&2
  echo "         Recording permission again after this build." >&2
fi

echo "restarting the daemon…"
launchctl kickstart -k "gui/$(id -u)/com.digimata.quill" 2>/dev/null \
  || echo "(daemon not loaded — start it with: quill)"

echo "done."
