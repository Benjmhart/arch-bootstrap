#!/usr/bin/env bash
# verify-due -- a fix is checked by its symptom, not its config, the day after it ships (Ben 2026-12-11: a script's
# checks all passed while the noise it fixed went on). The list is station-maintenance's verify.txt (private):
#   YYYY-MM-DD HOST REF COMMAND...
# From that date on, COMMAND runs on HOST (ssh, or here) and must exit 0 = the symptom is gone. Each run lists every
# due line PASS or FAIL; a FAIL that is new goes to the station-maintenance agent's inbox, once until it passes again
# (Ben 2026-12-26: "Yes, to the agent"; six sat unread in his notifications 2026-12-25). Only a mail that cannot be sent
# is "needs you" (75). A line stays until an agent deletes it, which it
# does after reading a PASS, or turns into a standing check: DUE "always" runs every day for good, so a fix that comes
# undone shows up (fleet 81: the condor memory cap silently failed for 5 days, 2026-12-07..12). Runs on one host only (VERIFY_HOST, default beast-arch): never on micro, which must not
# run commands from a repo other machines write (global CLAUDE.md).
# --now [REF]: run the lines for REF (all lines without one) today, whatever their date: an agent runs it when it adds a
# line, so a broken check shows up then and not as a FAIL at the next 08:30 (fleet/79-desk, 2026-12-12). A symptom
# check may still FAIL before its fix lands; what --now catches is a check that can't pass (syntax, wrong field).
set -uo pipefail
[[ $(uname -n) == "${VERIFY_HOST:-beast-arch}" ]] || { echo "verify-due runs on ${VERIFY_HOST:-beast-arch} only"; exit 0; }
f="$HOME/projects/station-maintenance/verify.txt"
[[ -r $f ]] || { echo "no verify.txt here"; exit 0; }
now=0 only='' new=()
known=${XDG_STATE_HOME:-$HOME/.local/state}/chores/verify-due.failing inbox=${VERIFY_INBOX:-$HOME/projects/station-maintenance/bin/inbox}
[[ ${1:-} == --now ]] && now=1 only=${2:-}
today=$(date +%F) pass=0 fails=() body=
while read -r due host ref cmd; do
  [[ $due =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}|always)$ && -n $cmd ]] || continue
  [[ -n $only && $ref != "$only" ]] && continue
  (( now )) || [[ $due == always || ! $due > $today ]] || continue
  if [[ $host == "$(uname -n)" ]]; then out=$(timeout 120 bash -c "$cmd" 2>&1 </dev/null)
  else out=$(timeout 120 ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$host" "$cmd" 2>&1); fi
  rc=$?
  if (( rc == 0 )); then pass=$((pass+1)); echo "PASS $ref @$host: $cmd"
  else
    fails+=("$ref"); msg="FAIL $ref @$host (exit $rc): $cmd"; [[ -n $out ]] && msg+=$'\n     '${out:0:400}
    echo "$msg"; grep -qxF -- "$ref" "$known" 2>/dev/null || { new+=("$ref"); body+=$msg$'\n'; }
  fi
done < "$f"
if (( ! now )); then
  if (( ${#new[@]} )) && ! { printf '%s\n' "$body" 'Find out why: fix the cause, or the line in verify.txt if the check itself is wrong. Ben was not told; ask him only for what is his. Sent once per failure, until it passes again.' |
       (cd "$HOME/projects/station-maintenance" && "$inbox" send --to station-maintenance --subject "verify-due $today: ${new[*]}") >/dev/null; }; then
    echo "${#new[@]} new failure(s), and the agent's inbox could not be reached: ${new[*]}"; exit 75
  fi
  mkdir -p "${known%/*}"; printf '%s\n' "${fails[@]}" > "$known"
  (( ${#fails[@]} )) && { echo "$pass passed, ${#fails[@]} failing (${#new[@]} new, mailed to station-maintenance): ${fails[*]}"; exit 0; }
fi
(( ${#fails[@]} )) && { echo "${#fails[@]} fix(es) not holding: ${fails[*]} ($pass passed)"; exit 75; }
echo "$pass due, all passed"
