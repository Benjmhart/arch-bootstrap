#!/usr/bin/env bash
# fpush-ready -- on micro, every 20 min while the last fpush failed: run `fleet preflight` and say once when it exits 0
# (pre-flight GO on every host and the canary passed exactly these heads), so the fleet is restored at the first fpush
# that can work, not whenever Ben next tries (Ben 2026-12-16, "yes go ahead"; fleet-control fleet 39: DORA restore
# median 2.3 h). One notification per pair of heads. Pre-flight (~2 min, read-only) runs only when the heads or the
# canary's result moved, or 3 h after the last look; never beside a running fpush. Exit 75 = ready (chore-run notifies).
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
st=${FLEET_STATE:-$HOME/.local/state/fleet}
fleet=${FPUSH_READY_FLEET:-$repo/tools/fleet}
mine=${XDG_STATE_HOME:-$HOME/.local/state}/fpush-ready
last=$(jq -cs '[.[] | select(.kind == "fpush" or .kind == "verdict")] | last // {}' "$st/deploys.jsonl" 2>/dev/null)
# After an ok fpush it still runs the pre-flight once the canary has passed the current heads, saying nothing: fpush then
# shows that verdict before the review and skips its own pre-flight on a GO (fleet 39, Ben 2026-12-18 "yes").
quiet=; [[ $(jq -r '.kind == "verdict" or .ok == false' <<<"$last") == true ]] || quiet=1
ps -eo args | grep -q '[t]ools/fleet \(push\|after\)' && { echo "an fpush is running: next look"; exit 0; }
git -C "$repo" fetch -q origin 2>/dev/null; git --git-dir="${FLEET_DOTDIR:-$HOME/.dot}" fetch -q origin 2>/dev/null
heads="$(git -C "$repo" rev-parse origin/main) $(git --git-dir="${FLEET_DOTDIR:-$HOME/.dot}" rev-parse origin/master)"
canary=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "${FLEET_CANARY_HOST:-beast-arch}" 'cat ~/.local/state/fleet/canary' 2>/dev/null | cut -d' ' -f1-4)
key="$heads $canary"
[[ -n $quiet && ( ${canary%% *} != "${heads%% *}" || $canary != *" pass" ) ]] && { echo "last fpush ok; the canary has not passed ${heads:0:7} yet"; exit 0; }
prev=$(tail -1 "$mine" 2>/dev/null)
if [[ ${prev%%$'\t'*} == "$key" ]]; then
  IFS=$'\t' read -r _ pt prc <<<"$prev"
  [[ $prc == 0 ]] && { echo "ready already said for ${heads:0:7}: fpush"; exit 0; }
  [[ -n $quiet ]] && { echo "pre-flight already run on ${heads:0:7} (rc $prc)"; exit 0; }
  # A pre-flight run since (by hand, after Ben cleared a blocker such as unread Arch news; 2026-12-22) is a move too.
  pl=$(stat -c %Y "$st/preflight-last" 2>/dev/null || echo 0)
  (( $(date +%s) - pt < 3 * 3600 && pl <= pt )) && { echo "nothing moved since the last look (pre-flight rc $prc)"; exit 0; }
fi
out=$("$fleet" preflight 2>&1); rc=$?
mkdir -p "$(dirname "$mine")"; printf '%s\t%s\t%s\n' "$key" "$(date +%s)" "$rc" >> "$mine"
read -r ab dot <<<"$heads"
# A canary bookmark (tools/fleet canary_line, Ben 2026-12-18): pre-flight GO on the last pass, not origin's newest.
bm=$(grep -ao 'BOOKMARK [0-9a-f]* / [0-9a-f]*' <<<"$out" | head -1)
[[ -n $bm ]] && { read -r _ ab _ dot <<<"$bm"; bm=" (the canary BOOKMARK: origin's newer commits wait for their canary)"; }
# Pre-flight GO: fill the package cache for these heads now, not in the fpush (Ben 2026-12-19 "proactively before the
# fpush", fleet 39). Its own user unit, so this look ends at once; a fill still running is left to finish.
if (( rc == 0 || rc == 2 )) && [[ -z ${FPUSH_READY_NO_WARM:-} ]]; then
  systemd-run --user --quiet --collect --unit=fleet-warm nice -n 10 "$fleet" warm "$ab" 2>/dev/null \
    && echo "package cache: filling for ${ab:0:7} (journalctl --user -u fleet-warm)"
fi
case $rc in
  0) [[ -n $quiet ]] && { echo "pre-flight GO on ${ab:0:7} / ${dot:0:7}: kept for the next fpush"; exit 0; }
     echo "fpush ready: arch-bootstrap ${ab:0:7}, dotfiles ${dot:0:7}${bm} pass pre-flight on every host and the canary (last fpush failed ${last:+$(jq -r '.finished[0:16] + " " + (.why // "")' <<<"$last")})"; exit 75 ;;
  2) echo "not yet: pre-flight GO, the canary has not passed ${ab:0:7} / ${dot:0:7}" ;;
  *) echo "not yet: pre-flight NO-GO (rc $rc): $(grep -aE 'NO-GO|nogo|blocker' <<<"$out" | tail -1 | sed 's/\x1b\[[0-9;]*m//g')" ;;
esac
exit 0
