#!/usr/bin/env bash
# fleet-disk -- hourly on micro: a filesystem on another machine at LOW_DISK_PCT% (low-disk's own verdict, read from
# that machine's chores/low-disk.json). low-disk warns only on its own screen, and fleet-health looks once a day: on
# 2026-12-08 surfboard's /home sat at 97-99 % for hours, unseen, while surf-test fell back to building on beast-arch
# (fleet-control fleet 39, Ben: "yes fix it"). Exit 75 (chore-run notifies) only when the set of full filesystems
# changes, one freed included; quiet otherwise (quiet-ok). An unreachable machine is host-down's to report.
set -euo pipefail
hosts=${FLEET_DISK_HOSTS:-beast-arch carbon media-center surfboard}
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/fleet-disk.last
full=() why=()
for h in $hosts; do
  s=$(SSH_AUTH_SOCK= ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" \
        'jq -r "select(.status == \"needs-you\") | .summary" ~/.local/state/chores/low-disk.json' 2>/dev/null) || continue
  [[ -n $s ]] || continue
  why+=("$h: ${s#*: }")
  for m in $(grep -oE '/[^ ]* [0-9]+%' <<<"${s#*: }" | cut -d' ' -f1); do full+=("$h:$m"); done
done
now=$(printf '%s\n' "${full[@]}" | sort | paste -sd' ')
was=$(cat "$last" 2>/dev/null || true)
echo "$now" > "$last"
if [[ $now != "$was" ]]; then
  freed=$(comm -23 <(tr ' ' '\n' <<<"$was" | sort) <(tr ' ' '\n' <<<"$now" | sort) | paste -sd' ')
  echo "filling up: ${why[*]:-none}${freed:+; freed: $freed}"
  exit 75
fi
echo "unchanged: ${why[*]:-none at the limit}"
