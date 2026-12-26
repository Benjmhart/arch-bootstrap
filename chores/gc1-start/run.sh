#!/usr/bin/env bash
# gc1-start -- every 2 min on the condor central manager: starts the GCE Spot node gc1 when a job it may run has waited
# 3 min (station-maintenance fleet 95; Ben 2026-12-20 "shut down after 15 idle minutes. start automatically, not by
# hand"). The stop is gc1's own cloud-idle-off (condor/setup.sh). ~/.config/gc1-starter (Ben's one-time script): env
# (GC1_PROJECT, GC1_ZONE; not for this public repo) and a service account that can only start and read gc1.
set -uo pipefail
conf=${GC1_CONF:-$HOME/.config/gc1-starter}; st=${XDG_STATE_HOME:-$HOME/.local/state}/gc1-starter
[[ -s $conf/env ]] || { echo "gc1-start: not set up ($conf/env)"; exit 0; }
. "$conf/env"; mkdir -p "$st"
now=$(date +%s)
up=$(condor_status -constraint 'FleetHost =?= "gc1"' -af Machine) || { echo "gc1-start: no answer from the pool"; exit 0; }
# Cap (Ben: about CA$150 of the credit). ponytail: minutes in the pool x a high Spot estimate, not the bill; the gc1
# budget mails Ben the real cost at 50/90/100%. Raise GC1_CAP_MIN in env when that says there is room.
min=$(cat "$st/minutes" 2>/dev/null || echo 0); cap=${GC1_CAP_MIN:-50000}   # 833 h at CA$0.18
if [[ -n $up ]]; then
  gap=$(( (now - $(cat "$st/seen" 2>/dev/null || echo "$now")) / 60 ))
  if (( gap > 0 )); then (( gap > 5 )) && gap=2; min=$((min + gap)); echo "$min" > "$st/minutes"; echo "$now" > "$st/seen"
  elif [[ ! -e $st/seen ]]; then echo "$now" > "$st/seen"; fi
  echo "gc1-start: gc1 is up ($min min used of $cap)"; exit 0
fi
rm -f "$st/seen"
# What gc1's START takes (condor/setup.sh). A CI job whose repo already has one running waits for the one-per-repo
# limit, not for a machine: starting gc1 for it would only burn credit.
running=" $(condor_q -allusers -constraint 'JobStatus == 2 && IsCI =?= true' -af CiRepo | tr '\n' ' ') "
want=$(condor_q -allusers -constraint 'JobStatus == 1 && EnteredCurrentStatus < time() - 180 && RequestCpus <= 8 && RequestMemory <= 32000 && (FleetRust =?= true || CiCloud =?= true || FleetHostWanted =?= "gc1")' \
  -af ClusterId CiRepo | while read -r id repo; do [[ $running == *" $repo "* ]] || echo "$id"; done | paste -sd' ')
[[ -n $want ]] || { echo "gc1-start: nothing waits for gc1"; exit 0; }
last=$(cat "$st/last-start" 2>/dev/null || echo 0)
(( now - last >= 1800 )) || { echo "gc1-start: job $want waits; gc1 was started $(( (now - last) / 60 )) min ago (30 min between starts)"; exit 0; }
echo "$now" > "$st/last-start"
(( min < cap )) || { echo "gc1 stays off: $min min used, cap $cap (about CA\$150); job $want waits"; exit 75; }
if out=$(CLOUDSDK_CONFIG=$conf/gcloud timeout 60 gcloud compute instances start gc1 --project "$GC1_PROJECT" --zone "$GC1_ZONE" --async --quiet 2>&1)
then echo "gc1-start: started gc1 for job $want"
else echo "gc1 did not start for job $want: $(tail -n1 <<<"$out" | cut -c1-200)"; exit 1; fi
