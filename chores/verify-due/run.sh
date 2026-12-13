#!/usr/bin/env bash
# verify-due -- a fix is checked by its symptom, not its config, the day after it ships (Ben 2026-12-11: a script's
# checks all passed while the noise it fixed went on). The list is station-maintenance's verify.txt (private):
#   YYYY-MM-DD HOST REF COMMAND...
# From that date on, COMMAND runs on HOST (ssh, or here) and must exit 0 = the symptom is gone. Each run lists every
# due line PASS or FAIL; a FAIL makes the chore "needs you" (75). A line stays until an agent deletes it, which it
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
now=0 only=
[[ ${1:-} == --now ]] && now=1 only=${2:-}
today=$(date +%F) pass=0 fails=()
while read -r due host ref cmd; do
  [[ $due =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}|always)$ && -n $cmd ]] || continue
  [[ -n $only && $ref != "$only" ]] && continue
  (( now )) || [[ $due == always || ! $due > $today ]] || continue
  if [[ $host == "$(uname -n)" ]]; then out=$(timeout 120 bash -c "$cmd" 2>&1 </dev/null)
  else out=$(timeout 120 ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$host" "$cmd" 2>&1); fi
  rc=$?
  if (( rc == 0 )); then pass=$((pass+1)); echo "PASS $ref @$host: $cmd"
  else fails+=("$ref"); echo "FAIL $ref @$host (exit $rc): $cmd"; [[ -n $out ]] && printf '     %s\n' "${out:0:400}"; fi
done < "$f"
(( ${#fails[@]} )) && { echo "${#fails[@]} fix(es) not holding: ${fails[*]} ($pass passed)"; exit 75; }
echo "$pass due, all passed"
