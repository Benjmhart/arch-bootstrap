#!/usr/bin/env bash
# ci-dead -- every 15 min where ci-condor runs (the condor central manager, beast-arch): CI broken under every repo.
# 2026-12-18 15:45-17:xx every CI job exited 127 in seconds (ci-sandbox not found: ab 4b6f9d4) and runs stayed queued,
# so nothing failed on GitHub and hermes ci-alerts stayed silent; castiron noticed ~35 min in (station-maintenance
# beast-arch 161). The runner exits 0 whatever the workflow's result, so a non-zero exit means the infrastructure broke.
# Dead = ci-condor.service down, or 3+ ci jobs ended in the last hour and none exited 0. Exit 75 (chore-run notifies)
# only when that state changes, recovery included; quiet otherwise (quiet-ok).
set -euo pipefail
last=${XDG_STATE_HOME:-$HOME/.local/state}/chores/ci-dead.last
bad=
if ! systemctl -q is-active ci-condor.service; then
  bad="ci-condor.service down"
else
  codes=$(condor_history -constraint 'Owner == "ci" && CompletionDate > time() - 3600' -af ExitCode 2>/dev/null | grep -E '^[0-9]+$' || true)
  n=$(grep -c . <<<"$codes" || true); z=$(grep -cx 0 <<<"$codes" || true)
  if (( n >= 3 && z == 0 )); then
    bad="every ci job failed in the last hour ($n; exit codes $(sort -u <<<"$codes" | paste -sd,))"
  fi
fi
was=$(cat "$last" 2>/dev/null || true)
echo "$bad" > "$last"
if [[ $bad != "$was" ]]; then
  echo "CI: ${bad:-jobs run again}${was:+ (was: $was)}${bad:+; see /home/ci/ci-condor/condor-*.out (ci only), station-maintenance beast-arch 161}"
  exit 75
fi
echo "unchanged: ${bad:-ok}"
