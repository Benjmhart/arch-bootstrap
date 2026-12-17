#!/usr/bin/env bash
# subs-canary -- beast-arch, weekly: castiron's live check of the subtitle sites its fetch-subs plugin scrapes (castiron
# asked 2026-12-17, Ben approved a weekly canary that day; castiron#256). Not on media-center: its VPN exit blocks
# bsplayer. Not a GitHub workflow: castiron's ADR-023 allows only ci.yml and ci-fork.yml. Outbound HTTP(S) only, no
# secrets. Runs `mise run fetch-subs-canary` in a clone of its own (never castiron's working tree) at origin/staging;
# a failure (exit 1, "BROKEN <site>: ..." lines) goes to the castiron agent by inbox, not to Ben.
set -uo pipefail
dir=${XDG_CACHE_HOME:-$HOME/.cache}/subs-canary/castiron
inbox=$HOME/projects/station-maintenance/bin/inbox
if [[ ! -d $dir/.git ]]; then
  mkdir -p "${dir%/*}"
  git clone -q --filter=blob:none https://github.com/Benjmhart/castiron "$dir" || { echo "clone failed"; exit 1; }
fi
cd "$dir" || exit 1
git fetch -q origin staging && git checkout -q --detach FETCH_HEAD || { echo "fetch of castiron staging failed"; exit 1; }
sha=$(git rev-parse --short HEAD)
grep -q '^\[tasks.fetch-subs-canary\]' mise.toml || { echo "castiron staging ($sha) has no fetch-subs-canary task yet (castiron#256)"; exit 75; }
mise trust -q mise.toml >/dev/null 2>&1
out=$(timeout 300 mise run fetch-subs-canary 2>&1); rc=$?
(( rc == 0 )) && { echo "subtitle sites OK (castiron $sha)"; exit 0; }
printf 'fetch-subs-canary failed (exit %s) on %s, castiron staging %s:\n\n%s\n' "$rc" "$(uname -n)" "$sha" "$out" \
  | "$inbox" send --to castiron --subject "fetch-subs-canary: subtitle site check failed ($(date +%F))" >/dev/null \
  || { echo "canary failed (exit $rc) and the inbox send to castiron failed too"; exit 1; }
echo "canary failed (exit $rc): sent to castiron: $(grep -m1 '^BROKEN' <<<"$out" || tail -1 <<<"$out")"
