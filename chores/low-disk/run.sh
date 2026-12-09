#!/usr/bin/env bash
# low-disk -- warn when any local filesystem is LOW_DISK_PCT% full or more (default 85;
# Ben 2026-12-07, fleet 39: 90 left too little room, surfboard went 68 -> 96 % in a day).
# Hourly on every machine (station-maintenance beast-arch 76): a full root is how the 2026-10-04
# runner move went wrong, and a full /boot fails a kernel upgrade half-way. Exit 75 (needs you)
# when one is over, so chore-run notifies; quiet when all are fine (quiet-ok beside this file).
set -euo pipefail
limit=${LOW_DISK_PCT:-85}
over=() all=() tops=()
report=${DISK_REPORT:-/var/lib/disk-report/du.txt}   # setup_disk_report, daily as root (fleet 74)
while read -r pct avail target; do
  pct=${pct%\%}
  [[ $target == /run/media/* ]] && continue      # USB sticks fill up on purpose
  [[ $target == /srv/media/* ]] && continue      # media drives: managed by media-system rebalancer, not chores
  all+=("$target $pct%")
  (( pct >= limit )) && over+=("$target $pct% ($avail free)") && tops+=("$target")
done < <(df -h --local --output=pcent,avail,target \
           -x tmpfs -x devtmpfs -x efivarfs -x squashfs -x overlay -x iso9660 | tail -n +2 | sort -u -k3)
if (( ${#over[@]} )); then
  printf '%s\n' "${over[@]}"
  big=()
  for m in "${tops[@]}"; do   # its largest dirs as of the last root report: what to look at first
    [[ -r $report ]] || continue
    sec=$(awk -v m="== $m" '$0 == m {f=1; next} /^(==|$)/ {f=0} f' "$report")
    [[ -n $sec ]] || continue
    echo "largest under $m (report $(sed -n '1s/.* //p' "$report")):"; tac <<<"$sec" | sed -n '2,8s/^/  /p'
    # the summary names the three biggest of the deepest level (leaves say more than /home/ben)
    deep=$(awk '{print gsub("/", "/", $2)}' <<<"$sec" | sort -n | tail -1)
    big+=("$(awk -v d="$deep" 'gsub("/", "/", $2) == d {print $2 " " $1}' <<<"$sec" | tail -3 | tac | paste -sd, | sed 's/,/, /g')")
  done
  echo "${#over[@]} filesystem(s) at ${limit}%+: ${over[*]}${big:+; largest: ${big[*]}}"
  exit 75
fi
echo "all below ${limit}%: ${all[*]}"
