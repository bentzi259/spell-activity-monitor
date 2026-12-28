#!/bin/zsh
# Updates the Homebrew tap cask to a released version. Does NOT push.
#   scripts/bump-tap.sh 0.10.0        (TAP_DIR overrides the tap path, default ~/spell-homebrew-tap)
set -euo pipefail
VER="${1:?usage: bump-tap.sh <version>}"
[[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad version: $VER" >&2; exit 1; }
ROOT="${0:A:h:h}"
TAP_DIR="${TAP_DIR:-$HOME/spell-homebrew-tap}"
CASK="$TAP_DIR/Casks/spell.rb"
SHAFILE="$ROOT/builds.noindex/release/Spell-$VER.dmg.sha256"
[[ -f "$SHAFILE" ]] || { echo "missing $SHAFILE" >&2; exit 1; }
[[ -f "$CASK" ]] || { echo "missing $CASK" >&2; exit 1; }
SHA="$(awk '{print $1; exit}' "$SHAFILE")"
[[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || { echo "bad sha256 in $SHAFILE" >&2; exit 1; }
sed -i '' -E "s/^( *version )\"[^\"]*\"/\1\"$VER\"/; s/^( *sha256 )\"[^\"]*\"/\1\"$SHA\"/" "$CASK"
ruby -c "$CASK" >/dev/null
git -C "$TAP_DIR" --no-pager diff -- Casks/spell.rb
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-bentzi259}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-54442183+bentzi259@users.noreply.github.com}" \
GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-bentzi259}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-54442183+bentzi259@users.noreply.github.com}" \
  git -C "$TAP_DIR" commit -q -am "spell $VER"
echo "Committed. Push with: git -C \"$TAP_DIR\" push origin main"
