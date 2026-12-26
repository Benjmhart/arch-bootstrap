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
# Cache roots (station-maintenance fleet 74 part 1, Ben 2026-12-09): fleet-run and surf-test prune their own caches,
# but only when they run, so a host they stop using keeps everything, and no root had a total cap (fleet-run held
# 103 G on beast-arch 2026-12-09). Here: drop each entry untouched for IDLE days, then the oldest until the root is
# under CAP G. "Touched" = any dir down to depth 3 changed (both tools touch theirs at each start).
# /home/ci's caches are the CI user's (ci-runner-job drops its condor-* dirs); vm-rehearsal holds VM images, not cache.
# root idle-days cap-G
caches=${BUILD_CACHE_ROOTS:-"$HOME/.cache/fleet-run 2 60
$HOME/.cache/surf-test 3 80"}
while read -r c idle cap; do
  [[ -d $c ]] || continue
  cd "$c" || continue
  for d in */; do
    d=${d%/}; [[ -d $d ]] || continue
    [[ -z $(find "$d" -maxdepth 3 -type d -newermt "-$idle days" -print -quit) ]] || continue
    rm -rf -- "$d"; echo "removed $c/$d (unused $idle+ days)"
  done
  # ponytail: oldest-first by top-level mtime; fine for a handful of entries
  for d in $(ls -1tr); do
    (( $(du -s -BG . | cut -f1 | tr -dc 0-9) > cap )) || break
    [[ -d $d && -z $(find "$d" -maxdepth 3 -type d -newermt '-1 day' -print -quit) ]] || continue  # never one in use
    rm -rf -- "$d"; echo "removed $c/$d (root over $cap G)"
  done
done <<<"$caches"
cd /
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
# As root through fleet-docker (fleet 85: the desk user is not in the docker group).
# FLEET_DOCKER: tests point it elsewhere (until 2026-12-19 tests/build-prune ran the host's real prune).
fd=${FLEET_DOCKER:-/usr/local/bin/fleet-docker}
if [[ -x $fd ]] && ! systemctl is-active -q docker.service docker.socket; then
  echo "docker is not running here: no docker prune"   # micro: installed, disabled (failed 2026-12-26, error unseen)
elif [[ -x $fd ]]; then
  sudo -n "$fd" prune 2>&1 | sed -n 's/^Total reclaimed space/docker images freed/p; s/^Total:/docker build cache freed:/p; /[Ee]rror\|[Cc]annot\|failed/p'
fi
