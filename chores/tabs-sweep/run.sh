#!/usr/bin/env bash
# tabs-sweep -- hourly on the browser host: agent-decide's `tabs sweep` asks a stale tab's owner once (owner gone, or 3 days
# untouched) and closes it 24 h later; tabs no agent owns (Ben's) are never closed (station-maintenance fleet 64, Ben 2026-12-05).
set -uo pipefail
command -v tabs >/dev/null || { echo "no tabs on PATH (agent-decide >= 0.6.0)"; exit 0; }
tabs sweep; rc=$?
echo "tabs sweep: exit $rc"; exit $rc
