#!/usr/bin/env bash
# fjobs-auto -- on micro, every 20 min: Nomad job changes that fpush brought (the canary smoked them) go onto the cluster
# by `fleet jobs --auto`, unless one may add a tailnet node: then one notice, "run fjobs" (Tailnet Lock needs Ben's
# signature). Ben 2026-12-23, fleet 39 decide "option 1": cal's job had waited 6 days for a hand fjobs. Never beside an
# fpush. Exit 75 = needs Ben (chore-run notifies); 1 = the deploy failed.
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
grep -q '[t]ools/fleet \(push\|after\)' < <(ps -eo args) && { echo "an fpush is running: next look"; exit 0; }
exec "${FJOBS_AUTO_FLEET:-$repo/tools/fleet}" jobs --auto
