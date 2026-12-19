#!/usr/bin/env bash
# opensnitch-review -- daily, where opensnitch-ui keeps its log on disk: fold the day's (program, destination) pairs into
# $OPS/<host>-opensnitch-seen.tsv; on Mondays, mail what is new since the last mail to station-maintenance's inbox,
# whose agent reviews it (Ben 2026-12-19: "save these to a log and make a job to review them"; beast-arch 162).
# Loopback is left out: it never leaves the machine. The UI's database keeps 2 days (setup_opensnitch); this file is the
# history. ponytail: one line per program+host+port, so a CDN-hopping program grows it; group by domain if it gets big.
set -uo pipefail
db=$HOME/.local/share/opensnitch/opensnitch.sqlite3
[[ -r $db ]] || { echo "no opensnitch log on this host ($db)"; exit 0; }
ops=${OPS:-$HOME/.local/state/ops}; mkdir -p "$ops"
seen=$ops/$(uname -n)-opensnitch-seen.tsv
state=${XDG_STATE_HOME:-$HOME/.local/state}/chores/opensnitch-review; mkdir -p "$state"
inbox=$HOME/projects/station-maintenance/bin/inbox
touch "$seen"
since=$(tail -1 "$seen" | cut -f1); since=${since:-0}
# first_seen  program  destination  port  protocol; tab-free values (sqlite -separator), sorted by time
new=$(sqlite3 -readonly -cmd '.timeout 30000' -separator $'\t' "$db" "
  select min(time), process, coalesce(nullif(dst_host,''), dst_ip), dst_port, protocol from connections
  where time > '$since' and dst_ip not like '127.%' and dst_ip != '::1' and process != ''
  group by 2,3,4,5 order by 1") || { echo "could not read $db"; exit 1; }
added=$(awk -F'\t' 'FILENAME == ARGV[1] { k[$2 FS $3 FS $4 FS $5]; next } !(($2 FS $3 FS $4 FS $5) in k)' "$seen" - <<<"$new" | tee -a "$seen" | grep -c .)
total=$(grep -c . "$seen")
[[ $(date +%u) == 1 || ${OPENSNITCH_REVIEW_SEND:-} == 1 ]] || { echo "$added new pairs today, $total kept ($seen)"; exit 0; }
last=$(cat "$state/last-sent" 2>/dev/null || echo 0)
week=$(awk -F'\t' -v t="$last" '$1 > t' "$seen")
[[ -n $week ]] || { echo "nothing new since the last review mail"; exit 0; }
old=$(awk -F'\t' -v t="$last" '$1 <= t { print $2 }' "$seen" | sort -u)
digest=$(awk -F'\t' '{ n[$2]++; if (n[$2] <= 8) s[$2] = s[$2] "    " $3 ":" $4 "/" $5 "\n" }
  END { for (p in n) printf "%s  (%d new destinations)\n%s", p, n[p], s[p] }' <<<"$week")
newprogs=$(cut -f2 <<<"$week" | sort -u | comm -23 - <(printf '%s\n' "$old") | sed 's/^/  /')
printf 'OpenSnitch on %s, new since %s (learning mode: all allowed). Full list: %s\n\nPrograms never seen before:\n%s\n\nNew destinations by program (first 8 each):\n%s\n\nReview: anything unexpected, then note it in beast-arch 162 and ack.\n' \
  "$(uname -n)" "$( [[ $last == 0 ]] && echo the start || echo "$last")" "$seen" "${newprogs:-  (none)}" "$digest" \
  | "$inbox" send --to station-maintenance --subject "opensnitch review: $(uname -n), week to $(date +%F)" >/dev/null \
  || { echo "inbox send failed"; exit 1; }
tail -1 "$seen" | cut -f1 > "$state/last-sent"
echo "review mail sent: $(grep -c . <<<"$week") new pairs, $(grep -c . <<<"$newprogs") new programs"
