#!/bin/zsh
# Installs Spell from a release zip (local path or https URL). No sudo.
#   ./install.sh <zip-or-url> [--sha256 <hex>] [--trust]
# Installs to /Applications if writable, else ~/Applications.
# The app is ad-hoc signed, not notarized, so macOS Gatekeeper blocks the first launch. Default: you right-click Open
# (or System Settings > Privacy & Security > Open Anyway). With --trust this script removes the quarantine
# attribute instead; that skips Gatekeeper's check for this app, so use it only for a zip you got from the developer.
set -euo pipefail
SRC=""; SUM=""; TRUST=0
while (( $# )); do
  case $1 in
    --sha256) SUM=${2:?--sha256 needs a value}; shift 2 ;;
    --trust) TRUST=1; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) SRC=$1; shift ;;
  esac
done
[[ -n $SRC ]] || { echo "usage: $0 <zip-or-url> [--sha256 <hex>] [--trust]" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
if [[ $SRC == http*://* ]]; then curl -fL --proto '=https' -o "$TMP/Spell.zip" "$SRC"; ZIP=$TMP/Spell.zip; else ZIP=$SRC; fi
[[ -f $ZIP ]] || { echo "not found: $ZIP" >&2; exit 1; }
if [[ -n $SUM ]]; then
  GOT=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
  [[ $GOT == "${SUM:l}" ]] || { echo "SHA-256 mismatch: expected $SUM, got $GOT" >&2; exit 1; }
  echo "SHA-256 ok"
fi
if [[ -w /Applications ]]; then DEST=/Applications; else DEST=$HOME/Applications; mkdir -p "$DEST"; fi
ditto -x -k "$ZIP" "$TMP/x"
[[ -d $TMP/x/Spell.app ]] || { echo "zip has no Spell.app" >&2; exit 1; }
osascript -e 'tell application "Spell" to quit' 2>/dev/null || true
sleep 1
rm -rf "$DEST/Spell.app"
ditto "$TMP/x/Spell.app" "$DEST/Spell.app"
if (( TRUST )); then
  echo "--trust: removing the quarantine attribute, so Gatekeeper will not check this app."
  xattr -dr com.apple.quarantine "$DEST/Spell.app" 2>/dev/null || true
else
  echo "Installed. First launch: right-click Spell in $DEST > Open > Open (or System Settings > Privacy & Security > Open Anyway)."
fi
echo "installed $DEST/Spell.app"
