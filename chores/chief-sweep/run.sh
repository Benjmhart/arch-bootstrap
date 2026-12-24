#!/usr/bin/env bash
# chief-sweep -- twice a day on micro: the chief of staff's sweep (station-maintenance fleet 53; Ben 2026-11-27:
# "you are the chief of staff on micro ... go ahead with 53").
# 1. Gathers the facts, read-only, into $OPS/micro-chief-sweep-<date>-<HHMM>.facts: every machine's agents (herdr),
#    the inbox mail waiting for the chief of staff (chief-of-staff@beast-arch / @media-center), scripts waiting for Ben,
#    and the newest fleet-health report.
# 2. Prompts the fleet-control agent on micro (a live Claude session: it has the Artifact tool, which a headless
#    `claude -p` does not) to read them, settle what decisions.md already answers, route the rest, and republish
#    Ben's brief. It prompts only an idle pane Ben is not looking at, so it never types into his conversation; it
#    retries every 10 min for 2 h, then gives up with a 🔖 and exit 75.
# Read-only everywhere except that one prompt. Offline machines are skipped and named.
set -uo pipefail
OPS=${OPS:-$HOME/.local/state/ops}
export PATH=$HOME/.local/bin:$PATH
hosts=${CHIEF_SWEEP_HOSTS:-beast-arch carbon media-center surfboard}
self=$(uname -n)
facts=$OPS/$self-chief-sweep-$(date +%F-%H%M).facts
sm='~/projects/station-maintenance'

agents() {  # herdr agents on one machine: pane, repo, status (muse = queue headings, skipped)
  jq -r '.result.agents[] | select(.agent != "muse") | "\(.pane_id) \(.cwd | split("/") | last) \(.agent) \(.agent_status)\(if .focused then " (focused)" else "" end)"' 2>/dev/null
}
{
  echo "chief-sweep facts $(date '+%F %H:%M') from $self"
  echo; echo "== agents"
  echo "-- $self"; herdr agent list 2>/dev/null | agents
  for h in $hosts; do
    echo "-- $h"
    ssh -o ConnectTimeout=8 -o BatchMode=yes "$h" '.local/bin/herdr agent list 2>/dev/null || herdr agent list' 2>/dev/null | agents || echo "(offline or no herdr)"
  done
  echo; echo "== mail for the chief of staff (ack each once handled)"
  for h in beast-arch media-center; do
    echo "-- $h"
    ssh -o ConnectTimeout=8 -o BatchMode=yes "$h" "cd $sm && bin/inbox list chief-of-staff --full" 2>/dev/null || echo "(offline)"
  done
  echo; echo "== scripts waiting for Ben (NEEDS-BEN, no log yet)"
  for h in $self $hosts; do
    p='o=${OPS:-$HOME/.local/state/ops}; for s in "$o"/*.sh; do [ -f "$s" ] || continue; w=$(sed -n "s/^# NEEDS-BEN: *//p" "$s" | head -1); [ -n "$w" ] && [ ! -e "${s%.sh}.log" ] && echo "$(basename "$s")|$w"; done; true'
    if [[ $h == "$self" ]]; then r=$(bash -c "$p"); else r=$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$h" "bash -c $(printf %q "$p")" 2>/dev/null) || r="(offline)"; fi
    [[ -n $r ]] && sed "s/^/$h: /" <<<"$r"
  done
  echo; echo "== errands open for Ben (every machine; improvement 3, Ben 2026-12-12)"
  errands list 2>/dev/null || echo "(errands failed)"
  # Arch news (Ben 2026-12-24: "take informant off sudo, and have you read it regularly"): the agent reads each item,
  # tells Ben only what needs him, and marks it read (`informant --no-cache read`: the cache is group informant; the read list is wheel-writable, bootstrap.sh).
  echo; echo "== unread Arch news on $self (read each: informant --no-cache read; its pacman hook and fpush wait on them)"
  command -v informant >/dev/null && { informant --no-cache list --unread 2>/dev/null || echo "(informant failed)"; } || echo "(no informant)"
  echo; echo "== newest fleet-health report"
  f=$(ls -t "$OPS/$self"-fleet-health-*.log 2>/dev/null | head -1)
  [[ -n $f ]] && { echo "($f)"; grep -E '^(PROBLEM|NEWS|NOTE)' "$f"; } || echo "(none)"
  # One line per paid cloud account and its guard (fleet 39 item 4, Ben 2026-12-14: credit left and days to expiry in
  # the brief; MLabs accounts add their guard's chore here). "GUARD OFF" means nothing stops charges: say so first.
  echo; echo "== cloud credit (the guards' newest hourly check)"
  for g in ${CLOUD_GUARDS:-azure-guard}; do
    echo "$g: $(journalctl --user -u "chore@$g.service" -n 20 -o cat --no-pager 2>/dev/null |
      grep -E '^(ok:|cost |DELETED|DELETE |GUARD OFF|nothing to guard)' | tail -1 || true)"
  done
  echo; echo "== newest key audit (chores/key-audit, weekly: new or gone keys, sudo rules, listeners, grants, nodes)"
  f=$(ls -t "$OPS/$self"-key-audit-*.log 2>/dev/null | head -1)
  [[ -n $f ]] && { echo "($f)"; grep -E '^(NEW|GONE|NOTE)' "$f" || echo "nothing new or gone"; } || echo "(none yet)"
  echo; echo "== fleet pushes, DORA (tools/dora; fleet 63)"
  "$(dirname "$(readlink -f "$0")")/../../tools/dora" --days 30 --line 2>/dev/null || echo "(dora failed)"
  echo; echo "== what changed for you, the newest fpush's note (tools/fleet; fleet 72)"
  awk '/^== /{b=""} {b=b $0 "\n"} END{printf "%s", b}' "$HOME/.local/state/fleet/what-changed.log" 2>/dev/null || echo "(none yet)"
  echo; echo "== dev-progress dashboard data (devprog.py on beast-arch)"
  dp=$OPS/$self-chief-sweep-devprog
  mkdir -p "$dp" && scp -q -o ConnectTimeout=8 -o BatchMode=yes "$(dirname "$(readlink -f "$0")")/devprog.py" beast-arch:/tmp/devprog.py \
    && ssh -o ConnectTimeout=8 -o BatchMode=yes beast-arch 'python3 /tmp/devprog.py /tmp' \
    && scp -q -o BatchMode=yes beast-arch:/tmp/devprog-repos.json beast-arch:/tmp/devprog-activity.json "$dp/" \
    && echo "$dp/devprog-repos.json $dp/devprog-activity.json" || echo "(beast-arch offline: dashboard not refreshed)"
} >"$facts" 2>&1
[[ ${CHIEF_SWEEP_NO_PROMPT:-0} == 1 ]] && { echo "facts only (CHIEF_SWEEP_NO_PROMPT): $facts"; exit 0; }

# Try these: three rows a brief, rotating by the day, not the whole list (Ben 2026-12-10: 30+ rows was too many).
n=$(grep -c '^| 20' ~/projects/fleet-control/machines/fleet/try-these.md 2>/dev/null) || n=0
(( n > 3 )) || n=3
d=$((10#$(date +%j))); picks="$((d*3 % n + 1)), $(((d*3+1) % n + 1)) and $(((d*3+2) % n + 1))"
msg="Chief-of-staff sweep: the facts are in $facts. Read them with decisions.md, the fleet index and machines/fleet/try-these.md (only its table rows $picks go in the brief under \"Try these\", each with its one command, then one line \"$((n - 3)) more in try-these.md\"); each \"try:\" line of the newest fpush note not yet in try-these.md becomes a row there; check each errand (Ben 2026-12-12: \"the smallest version of the task, so that the agent can pick up and automate the steps it can\"; \"say WHY the task exists\"): one with no reason, or with steps an agent could do (open or fill a page, write or run a script, check a result), goes back to the agent that filed it (SendMessage, else agent-prompt over ssh) asking it to do those steps and shrink the errand to the human-only piece; the brief lists errands grouped by machine, each with its why; settle and route what decisions.md already answers (inbox, ack each chief-of-staff message you handled); republish Ben's brief (the brief.html Artifact, edition +1; the DORA line and each cloud-credit line go under Machines (GUARD OFF or DELETED first, as a problem), and a "waiting" over a day is a reason to fpush); if the facts list devprog JSON files, upload them to the dev-progress dashboard (https://claude.ai/artifact/Tx1dPdoPrGB2kZ333zrvi8) and point its repos and activity datasets at the new uploads (update, with updated.at) with only real decisions under Needs you; flag yourself 🔖 only if there is a new decision for Ben. Read-only otherwise: no pushes, no root, nothing new decided. Log one line in fleet 53."
# The morning sweep also reads station-maintenance's for-micro.md into fleet-control (Ben 2026-12-24: "read in the
# notes from other station maintenance on a daily basis"): the one write the sweep makes.
(( 10#$(date +%H) < 12 )) && msg+=" Then (the morning sweep only) read in station-maintenance's for-micro.md (git show origin/main:for-micro.md): Ben's own words to decisions.md, findings to their fleet tasks, commit, push, bin/mirror, then SendMessage station-maintenance on beast-arch which entries to remove."
pane() {  # the fleet-control agent here (micro's own repo since 2026-12-06, fleet 69), if idle and not in front of Ben
  herdr agent list 2>/dev/null | jq -r '[.result.agents[] | select(.agent == "claude" and (.cwd | endswith("/fleet-control")))] | sort_by(.pane_id) | .[0] | select(. != null) | "\(.pane_id) \(.agent_status) \(.focused)"'
}
for try in $(seq 12); do
  read -r p st foc <<<"$(pane)"
  [[ -z ${p:-} ]] && { echo "no fleet-control agent on $self: facts left in $facts"; exit 75; }
  if [[ $st == idle && $foc != true ]]; then
    agent-prompt "$p" "$msg" && { echo "prompted the fleet-control agent ($p) with $facts"; exit 0; }
  fi
  sleep 600
done
herdr-queues revisit "$p" on >/dev/null 2>&1
echo "the fleet-control agent ($p) stayed busy or in front of Ben for 2 h: sweep not run; facts in $facts"
exit 75
