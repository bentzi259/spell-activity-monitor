#!/bin/zsh
# Exits 1 when CHANGELOG.md has no section "## [<version>]" with at least one line of text under it. The update pill and the
# "What's new" sheet are made from that section (scripts/appcast.py), so a release without one must not be built.
#   check-changelog.sh <version> [CHANGELOG.md]
set -euo pipefail
VER=${1:?usage: check-changelog.sh <version> [file]}
FILE=${2:-${0:A:h}/../CHANGELOG.md}
[[ -f $FILE ]] || { echo "ERROR: $FILE not found"; exit 1; }
BODY=$(awk -v h="## [$VER]" 'index($0,h)==1{f=1;next} /^## \[/{f=0} f' "$FILE" | tr -d '[:space:]')
[[ -n $BODY ]] || { echo "ERROR: CHANGELOG.md has no section (with text) for version $VER: add \"## [$VER] - <date>\" before releasing"; exit 1; }
