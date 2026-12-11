#!/usr/bin/env bash
# image-bump -- Mondays 09:00 on beast-arch (Ben 2026-12-11, station-maintenance fleet 78: "weekly image-bump
# workflow"). Finds newer image tags for infra/nomad/jobs (chores/image-updates) and, if any, prompts the idle
# station-maintenance Claude pane to apply them in arch-bootstrap-dev: read the notes, commit, push, add verify.txt
# lines. Ben's fpush deploys; the jobs' update{auto_revert} rolls back an image that won't stay up. Same pane rules as
# comms-check: only an idle pane Ben isn't looking at; retries every 10 min for 2 h, then skips (exit 0).
set -uo pipefail
export PATH=$HOME/.local/bin:$PATH
n=$(IMAGE_UPDATES_REPORT=${XDG_CACHE_HOME:-$HOME/.cache}/image-bump.md "$(dirname "$(realpath "$0")")/../image-updates/run.sh" | grep -oE '^[0-9]+')
[[ ${n:-0} == 0 ]] && { echo "image-bump: no newer images"; exit 0; }
msg="Weekly image bump (arch-bootstrap chores/image-bump, fleet 78): $n newer image tag(s). In ~/projects/arch-bootstrap-dev: pull, run chores/image-updates/run.sh --bump, read each release note (a breaking change or a database major: revert that file and note it in fleet 78), nomad job plan each changed job, commit, push; add a verify.txt line per job that its allocation runs the new tag; tell Ben fpush waits. Set the revisit flag."
pane() {
  herdr agent list 2>/dev/null | jq -r '[.result.agents[] | select(.agent == "claude" and (.cwd | endswith("/station-maintenance")))] | sort_by(.pane_id) | .[0] | select(. != null) | "\(.pane_id) \(.agent_status) \(.focused)"'
}
for try in $(seq "${TRIES:-12}"); do
  read -r p st foc <<<"$(pane)"
  [[ -z ${p:-} ]] && { echo "image-bump: $n update(s), no station-maintenance agent on $(uname -n): fpush pre-flight still counts them"; exit 0; }
  if [[ $st == idle && $foc != true ]]; then
    agent-prompt "$p" "$msg" >/dev/null && { echo "image-bump: $n update(s), prompted the station-maintenance pane ($p)"; exit 0; }
  fi
  [[ $try -lt ${TRIES:-12} ]] && sleep "${WAIT:-600}"
done
echo "image-bump: the station-maintenance pane (${p:-}) stayed busy or in front of Ben for 2 h"
exit 0
