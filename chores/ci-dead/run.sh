#!/usr/bin/env bash
# ci-dead -- every 15 min where ci-condor runs (the condor central manager, beast-arch): CI broken under every repo.
# 2026-12-18 15:45-17:xx every CI job exited 127 in seconds (ci-sandbox not found: ab 4b6f9d4) and runs stayed queued,
# so nothing failed on GitHub and hermes ci-alerts stayed silent; castiron noticed ~35 min in (station-maintenance
# beast-arch 161). The runner exits 0 whatever the workflow's result, so a non-zero exit means the infrastructure broke.
# Dead = ci-condor.service down, or 3+ ci jobs ended in the last hour and none exited 0, or (Ben 2026-12-18, orchestrator)
# a ci job has waited 2 h and none exited 0 in those 2 h (a queue no slot takes). Exit 75 (chore-run notifies) only
# when that state changes, recovery included; quiet otherwise (quiet-ok). The state compared is the reason without
# its counts: with them, 2026-12-18 20:45-21:55 notified every 15 min for one outage.
# Each run also pushes the verdict to Uptime Kuma's push monitor "CI" (infra/nomad/jobs/uptime-kuma.nomad.hcl), which
# alerts through Kuma's ntfy like every service; no push for 30 min (beast-arch down, this timer dead) is down too.
# Its push URL is in a host-only file (~/.config/fleet/ci-push, mode 600, not in the dotfiles): the token sits in Nomad
# variable nomad/jobs/uptime-kuma (ci_push_token), never in this public repo, where anyone could push "up" over an
# outage (fleet-control, 2026-12-18; the first token, in 63ad4d3, is burnt). No file: no push, said in the output.
KUMA_PUSH=${KUMA_PUSH:-$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/fleet/ci-push" 2>/dev/null || true)}
set -euo pipefail
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/ci-dead.last
bad= why=
if ! systemctl -q is-active ci-condor.service; then
  bad="ci-condor.service down"
else
  codes=$(condor_history -constraint 'Owner == "ci" && CompletionDate > time() - 3600' -af ExitCode 2>/dev/null | grep -E '^[0-9]+$' || true)
  n=$(grep -c . <<<"$codes" || true); z=$(grep -cx 0 <<<"$codes" || true)
  if (( n >= 3 && z == 0 )); then
    bad="every ci job failed in the last hour"; why="$n; exit codes $(sort -u <<<"$codes" | paste -sd,)"
  else
    old=$(condor_q -all -constraint 'Owner == "ci" && JobStatus == 1 && QDate < time() - 7200' -af ClusterId 2>/dev/null | grep -c . || true)
    ok2=$(condor_history -limit 1 -constraint 'Owner == "ci" && ExitCode == 0 && CompletionDate > time() - 7200' -af ClusterId 2>/dev/null | grep -c . || true)
    if (( old > 0 && ok2 == 0 )); then bad="ci jobs wait 2 h and none succeeded"; why="$old waiting; no slot takes them?"; fi
  fi
fi
st=up; [[ -z $bad ]] || st=down
if [[ -z $KUMA_PUSH ]]; then echo "no ~/.config/fleet/ci-push: Kuma's CI monitor not pushed"
else curl -fsS -m 15 -o /dev/null -G "$KUMA_PUSH" --data-urlencode "status=$st" --data-urlencode "msg=${bad:-ok}${why:+ ($why)}" ||
  echo "could not reach Kuma's push monitor (it goes down by itself after 30 min)"; fi
was=$(cat "$last" 2>/dev/null || true)
echo "$bad" > "$last"
if [[ $bad != "$was" ]]; then
  echo "CI: ${bad:-jobs run again}${why:+ ($why)}${was:+ (was: $was)}${bad:+; see /home/ci/ci-condor/condor-*.out (ci only), station-maintenance beast-arch 161}"
  exit 75
fi
echo "unchanged: ${bad:-ok}"
