#!/bin/zsh
# Builds builds.noindex/build/Spell.app (app + embedded root helper) and signs it ad-hoc with the hardened runtime.
# Test builds live under builds.noindex/: Spotlight skips folders named *.noindex, so only /Applications shows up.
#   SCRATCH=.build-x   SwiftPM build folder (use one per parallel worker)
#   CONFIG=debug       default release
#   SIGN_ID="name"     signing identity; default "-" (ad-hoc). The app and the helper are always signed with `-o runtime`
#                      (hardened runtime): dyld then ignores DYLD_* variables for the root helper (see SECURITY.md).
#   OUT=build-x        output folder under builds.noindex/ (default build)
#   INSTALL=1          also copy the app to /Applications (replaces an installed Spell.app)
# Sparkle.framework (in-app updates, pinned in Package.swift) is embedded in Contents/Frameworks, thinned to arm64 and
# signed ad-hoc inside-out (Autoupdate, Updater.app, the framework, then the app; never --deep). Its XPC services are
# removed (the app is not sandboxed). Only the app gets the disable-library-validation entitlement; the helper does not.
# The helper is always built from source. macOS ties the Login Items approval to the helper file's checksum
# (an ad-hoc build has no Team ID), so a helper that changed needs to be approved again in
# System Settings > General > Login Items & Extensions.
# Identifiers are read from the two plists that ship, never typed here; IdentifierConsistencyTests checks
# that they agree with Sources/SpellShared/Shared.swift.
set -euo pipefail
cd "${0:A:h}/.."
SCRATCH=${SCRATCH:-.build}
CONFIG=${CONFIG:-release}
SIGN_ID=${SIGN_ID:--}
INFO=Resources/Info.plist
APP_ID=$(plutil -extract CFBundleIdentifier raw "$INFO")
APP_EXE=$(plutil -extract CFBundleExecutable raw "$INFO")
HELPER_PLIST=(Resources/*.roothelper.plist)
[[ ${#HELPER_PLIST} -eq 1 ]] || { echo "ERROR: expected exactly one Resources/*.roothelper.plist"; exit 1; }
HELPER_BIN=$(plutil -extract BundleProgram raw "${HELPER_PLIST[1]}")   # Contents/MacOS/SpellHelper
HELPER_ID=$(plutil -extract MachServices xml1 -o - "${HELPER_PLIST[1]}" | sed -n 's/.*<key>\(.*\)<\/key>.*/\1/p' | head -1)
PROBE_ID=$APP_ID.probe
for p in $APP_EXE SpellHelper SpellProbe; do
  swift build -c "$CONFIG" --scratch-path "$SCRATCH" --product "$p"
done
BIN=$(swift build -c "$CONFIG" --scratch-path "$SCRATCH" --show-bin-path)
OUTDIR=builds.noindex/${OUT:-build}
APP=$OUTDIR/$APP_EXE.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Library/LaunchDaemons" "$APP/Contents/Resources"
cp "$BIN/$APP_EXE" "$APP/Contents/MacOS/"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/$APP_EXE"   # where Sparkle.framework lives in the bundle
cp "$BIN/SpellHelper" "$APP/$HELPER_BIN"
# Drop debug-map entries: they hold absolute build paths (the builder's home folder) that must not ship.
strip -S "$APP/Contents/MacOS/$APP_EXE" "$APP/$HELPER_BIN"
codesign -f -o runtime -s "$SIGN_ID" -i "$HELPER_ID" "$APP/$HELPER_BIN"
echo "helper: built $(shasum -a 256 "$APP/$HELPER_BIN" | cut -c1-16) (a changed helper needs approval in Login Items again)"
cp "$INFO" "$APP/Contents/"
cp Resources/AppIcon/AppIcon.icns "$APP/Contents/Resources/"   # made by Resources/AppIcon/make_icon.py
cp "${HELPER_PLIST[1]}" "$APP/Contents/Library/LaunchDaemons/"
# Sparkle.framework: from the SwiftPM binary artifact, arm64 slice only, no XPC services.
SPARKLE_SRC=$(print -rl -- "$SCRATCH"/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-*/Sparkle.framework(N) | head -1)
[[ -d "$SPARKLE_SRC" ]] || { echo "ERROR: Sparkle.framework not found under $SCRATCH/artifacts (swift build fetches it)"; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_SRC" "$APP/Contents/Frameworks/Sparkle.framework"
SPK="$APP/Contents/Frameworks/Sparkle.framework"
SPKV="$SPK/Versions/B"
rm -rf "$SPKV/XPCServices" "$SPK/XPCServices"
for f in "$SPKV/Sparkle" "$SPKV/Autoupdate" "$SPKV/Updater.app/Contents/MacOS/Updater"; do
  if [[ "$(lipo -archs "$f")" != "arm64" ]]; then lipo -thin arm64 "$f" -output "$f.arm64"; mv -f "$f.arm64" "$f"; fi
done
codesign -f -o runtime -s "$SIGN_ID" "$SPKV/Autoupdate"
codesign -f -o runtime -s "$SIGN_ID" "$SPKV/Updater.app"
codesign -f -o runtime -s "$SIGN_ID" "$SPK"
# Apple silicon only: refuse to ship anything but a single arm64 slice (never universal).
[[ "$(lipo -archs "$APP/Contents/MacOS/$APP_EXE")" == "arm64" ]] || { echo "ERROR: app binary is not arm64 only"; exit 1; }
[[ "$(lipo -archs "$SPKV/Sparkle")" == "arm64" ]] || { echo "ERROR: Sparkle is not arm64 only"; exit 1; }
codesign -f -o runtime --entitlements Resources/Spell.entitlements -s "$SIGN_ID" -i "$APP_ID" "$APP"
codesign --verify --deep --strict "$APP"
# The probe is NOT part of the app: it has another identifier on purpose (the helper must refuse it).
cp "$BIN/SpellProbe" "$OUTDIR/SpellProbe"
codesign -f -s "$SIGN_ID" -i "$PROBE_ID" "$OUTDIR/SpellProbe"
echo "built $APP"
if [[ "${INSTALL:-0}" == 1 ]]; then
  # Quit the running app first, as uninstall.sh does: a deleted bundle under a running app breaks it.
  osascript -e 'tell application "Spell" to quit' 2>/dev/null || true
  sleep 1
  echo "note: if the helper changed, macOS asks for approval again in System Settings > General > Login Items & Extensions"
  rm -rf "/Applications/$APP_EXE.app"
  cp -R "$APP" /Applications/
  echo "installed /Applications/$APP_EXE.app"
fi
