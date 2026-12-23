#!/usr/bin/env bash
# castiron-pull -- media-center, every 2 min: deploy the newest green castiron staging build (station-maintenance fleet 64;
# Ben 2026-12-05 "Trigger; fetch CI's artifact"). castiron's CI uploads target/release/castiron as artifact castiron-<sha>
# on each push to staging; this takes the newest successful push run of ci.yml on staging, downloads that run's artifact
# and hands it to castiron-deploy --binary, which still checks staging, waits for an idle TV, backs up and rolls back.
# Nothing reaches into media-center: it only reads GitHub, so no CI job can hand it a binary of its own. Each deploy is a
# GitHub deployment (environment production) as castiron-ship records them (fleet 63). Replaces tools/castiron-ship.
# Token: fine-grained, Benjmhart/castiron only, Actions read + Deployments read/write.
set -uo pipefail
repo=Benjmhart/castiron tok=$HOME/.config/castiron-pull/github-token
state=${XDG_STATE_HOME:-$HOME/.local/state}/castiron-pull api=https://api.github.com/repos/$repo
[[ -s $tok ]] || { echo "no $tok (castiron: Actions read, Deployments read/write)"; exit 75; }
export GH_TOKEN; GH_TOKEN=$(<"$tok")
mkdir -p "$state"
# Never beside an fpush or a bootstrap run: a restart mid-apply fails its verify stage (castiron health, fpush
# 2026-12-23 17:08: e53f8f1 deployed 17:09, media-center FAILED). The next look, 2 min on, deploys.
ps -eo args | grep -q '[f]leet-apply\|[b]ootstrap\.sh' && { echo "fleet-apply or bootstrap.sh running here: next look"; exit 0; }
# A GitHub outage is quiet for an hour (chore-run notifies on the TV); past that it is a failure.
fail() { echo "$*"; [[ -e $state/failing ]] || touch "$state/failing"
  [[ -n $(find "$state/failing" -mmin +60) ]] && exit 1; exit 0; }
gave_up() { echo "$1" >> "$state/gave-up"; }

read -r run sha < <(gh api "repos/$repo/actions/workflows/ci.yml/runs?branch=staging&event=push&status=success&per_page=1" \
  --jq '.workflow_runs[0] | "\(.id) \(.head_sha)"' 2>/dev/null)
[[ ${sha:-} =~ ^[0-9a-f]{40}$ ]] || fail "GitHub: no green staging run read (unreachable or token refused)"
rm -f "$state/failing"
last=$(sed -n 's/^[^ ]* deployed \([0-9a-f]\{40\}\) .*/\1/p' /var/log/castiron-deploy.log 2>/dev/null | tail -1)
[[ $sha == "$last" ]] && { echo "up to date (${sha:0:7})"; exit 0; }
grep -qx "$sha" "$state/gave-up" 2>/dev/null && { echo "${sha:0:7} failed before: waiting for the next staging build"; exit 0; }
# Never back: castiron-ship (or a hand deploy) may already have put a newer commit on.
if [[ -n $last ]]; then
  case $(gh api "repos/$repo/compare/$sha...$last" --jq .status 2>/dev/null) in
    ahead|identical) echo "deployed ${last:0:7} is newer than green ${sha:0:7}"; exit 0 ;;
    "") fail "GitHub: compare ${sha:0:7}...${last:0:7} failed" ;;
  esac
fi
aid=$(gh api "repos/$repo/actions/runs/$run/artifacts" \
  --jq ".artifacts[] | select(.name == \"castiron-$sha\" and (.expired | not)) | .id" 2>/dev/null | head -1)
[[ -n $aid ]] || { echo "run $run (${sha:0:7}) has no castiron-$sha artifact"; exit 0; }

bin=$HOME/.cache/castiron-ship/castiron-$sha   # the one path castiron-deploy --binary accepts
mkdir -p "${bin%/*}"; find "${bin%/*}" -name 'castiron-*' -mtime +2 -delete
# curl drops the token on the redirect to the blob host.
curl -fsSL -H "Authorization: Bearer $GH_TOKEN" -o "$state/artifact.zip" "$api/actions/artifacts/$aid/zip" \
  && bsdtar -xOf "$state/artifact.zip" castiron > "$bin.part" && chmod 755 "$bin.part" && mv "$bin.part" "$bin" \
  || { rm -f "$bin.part" "$state/artifact.zip"; fail "download of artifact $aid failed"; }
rm -f "$state/artifact.zip"
"$bin" --version >/dev/null 2>&1 || { gave_up "$sha"; echo "castiron-$sha from run $run does not run here"; exit 1; }

dep=$(printf '{"ref":"%s","environment":"production","auto_merge":false,"required_contexts":[],"description":"castiron-pull on media-center"}' "$sha" \
  | timeout 20 gh api --input - "repos/$repo/deployments" --jq .id 2>/dev/null) || dep=""
echo "== deploy ${sha:0:7} (run $run, artifact $aid)"
sudo -n /usr/local/sbin/castiron-deploy "$sha" --binary "$bin"; rc=$?
st=failure; (( rc == 0 )) && st=success
if [[ -n $dep ]]; then
  if (( rc == 3 || rc == 4 )); then   # not on staging / another deploy running: no deployment happened
    timeout 20 gh api "repos/$repo/deployments/$dep/statuses" -f state=inactive >/dev/null 2>&1
    timeout 20 gh api -X DELETE "repos/$repo/deployments/$dep" >/dev/null 2>&1
  else timeout 20 gh api "repos/$repo/deployments/$dep/statuses" -f state=$st -f description="castiron-deploy exit $rc" >/dev/null 2>&1; fi
fi
case $rc in
  0) echo "deployed ${sha:0:7}" ;;
  4) echo "another deploy running: ${sha:0:7} next time" ;;
  *) gave_up "$sha"; echo "castiron-deploy ${sha:0:7} exit $rc (3 not on staging, 5 rolled back): see /var/log/castiron-deploy.log"; exit 1 ;;
esac
