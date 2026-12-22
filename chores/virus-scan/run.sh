#!/usr/bin/env bash
# virus-scan -- weekly ClamAV scan of $HOME on every machine (station-maintenance beast-arch 129).
# Signatures come from clamav-freshclam.service (SYSTEM_UNITS). Exit 75 (needs you) on a hit or when there are no
# signatures yet, so chore-run notifies; quiet when clean (quiet-ok). The hit list is in ~/.local/state/chores/virus-scan.log.
# ponytail: clamscan loads the whole signature set (~1.5 GB RSS) per run; clamd only pays off for frequent scans.
set -uo pipefail
db=${CLAMAV_DB:-/var/lib/clamav}
compgen -G "$db/*.c[lv]d" >/dev/null || { echo "no ClamAV signatures in $db yet (is clamav-freshclam.service running?)"; exit 75; }
# Bulk that is not ours to scan: caches, game installs, container layers (beast-arch keeps Docker under /home),
# toolchains, and restic repos (encrypted, so no signature can match). The first run (2026-10-23) was still in
# ~/.rustup's docs on micro after 3 h, with micro's 30 GB of restic repos still ahead.
excl=(.cache .local/share/Steam/steamapps .local/share/docker .local/share/containerd .local/share/containers
      .rustup .stack .ghcup .config/restic/repo .local/share/restic-copy)
args=()
for e in "${excl[@]}"; do args+=(--exclude-dir="^$HOME/$e"); done
# Cargo build output: our own code, recompiled (beast-arch's projects are 117 GB, mostly target/).
# ponytail: skips any dir named target; narrow it if a project keeps sources under one.
args+=(--exclude-dir='/target$')
# Wine/Proton prefixes: dosdevices/z: is a link to /, so each prefix scanned the whole system (surfboard 2026-12-13:
# 5 h, 17.9 G peak, ~/games-keep/compatdata) and read every binary, which try-errands took for runs (fleet 80).
args+=(--exclude-dir='/dosdevices$')
out=$(nice -n 19 ionice -c 3 clamscan -r -i --no-summary --database="$db" "${args[@]}" "$HOME" 2>&1); rc=$?
case $rc in
  0) echo "clean: $HOME" ;;
  1) printf '%s\n' "$out" | grep ' FOUND$'
     echo "$(grep -c ' FOUND$' <<<"$out") infected file(s) under $HOME -- see ~/.local/state/chores/virus-scan.log"; exit 75 ;;
  # rc 2 = some error, and it wins over 1, so hits are still looked for. The error lines are kept: tail -5 showed only
  # xz warnings and hid the real one, two Sundays running (2026-11-08, 11-15).
  # Only xz errors (a truncated .xz somewhere: "premature end of compressed stream") and no hit: clean, said so. That
  # alone failed beast-arch's chore every Sunday (2026-11-15, station-maintenance fleet 39); the xz lines were already
  # hidden as noise, the rc 2 was not.
  # Also ClamAV 1.5's zip parser: "index_local_file_headers_within_bounds: Invalid offset arguments" (end_offset=0) on
  # archives it cannot index; the only error in the 2026-12-20 beast-arch run (21 of them, 0 hits) that failed the chore.
  *) noise='cli_scanxz|index_local_file_headers_within_bounds'
     if ! grep -q ' FOUND$' <<<"$out" && ! grep -i 'error' <<<"$out" | grep -qEv "$noise"; then
       echo "clean: $HOME ($(grep -i 'error' <<<"$out" | grep -cE "$noise") archive parse error(s): truncated or odd archives, not infections)"; exit 0
     fi
     printf '%s\n' "$out" | grep ' FOUND$'
     printf '%s\n' "$out" | grep -i 'error' | grep -Ev "$noise" | sort | uniq -c | sort -rn | head -40
     echo "clamscan failed (rc $rc), $(grep -c ' FOUND$' <<<"$out") hit(s)"; exit "$rc" ;;
esac
