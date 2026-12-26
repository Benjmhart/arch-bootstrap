#!/usr/bin/env bash
# gpu-watch -- every 5 min where an Nvidia GPU answers at bootstrap (surfboard): a GPU that fell off the bus (Xid 79) or
# stops answering nvidia-smi pages Ben through Uptime Kuma. It writes a hold that makes chore-run report this host
# DOWN to Kuma, with the reason, until the reboot (/run clears it), and saves the evidence to $OPS first.
# Why: surfboard's GPU fell off the bus 2026-12-17 17:24, the box hung at 17:34 and sat dead until Ben found it ~18:50
# (station-maintenance surfboard 13, Ben "go ahead"). ponytail: no nvidia-bug-report.sh (needs root); the kernel
# journal + nvidia-smi -q are kept, run the bug report by hand before the reboot if the box still answers.
set -uo pipefail
hold=${XDG_RUNTIME_DIR:-/run/user/$UID}/chore-hold/gpu-watch
[[ -s $hold ]] && { cat "$hold"; exit 1; }   # caught already this boot
why=$(journalctl -k -b --no-pager -q -g 'Xid .*: 79,|fallen off the bus' 2>/dev/null | tail -1)
if [[ -z $why ]] && ! smi=$(timeout 30 nvidia-smi -L 2>&1); then
  # A driver upgrade does this until the reboot; the GPU is fine (paged Ben twice on 2026-12-24).
  [[ $smi == *"version mismatch"* ]] && { echo "driver upgraded, not loaded until the reboot"; exit 0; }
  why="nvidia-smi does not answer"
fi
[[ -z $why ]] && { echo "GPU answers"; exit 0; }
ops=${OPS:-$HOME/.local/state/ops}; mkdir -p "$ops" "${hold%/*}"
log=$ops/$(uname -n)-gpu-fault-$(date +%Y%m%d-%H%M).log
{ echo "$why"; journalctl -k -b --no-pager -n 400; timeout 60 nvidia-smi -q; } > "$log" 2>&1
echo "GPU fault on $(uname -n): ${why:0:160}. Evidence $log; sudo nvidia-bug-report.sh, then reboot" | tee "$hold"
exit 1
