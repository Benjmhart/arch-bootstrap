#!/usr/bin/env bash
# cpu-temp -- every 15 minutes, one line to $OPS/<host>-cpu-temp.log: time, CPU package temperature, 1-minute load
# (station-maintenance beast-arch 141; Ben 2026-11-08). The same sensor as xmobar's ~/bin/cputemp-xmobar.
set -uo pipefail
log="${OPS:-$HOME/.local/state/ops}/$(uname -n)-cpu-temp.log"; mkdir -p "${log%/*}"
for d in /sys/class/hwmon/hwmon*; do
  case $(cat "$d/name" 2>/dev/null) in coretemp|k10temp|zenpower) ;; *) continue ;; esac
  for l in "$d"/temp*_label; do
    case $(cat "$l") in "Package id 0"|Tctl|Tdie) f=${l%_label}_input; break 2 ;; esac
  done
done
[[ -n ${f:-} ]] || { echo "no CPU sensor"; exit 0; }
# The package sensor jumps 10-20 C for a few ms whenever one core turbo-boosts (an i7-10700 at idle read 49, 64, 49
# within 50 ms, 2026-12-02: real die hotspots, not a broken sensor). One instant reading every 15 min logged those
# spikes as "CPU reached 92 C". So: 20 readings over 10 s; the median is the temperature, the max is kept beside it.
# Then the time the CPU spent throttled for heat (the kernel's cumulative counter, reset at boot): what actually hurts.
for i in {1..20}; do echo $(( $(cat "$f") / 1000 )); sleep 0.5; done | sort -n > "${log%/*}/.cpu-temp.$$"
t=$(sed -n 10p "${log%/*}/.cpu-temp.$$"); mx=$(tail -1 "${log%/*}/.cpu-temp.$$"); rm -f "${log%/*}/.cpu-temp.$$"
th=$(cat /sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_total_time_ms 2>/dev/null || echo -)
# time  median-C  load  max-C  throttled-ms-since-boot (the last two since 2026-12-02)
printf '%s %s %s %s %s\n' "$(date +%FT%H:%M)" "$t" "$(cut -d' ' -f1 /proc/loadavg)" "$mx" "$th" >> "$log"
# Too hot (station-maintenance fleet 73, Ben 2026-12-07: media-center sat at 84-85 C, crit 85, for hours unnoticed):
# exit 75 so chore-run notifies, while the median is within 5 C of the sensor's crit. desk-presence caps the heavy
# slices at the same line (its log: ~/.local/state/desk-presence.log); its $XDG_RUNTIME_DIR/thermal-hot says so.
crit=$(( $(cat "${f%_input}_crit" 2>/dev/null || echo 100000) / 1000 ))
if (( t >= crit - 5 )); then
  capped=$(cat "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/thermal-hot" 2>/dev/null)
  echo "${t} C (max $mx, crit $crit): too hot; $([[ $capped == 1 ]] && echo "heavy work capped by desk-presence" || echo "NOT capped (desk-presence not running?)"). Check the fan and what runs: top"
  exit 75
fi
echo "${t} C (max $mx)"
