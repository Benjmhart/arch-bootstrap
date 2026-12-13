#!/usr/bin/env bash
# host-down -- every 5 min on micro: an always-on machine off the tailnet for 10 minutes or more (Ben 2026-12-08,
# station-maintenance fleet 64: carbon was gone 5 h unnoticed; fleet-health looks once a day). Read from micro's own
# `tailscale status --json`. Exit 75 (chore-run notifies) only when the set of down machines changes, a machine coming
# back included; quiet otherwise (quiet-ok). ALWAYS_ON_HOSTS (bootstrap.conf) overrides the list.
set -euo pipefail
# A planned tools/fleet-reboot (its flag, fresh for 4 h): hosts are meant to be down; quiet, and the set stays as before.
[[ -n $(find "${XDG_STATE_HOME:-$HOME/.local/state}/fleet-reboot" -mmin -240 2>/dev/null) ]] && { echo "fleet-reboot running: not checked"; exit 0; }
hosts=${ALWAYS_ON_HOSTS:-beast-arch media-center surfboard}
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/host-down.last
down=$(tailscale status --json | jq -r --arg h "$hosts" '
  ($h | split(" ")) as $want | .Peer[] | (.DNSName | split(".")[0]) as $n | select($want | index($n)) |
  select(.Online | not) |
  select((.LastSeen | sub("\\.[0-9]+"; "") | fromdateiso8601) < (now - 600)) | $n' | sort | paste -sd' ')
was=$(cat "$last" 2>/dev/null || true)
echo "$down" > "$last"
if [[ $down != "$was" ]]; then
  back=$(comm -23 <(tr ' ' '\n' <<<"$was" | sort) <(tr ' ' '\n' <<<"$down" | sort) | paste -sd' ')
  echo "off the tailnet 10+ min: ${down:-none}${back:+; back: $back}"
  exit 75
fi
echo "unchanged: off the tailnet: ${down:-none}"
