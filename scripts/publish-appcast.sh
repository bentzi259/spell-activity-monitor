#!/bin/zsh
# Uploads builds.noindex/release/appcast.xml to the release tagged `appcast` (the app's SUFeedURL points there).
# Creates that release if it is missing. Run it after the version's release assets are uploaded: an appcast item whose
# zip is not online yet would send updaters to a 404.
set -euo pipefail
cd "${0:A:h}/.."
REPO=${REPO:-bentzi259/spell-activity-monitor}
FILE=builds.noindex/release/appcast.xml
[[ -f "$FILE" ]] || { echo "ERROR: $FILE missing (run scripts/release.sh or scripts/appcast.sh)"; exit 1; }
xmllint --noout "$FILE"
if ! gh release view appcast -R "$REPO" >/dev/null 2>&1; then
  gh release create appcast -R "$REPO" --prerelease --title "Appcast" \
    --notes "Update feed for the Spell app (appcast.xml). Not a release: the app reads this file; there is nothing to download here." "$FILE"
else
  gh release upload appcast "$FILE" -R "$REPO" --clobber
fi
echo "published: https://github.com/$REPO/releases/download/appcast/appcast.xml"
