#!/bin/zsh
# Compare our numbers with `top -l 2 -s 1 -stats pid,mem,power`, and check cpu ticks against ps.
set -euo pipefail
cd "${0:A:h}/.."
SCRATCH=${SCRATCH:-.build-t}
swift build -c release --scratch-path "$SCRATCH" --product SpellBench >/dev/null
"$SCRATCH/release/SpellBench" cpucheck
"$SCRATCH/release/SpellBench" compare
