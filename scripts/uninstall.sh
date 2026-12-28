#!/bin/zsh
# Removes Spell from this Mac. Order matters: the helper is unregistered BEFORE the app is deleted,
# otherwise macOS keeps a dangling Login Items entry for a helper that no longer exists.
#   ./scripts/uninstall.sh            app, helper registration, preferences, caches
#   KEEP_DATA=1 ./scripts/uninstall.sh   keep preferences and the battery history
#   sudo ./scripts/uninstall.sh --legacy   remove the helper of the old "Lucid" app (before the rename), then stop
# The sudo-installed helper (scripts/install-helper-sudo.sh), if you used it, is removed with:
#   sudo ./scripts/uninstall-helper-sudo.sh
set -uo pipefail
if [[ "${1:-}" == "--legacy" ]]; then
  # The old Lucid helper (bundle id io.github.bentzi259.lucid, before the rename to Spell). Needs root. Fixed paths, no globs.
  if [[ $EUID -ne 0 ]]; then echo "run with sudo: sudo $0 --legacy" >&2; exit 1; fi
  OLD=io.github.bentzi259.lucid.helper
  # The helper Lucid registered itself (Settings › Helper) can only be unregistered by Lucid.app, as you, before it is deleted.
  LAPP=/Applications/Lucid.app/Contents/MacOS/Lucid
  if [[ -x $LAPP && -n "${SUDO_USER:-}" ]]; then
    osascript -e 'tell application id "io.github.bentzi259.lucid" to quit' 2>/dev/null || true
    echo "unregistering the helper Lucid.app registered"
    sudo -u "$SUDO_USER" "$LAPP" --unregister-helper || echo "warning: could not; remove it in System Settings > General > Login Items & Extensions"
  elif [[ ! -x $LAPP ]]; then
    echo "note: if Login Items & Extensions still lists Lucid's helper, switch it off there."
  fi
  echo "stopping $OLD"
  launchctl bootout system/$OLD 2>/dev/null || echo "(was not loaded)"
  echo "removing /Library/LaunchDaemons/$OLD.plist"
  rm -f "/Library/LaunchDaemons/$OLD.plist"
  echo "removing /Library/PrivilegedHelperTools/$OLD"
  rm -f "/Library/PrivilegedHelperTools/$OLD"
  echo "removed the old Lucid helper. Remove the old Lucid.app by hand if it is still in /Applications."
  exit 0
fi
APP=/Applications/Spell.app
ID=io.github.bentzi259.spell
if [[ -x $APP/Contents/MacOS/Spell ]]; then
  # 1. Unregister the helper through the app (SMAppService needs the bundle). Quit the app first.
  osascript -e 'tell application "Spell" to quit' 2>/dev/null || true
  "$APP/Contents/MacOS/Spell" --unregister-helper || echo "warning: could not unregister the helper; remove it in System Settings > General > Login Items & Extensions"
  hstatus=$("$APP/Contents/MacOS/Spell" --helper-status 2>/dev/null)
  echo "helper status after unregister: $hstatus"
fi
# 2. Only now delete the app.
rm -rf "$APP"
if [[ "${KEEP_DATA:-0}" != 1 ]]; then
  defaults delete $ID 2>/dev/null || true
  rm -f "$HOME/Library/Preferences/$ID.plist"
  rm -rf "$HOME/Library/Application Support/Spell" "$HOME/Library/Caches/$ID" "$HOME/Library/Caches/Spell"
fi
echo "Spell removed."
