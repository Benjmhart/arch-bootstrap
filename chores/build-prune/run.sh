#!/usr/bin/env bash
# build-prune -- weekly: delete each Rust project's whole target/ under ~/projects that no build has written to for
# BUILD_PRUNE_DAYS days (default 14) (station-maintenance fleet 47, Ben 2026-11-22: "yes go ahead and set this up").
# 2026-11-22 the target dirs on beast-arch held 271 G (castiron 165, multiclip 55, dungeon-smash 51).
# Only a dir cargo marked as its own (CACHEDIR.TAG) goes. "Written to" = any directory down to target/<triple>/debug/deps
# changed: every build adds or replaces files there. The next build remakes it all.
# Then cargo-sweep trims what is left: artifacts no build has used for BUILD_SWEEP_DAYS days (default 7), by the
# fingerprints' access times (relatime is accurate to a day; a noatime mount would make it delete live artifacts).
# Agents' rebuilds leave every old artifact behind: 2026-12-06 castiron 176 G, of which 120 G would go (station-
# maintenance fleet 66, Ben 2026-12-06: "yes"). A deleted artifact that is still wanted is rebuilt (sccache helps).
# Quiet (quiet-ok): what it freed goes to the journal.
set -euo pipefail
root=${BUILD_PRUNE_ROOT:-$HOME/projects} days=${BUILD_PRUNE_DAYS:-14} sweep_days=${BUILD_SWEEP_DAYS:-7}
[[ -d $root ]] || { echo "no $root: nothing to prune"; exit 0; }
n=0 freed=0
while IFS= read -r -d '' tag; do
  t=${tag%/CACHEDIR.TAG}
  [[ -f ${t%/target}/Cargo.toml ]] || continue
  [[ -z $(find "$t" -maxdepth 4 -type d -newermt "-$days days" -print -quit) ]] || continue
  kb=$(du -sk "$t" | cut -f1)
  rm -rf -- "$t"
  echo "removed $t ($((kb / 1024)) M, unused $days+ days)"
  n=$((n + 1)) freed=$((freed + kb))
done < <(find "$root" -mindepth 2 -maxdepth 4 -path '*/target/CACHEDIR.TAG' -not -path '*/.git/*' -print0)
echo "build-prune: $n target dir(s) removed, $((freed / 1048576)) G freed under $root"
if ! command -v cargo-sweep >/dev/null; then
  echo "cargo-sweep not installed: no trimming"
elif [[ $(findmnt -no OPTIONS -T "$root") == *noatime* ]]; then
  echo "cargo-sweep skipped: $root is mounted noatime"
else
  cargo-sweep sweep --time "$sweep_days" -r "$root" 2>&1 | grep -E 'Cleaned [^n]' || true
fi
# Docker (fleet 66, Ben 2026-12-06 "accept your recommendation"): images no container uses, then the build cache down
# to 20 GB, in that order (the images hold cache back: 2026-12-06 beast-arch freed 36 G + 58 G). Both come back by
# pulling or rebuilding. Volumes are never pruned here: an orphan one may hold a database.
if docker info >/dev/null 2>&1; then
  docker image prune -af 2>&1 | sed -n 's/^Total reclaimed space/docker images freed/p'
  docker builder prune -f --max-used-space 20GB 2>&1 | sed -n 's/^Total:/docker build cache freed:/p'
fi
