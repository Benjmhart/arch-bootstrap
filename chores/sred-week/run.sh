#!/usr/bin/env bash
# sred-week -- Mondays 09:00 on beast-arch (Ben 2026-12-25 "Fix, then weekly", tax-prep's request): prompts the tax-prep
# Claude pane to file Ben's weekly SR&ED check. A prompt, not the script itself: decide sends Ben's answer back to the
# pane that asked. Only an idle pane that Ben isn't looking at and with no unsent draft (agent-prompt would submit it);
# retries every 10 min for 2 h, then the inbox.
set -uo pipefail
repo=$HOME/projects/tax-prep msg="SR&ED weekly check: run sred/confirm-week ask"
pane() {
  herdr agent list 2>/dev/null | jq -r --arg d "$repo" 'first(.result.agents[] | select(.agent == "claude" and .cwd == $d
    and (.agent_status | IN("idle", "done")) and .focused != true and ((.tokens.queues_draft // "") | IN("", "0"))) | .pane_id)'
}
for try in $(seq "${TRIES:-12}"); do
  p=$(pane)
  if [[ -n $p ]] && agent-prompt "$p" "$msg" >/dev/null; then echo "sred-week: prompted the tax-prep pane ($p)"; exit 0; fi
  [[ $try -lt ${TRIES:-12} ]] && sleep "${WAIT:-600}"
done
# from station-maintenance, which owns this chore: a sender with no agent never sees the replies
cd "$HOME/projects/station-maintenance" && bin/inbox send --to tax-prep --subject "SR&ED weekly check ($(date +%F))" <<<"$msg" >/dev/null ||
  { echo "sred-week: no free tax-prep pane, and the inbox send failed"; exit 1; }
echo "sred-week: no free tax-prep pane: left in its inbox"
