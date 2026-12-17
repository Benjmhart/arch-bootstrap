#!/usr/bin/env bash
# gh-watch -- daily: GitHub issues and discussions an agent follows upstream; a new comment files an agent-inbox
# message to that agent's repo (inbox-nudge then prompts its agent). The gh token needs no notifications scope.
# Lists: ~/.config/gh-watch/<repo> (written by that repo's agent), one thread per line: "owner/name#N" (issue or PR)
# or "owner/name/discussions/N"; # comments. State (comment counts seen): ~/.local/state/gh-watch/<repo>.json.
# herdr-queues agent, Ben 2026-12-17 (dream: "standing: daily timer"). Not on micro (station-maintenance is data there).
set -uo pipefail
[[ $(uname -n) == micro ]] && { echo "micro: skipped"; exit 0; }
inbox=${GHW_INBOX:-~/projects/station-maintenance/bin/inbox}
cfg=~/.config/gh-watch state=${XDG_STATE_HOME:-$HOME/.local/state}/gh-watch
mkdir -p "$state"; shopt -s nullglob
for list in "$cfg"/*; do
  to=$(basename "$list") st="$state/$to.json"
  [[ -s $st ]] || echo '{}' >"$st"
  while read -r t _; do
    [[ -z $t || $t == \#* ]] && continue
    if [[ $t =~ ^([^/]+)/([^/#]+)/discussions/([0-9]+)$ ]]; then
      got=$(gh api graphql -f query="{repository(owner:\"${BASH_REMATCH[1]}\",name:\"${BASH_REMATCH[2]}\"){discussion(number:${BASH_REMATCH[3]}){comments(last:1){totalCount nodes{author{login}}}}}}" \
        --jq '.data.repository.discussion.comments|"\(.totalCount) \(.nodes[0].author.login // "-")"') || { echo "$t: gh failed"; continue; }
    elif [[ $t =~ ^([^/]+/[^/#]+)#([0-9]+)$ ]]; then
      # the count from the issue itself: a comments page holds at most 100, so a longer thread never looked new
      iss="repos/${BASH_REMATCH[1]}/issues/${BASH_REMATCH[2]}"
      n=$(gh api "$iss" --jq .comments) || { echo "$t: gh failed"; continue; }
      who=-; [[ $n =~ ^[1-9][0-9]*$ ]] && who=$(gh api "$iss/comments?per_page=1&page=$n" --jq '.[0].user.login')
      got="$n ${who:--}"
    else echo "$t: not owner/name#N or owner/name/discussions/N"; continue; fi
    n=${got%% *} who=${got#* }
    [[ $n =~ ^[0-9]+$ ]] || { echo "$t: no comment count read"; continue; }
    was=$(jq -r --arg t "$t" '.[$t] // empty' "$st")
    if [[ -n $was && $n -gt $was ]]; then
      echo "$t: $((n - was)) new, last by $who"
      [[ -x $inbox ]] && printf 'New comment(s) on %s since the last check: %s, the last by %s.\nhttps://github.com/%s\n' \
        "$t" "$((n - was))" "$who" "${t/\#//issues/}" | "$inbox" send --to "$to" --subject "gh-watch: $t has a new reply"
    else echo "$t: ${n} comments, nothing new"; fi
    jq --arg t "$t" --argjson n "$n" '.[$t]=$n' "$st" >"$st.tmp" && mv "$st.tmp" "$st"
  done <"$list"
done
