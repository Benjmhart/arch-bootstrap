#!/usr/bin/env bash
# stuck-check -- every 10 min: things that run but no longer work, which a pgrep cannot see (Ben 2026-12-31, fleet 39;
# all three hit him on micro 2026-12-30). Exit 75 (chore-run notifies) only when something new is found.
set -uo pipefail
st=${XDG_STATE_HOME:-$HOME/.local/state}; last=$st/chores/stuck-check.last; mkdir -p "$st/chores"
said=(); now=()
# picom: 0 wakeups in 10 s is a hang; working ones had 25 or more, screen off included (3 hosts). Restarted here.
wakes() { awk '/^voluntary/ {print $2}' "${PROC:-/proc}/$1/status" 2>/dev/null; }
if p=$(pgrep -o -u "$UID" -x picom); then
  a=$(wakes "$p"); sleep "${STUCK_WAIT:-10}"; b=$(wakes "$p")
  if [[ -n $a && $a == "$b" ]]; then
    "$HOME/bin/compositor-start" && said+=("picom was hung: restarted") || said+=("picom is hung and did not restart")
  fi
fi
# A YubiKey touch asked for by ssh or sudo, waiting 5+ min: it blocks every other use of the key, the unlock included.
for pid in $(pgrep -u "$UID" -x ssh-sk-helper); do
  age=$(ps -o etimes= -p "$pid" | tr -d ' '); (( ${age:-0} >= ${STUCK_TOUCH:-300} )) || continue
  now+=("touch:$pid"); grep -qsx "touch:$pid" "$last" || said+=("a YubiKey touch has waited $((age / 60)) min: unplug and replug the key to cancel it")
done
# xmonad could not start a program (dotfiles 700b18a should have ended these).
n=$(cat "$st/startx/$(date +%F).log" 2>/dev/null | grep -c 'failed to create OS thread'); key="threads:$(date +%F):$n"
if (( n )); then now+=("$key"); grep -qs "^$key\$" "$last" || said+=("xmonad failed to start a program ($n today, ~/.local/state/startx)"); fi
printf '%s\n' "${now[@]}" >"$last"
(( ${#said[@]} )) || { echo "nothing stuck"; exit 0; }
printf -v out '%s; ' "${said[@]}"; echo "${out%; }"; exit 75
