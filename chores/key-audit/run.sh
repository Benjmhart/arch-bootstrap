#!/usr/bin/env bash
# key-audit -- weekly on micro (fleet 39; Ben 2026-12-10: "yes to a weekly key audit"): who and what can get into each
# machine, against last week. Read-only, over micro's own ssh (the peer key, no agent), like fleet-health.
#   each host: ben's authorized_keys (fingerprint + comment; a hash of the file, so a changed option shows too), ben's
#   sudo rules (`sudo -n -l`; "unread" where it needs a password), the wheel group, accounts with a login shell, TCP/UDP
#   listeners not on loopback (ephemeral ports >= 32768 and the ignore file left out: they move on their own)
#   micro: the tailnet policy's grant lines (~/secrets/tailnet_access.json) and every tailnet node with its tags
# Not read: root's authorized_keys and /etc/sudoers.d (root only). ponytail: ben's view only; root's needs a sudo rule.
# Snapshot ~/.local/state/key-audit/<date>.txt; report $OPS/<self>-key-audit-<date>.log with NEW/GONE lines against the
# previous snapshot. Exit 75 (chore-run notifies, the brief shows it) when anything is new or gone; first run = baseline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
OPS=${OPS:-$HOME/.local/state/ops}
state=${KEY_AUDIT_STATE:-$HOME/.local/state/key-audit}
hosts=${KEY_AUDIT_HOSTS:-micro beast-arch carbon media-center surfboard}
policy=${KEY_AUDIT_POLICY:-$HOME/secrets/tailnet_access.json}
self=$(uname -n); day=$(date +%F)
mkdir -p "$state" "$OPS"
snap=$state/$day.txt out=$OPS/$self-key-audit-$day.log
prev=$(ls "$state"/*.txt 2>/dev/null | grep -v -- "/$day.txt$" | tail -1)

probe='f=~/.ssh/authorized_keys
if [ -f "$f" ]; then ssh-keygen -lf "$f" 2>/dev/null | awk "{\$1=\"\"; sub(/^ /,\"\"); print \"authkey \" \$0}"
  echo "authkeys-file $(sha256sum < "$f" | cut -c1-16)"; else echo "authkeys-file none"; fi
s=$(sudo -n -l 2>/dev/null | sed -n "/may run the following/,\$p" | tail -n +2 | sed "s/^ *//") && [ -n "$s" ] \
  && printf "%s\n" "$s" | sort -u | sed "s/^/sudo /" || echo "sudo unread (needs a password)"
echo "wheel $(getent group wheel | cut -d: -f4)"
getent passwd | awk -F: "\$7 !~ /(nologin|false|sync|shutdown|halt)\$/ {print \"login \" \$1 \" \" \$7}"
ss -Htlnu 2>/dev/null | awk "{print \$1, \$5}" | sort -u'

ignore=$(grep -vE '^[[:space:]]*(#|$)' "$here/ignore" 2>/dev/null | paste -sd'|')
{
for h in $hosts; do
  if [[ $h == "$self" ]]; then r=$(bash -c "$probe" 2>/dev/null)
  else r=$(SSH_AUTH_SOCK= ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "bash -c $(printf %q "$probe")" 2>/dev/null) || r=; fi
  [[ -n $r ]] || { echo "$h unreachable"; continue; }
  while read -r k v; do
    if [[ $k == tcp || $k == udp ]]; then
      [[ $v =~ ^(127\.|\[::1\]|\[::ffff:127\.)|%lo: ]] && continue
      p=${v##*:}; [[ $p =~ ^[0-9]+$ ]] && (( p >= 32768 )) && continue
    fi
    echo "$h $k $v"
  done <<<"$r"
done
if [[ -r $policy ]]; then grep -E '"src"' "$policy" | sed 's/^[[:space:]]*//; s/,$//' | sed "s/^/$self grant /"; else echo "$self grant unread ($policy)"; fi
tailscale status --json 2>/dev/null | jq -r '[.Self] + [.Peer[]] | .[] | "tailnet node \(.HostName) \((.Tags // []) | join(","))"'
} | { if [[ -n $ignore ]]; then grep -vE "$ignore"; else cat; fi; } | sort -u > "$snap"

{
  echo "key audit $(date '+%F %H:%M') from $self: $(wc -l < "$snap") lines ($snap)"
  grep ' unreachable$\| unread' "$snap" | sed 's/^/NOTE    /'
  if [[ -z $prev ]]; then echo "NOTE    first run: this is the baseline, nothing to compare"
  else
    echo "== against $(basename "$prev" .txt)"
    comm -13 "$prev" "$snap" | grep -v ' unreachable$' | sed 's/^/NEW     /'
    comm -23 "$prev" "$snap" | grep -v ' unreachable$' | sed 's/^/GONE    /'
  fi
} > "$out"
cat "$out"
grep -qE '^(NEW|GONE) ' "$out" && exit 75
exit 0
