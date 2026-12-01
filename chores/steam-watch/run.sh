#!/usr/bin/env bash
# steam-watch -- every 10 min where Steam is installed: a steamwebhelper that has used over 80 % of a core for the last
# 30+ min while no game runs is stopped; Steam starts a new one (the Big Picture session and the games X stay up).
# Why: on surfboard one sat at ~92 % CPU for 1 d 23 h with no game (2026-11-30; station-maintenance fleet 39, Ben "do it").
# State: per pid, the CPU ticks and time first seen, in $XDG_STATE_HOME/steam-watch. Exit 75 (notify) when one is stopped.
set -uo pipefail
st=${XDG_STATE_HOME:-$HOME/.local/state}/steam-watch; mkdir -p "$st"
hz=$(getconf CLK_TCK); now=$(date +%s); rc=0
pgrep -f '[S]teamLaunch AppId=' >/dev/null && { rm -f "$st"/*; echo "a game is running: not watching"; exit 0; }
for p in $(pgrep -x steamwebhelper); do
  t=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null) || continue
  f=$st/$p
  if [[ ! -s $f ]]; then echo "$t $now" > "$f"; continue; fi
  read -r t0 n0 < "$f"; dt=$(( now - n0 ))
  (( dt >= 1800 )) || continue
  pct=$(( (t - t0) * 100 / hz / dt ))
  if (( pct > 80 )); then
    kill "$p" && echo "steamwebhelper $p: ${pct}% of a core for $((dt / 60)) min with no game: stopped (Steam starts a new one)"; rc=75; rm -f "$f"
  else echo "$t $now" > "$f"; fi   # a fresh window: only a sustained burn counts
done
for f in "$st"/*; do [[ -e $f && ! -d /proc/${f##*/} ]] && rm -f "$f"; done   # pids that ended
exit $rc
