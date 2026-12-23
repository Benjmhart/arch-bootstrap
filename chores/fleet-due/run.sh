#!/usr/bin/env bash
# fleet-due -- on micro, daily: say when the fleet's packages are a week old (station-maintenance
# beast-arch 76, Ben 2026-10-09: "a chore to update all systems every week or so -- and to review
# any local holds"). Reads the last approved snapshot's repo-date; nothing is changed here, since a
# fleet update needs Ben's review and passwords. Exit 75 (needs you) when due, so chore-run
# notifies; quiet otherwise (quiet-ok).
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
snaps=${FLEET_SNAPSHOTS:-$HOME/.local/state/fleet/snapshots}
days=${FLEET_DUE_DAYS:-7}
[[ -s $snaps ]] || { echo "no approved fleet snapshot yet: run fpush"; exit 75; }
read -r t ab _ <<<"$(tail -1 "$snaps")"
date=$(git -C "$repo" show "$ab:repo-date" 2>/dev/null) || { echo "fleet snapshot ${ab:0:7} has no repo-date (not pinned): run fpush"; exit 75; }
age=$(( ( $(date -d "${FLEET_TODAY:-today}" +%s) - $(date -d "$date" +%s) ) / 86400 ))
held=$(git -C "$repo" show "$ab:holds" 2>/dev/null | awk '!/^#/ && NF' | wc -l)
# A fleet reboot is due when a machine runs an older kernel than it has installed (kernel-modules-hook keeps the old one
# working until then) or has been up REBOOT_DAYS (Ben 2026-11-18: "we should schedule fleet reboots typically";
# station-maintenance fleet 30). Offline machines are skipped. The reboot is Ben's: tools/fleet-reboot (password, YubiKey).
rdays=${FLEET_REBOOT_DAYS:-14}; reboot=""
for h in ${FLEET_HOSTS:-beast-arch carbon media-center surfboard}; do
  read -r run inst up < <(ssh -o BatchMode=yes -o ConnectTimeout=6 "$h" \
    'echo "$(uname -r) $(pacman -Q linux 2>/dev/null | cut -d" " -f2 | sed "s/\.arch/-arch/") $(cut -d. -f1 /proc/uptime)"' 2>/dev/null) || continue
  why=""; [[ -n $inst && $run != "$inst" ]] && why="kernel $run, $inst installed"
  (( ${up:-0} / 86400 >= rdays )) && why+="${why:+; }up $(( up / 86400 )) days"
  [[ -n $why ]] && reboot+="${reboot:+, }$h ($why)"
done
# An fpush backlog: commits on origin that have waited FLEET_BACKLOG_HOURS since the last approved snapshot (Ben 2026-12-06,
# "fpush alert: Yes, send it to micro"; fleet 30/53). Fetch only: micro never pulls these repos.
read -r _ _ snapdot snapsec _ <<<"$(tail -1 "$snaps")"
bhours=${FLEET_BACKLOG_HOURS:-6}; now=${FLEET_NOW:-$(date +%s)}; backlog=""
for r in "arch-bootstrap $repo $ab" "dotfiles ${FLEET_DOTDIR:-$HOME/.dot} $snapdot" "secrets ${FLEET_SECRETS:-$HOME/secrets} $snapsec"; do
  read -r name dir snap <<<"$r"
  [[ -d $dir/.git || -f $dir/HEAD ]] || continue
  [[ ${FLEET_BACKLOG_FETCH:-1} == 1 ]] && timeout 60 git -C "$dir" fetch -q origin 2>/dev/null
  tip=$(git -C "$dir" rev-parse -q --verify origin/HEAD || git -C "$dir" rev-parse -q --verify origin/main ||
        git -C "$dir" rev-parse -q --verify origin/master) || continue
  first=$(git -C "$dir" log --reverse --format=%ct "$snap..$tip" 2>/dev/null | sed -n 1p)   # head -1: SIGPIPE, rc 141 under pipefail (12-22)
  [[ -n $first ]] && (( (now - first) / 3600 >= bhours )) || continue
  backlog+="${backlog:+, }$name $(git -C "$dir" rev-list --count "$snap..$tip") commit(s), oldest $(( (now - first) / 3600 )) h"
done
due=0
[[ -n $backlog ]] && { echo "fpush backlog: $backlog waiting since the last approved snapshot -- run fpush"; due=1; }
if (( age >= days )); then
  echo "fleet update due: packages are pinned to $date ($age days); $held held package(s) to review -- run fpush"; due=1
else
  echo "fleet packages at $date ($age days old, due at $days); approved $t; $held held"
fi
[[ -n $reboot ]] && { echo "fleet reboot due: $reboot -- run fleet-reboot after fpush"; due=1; }
(( due )) && exit 75
exit 0
