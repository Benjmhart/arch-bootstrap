#!/usr/bin/env bash
# hermes-quiet -- every 30 min where the Hermes VM lives (~/.local/share/pve, beast-arch): Hermes cron gone quiet.
# Its cron was dead ~2 days after a VM reboot (2026-12-16..18) and nobody noticed (station-maintenance beast-arch 161,
# Ben 2026-12-18 "yes"). Failed runs already reach Telegram (failure_deliver); this catches what cannot report itself:
# the VM down, or an enabled job past its next_run_at by over an hour (no gateway firing). Exit 75 (chore-run
# notifies) only when that set changes, recovery included; quiet otherwise (quiet-ok).
set -euo pipefail
d=$HOME/.local/share/pve
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/hermes-quiet.last
# Down = start it (2026-12-19: nothing started it after the 12:44 fleet reboot, so the 12-20 07:15 reports would have
# been missed; Ben 2026-12-18 "fix the hermes agent cronjobs"). Hermes (VM 100) has onboot=1 inside PVE.
started=
if ! systemctl --user -q is-active pve-bench; then
  timeout 600 "$HOME/.local/bin/pve" up >/dev/null 2>&1 && systemctl --user -q is-active pve-bench && started=1 && sleep 90
fi
if ! systemctl --user -q is-active pve-bench; then
  bad="vm-down"
elif ! bad=$(timeout 60 ssh -o ConnectTimeout=15 -o BatchMode=yes -F "$d/ssh_config" hermes python3 - </dev/null 2>/dev/null <<'PY'
import json, datetime as dt
j = json.load(open("/home/hermes/.hermes/cron/jobs.json")); jj = j if isinstance(j, list) else j.get("jobs", j)
jj = jj if isinstance(jj, list) else list(jj.values()); now = dt.datetime.now(dt.timezone.utc)
late = sorted(x["name"] for x in jj if x.get("enabled") and x.get("next_run_at")
              and (now - dt.datetime.fromisoformat(x["next_run_at"])).total_seconds() > 3600)
print(" ".join(late))
PY
); then
  bad="vm-unreachable"
fi
was=$(cat "$last" 2>/dev/null || true)
[[ -n $started ]] && echo "Hermes VM was down: started it (pve up)"
echo "$bad" > "$last"
if [[ $bad != "$was" ]]; then
  echo "Hermes cron: ${bad:-all on time}${was:+ (was: $was)}${bad:+; fix: station-maintenance beast-arch 161, pve ssh}"
  exit 75
fi
echo "unchanged: ${bad:-all on time}"
