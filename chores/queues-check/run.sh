#!/usr/bin/env bash
# queues-check -- daily: herdr-queues copies that have disagreed between machines for a day, and agent plugins older
# than their newest release, as an agent-inbox message to herdr-queues; sent again only when the text changes.
# herdr-queues agent, Ben 2026-12-29 (dream: "standing: Daily check"). Runs on beast-arch only.
# Not covered: agent plugins on micro (no ssh from here), point-here and browser-steering (Claude plugins).
set -uo pipefail
[[ $(uname -n) == beast-arch ]] || { echo "not beast-arch: skipped"; exit 0; }
inbox=${QC_INBOX:-~/projects/station-maintenance/bin/inbox}
state=${XDG_STATE_HOME:-$HOME/.local/state}/queues-check; mkdir -p "$state"
q=${QC_QUEUES:-$(ls -t ~/.config/herdr/plugins/github-installations/benjmhart.queues-*/*/checkout/queues.py 2>/dev/null | head -1)}
[[ -n $q ]] || { echo "herdr-queues is not installed"; exit 1; }
# before 0.58.0 there is no `check`: the usage text would be mailed as a finding
grep -q '^def check(' "$q" || { echo "herdr-queues here is older than 0.58.0: skipped"; exit 0; }
out=$(python3 "$q" check micro="$HOME/.local/state/peer-status/micro/queues.json" 2>&1) && out=
# the other plugins: installed tag against the newest one, a day of grace per release
now=$(date +%s)
for p in agent-decide:herdr-decide agent-upgrade:agent-upgrade agent-refresh:agent-refresh agent-next:agent-next; do
  repo=${p%%:*} dir=.local/share/${p#*:}
  new=$(timeout 20 git ls-remote --tags --refs "https://github.com/Benjmhart/$repo" 'v*' | sed 's|.*/||' | sort -V | tail -1)
  [[ -n $new ]] || { echo "$repo: newest release not read"; continue; }
  f=$state/$repo-$new; [[ -e $f ]] || touch "$f"
  (( now - $(stat -c %Y "$f") >= 86400 )) || continue
  for h in beast-arch ${QC_HOSTS-carbon media-center surfboard}; do
    if [[ $h == beast-arch ]]; then have=$(git -C ~/"$dir" describe --tags --abbrev=0 2>/dev/null)
    else have=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "git -C $dir describe --tags --abbrev=0" 2>/dev/null </dev/null); fi
    [[ -z $have || $have == "$new" ]] || out+=${out:+$'\n'}"$h has $repo $have, the newest release is $new"
  done
done
echo "${out:-all agree}"
if [[ $out != "$(cat "$state/last" 2>/dev/null)" ]]; then
  [[ -z $out ]] || printf '%s\n' "$out" | "$inbox" send --to herdr-queues --subject "queues-check: machines disagree or run old plugins" || exit 1
  printf '%s' "$out" >"$state/last"
fi
