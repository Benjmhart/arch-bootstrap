#!/usr/bin/env bash
# host-down -- every 5 min on micro: an always-on machine off the tailnet for 10 minutes or more (Ben 2026-12-08,
# station-maintenance fleet 64: carbon was gone 5 h unnoticed; fleet-health looks once a day). Read from micro's own
# `tailscale status --json`. Exit 75 (chore-run notifies) only when the set of down machines changes, a machine coming
# back included; quiet otherwise (quiet-ok). ALWAYS_ON_HOSTS (bootstrap.conf) overrides the list.
set -euo pipefail
# A planned tools/fleet-reboot (its flag, fresh for 4 h): hosts are meant to be down; quiet, and the set stays as before.
[[ -n $(find "${XDG_STATE_HOME:-$HOME/.local/state}/fleet-reboot" -mmin -240 2>/dev/null) ]] && { echo "fleet-reboot running: not checked"; exit 0; }
# DNS too: exactly one host must hold the house's address (two did for 17 h, unseen, 2026-12-29). Looked at twice: a
# failover takes a few seconds. All DNS hosts "down" is this machine's own network: not judged.
here=$(cd "$(dirname "$0")/../.." && pwd); dlast=${XDG_STATE_HOME:-$HOME/.local/state}/chores/dns-holder.last; rc=0
holders() { "$here/tools/dns-hosts" | awk '{n++} $2 == "down" {d++} $2 == "holder" {h = h (h ? " " : "") $1}
  END {if (d == n) print "unknown"; else print (h ? h : "none")}'; }
dns=$(holders); [[ $dns == none || $dns == *" "* ]] && { sleep "${DNS_RECHECK:-20}"; dns=$(holders); }
if [[ $dns != unknown ]]; then
  bad=""; [[ $dns == none || $dns == *" "* ]] && bad=$dns
  [[ $bad == "$(cat "$dlast" 2>/dev/null || true)" ]] || { echo "house DNS address held by: $dns${bad:+ (exactly one host must: tools/dns-hosts)}"; rc=75; }
  echo "$bad" >"$dlast"
fi
hosts=${ALWAYS_ON_HOSTS:-beast-arch media-center surfboard}
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/host-down.last
# A host missing from the list (removed, or never let back in) is down too: surfboard was cut off for 2 h on 2026-12-30
# and this said "none". All of them missing is this machine's own login: not judged.
down=$(tailscale status --json | jq -r --arg h "$hosts" '
  ($h | split(" ")) as $want | [.Peer[] | {n: (.DNSName | split(".")[0]), Online, LastSeen} | select(.n as $n | $want | index($n))] as $have |
  ($have[] | select(.Online | not) |
    select((.LastSeen | sub("\\.[0-9]+"; "") | fromdateiso8601) < (now - 600)) | .n),
  (if $have == [] then empty else ($want - [$have[].n])[] end)' | sort | paste -sd' ')
was=$(cat "$last" 2>/dev/null || true)
echo "$down" > "$last"
if [[ $down != "$was" ]]; then
  back=$(comm -23 <(tr ' ' '\n' <<<"$was" | sort) <(tr ' ' '\n' <<<"$down" | sort) | paste -sd' ')
  echo "off the tailnet 10+ min, or removed from it: ${down:-none}${back:+; back: $back}"
  exit 75
fi
(( rc )) && exit "$rc"
echo "unchanged: off the tailnet: ${down:-none}"
