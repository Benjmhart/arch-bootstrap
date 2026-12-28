#!/usr/bin/env bash
# canary -- on the KVM host, soon after each push: the VM canary (tests/rehearse-install canary) on origin's heads of
# arch-bootstrap and the dotfiles, so `fleet push` can say whether what it is about to apply already ran in a fleet-like
# guest (station-maintenance fleet 11; Ben 2026-11-10). Result: ~/.local/state/fleet/canary, one line
# "<ab> <dot> <time> pass|FAIL <log>", which fleet-apply's `canary` request hands to fleet push. Log in $OPS.
# Every 15 min it looks; it runs once origin's heads differ from the last tested and the newest commit on either is
# CANARY_SETTLE_MIN (15; Ben 2026-12-19, was 30) old, so a burst of pushes is tested once. Two fpushes a day made the nightly run test what had
# already shipped (Ben 2026-12-08: "re-think how we do canaries"; fleet-control fleet 39). Same heads: a pass is not
# rerun, a FAIL or HUNG is retried after 12 h. A passing canary becomes the next one's baseline (tests/rehearse-install).
# Heads pushed while a run is going are queued, never interrupt it (fleet-control fleet 39, 2026-12-19; Ben left the
# choice to the agents): a finished pass is a bookmark fpush can ship, and the next 15-min look tests the newer heads.
# At nice 19 / idle I/O: beast-arch is Ben's desk machine, and these runs now come in the day.
# Exit 75 (notify) on FAIL or when there is no provisioned guest.
# The guest: ~/.cache/vm-rehearsal/uefi-virtio, made once by `tests/rehearse-install install` then `... provision`.
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
OPS=${OPS:-$HOME/.local/state/ops}
state=${FLEET_STATE:-$HOME/.local/state/fleet}/canary
work=$HOME/.cache/vm-rehearsal
[[ -s $work/uefi-virtio/disk.raw && -f $work/uefi-virtio/provision.log ]] \
  || { echo "canary: no provisioned guest in $work/uefi-virtio (tests/rehearse-install install, then provision)"; exit 75; }
git -C "$repo" fetch -q origin && git --git-dir="$HOME/.dot" fetch -q origin || { echo "canary: fetch failed"; exit 1; }
ab=$(git -C "$repo" rev-parse origin/main) dot=$(git --git-dir="$HOME/.dot" rev-parse origin/master)
if [[ -f $state ]] && read -r lab ldot lt lres _ < "$state" && [[ $lab == "$ab" && $ldot == "$dot" ]] &&
   { [[ $lres == pass ]] || (( $(date +%s) - $(date -d "$lt" +%s) < 12 * 3600 )); }; then
  rm -f "$state-now"; echo "canary: nothing new since $lt ($lres for ${ab:0:7} / ${dot:0:7})"; exit 0
fi
ta=$(git -C "$repo" log -1 --format=%ct "$ab") td=$(git --git-dir="$HOME/.dot" log -1 --format=%ct "$dot")
wait_s=$(( (ta > td ? ta : td) + ${CANARY_SETTLE_MIN:-15} * 60 - $(date +%s) ))
# The settle never holds a run more than CANARY_SETTLE_MAX_MIN (60) after the first commit it has not tested: a steady
# stream of agent pushes kept resetting it (2026-12-18: no run 13:02-14:45). Ben 2026-12-18 (fleet 39 Q4).
first=$( { git -C "$repo" log --format=%ct "${lab:+$lab..}$ab" 2>/dev/null | tail -1
           git --git-dir="$HOME/.dot" log --format=%ct "${ldot:+$ldot..}$dot" 2>/dev/null | tail -1; } | sort -n | head -1)
(( ${first:-0} > 0 && $(date +%s) - first >= ${CANARY_SETTLE_MAX_MIN:-60} * 60 )) && wait_s=0
# `fleet canary now` (Ben 2026-12-19, fleet 39): a flag file skips the settle and the desk hold once.
now=0; [[ -f $state-now ]] && { rm -f "$state-now"; wait_s=0; now=1; }
(( wait_s <= 0 )) || { echo "canary: new heads, waiting $(( wait_s / 60 + 1 )) min more for pushes to settle"; exit 0; }
# People first (Ben 2026-11-22): no guest while Ben is at this machine, at most CANARY_DESK_MAX_MIN (180) after the first
# look that held it (its age is $state-held's). 2026-12-26: a run was among the load when his workspace switches stalled.
if (( ! now )) && [[ $(timeout 20 at-desk 2>/dev/null) == "$(uname -n)" ]]; then
  [[ -f $state-held ]] || { mkdir -p "$(dirname "$state")"; touch "$state-held"; }
  held=$(( ($(date +%s) - $(stat -c %Y "$state-held")) / 60 ))
  (( held >= ${CANARY_DESK_MAX_MIN:-180} )) || { echo "canary: new heads, but Ben is at this machine (held $held min)"; exit 0; }
fi
rm -f "$state-held"
mkdir -p "$OPS" "$(dirname "$state")"
# The last pass's failed Nomad jobs (below), read before this run's log can overwrite it (same minute, same name).
prevfail=$(sed -n 's#^ADVISORY FAIL \([A-Za-z0-9_.-]*\):.*#infra/nomad/jobs/\1.nomad.hcl#p' "$(cut -d' ' -f5 "$state-pass" 2>/dev/null)" 2>/dev/null)
log=$OPS/$(uname -n)-canary-$(date +%F-%H%M).log
# The harness from the commit under test, not this live checkout (Ben 2026-12-16, fleet-control fleet 39): a fix to the
# canary's own guest trim reached this checkout only with an fpush, which the failing canary blocked (12-15, 12-16).
# This checkout keeps run.sh and the git objects (AB_REPO); tests/ and tools/ come from $ab.
src=$(mktemp -d); trap 'rm -rf "$src"' EXIT
git -C "$repo" archive "$ab" | tar -x -C "$src" || { echo "canary: git archive ${ab:0:7} failed"; exit 1; }
# The commit's own tests first, those fpush's pre-flight runs (tools/fleet ab_tests): a pass here is the bookmark fpush
# ships, and 1c90a73 passed the guest but failed tests/stage-steps, so every fpush of it was a NO-GO (2026-12-25).
rc=0; : > "$log"
for t in stage-steps aur-built stage-prints grub-menu; do
  [[ -f $src/tests/$t ]] || continue
  out=$(nice -n 19 bash "$src/tests/$t" 2>&1) || { printf '%s\n' "$out" "FAIL tests/$t (arch-bootstrap ${ab:0:7}'s own test; no guest run)" >> "$log"; rc=1; }
done
# flock: one guest at a time (a rehearsal by hand holds the disk's write lock too)
if (( rc == 0 )); then
AB=$ab DOT=$dot AB_REPO=$repo VM_MEM=6144 VM_CPUS=6 flock -n -E 200 "$work/canary.lock" nice -n 19 ionice -c 3 "$src/tests/rehearse-install" canary > "$log" 2>&1
rc=$?
fi
(( rc == 200 )) && { rm -f "$log"; echo "canary: the guest is busy (a rehearsal by hand): next look"; exit 0; }
# Then the same apply in each host's role, on a throwaway layer over the disk that just passed: micro's always, the
# others' when stages beyond fpush's defaults changed (Ben 2026-12-19, fleet-control fleet 39 Q1). A role that fails
# makes the canary FAIL. ponytail: "changed" is the guest's `bootstrap.sh --changed`, not each host's own done stages.
if (( rc == 0 )); then
  roles=micro
  [[ $(sed -n 's/^changed stages: //p' "$log" | tail -1) != "(none)" ]] && roles+=" ${CANARY_ROLES:-beast-arch carbon media-center surfboard}"
  for r in $roles; do
    echo "== role $r" >> "$log"
    ROLE=$r AB=$ab DOT=$dot AB_REPO=$repo VM_MEM=6144 VM_CPUS=6 flock -n -E 200 "$work/canary.lock" nice -n 19 ionice -c 3 "$src/tests/rehearse-install" role >> "$log" 2>&1
    case $? in 0) ;; 200) echo "note role $r not run: the guest is busy" >> "$log" ;; *) echo "FAIL role $r" >> "$log"; rc=1 ;; esac
  done
fi
# fleet-run as the dotfiles head has it, through HTCondor (fleet 74 part 4); 75 = no slot free: noted, not a failure
fr=$(mktemp); git --git-dir="$HOME/.dot" show "$dot:.local/bin/fleet-run" > "$fr"; chmod +x "$fr"
echo "== tests/fleet-run-output" >> "$log"; "$src/tests/fleet-run-output" "$fr" >> "$log" 2>&1 || { echo "FAIL tests/fleet-run-output" >> "$log"; rc=1; }
echo "== tests/fleet-run-target" >> "$log"; "$src/tests/fleet-run-target" "$fr" >> "$log" 2>&1 || { echo "FAIL tests/fleet-run-target" >> "$log"; rc=1; }
echo "== tests/fleet-run" >> "$log"; "$src/tests/fleet-run" "$fr" >> "$log" 2>&1; frc=$?; rm -f "$fr"
(( frc && frc != 75 )) && { echo "FAIL tests/fleet-run (rc $frc)" >> "$log"; rc=1; }
# Nomad jobs changed since the last pass, each started in a throwaway dev agent (tools/nomad-smoke; Ben 2026-12-18,
# fleet 39 Q2) inside the guest that just passed, as root on a throwaway layer (rehearse-install smoke; Ben 2026-12-19,
# fleet 39 Q1 "lets have the canary run a nomad agent": the desk user here has no docker since fleet 85). Only after a
# pass: smoke_failed reads pass logs only. Advisory: an "ADVISORY FAIL" line in the log, not a canary FAIL; fpush skips
# that job (tools/fleet smoke_failed).
pab=$(cut -d' ' -f1 "$state-pass" 2>/dev/null)
# ... and every job that failed in the last pass's smoke and still exists: fpush does not deploy a job that failed here
# (Ben 2026-12-19, fleet 39), so it is smoked again until it passes, changed or not.
mapfile -t jobs < <({ git -C "$repo" diff --name-only --diff-filter=d "${pab:-$ab~1}" "$ab" -- 'infra/nomad/jobs/*.nomad.hcl' 2>/dev/null
  for f in $prevfail; do git -C "$repo" cat-file -e "$ab:$f" 2>/dev/null && echo "$f"; done; } | sort -u)
if (( rc == 0 && ${#jobs[@]} )) && [[ -x $src/tools/nomad-smoke ]]; then
  echo "== tools/nomad-smoke in the guest: ${jobs[*]##*/}" >> "$log"
  SMOKE_JOBS="${jobs[*]}" AB=$ab DOT=$dot AB_REPO=$repo VM_MEM=6144 VM_CPUS=6 flock -n -E 200 "$work/canary.lock" nice -n 19 ionice -c 3 \
    "$src/tests/rehearse-install" smoke 2>&1 | sed -e 's/^FAIL/ADVISORY FAIL/' -e 's/^TIMEOUT\|^HUNG/ADVISORY &/' >> "$log"
  (( PIPESTATUS[0] == 200 )) && echo "note nomad-smoke not run: the guest is busy" >> "$log"
fi
res=pass; (( rc )) && res=FAIL
printf '%s %s %s %s %s\n' "$ab" "$dot" "$(date -Iseconds)" "$res" "$log" > "$state"
[[ $res == pass ]] && cp "$state" "$state-pass"   # the bookmark fpush can ship while newer heads wait (tools/fleet canary_line)
grep -E '^(FAIL|TIMEOUT|HUNG|ADVISORY FAIL)' "$log" | head -3
echo "canary: $res for arch-bootstrap ${ab:0:7}, dotfiles ${dot:0:7} -- $log"
(( rc )) && exit 75
exit 0
