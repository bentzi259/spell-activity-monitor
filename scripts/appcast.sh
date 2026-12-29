#!/bin/zsh
# Signs builds.noindex/release/Spell-<version>.zip with the EdDSA key (login Keychain, account "spell-sparkle") and
# adds the release to builds.noindex/release/appcast.xml (older items stay). Called by release.sh; safe to run alone.
# Sparkle updates use the .zip, not the .dmg: the zip is what Sparkle unpacks directly (no disk image to mount), it is the
# same file scripts/install.sh and the Homebrew cask already download, and it is smaller. The DMG is for first installs.
# The previous appcast is fetched from the release tagged `appcast` so a build on another Mac keeps the history.
# Never prints the private key (sign_update reads it from the Keychain and prints only the signature).
#   SPARKLE_ACCOUNT=spell-sparkle   Keychain account name
#   SPARKLE_ED_KEY_FILE=<file>       sign with an exported key file instead of the Keychain (another Mac, a CI job)
# The first run on a Mac asks to let sign_update use the Keychain item: choose Always Allow.
set -euo pipefail
cd "${0:A:h}/.."
VER=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
BUILD=$(plutil -extract CFBundleVersion raw Resources/Info.plist)
MINOS=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
ACCOUNT=${SPARKLE_ACCOUNT:-spell-sparkle}
KEYARGS=(--account "$ACCOUNT")
[[ -n "${SPARKLE_ED_KEY_FILE:-}" ]] && KEYARGS=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
REL=${RELEASE_DIR:-builds.noindex/release}
ZIP=$REL/Spell-$VER.zip
[[ -f "$ZIP" ]] || { echo "ERROR: $ZIP missing (run scripts/release.sh)"; exit 1; }
BIN=${SPARKLE_BIN:-${SCRATCH:-.build}/artifacts/sparkle/Sparkle/bin}
[[ -x "$BIN/sign_update" ]] || { echo "ERROR: $BIN/sign_update missing (swift build fetches the Sparkle package)"; exit 1; }
SIG_LINE=$("$BIN/sign_update" "${KEYARGS[@]}" "$ZIP")   # sparkle:edSignature="..." length="..."
SIG=${${SIG_LINE#*sparkle:edSignature=\"}%%\"*}
LEN=${${SIG_LINE#*length=\"}%%\"*}
[[ -n "$SIG" && "$LEN" == <-> ]] || { echo "ERROR: could not read the signature from sign_update"; exit 1; }
# Check it back against the same key before it goes into the feed.
"$BIN/sign_update" "${KEYARGS[@]}" --verify "$ZIP" "$SIG" >/dev/null || { echo "ERROR: the new signature does not verify"; exit 1; }
EXISTING=()
OLD=$REL/appcast.previous.xml
if [[ -f $REL/appcast.xml ]]; then cp "$REL/appcast.xml" "$OLD"; EXISTING=(--existing "$OLD")
elif command -v gh >/dev/null && gh release download appcast -p appcast.xml -O "$OLD" --clobber -R "${REPO:-bentzi259/spell-activity-monitor}" 2>/dev/null; then EXISTING=(--existing "$OLD"); fi
python3 -I scripts/appcast.py --out "$REL/appcast.xml" "${EXISTING[@]}" --version "$VER" --build "$BUILD" --min-os "$MINOS" \
  --signature "$SIG" --length "$LEN" --changelog CHANGELOG.md
rm -f "$OLD"
xmllint --noout "$REL/appcast.xml"
echo "appcast: $REL/appcast.xml ($VER, build $BUILD, $LEN bytes); publish with scripts/publish-appcast.sh"
