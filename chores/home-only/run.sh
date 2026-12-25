#!/usr/bin/env bash
# home-only -- every 2 min on a laptop (carbon): home-only.target (dotfiles) runs only at home, which means on the home
# wifi AND on AC power; away, it is stopped, and so is every unit that joined it. Heavy background work joins with
#   [Unit] PartOf=home-only.target   [Install] WantedBy=home-only.target   (then `systemctl --user enable` it)
# (station-maintenance fleet 45; Ben 2026-11-22: "stop the carbon conversion job until it re-joins the garfield wifi").
# Travel mode follows the wifi alone: away.target (below).
# ponytail: home = one wifi SSID; a wired-only home connection reads as away. Add an ethernet check if carbon ever docks.
set -uo pipefail
target=${HOME_ONLY_TARGET:-home-only.target}
ssid=${HOME_SSID:-Garfield}
why=""
# The SSID of each wifi device's active connection, after NetworkManager is up (nm-online, at most 20 s). Not the scan
# list's "active" column: just after a resume it still said no, so carbon woke on Garfield (2026-12-24 19:24:53, two s
# after NetworkManager was CONNECTED_GLOBAL) and travel mode came on for 2 min, notification and all (fleet-control 39).
on_ssid() { local d t c
  while IFS=: read -r d t; do
    [[ $t == wifi ]] && c=$(nmcli -g GENERAL.CONNECTION dev show "$d" 2>/dev/null) && [[ -n $c ]] \
      && [[ $(nmcli -g 802-11-wireless.ssid connection show id "$c" 2>/dev/null) == "$1" ]] && return 0
  done < <(nmcli -t -f DEVICE,TYPE dev 2>/dev/null)
  return 1; }
nm-online -q -t 20 >/dev/null 2>&1 || true
on_ssid "$ssid" || why="not on $ssid"
# Travel mode (station-maintenance fleet 58; Ben 2026-11-27: "it should go on whenever carbon leaves the garfield wifi
# network"): away.target (dotfiles) on the wifi alone, whatever the power.
away=${AWAY_TARGET:-away.target}
if [[ -n $why ]]; then
  systemctl --user is-active --quiet "$away" || { systemctl --user start "$away" && echo "travel mode on: started $away"; }
else
  systemctl --user is-active --quiet "$away" && systemctl --user stop "$away" && echo "home on $ssid: stopped $away (travel mode off)"
fi
ac=0; for s in /sys/class/power_supply/*; do
  [[ $(cat "$s/type" 2>/dev/null) == Mains && $(cat "$s/online" 2>/dev/null) == 1 ]] && ac=1; done
(( ac )) || why+="${why:+, }on battery"
# For condor/desk-busy (root, every 5 s): a file it can read, so it never opens a user-bus session to ask (each one was
# a PAM login with a gkr-pam "couldn't unlock" line, ~700/h on carbon; fleet 39).
flag=/run/user/$(id -u)/home-only; if [[ -n $why ]]; then rm -f "$flag"; else : > "$flag"; fi
if [[ -n $why ]]; then
  systemctl --user is-active --quiet "$target" || { echo "away ($why): $target already stopped"; exit 0; }
  systemctl --user stop "$target" && echo "away ($why): stopped $target and its units"
else
  systemctl --user is-active --quiet "$target" && { echo "home: $target running"; exit 0; }
  systemctl --user start "$target" && echo "home (on $ssid, on AC): started $target"
fi
