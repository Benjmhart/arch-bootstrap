#!/usr/bin/env bash
# restore-test -- on micro, weekly: prove the backups restore (station-maintenance fleet 19, Ben 2026-11-10). chores/backup
# proves a snapshot exists and its Sunday `restic check` reads 5% of the data; neither restores a file. This restores a
# few random files from each machine's newest snapshot, from the repo (its address is ~/.config/restic/repository) and from micro's copy of it, with --verify
# (restic re-reads each restored file and compares it with the snapshot), and checks every size. Read-only on the repos.
set -euo pipefail
repofile=$HOME/.config/restic/repository
export RESTIC_REPOSITORY=${RESTIC_REPOSITORY:-$( [[ -s $repofile ]] && cat "$repofile" || echo "rclone:personal drive:restic")}
export RESTIC_PASSWORD_FILE=${RESTIC_PASSWORD_FILE:-$HOME/.config/restic/password}
self=${FLEET_SELF_HOST:-micro}
[[ $(uname -n) == "$self" ]] || { echo "restore tests run on $self; nothing to do here"; exit 0; }
[[ -s $RESTIC_PASSWORD_FILE ]] || { echo "no restic key on $self ($RESTIC_PASSWORD_FILE)"; exit 75; }
hosts="$self ${BACKUP_HOSTS:-beast-arch carbon media-center}" n=${RESTORE_FILES:-3}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
failed=0

# test REPO HOST: n random files (1 byte .. 20 MB) from HOST's newest snapshot in REPO. --retry-lock: a backup still
# running (its Sunday check, or one late after a suspend) holds the repo; wait for it rather than fail at once.
test_one() {
  local repo=$1 h=$2 id t inc=() p
  # A stale lock (a backup killed mid-way: 2026-12-13 00:33, the 12:00 run then failed) is cleared as chores/backup does;
  # unlock removes only stale locks, never a live run's.
  restic -r "$repo" unlock --quiet || true
  id=$(restic -r "$repo" snapshots --retry-lock 1h --host "$h" --latest 1 --json | jq -r '.[0].short_id // empty')
  [[ -n $id ]] || { echo "FAIL  $h ($repo): no snapshot"; failed=1; return; }
  restic -r "$repo" ls --retry-lock 1h --json "$id" | jq -r 'select(.type == "file" and .size > 0 and .size < 20000000) | "\(.size) \(.path)"' \
    | shuf -n "$n" > "$tmp/pick"
  [[ -s $tmp/pick ]] || { echo "FAIL  $h ($repo): snapshot $id lists no files"; failed=1; return; }
  while read -r _ p; do inc+=(--include "$p"); done < "$tmp/pick"
  rm -rf "$tmp/out"
  if ! restic -r "$repo" restore --retry-lock 1h "$id" --target "$tmp/out" --verify --quiet "${inc[@]}" >/dev/null; then
    echo "FAIL  $h ($repo): restic restore of snapshot $id failed"; failed=1; return
  fi
  while read -r size p; do
    t=$(stat -c %s "$tmp/out$p" 2>/dev/null || echo missing)
    [[ $t == "$size" ]] || { echo "FAIL  $h ($repo): $p restored as $t bytes, snapshot says $size"; failed=1; return; }
  done < "$tmp/pick"
  echo "ok    $h ($repo): $(wc -l < "$tmp/pick") files from $id restored and verified"
}

for h in $hosts; do test_one "$RESTIC_REPOSITORY" "$h"; done
# The copy chores/backup makes: the RESTIC SD card when it is in (micro's same-disk copy dropped 2026-12-17, fleet 39).
for copy in ${RESTORE_COPIES:-"/run/media/$USER/RESTIC/restic"}; do
  [[ -f $copy/config ]] && test_one "$copy" "$self"
done
(( failed )) && { echo "restore test FAILED (see above)"; exit 1; }
echo "restore test: every machine's newest snapshot restored $n files and verified"
