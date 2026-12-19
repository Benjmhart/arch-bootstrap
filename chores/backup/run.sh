#!/usr/bin/env bash
# backup -- restic snapshots of $HOME on every machine, into one repo on Google Drive (station-maintenance
# beast-arch 92). What is in and out: excludes, beside this file. Retention: 7 daily, 4 weekly, 12 monthly, per host.
#
# Only micro (the fleet controller) holds the Drive token and runs this nightly (Ben 2026-10-17, decision 4).
# It backs itself up, then serves the repo APPEND-ONLY on its loopback (`rclone serve restic --append-only`)
# and lends it to each dirty machine over an `ssh -R` it opens itself: micro takes no inbound. On the dirty
# machine this file runs as `run.sh tunnel`, the forced command of micro's backup key, and can add snapshots
# but not delete or overwrite anything (forget, prune, key remove, raw DELETE: 403, tested 2026-10-16). So a
# compromised machine cannot destroy the backups. forget, rewrite, prune and check run only on micro.
#
# Each machine opens the repo with its OWN restic key (password file below, never in ~/secrets), so a
# compromised machine's key is revoked with `restic key remove` without touching the others (beast-arch 94).
# Until a machine has one, this exits 75 (needs you) and says how to set it up.
set -euo pipefail
# The repo's address is a file on micro, so moving it (Ben 2026-10-17: to a second Google account whose token only micro
# holds, since every machine keeps the personal one) is one edit there, not a change timed against an fpush.
repofile=$HOME/.config/restic/repository
export RESTIC_REPOSITORY=${RESTIC_REPOSITORY:-$( [[ -s $repofile ]] && cat "$repofile" || echo "rclone:personal drive:restic")}
export RESTIC_PASSWORD_FILE=${RESTIC_PASSWORD_FILE:-$HOME/.config/restic/password}
here="$(dirname "$(readlink -f "$0")")"
host=${BACKUP_HOST:-$(uname -n)} self=${FLEET_SELF_HOST:-micro} port=${BACKUP_PORT:-18731}

if [[ ${1:-} == tunnel ]]; then
  export RESTIC_REPOSITORY="rest:http://127.0.0.1:$port/"   # micro's server, through its ssh -R
elif [[ $host != "$self" ]]; then
  echo "backups of $host run from $self (station-maintenance beast-arch 92); nothing to do here"
  exit 0
fi

if [[ ! -s $RESTIC_PASSWORD_FILE ]]; then
  echo "no restic key on $host: add one from micro (station-maintenance beast-arch 92), then save it to $RESTIC_PASSWORD_FILE (mode 600)"
  exit 75
fi

# surfboard (Ben 2026-10-25): nothing on it needs a backup but the ROM saves (and since 2026-12-16 ~/service-backups:
# changedetection's nightly copy, service-backup's surfboard group; old copies pile up here, ~1 MB a day), so it gets no restic key: micro copies
# RetroArch's saves and states into its own $HOME and they ride in micro's snapshot. Off, or in Windows: skipped, and
# the copy from the last night it was up stays. ponytail: extracted over the last copy, so a save deleted on surfboard
# stays here, and a dropped connection can leave one file half-written (the earlier snapshots still hold it).
if [[ ${1:-} != tunnel ]]; then
  pull=$HOME/fleet-saves/surfboard
  mkdir -p "$pull"
  # An idle tunnel to surfboard takes longer than ssh's 10 s to come back (00:35:45 2026-11-02: tailscaled's "new
  # contact" via DERP, then direct): 5 of 6 nights 2026-10-28..11-02 timed out while it was up. Ping wakes the path.
  if ! tailscale ping -c 1 --timeout 20s surfboard >/dev/null 2>&1; then
    echo "skip  surfboard saves: not on the tailnet (off, asleep, or in Windows)"
  elif ssh -o BatchMode=yes -o ConnectTimeout=30 surfboard 'cd ~/.config/retroarch && tar -c $(ls -d saves states 2>/dev/null) $(cd ~ && ls -d service-backups >/dev/null 2>&1 && echo -C ~ service-backups)' | tar -x -C "$pull"; then
    echo "saves surfboard: $(find "$pull" -type f | wc -l) files"
  else
    echo "FAIL  surfboard saves: surfboard answered on the tailnet but the copy failed"
  fi
fi

# --retry-lock: forget and prune need the repo to themselves. A run killed mid-backup (a laptop shut down, a
# stopped unit) leaves its lock behind and waiting never clears it, so `unlock` (stale locks only: older than
# 30 min with no refresh, or this host's with a dead PID; append-only allows it) runs after each backup.
# ...and before it too: a run killed mid-way (micro suspended, 2026-11-28 00:54) left an exclusive lock that the next
# runs waited 2 h on and failed, three days running, never reaching the unlock above (station-maintenance fleet 53).
# People first (Ben 2026-12-14: "the backup should get throttled if i'm using the machine"): 00:36 on 12-14 one
# unthrottled upload pinned micro (tailscaled 88 %, load 16 on 4 cores) while Ben worked. So uploads are capped while
# he is at this machine (desk-presence's desk-local) or at micro (micro sends "tunnel slow" to the forced command).
# ponytail: decided once per run; a run that starts while he works stays capped after he leaves.
desk() { [[ $(cat "${BACKUP_DESK_FILE:-/run/user/$(id -u)/desk-local}" 2>/dev/null) == [1r] ]]; }   # r: herdr from elsewhere, still him
limit=()
if desk || [[ ${1:-} == tunnel && ${SSH_ORIGINAL_COMMAND:-} == "tunnel slow" ]]; then
  limit=(--limit-upload "${BACKUP_SLOW_KIB:-2048}")   # KiB/s
  echo "slow  $host: Ben at the desk, uploads capped at ${limit[1]} KiB/s"
fi
restic unlock --quiet
restic backup "${limit[@]}" --retry-lock 2h --quiet --host "$host" --one-file-system --exclude-caches \
  --exclude-file "$here/excludes" "$HOME"
restic unlock --quiet
if [[ ${1:-} == tunnel ]]; then
  echo "snapshot $(restic snapshots --host "$host" --latest 1 --json | jq -r '.[0] | "\(.short_id) \(.time[:16])"') of $HOME on $host"
  exit 0
fi

# micro from here. The dirty machines, one at a time over the tunnel. A machine that is off is skipped, not a
# failure (carbon is often off at night); a reachable one whose backup fails is. Staleness is checked below.
failed=0 needs=0

# Nomad (Ben 2026-12-10: "Yes, admin token on micro"): a nightly Raft snapshot, the 7 newest kept on micro only. Not in
# restic: it holds the ACL tokens and variables, and every host's restic key reads micro's snapshots (see excludes).
# Restore: nomad operator snapshot restore <file>.
nsnap=$HOME/.local/share/nomad-snapshots ntok=$HOME/secrets/nomad/management.token
if [[ -s $ntok ]]; then
  # shellcheck disable=SC2174  # only the last dir needs 700
  mkdir -p -m 700 "$nsnap"; f=$nsnap/$(date +%F).snap
  got=
  for s in ${NOMAD_SERVERS:-media-center beast-arch surfboard}; do
    curl -sf --max-time 120 --cacert "$HOME/secrets/nomad/ca.pem" -H @<(printf 'X-Nomad-Token: %s\n' "$(<"$ntok")") \
      "https://$s:4646/v1/operator/snapshot" -o "$f.tmp" && gzip -t "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" && got=$s && break
  done
  rm -f "$f.tmp"
  if [[ -n $got ]]; then
    echo "nomad snapshot $(stat -c %s "$f") B from $got"
    ls -1t "$nsnap"/*.snap | tail -n +8 | xargs -r rm --
  else
    echo "FAIL  nomad snapshot: no server answered"; failed=1
  fi
fi
key=${BACKUP_KEY:-$HOME/.ssh/id_ed25519_backup}
hosts=${BACKUP_HOSTS:-"beast-arch carbon media-center"}
if [[ ! -f $key ]]; then
  echo "no backup key $key: create it on $self (station-maintenance beast-arch 92) -- the dirty machines were not backed up"
  needs=1
else
  rclone serve restic --append-only --addr "127.0.0.1:$port" "${RESTIC_REPOSITORY#rclone:}" & srv=$!
  trap 'kill $srv 2>/dev/null || true' EXIT
  for _ in $(seq 60); do curl -sfI -o /dev/null "http://127.0.0.1:$port/config" && break; sleep 1; done
  domain=${BACKUP_DOMAIN-$(tailscale status --json 2>/dev/null | jq -r '.MagicDNSSuffix // empty')}
  for h in $hosts; do
    rc=0
    # -F /dev/null: none of ~/.ssh/config's peer stanzas; the key's forced command decides what runs there.
    # shellcheck disable=SC2086
    ssh -F /dev/null -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
        -o ExitOnForwardFailure=yes -o HostKeyAlias="$h" -o UserKnownHostsFile="$HOME/.ssh/known_hosts" \
        ${BACKUP_SSH_ARGS:-} -R "127.0.0.1:${BACKUP_TUNNEL_PORT:-$port}:127.0.0.1:$port" "$h${domain:+.$domain}" \
        "tunnel$(desk && echo ' slow')" || rc=$?
    case $rc in
      0) ;;
      255) echo "skip  $h: unreachable (off?) or the tunnel was refused" ;;
      *) echo "FAIL  $h: backup exited $rc"; failed=1 ;;
    esac
  done
  kill "$srv" 2>/dev/null || true; wait "$srv" 2>/dev/null || true
fi

restic forget --retry-lock 2h --quiet --keep-daily 7 --keep-weekly 4 --keep-monthly 12   # grouped by host
# Old snapshots follow the CURRENT excludes (Ben 2026-10-17: backup cleanup "fully automatic"): rewrite drops
# excluded paths from every snapshot taken before they were excluded -- the credentials before d20c7bd, media-center's
# ~/media in 3d562073 -- and leaves the rest untouched (a no-op run says "no snapshots were modified"). prune below
# then deletes the data. ponytail: so a new exclude also strips history, which is the point for credentials and
# media; to keep old copies of something, stop excluding it rather than add it.
restic rewrite --retry-lock 2h --quiet --forget --exclude-file "$here/excludes"
restic prune --retry-lock 2h --quiet
# A weekly read of 5% of the data catches a damaged repo before the day a restore needs it.
if [[ $(date +%u) == 7 ]]; then restic check --retry-lock 2h --read-data-subset=5%; fi

# Copy (Ben 2026-10-17): an SD card labelled RESTIC whenever one is in (udiskie mounts it at /run/media/$USER/RESTIC):
# its own repo under micro's key, same chunker (dedups), same retention. The nightly copy on micro's own disk is gone
# (Ben 2026-12-17, fleet 39): a second copy on the same disk filled /home (111 + 102 GB of 260) when beast-arch's
# ~/Audiobooks added 62 GB, and guards nothing the card doesn't. BACKUP_COPIES: other paths, space-separated.
for c in ${BACKUP_COPIES:-"/run/media/$USER/RESTIC/restic"}; do
  [[ -d $(dirname "$c") ]] || continue   # no card in
  from=(--from-repo "$RESTIC_REPOSITORY" --from-password-file "$RESTIC_PASSWORD_FILE")
  if [[ ! -f $c/config ]] && ! restic -r "$c" init --quiet "${from[@]}" --copy-chunker-params; then
    echo "FAIL  copy $c: init"; failed=1; continue
  fi
  if restic -r "$c" copy --quiet "${from[@]}" &&
     restic -r "$c" forget --prune --quiet --keep-daily 7 --keep-weekly 4 --keep-monthly 12; then
    echo "copy  $c: $(restic -r "$c" snapshots --json | jq length) snapshots"
  else echo "FAIL  copy $c"; failed=1; fi
done

# One line per machine; a machine with no snapshot in 3 days fails the run (off for days, or broken).
now=$(date +%s)
for h in $self $hosts; do
  t=$(restic snapshots --host "$h" --latest 1 --json | jq -r '.[0] // empty | "\(.short_id) \(.time)"')
  if [[ -z $t ]]; then echo "FAIL  $h: no snapshot at all"; failed=1; continue; fi
  age=$(( (now - $(date -d "${t#* }" +%s)) / 3600 ))
  if (( age > 72 )); then echo "FAIL  $h: newest snapshot ${t%% *} is ${age}h old"; failed=1
  else echo "snapshot ${t%% *} ${t:9:16} on $h"; fi
done
(( needs )) && exit 75
exit "$failed"
