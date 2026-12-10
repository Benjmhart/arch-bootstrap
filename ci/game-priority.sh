#!/bin/sh
# game-priority -- people first on surfboard. While a Steam game runs, or Ben is at the desk or typing in a shell there
# (ssh or a terminal; input in the last IDLE_MIN minutes), ci.slice (Actions/GitLab jobs, and test runs offloaded with
# surf-test) is held to two CPUs and CI_MEM of memory, and $CI_HOLD names why: testvm-wait.sh keeps new jobs waiting
# while it exists. All of it again after.
# Ben 2026-11-21: "gameplay on surfboard should always take priority over other activity". Ben 2026-11-22: "user
# interactions via ssh or direct access should always take preference over ci, tests, builds, or conversions" and
# "make sure it doesn't override the memory preference for games" (station-maintenance fleet 47).
# ci.slice is already idle-priority (ci/ci.slice), so a game or the desk wins every core it uses; the hold also keeps the
# heat and memory of a Rust build off the machine. Steam starts every game as `reaper SteamLaunch AppId=<id> -- ...`.
# Desk = X idle time (xprintidle on :0). Shell = a /dev/pts with input read lately (a tty's atime is its last input;
# agents' own `ssh host cmd` has no tty, so it never counts).
# Runs as root (game-priority.service): set-property on a system slice. --runtime: nothing survives a reboot.
CI_CPUS=${CI_CPUS:-6-7} CI_MEM=${CI_MEM:-8G} IDLE_MIN=${IDLE_MIN:-5} CI_HOLD=${CI_HOLD:-/run/ci-hold}
why() {
  pgrep -f '[S]teamLaunch AppId=' >/dev/null && { echo "a game is being played"; return 0; }
  ms=$(DISPLAY=:0 XAUTHORITY=/home/ben/.Xauthority xprintidle 2>/dev/null) &&
    [ "$ms" -lt $((IDLE_MIN * 60000)) ] && { echo "Ben is at the desk"; return 0; }
  [ -n "$(find /dev/pts -maxdepth 1 -name '[0-9]*' -amin -"$IDLE_MIN" -print -quit 2>/dev/null)" ] &&
    echo "Ben is using a shell there (ssh or a terminal)"
  return 0
}
[ "${1:-}" = --why ] && { why; exit 0; }   # what it would decide now, changing nothing
# The disk too (2026-12-04, Ben: Dicey Dungeons "freezing and stuttering"): CI's work dir is on the games disk since
# 2026-12-01 (/srv/games/ci), and a surf-test Rust build there held I/O pressure at 66-70 % "full" under the game. The
# disk is dm-crypt on BFQ, so ci.slice's IOWeight=10 does not reach it (kcryptd writes it on CI's behalf); io.max on the
# dm device does, at submission. CI_IO per direction while held; nothing on a machine without $CI_DISK.
# CI_DISK is whatever holds the runners' work dir (/var/lib/gha-runner, and surf-test's ~/.cache/surf-test beside it in
# /home): a fixed /dev/mapper/games went stale when that drive was retired (surfboard 11, 2026-12-09), and a surf-test
# build on /home stalled Sentient Gun 210-512 ms the next day with no I/O limit at all (2026-12-10).
CI_DISK=${CI_DISK:-$(df --output=source /var/lib/gha-runner 2>/dev/null | tail -n +2)} CI_IO=${CI_IO:-10M}
hold() {
  if [ -b "$CI_DISK" ]; then
    if [ "$1" ]; then set -- "$1" "$2" IOReadBandwidthMax="$CI_DISK $CI_IO" IOWriteBandwidthMax="$CI_DISK $CI_IO"
    else set -- "$1" "$2" IOReadBandwidthMax= IOWriteBandwidthMax=; fi
  else set -- "$1" "$2"; fi
  c=$1 m=$2; shift 2
  systemctl set-property --runtime ci.slice AllowedCPUs="$c" MemoryHigh="$m" "$@"
}
# Runners off while surfboard is taken (2026-12-04, nihongo-smash via arch-bootstrap): testvm-wait.sh made jobs wait in
# "Set up runner", and GitHub counts that against timeout-minutes, so they were cancelled before they ran (a 2-min
# branch-policy job twice, a 25-min one once). A runner that is stopped takes no job: it stays queued at GitHub, where
# waiting is free, or goes to the repo's other runners (beast-arch). So while a game, the desk, a shell, a test VM, an
# Actions job or a surf-test run has surfboard, each IDLE runner is stopped; all of them start again when it is free.
# A runner with a job (a Runner.Worker in its unit's cgroup) is never stopped. ponytail: a job taken in the instant
# between that check and the stop is lost (the runner cancels it); testvm-wait.sh still holds any that slip through.
PARKED=/run/ci-parked
runner_units() { systemctl list-units --plain --no-legend --all 'actions.runner.*.service' | awk '{print $1}'; }
has_job() {
  for p in $(cat /sys/fs/cgroup/ci.slice/"$1"/cgroup.procs 2>/dev/null); do [ "$(cat /proc/$p/comm 2>/dev/null)" = Runner.Worker ] && return 0; done; return 1; }
taken() { [ -n "$1" ] || pgrep -x qemu-system-x86 >/dev/null || pgrep -x Runner.Worker >/dev/null || pgrep -f '[c]i-run env CARGO_TARGET_DIR' >/dev/null; }
park() {
  if taken "$1"; then
    for u in $(runner_units); do
      systemctl is-active --quiet "$u" || continue; has_job "$u" && continue
      systemctl stop "$u" && echo "$u" >> "$PARKED" && echo "runner parked while surfboard is taken: $u"
    done
  elif [ -s "$PARKED" ]; then
    for u in $(sort -u "$PARKED"); do systemctl start "$u" && echo "runner back: $u"; done; rm -f "$PARKED"
  fi
}
hold "" infinity; rm -f "$CI_HOLD"   # a restart after a crash mid-game starts from "all"
[ -s "$PARKED" ] && for u in $(sort -u "$PARKED"); do systemctl start "$u"; done; rm -f "$PARKED"
on=""
while :; do
  w=$(why)
  if [ -n "$w" ]; then
    [ -n "$on" ] || { hold "$CI_CPUS" "$CI_MEM" && echo "$w: CI held to CPUs $CI_CPUS and $CI_MEM"; on=1; }
    [ "$w" = "$(cat "$CI_HOLD" 2>/dev/null)" ] || echo "$w" > "$CI_HOLD"
  elif [ -n "$on" ]; then
    hold "" infinity && echo "nobody is using surfboard: CI gets every CPU and all memory again"
    rm -f "$CI_HOLD"; on=""
  fi
  park "$w"
  sleep 5
done
