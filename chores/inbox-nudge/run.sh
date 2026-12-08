#!/usr/bin/env bash
# inbox-nudge -- every 30 minutes: an agent-inbox request unread for 1 h prompts the receiving repo's herdr agent
# here; with no agent here, or still unread at 4 h, its sender is told (station-maintenance fleet 73; Ben 2026-12-07:
# requests that stick. A message to media-system sat in the wrong machine's spool all afternoon while media-center
# ran at 84 C). The daily `inbox escalate` (repo-hygiene) stays the backstop. Not on micro: it never runs
# station-maintenance's bin/ (fleet 69).
set -uo pipefail
[[ $(uname -n) == micro ]] && { echo "micro: skipped (station-maintenance is data here)"; exit 0; }
inbox=~/projects/station-maintenance/bin/inbox
[[ -x $inbox ]] || { echo "no $inbox"; exit 0; }
# Fast-forward first: nudge needs a current bin/inbox, and repo-hygiene's daily pull misses a day when its one fetch
# fails (carbon, 2026-12-08: inbox had no `nudge` yet, the chore exited 2). Dirty or diverged: git refuses, harmless.
timeout 60 git -C "${inbox%/bin/inbox}" pull -q --ff-only >/dev/null 2>&1 || :
"$inbox" nudge
