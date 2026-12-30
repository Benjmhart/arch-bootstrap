#!/usr/bin/env bash
# fleet-health -- on micro, daily: every machine's health in one report, $OPS/micro-fleet-health-<date>.log
# (station-maintenance fleet 14; Ben 2026-11-10). Read-only: it reads each host over ssh (the peer key, no agent) and the
# logs the other chores keep there (cpu-temp, tailnet-paths). PROBLEM and NEWS lines are what count: when their set
# differs from the last report's, exit 75 so chore-run notifies and flag 🔖 the fleet-control agent; otherwise quiet.
#
#   PROBLEM  unreachable, failed units (system or user), a filesystem >= 90 % (not /srv/media/*: Ben keeps those full,
#            decisions.md 2026-12-22; their disk faults still show through smartd), CPU >= 85 C in the last day, kernel
#            memory errors (EDAC/MCE) in the last day, the last fpush apply rc != 0
#   NOTE     reboot pending (running kernel's modules gone), the last fpush's age, journal errors in the last day,
#            tailnet address moves yesterday
#   PROBLEM  (fleet 17) smartd not running, or it warned in the last day; (fleet 20) a tailnet node key expiring in
#            30 days or less, read from micro's own `tailscale status`
#   PROBLEM  (fleet 53) a chore that failed its last 2+ runs, has not succeeded within chores/NAME/max-age hours,
#            or has been running 4 h or more
#   PROBLEM  (fleet 59) an installed package with a High/Critical security issue already fixed in a newer version
#            (arch-audit -u); NOTE for the counts and lower severities
#   PROBLEM  (fleet 79) the desktop (user.slice) fully stalled on memory 300 s or more since the last report (PSI); NOTE
#            below that. Cumulative counter per boot: the delta comes from the last report's "(psi BOOT_ID US)".
#   NOTE     (fleet 81) explicitly installed packages no pkglist wants on that host (pkg-installer: what install.sh
#            puts there). Ben 2026-12-12: each is adopted into the lists or deleted (pkglist-remove.txt)
#   PROBLEM  (fleet 39) service-backup: a volume whose newest ~/service-backups tarball is 26 h old or more (the job
#            failed, skipped a stale dump, or did not run)
#   PROBLEM  (fleet 39, Ben 2026-12-13 "yes to all of these") a unit restarted by systemd more than 10 times in the
#            last day (surfboard's getty@tty1 restarted 62 times on 12-10 unseen); a journal error source at 50+ a day
#            and 10x its count on the same weekday last week (NOTE when the journal is too short to compare)
#   NOTE     (same) Mondays (FLEET_HEALTH_DRIFT=1 any day): drift: /etc files modified from their package or owned by
#            none, that bootstrap.sh does not name (hand edits: surfboard's fstab/crypttab, 12-09), and the changes a
#            full `bootstrap.sh --dry-run` would make
#   PROBLEM  (fleet 39, same) station-maintenance's for-micro.md holds lines older than 24 h: Ben's decisions waited
#            there unrecorded for six days (12-07..12-13)
#   NOTE     (fleet 39, Ben 2026-12-13) what startx printed yesterday/today (dotfiles' zsh wrapper keeps it); PROBLEM an
#            xauth lock (~/.Xauthority-c/-l) older than 10 min
#   PROBLEM  (fleet 39, Ben 2026-12-23) new lines in a Nomad job's logs matching its `# log-fail:` (tools/nomad-logscan)
#   NEWS     Arch news newer than the fleet's pinned repo-date: manual interventions are announced there, so read
#            them before the next fpush moves the date (Ben 2026-11-10: "put it in the fleet health report")
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
OPS=${OPS:-$HOME/.local/state/ops}
hosts=${FLEET_HEALTH_HOSTS:-micro beast-arch carbon media-center surfboard}
self=$(uname -n)
out=$OPS/$self-fleet-health-$(date +%F).log
prev=$(ls "$OPS/$self"-fleet-health-*.log 2>/dev/null | grep -v -- "-$(date +%F).log" | tail -1)

# Run on each host by `bash -s`: plain KEY VALUE lines.
probe() { printf 'noise=%q\n' "$(grep -vE '^[[:space:]]*(#|$)' "$repo/chores/fleet-health/journal-noise")"
# the package lists, filtered on each host by its own name as bootstrap.sh host_pkgs does ("# only:", "# not:");
# pkglist-remove.txt is no list of wanted packages (fleet 81)
printf 'lists=%q\n' "$(cat $(ls "$repo"/pkglist-*.txt | grep -v pkglist-remove) "$repo/chores/fleet-health/pkg-installer")"
# for the weekly drift (fleet 39): the /etc paths any file of arch-bootstrap names (bootstrap.sh, condor/setup.sh, ci/...),
# and the ones the system writes itself (drift-ignore)
printf 'managed=%q\n' "$(git -C "$repo" grep -ohE '/etc/[A-Za-z0-9._@/+-]+' HEAD 2>/dev/null | sed 's/\.$//' | sort -u)"
printf 'ignore=%q\n' "$(grep -vE '^[[:space:]]*(#|$)' "$repo/chores/fleet-health/drift-ignore")"
printf 'drift=%q\n' "$([[ $(date +%u) == 1 || -n ${FLEET_HEALTH_DRIFT:-} ]] && echo 1)"; cat <<'P'
h=$(uname -n); ops=${OPS:-$HOME/.local/state/ops}
# each failed unit with the time it failed: a weekly unit stays "failed" until its next run
for u in '' --user; do
  echo "failed-$([ -n "$u" ] && echo user || echo system) $(systemctl $u --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | while read -r n; do
    printf '%s(%s) ' "$n" "$(date -d "$(systemctl $u show -p StateChangeTimestamp --value "$n")" '+%m-%d %H:%M' 2>/dev/null)"; done)"
done
df -P -x tmpfs -x devtmpfs -x efivarfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $6 !~ "^/srv/media/" {sub("%","",$5); if ($5+0 >= 90) print "disk-full " $6 " " $5 "%"}'
# Headroom for the next fpush, a day before it is a hold (fleet 39, 2026-12-16: full disks failed or held 6 fpushes in
# two weeks): pre-flight holds a machine under 5G free on / or 1G btrfs unallocated (tools/fleet PRE_HOST).
echo "root-free $(df -BG --output=avail / | tail -1 | tr -dc 0-9)"
[ "$(findmnt -no FSTYPE /)" = btrfs ] && echo "unalloc $(btrfs filesystem usage -b / 2>/dev/null | awk '/Device unallocated/{print int($3/2^30); exit}')"
since=$(date -d '-1 day' +%Y-%m-%dT%H:%M)
for v in $(ls ~/service-backups 2>/dev/null | sed -n 's/^\(.*\)-[0-9]\{8\}-[0-9]\{4\}\.tar\.gz$/\1/p' | sort -u); do
  n=$(ls -t ~/service-backups/"$v"-*.tar.gz | head -1); a=$(( ($(date +%s) - $(stat -c %Y "$n")) / 3600 ))
  echo "backup-age $v $a"
done
[ -f "$ops/$h-cpu-temp.log" ] && echo "temp-max $(awk -v s="$since" '$1 >= s && $2 ~ /^[0-9]+$/ { if ($2 > m) m = $2 } END { print m+0 }' "$ops/$h-cpu-temp.log")"
# Seconds throttled for heat in the last day: the sum of rises in the cumulative counter (it restarts at boot).
[ -f "$ops/$h-cpu-temp.log" ] && echo "throttle-s $(awk -v s="$since" '$5 ~ /^[0-9]+$/ { if ($1 >= s && p != "" && $5 >= p) t += $5 - p; p = $5 } END { print int(t / 1000) }' "$ops/$h-cpu-temp.log")"
# Load held above 2x the cores (fleet 39, Ben 2026-12-14: micro at load 16-20 on 4 cores dropped the agent queue and
# looked like "agents missing"): the longest run of consecutive 15-min samples over the line in the last day, its peak
# and when it started. One sample alone is a burst; two or more is sustained.
[ -f "$ops/$h-cpu-temp.log" ] && echo "load-run $(awk -v s="$since" -v c="$(nproc)" '$1 >= s && $3 ~ /^[0-9.]+$/ {
  if ($3 > 2 * c) { if (!n) st = $1; n++; if ($3 > pk) pk = $3; if (n > bn) { bn = n; bp = pk; bs = st } } else { n = 0; pk = 0 } }
  END { print bn + 0, bp + 0, bs ? bs : "-", c }' "$ops/$h-cpu-temp.log")"
echo "mem-errors $(journalctl -k --since -1d -q --no-pager 2>/dev/null | grep -ciE 'hardware error|machine check events|EDAC.*(error|[^a-z]CE[^a-z]|[^a-z]UE[^a-z])')"
# Error entries of the last day, one per entry (a multi-line stack trace counts once), less journal-noise (known and
# harmless), with the three most frequent of the rest: the count means something again (Ben 2026-12-02).
command -v jq >/dev/null || { echo "journal-errors -1 (jq missing: not counted)"; }
command -v jq >/dev/null && errs=$(journalctl -p err --since -1d -q --no-pager -o json 2>/dev/null | jq -r '(.SYSLOG_IDENTIFIER // ._COMM // "?") + ": " + ((.MESSAGE // "") | tostring | split("\n")[0])' 2>/dev/null | grep -vE "${noise:-^$}" | grep -v ': $')
command -v jq >/dev/null && echo "journal-errors $(grep -c . <<<"$errs") $(sed -E 's/[0-9]+/N/g' <<<"$errs" | cut -c1-90 | sort | uniq -c | sort -rn | head -3 | awk '{c=$1; $1=""; printf "%s[%dx%s] ", (NR>1?"":""), c, $0}')"
# the desk's memory stall (PSI "full": every desk task waiting on memory), microseconds since boot (fleet 79)
[ -r /sys/fs/cgroup/user.slice/memory.pressure ] && echo "desk-psi $(cat /proc/sys/kernel/random/boot_id) $(awk '$1 == "full" {sub("total=", "", $5); print $5}' /sys/fs/cgroup/user.slice/memory.pressure) $(cut -d. -f1 /proc/uptime)"
# Not "its modules folder is gone": kernel-modules-hook (2026-11-14) puts the running kernel's back after every upgrade,
# so that never fired again. The copy it restores belongs to no package (fleet 79, 2026-12-11).
pacman -Qqo "/usr/lib/modules/$(uname -r)/vmlinuz" >/dev/null 2>&1 || echo "reboot-pending $(uname -r)"
# startx's own messages, kept by the zsh startx wrapper (dotfiles; Ben 2026-12-13 "errors when i run startx"), and
# an xauth lock left behind (~/.Xauthority-c/-l): every later xauth, startx's included, then times out
s=$(for d in $(date -d yesterday +%F) $(date +%F); do f=~/.local/state/startx/$d.log; [ -f "$f" ] && grep -vE '^=== (exit 0$|[0-9-]+ [0-9:]+ startx)' "$f"; done)
[ -n "$s" ] && echo "startx-msgs $(grep -c . <<<"$s") $(head -3 <<<"$s" | paste -sd ';' | cut -c1-240)"
l=$(find ~ -maxdepth 1 -name '.Xauthority-[cl]' -mmin +10 2>/dev/null | head -1); [ -n "$l" ] && echo "xauth-lock $l"
[ -f ~/.local/state/fleet/applied ] && echo "applied $(cut -d' ' -f4,5 ~/.local/state/fleet/applied)"
[ -f "$ops/$h-tailnet-paths.log" ] && echo "tailnet $(grep '^== ' "$ops/$h-tailnet-paths.log" | tail -1 | sed 's/^== //')"
# smartd logs a failing disk (health, pending/reallocated sectors, self-test errors) at warning or worse (fleet 17)
if systemctl is-active --quiet smartd 2>/dev/null; then
  # The distinct warnings, not how often: smartd repeats the same "8 pending sectors" every 30 min, so a count changed
  # daily and notified every morning (surfboard sdb, 2026-11-11). Same counts = same line = quiet; growth = a new line.
  w=$(journalctl -u smartd --since -1d -p warning -q --no-pager -o cat 2>/dev/null | sed 's/^Device: //' | sort -u)
  echo "smart $(grep -c . <<<"$w") $(head -4 <<<"$w" | paste -sd ';' | cut -c1-240)"
else echo "no-smartd"; fi
# chores that keep failing, haven't succeeded within their max-age, or have run for hours (fleet 53: backup stalled
# on a lock 2026-11-28..30 and showed nowhere: still "activating" at report time, its own staleness check unreached)
st=${XDG_STATE_HOME:-$HOME/.local/state}/chores; cdir=$(dirname "$(readlink -f ~/.local/bin/chore-run 2>/dev/null)")
for f in "$st"/*.json; do
  [ -f "$f" ] || continue
  set -- $(jq -r '"\(.name) \(.fails // 0) \(.last_ok // "never")"' "$f" 2>/dev/null); [ $# -eq 3 ] || continue
  [ "$2" -ge 2 ] && echo "chore-failing $1 $2 $3"
  # Only where its timer runs: backup runs from micro alone, and an October state file elsewhere read "never" (2026-12-04)
  if [ -s "$cdir/$1/max-age" ] && systemctl --user is-enabled --quiet "chore-$1.timer" 2>/dev/null; then
    max=$(cat "$cdir/$1/max-age"); age=never
    [ "$3" != never ] && age=$(( ( $(date +%s) - $(date -d "$3" +%s) ) / 3600 ))
    { [ "$age" = never ] || [ "$age" -gt "$max" ]; } && echo "chore-stale $1 $age $max"
  fi
done
systemctl --user list-units 'chore@*' --state=activating --no-legend --plain 2>/dev/null | awk '{print $1}' | while read -r u; do
  # When this run started: InactiveExit. A oneshot never sets ActiveEnter, and `date -d ""` is midnight, so chores
  # running for seconds at the 08:30 report read "running for 8 h" (2026-12-03)
  t=$(systemctl --user show -p InactiveExitTimestamp --value "$u"); [ -n "$t" ] || continue; h=$(( ( $(date +%s) - $(date -d "$t" +%s) ) / 3600 ))
  [ "$h" -ge 4 ] && echo "chore-long ${u#chore@} $h"
done
# explicitly installed packages no list names (fleet 81): installed by hand, so a rebuild loses them. A NOTE: Ben picks
# which go into a pkglist, the rest he removes or leaves.
# -t: a package another one requires (dbus-glib for zen-browser-bin) is a dependency, not a hand install.
listed=$(printf '%s\n' "$lists" | awk -v h="$h" '!/^[[:space:]]*(#|$)/ {
    if (match($0, /# *only: *[^#]*/)) { n = split(substr($0, RSTART, RLENGTH), w, /[:, \t]+/); ok = 0
      for (i = 2; i <= n; i++) if (w[i] == h) ok = 1
      if (!ok) next }
    if (match($0, /# *not: *[^#]*/)) { n = split(substr($0, RSTART, RLENGTH), w, /[:, \t]+/)
      for (i = 2; i <= n; i++) if (w[i] == h) next }
    print $1 }')
echo "pkg-unlisted $(pacman -Qqet 2>/dev/null | grep -vxF -f <(printf '%s\n' "$listed") | paste -sd' ' | cut -c1-300)"
# installed packages with a known security issue (arch-audit; fleet 59): how many, and which are already fixed in a
# newer version (the next archive date brings those), with the worst severity first
if command -v arch-audit >/dev/null; then
  a=$(arch-audit -f '%n %s' 2>/dev/null) && echo "vuln-all $(grep -c . <<<"$a")"
  u=$(arch-audit -u -f '%n %s' 2>/dev/null) && echo "vuln-fixed $(grep -c . <<<"$u") $(sort -k2 <<<"$u" | awk 'NF {print $1 "(" $2 ")"}' | paste -sd' ' | cut -c1-200)"
fi
# units systemd restarted in the last day (its "restart scheduled" message, SD_MESSAGE_UNIT_RESTART_SCHEDULED), system
# and user, more than 10 times each (fleet 39)
for u in '' --user; do
  journalctl $u --since -1d -q --no-pager -o json MESSAGE_ID=5eb03494b6584870a536b337290809b3 2>/dev/null \
    | jq -r '.UNIT // .USER_UNIT // "?"' 2>/dev/null | sort | uniq -c | awk '$1 > 10 {print "restarts", $2, $1}'
done
# error entries per source: the last day against the same day a week ago, when the journal reaches back that far
errc() { journalctl -p err --since "$1" --until "$2" -q --no-pager -o json 2>/dev/null | jq -r '.SYSLOG_IDENTIFIER // ._COMM // "?"' 2>/dev/null | sort | uniq -c | awk '{print $2, $1}' | sort; }
if [ -n "$(journalctl --since -8d --until -7d -q --no-pager -n 1 -o cat 2>/dev/null)" ]; then
  join -a1 -e0 -o 0,1.2,2.2 <(errc -1d now) <(errc -8d -7d) | awk '$2 >= 50 && $2 >= 10 * $3 {print "err-spike", $1, $2, $3}'
else echo "err-nobase"; fi
# weekly drift: /etc hand edits (modified from the package, or no package's) that bootstrap.sh does not name, and what
# a full dry run would change. Read-only; slow (minutes), so weekly.
if [ -n "$drift" ]; then
  # pacman -Qii marks a changed config file MODIFIED from its stored checksum (~1 min on micro; -Qkk took 10+ min)
  mod=$(pacman -Qii 2>/dev/null | awk '$1 == "MODIFIED" && $2 ~ /^\/etc\// {print $2}')
  unowned=$(find /etc -xdev -type f 2>/dev/null | sort | comm -23 - <(pacman -Qlq | grep '^/etc/.*[^/]$' | sort -u))
  hand=$(printf '%s\n' "$mod" "$unowned" | grep . | grep -vE -f <(printf '%s\n' "$ignore") | sort -u | while read -r f; do
    while read -r p; do [ -n "$p" ] || continue; case $f in "$p"|"${p%/}"/*) continue 2;; esac; done <<<"$managed"
    echo "$f"; done)
  echo "drift-etc $(grep -c . <<<"$hand") $(head -12 <<<"$hand" | paste -sd' ' | cut -c1-400)"
  d=$(cd ~/projects/arch-bootstrap 2>/dev/null && timeout 900 ./bootstrap.sh --dry-run --skip preflight,ssh,manual </dev/null 2>&1 | sed 's/\x1b\[[0-9;]*m//g')
  echo "drift-bootstrap $(grep -oE 'would make [0-9]+ change|would change nothing' <<<"$d" | grep -oE '[0-9]+' || echo 0)"
fi
P
}

{
echo "fleet health $(date '+%F %H:%M') from $self"
# A volume's freshest copy on any host counts: a job that moved hosts leaves its old tarballs behind (fleet 39, 2026-12-22).
declare -A bk=()
for h in $hosts; do
  if [[ $h == "$self" ]]; then r=$(probe | bash -s 2>/dev/null)
  else r=$(probe | SSH_AUTH_SOCK= ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" bash -s 2>/dev/null) || r=; fi
  echo "== $h"
  if [[ -z $r ]]; then echo "PROBLEM $h: unreachable"; continue; fi
  while read -r k v; do
    case $k in
      failed-system|failed-user) [[ -n $v ]] && echo "PROBLEM $h: ${k#failed-} units failed: $v" ;;
      disk-full)      echo "PROBLEM $h: filesystem $v full" ;;
      root-free)      (( v < 8 )) && echo "PROBLEM $h: / has ${v}G free: fpush holds it under 5G, clear space before the next one" ;;
      unalloc)        [[ -n $v ]] && (( v < 3 )) && echo "PROBLEM $h: btrfs / has ${v}G unallocated: fpush holds it under 1G (sudo btrfs balance start -dusage=25 /)" ;;
      temp-max)       (( v >= 85 )) && echo "PROBLEM $h: CPU peaked at $v C in the last day (hottest 15-min sample, each a 10 s median)" || echo "ok      $h: CPU max $v C" ;;
      throttle-s)     (( v >= 600 )) && echo "PROBLEM $h: CPU throttled for heat $(( v / 60 )) min in the last day" \
                        || { (( v > 0 )) && echo "NOTE    $h: CPU throttled for heat ${v} s in the last day"; } ;;
      load-run)       read -r n pk st c <<<"$v"
                      (( n >= 2 )) && echo "PROBLEM $h: load above 2x its $c cores for ~$(( (n - 1) * 15 ))-$(( n * 15 )) min from ${st/T/ } (peak $pk): what ran then?" ;;
      mem-errors)     (( v > 0 )) && echo "PROBLEM $h: $v kernel memory-error lines in the last day (EDAC/MCE)" ;;
      journal-errors) read -r n top <<<"$v"; (( n < 0 )) && echo "PROBLEM $h: journal errors not counted: $top"; (( n > 0 )) && echo "NOTE    $h: $n journal errors in the last day (known noise left out); most: $top" ;;
      desk-psi)       set -- $v
                      p=$(grep -E "^(PROBLEM|NOTE) +$h: desk .*\(psi $1 [0-9]+\)$" "${prev:-/dev/null}" | tail -1 | grep -oE '[0-9]+\)$' | tr -d ')')
                      if [[ -n $p ]]; then t=$(( ($2 - p) / 1000000 )) span="since the last report"
                      else t=$(( $2 / 1000000 )) span="since boot ($(( $3 / 3600 )) h ago)"; fi
                      # ponytail: fixed 300 s; fleet 64's swap storm (load 360) stalled the desk for hours
                      (( t >= 300 )) && l=PROBLEM || l='NOTE   '
                      echo "$l $h: desk (user.slice) fully stalled on memory $t s $span (psi $1 $2)" ;;
      startx-msgs)    read -r n top <<<"$v"; echo "NOTE    $h: startx printed $n lines (yesterday/today, ~/.local/state/startx): $top" ;;
      xauth-lock)     echo "PROBLEM $h: stale xauth lock $v (10+ min): startx's xauth times out until it is removed" ;;
      reboot-pending) echo "NOTE    $h: reboot pending (running $v; no longer the installed kernel)" ;;
      applied)        set -- $v
                      [[ $2 == rc=0 ]] || echo "PROBLEM $h: last fpush apply ${2} ($1)"
                      echo "NOTE    $h: last fpush applied $1 ($(( ( $(date +%s) - $(date -d "$1" +%s) ) / 86400 )) days ago)" ;;
      tailnet)        echo "NOTE    $h: tailnet $v" ;;
      no-smartd)      echo "PROBLEM $h: SMART not watched (smartd not running)" ;;
      smart)          (( ${v%% *} > 0 )) && echo "PROBLEM $h: smartd warnings in the last day: ${v#* }" ;;
      chore-failing)  set -- $v; echo "PROBLEM $h: chore $1 failed its last $2 runs (last ok: ${3%%T*} ${3:11:5})" ;;
      backup-age)     set -- $v; [[ -z ${bk[$1]-} ]] || (( $2 < ${bk[$1]%% *} )) && bk[$1]="$2 $h" ;;
      chore-stale)    set -- $v; echo "PROBLEM $h: chore $1 has not succeeded in $2 h (allowed $3 h)" ;;
      chore-long)     set -- $v; echo "PROBLEM $h: chore $1 running for $2 h" ;;
      restarts)       set -- $v; echo "PROBLEM $h: $1 restarted $2 times in the last day" ;;
      err-spike)      set -- $v; echo "PROBLEM $h: $1 logged $2 errors in the last day, $3 on the same day last week" ;;
      err-nobase)     echo "NOTE    $h: journal shorter than 8 days: error counts not compared with last week" ;;
      drift-etc)      (( ${v%% *} > 0 )) && echo "NOTE    $h: drift: ${v%% *} /etc file(s) changed by hand (no package's, or modified; bootstrap.sh names none): ${v#* }" ;;
      drift-bootstrap) (( v > 0 )) && echo "NOTE    $h: drift: a full bootstrap run would make $v change(s) (bootstrap.sh --dry-run)" ;;
      pkg-unlisted)   [[ -n $v ]] && echo "NOTE    $h: installed but in no pkglist (a rebuild loses them): $v" ;;
      vuln-all)       echo "NOTE    $h: arch-audit: $v installed package(s) with an open security issue" ;;
      vuln-fixed)     (( ${v%% *} > 0 )) && { [[ $v == *'(High)'* || $v == *'(Critical)'* ]] && l=PROBLEM || l='NOTE   '
                        echo "$l $h: arch-audit: fixed in a newer version, the next archive date brings them: ${v#* }"; } ;;
    esac
  done <<<"$r"
done
for v in "${!bk[@]}"; do set -- ${bk[$v]}
  (( $1 >= 26 )) && echo "PROBLEM $2: service-backup: $v last copied $1 h ago (nightly 23:15; job service-backup)"; done

# Node keys: an expired key drops the node off the tailnet (ssh, backups, fpush). Expiry is turned off per machine
# in the admin console (fleet 20); this catches any machine where it is still on, or a newly added one.
echo "== tailnet node keys"
tailscale status --json 2>/dev/null | jq -r --argjson now "$(date +%s)" '
  [.Self] + [.Peer[]] | .[] | select(.KeyExpiry) | (.KeyExpiry | sub("\\.[0-9]+"; "") | fromdateiso8601) as $t |
  if $t - $now < 30*86400 then "PROBLEM \(.HostName): tailnet key expires \(.KeyExpiry[:10])"
  else "NOTE    \(.HostName): tailnet key expires \(.KeyExpiry[:10])" end'

# Fleet pushes, DORA (fleet 63): one NOTE line; PROBLEM when shipped work waits more than a day and a half (lead time
# for changes is what the fleet optimizes; it grows with every hour a pushed commit sits unshipped).
if d=$("$repo/tools/dora" --days 30 --json 2>/dev/null); then
  echo "NOTE    fleet: $("$repo/tools/dora" --days 30 --line)"
  w=$(jq -r '.waiting_oldest_s // 0 | floor' <<<"$d"); n=$(jq -r .waiting_commits <<<"$d")
  (( w > 36 * 3600 )) && echo "PROBLEM fleet: $n commit(s) pushed but not shipped, the oldest $(( w / 3600 )) h: run fpush"
fi

# station-maintenance's notes to micro (fleet 39, Ben 2026-12-13): lines below "## Entries" older than 24 h mean micro
# has not read them, or has and station-maintenance has not cleared them. Dated by git blame of origin/main.
sm=${FLEET_HEALTH_SM:-$HOME/projects/station-maintenance}
if [[ $self == micro && -d $sm/.git ]] && git -C "$sm" fetch -q origin 2>/dev/null; then
  read -r n m < <(git -C "$sm" blame --line-porcelain origin/main -- for-micro.md 2>/dev/null | awk '
    /^author-time /{t=$2; next} /^\t/{ l=substr($0,2); if (e && l ~ /[^ ]/) { n++; if (!m || t < m) m=t } if (l == "## Entries") e=1 }
    END { print n+0, m+0 }')
  (( n > 0 && $(date +%s) - m > 86400 )) && echo "PROBLEM fleet: station-maintenance for-micro.md: $n line(s) waiting, the oldest from $(date -d "@$m" '+%F %H:%M'): read them into fleet-control, then ask station-maintenance to clear them"
fi

# Hosted services' known failure lines (fleet 39, Ben 2026-12-23): each job file's `# log-fail:` in its logs.
if [[ $self == micro ]]; then echo "== nomad job logs"; "$repo/tools/nomad-logscan"; fi

# Arch news newer than the pinned date of the last approved snapshot (what the fleet runs).
snaps=${FLEET_SNAPSHOTS:-$HOME/.local/state/fleet/snapshots}
ab=$(tail -1 "$snaps" 2>/dev/null | cut -d' ' -f2)
pinned=$(git -C "$repo" show "${ab:-HEAD}:repo-date" 2>/dev/null)
echo "== Arch news since the fleet's repo-date (${pinned:-unknown})"
if [[ -n $pinned ]] && feed=$(curl -fsS -m 30 https://archlinux.org/feeds/news/); then
  python3 -I -c '
import sys, email.utils, xml.etree.ElementTree as ET
since = sys.argv[1]
for i in ET.fromstring(sys.stdin.read()).iter("item"):
    d = email.utils.parsedate_to_datetime(i.findtext("pubDate")).strftime("%Y-%m-%d")
    if d >= since: print("NEWS   ", d, i.findtext("title"), i.findtext("link"))
' "$pinned" <<<"$feed"
else echo "NOTE    news not read (no repo-date, or archlinux.org did not answer)"; fi
} > "$out"

keys() { grep -E '^(PROBLEM|NEWS)' "$1" 2>/dev/null | sort; }
n=$(keys "$out" | grep -c ^PROBLEM); news=$(keys "$out" | grep -c ^NEWS)
new=$(comm -13 <(keys "${prev:-/dev/null}") <(keys "$out") | wc -l)
summary="fleet health: $n problem(s), $news news item(s); $new new since the last report -- $out"
# A new problem also flags 🔖 the fleet-control agent here (the first one, by pane), so it waits in Ben's queue on
# every machine and not only in a popup that goes away (fleet 44; 2026-11-22: a failed unit sat 5 days unread). It
# looked for a station-maintenance agent until 2026-12-08, and micro runs none (fleet 69): it flagged nobody.
flag() {
  local p; p=$(PATH=$HOME/.local/bin:$PATH herdr agent list 2>/dev/null \
    | jq -r '[.result.agents[] | select(.agent == "claude" and (.cwd | endswith("/fleet-control")))] | sort_by(.pane_id) | .[0].pane_id // empty')
  [[ -n $p ]] && "$HOME/.local/bin/herdr-queues" revisit "$p" on >/dev/null 2>&1 && echo "flagged 🔖 the fleet-control agent ($p)"
}
if (( new )); then
  comm -13 <(keys "${prev:-/dev/null}") <(keys "$out") | head -5
  flag
  echo "$summary"; exit 75
fi
echo "$summary"
