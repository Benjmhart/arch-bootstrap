#!/usr/bin/env bash
# try-errands -- on micro, hourly: one errand per program the fleet installed that Ben has never run, at a machine that
# has it, so `errands` on any machine shows "try Widelands on surfboard" (fleet 80; Ben 2026-12-12: "errands that are
# just trying out newly installed or deployed software, including things that have been installed on other machines but
# have never been run"). Read-only on the hosts (ssh, the peer key, like fleet-health); writes only errands and its state.
#
#   program  an explicitly installed package with a .desktop file that shows in menus (apps and games; CLI tools and
#            daemons have none). not-to-try lists the ones that are plumbing, not something to try.
#   ran      on any host, ever: a binary's atime past its birth (relatime: run or read since install; not in an hour
#            when 50+ of /usr/bin were read: that is a scan), a rofi drun launch, the binary as a command in zsh
#            history, an app-*.scope naming it in the user journal (30 days), or running now (its name or a binary's as
#            a path part of a process: apps xmonad starts leave no other trace), or
#            a home dir by its name (~/.config/X, ~/.local/share/X, ~/.X: games from Steam shortcuts). A config the
#            bootstrap writes makes a program look tried: a missed errand, never a wrong one.
#            An upgrade resets atime, so what was once seen run is kept in $st/ran for good.
#   errands  at most $TRY_OPEN (3) open (Ben 2026-12-10: 30+ rows was too many), the newest installed first, at the
#            first host in $TRY_HOSTS that has it, a game (desktop Categories) at surfboard first: the games machine. Seen run: closed here (done). Closed
#            by Ben (done or drop): never filed again.
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
hosts=${TRY_HOSTS:-beast-arch surfboard carbon media-center micro}; max=${TRY_OPEN:-3}
st=${XDG_STATE_HOME:-$HOME/.local/state}/try-errands; mkdir -p "$st"; touch "$st"/{ran,closed,open}
errands=${ERRANDS:-$HOME/.local/bin/errands}
skip=$(grep -vE '^[[:space:]]*(#|$)' "$repo/chores/try-errands/not-to-try" | awk '{print $1}')

# Run on each host by `bash -s`: "pkg<TAB>first-installed<TAB>ran|-<TAB>name<TAB>command<TAB>game 0|1" per program.
probe() { cat <<'P'
scopes=$(journalctl --user -o cat --since -30d 2>/dev/null | grep -o 'app-[^ ]*\.scope' | sort -u)
procs=$(ps -eo args= 2>/dev/null); homes=$(cd ~ && ls -d .config/* .local/share/* .[!.]* 2>/dev/null | sed 's|.*/||; s|^\.||' | tr 'A-Z' 'a-z' | sort -u); drun=$(cat ~/.cache/rofi3.druncache 2>/dev/null); hist=$(cut -d';' -f2- ~/.zsh_history 2>/dev/null | awk '{print ($1=="sudo"?$2:$1)}' | sort -u)
declare -A first; while read -r d p; do [[ -n ${first[$p]:-} ]] || first[$p]=$d; done < <(sed -n 's/^\[\([0-9-]\{10\}\)T[^]]*\] \[ALPM\] installed \([^ ]*\).*/\1 \2/p' /var/log/pacman.log)
# Hours in which 50+ of /usr/bin were read: a bulk reader (a scan through a Wine prefix's z: -> /), not runs (fleet 80, 12-13).
bulk=$(stat -c %X /usr/bin/* 2>/dev/null | awk '{c[int($1/3600)]++} END {for (h in c) if (c[h] >= 50) print h}')
ql=$(pacman -Ql $(pacman -Qqe) 2>/dev/null | awk '$2 ~ /^\/usr\/(share\/applications\/[^\/]+\.desktop|bin\/[^\/]+)$/')
for p in $(awk '$2 ~ /\.desktop$/ {print $1}' <<<"$ql" | sort -u); do
  desk=$(awk -v p="$p" '$1==p && $2 ~ /\.desktop$/ {print $2}' <<<"$ql" | while read -r x; do grep -qiE '^(NoDisplay|Hidden)=true' "$x" || echo "$x"; done)
  [[ -n $desk ]] || continue
  bins=$(awk -v p="$p" '$1==p && $2 ~ /^\/usr\/bin\// {print $2}' <<<"$ql"); ran=-
  for b in $bins; do t=($(stat -c '%X %W' "$b")); (( t[0] > t[1] + 60 )) && ! grep -qxF $((t[0] / 3600)) <<<"$bulk" && ran=atime
    grep -qxF "${b##*/}" <<<"$hist" && ran=zsh; done
  grep -qE "(^|/)(${p//+/\\+}|$(printf '%s|' ${bins//\/usr\/bin\//} | sed 's/[.+]/\\&/g; s/|$//'))( |/|$)" <<<"$procs" && ran=running
  for x in $desk; do grep -qE "^[1-9][0-9]* ${x##*/}$" <<<"$drun" && ran=drun; grep -qF "app-${x##*/}" <<<"$scopes" && ran=scope; done
  x=${desk%%$'\n'*}; name=$(sed -n 's/^Name=//p' "$x" | head -1); cmd=$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$x" | head -1)
  game=0; grep -qE '^Categories=(.*;)?Game(;|$)' "$x" && game=1
  for d in "${p%-bin}" ${bins//\/usr\/bin\//} "${name// /}"; do grep -qxiF "$d" <<<"$homes" && ran=home; done
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$p" "${first[$p]:-0000-00-00}" "$ran" "$name" "${cmd##*/}" "$game"
done
P
}

all=$(for h in $hosts; do
  if [[ $h == "$(uname -n)" ]]; then r=$(probe | bash -s 2>/dev/null)
  else r=$(probe | SSH_AUTH_SOCK= ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" bash -s 2>/dev/null) || { echo "$h: unreachable" >&2; continue; }; fi
  sed "s/^/$h\t/" <<<"$r"
done)
[[ -n $all ]] || { echo "no host answered"; exit 1; }
awk -F'\t' '$4 != "-" {print $2}' <<<"$all" | sort -u - "$st/ran" -o "$st/ran"

# Open errands: seen run -> done; gone (Ben closed it) -> closed for good.
: > "$st/open.new"; n=0; msg=()
while read -r p id; do
  [[ -n $p ]] || continue
  if [[ ! -e ${ERRANDS_DIR:-$HOME/.local/state/errands}/$id.json ]]; then echo "$p" >> "$st/closed"; msg+=("$p: errand $id closed by Ben")
  elif grep -qxF "$p" "$st/ran"; then "$errands" "done" "$id" "seen run" >/dev/null; echo "$p" >> "$st/closed"; msg+=("$p: seen run, errand $id done")
  else echo "$p $id" >> "$st/open.new"; n=$((n+1)); fi
done < "$st/open"
mv "$st/open.new" "$st/open"

# New errands, newest first (by the earliest install anywhere), while fewer than $max are open.
while read -r first p; do
  (( n < max )) || break
  order=$hosts; awk -F'\t' -v p="$p" '$2==p && $7==1 {f=1} END{exit !f}' <<<"$all" && order="surfboard $hosts"
  at=; for h in $order; do awk -F'\t' -v h="$h" -v p="$p" '$1==h && $2==p {f=1} END{exit !f}' <<<"$all" && { at=$h; break; }; done
  IFS=$'\t' read -r _ _ _ _ name cmd _ < <(awk -F'\t' -v h="$at" -v p="$p" '$1==h && $2==p' <<<"$all")
  others=$(awk -F'\t' -v h="$at" -v p="$p" '$2==p && $1!=h {printf "%s ", $1}' <<<"$all")
  how="pick \"$name\" in rofi (mod-p) or run \`$cmd\`"
  [[ $at == surfboard ]] && how="start the games session and pick \"$name\" in Steam (a non-Steam game there), or run \`$cmd\`"
  out=$("$errands" add --at "$at" --no-page --again --task "fleet 80" \
    --why "installed ${first}${others:+, also on ${others% }}, never run on any machine (fleet 80: try what the fleet installed)" \
    --done-if "you have opened $name once and seen what it is (this errand closes itself within the hour after it runs; drop it if you don't want it)" \
    "Try $name on $at: $how. Keep it or say so: \"remove $p\" to the fleet-control agent." 2>&1) || { echo "$p: errands add refused: $out"; continue; }
  id=$(sed -n 's/^errand \([0-9a-f]\{4\}\): .*/\1/p' <<<"$out" | head -1)
  [[ -n $id ]] || { echo "$p: no errand id in: $out"; continue; }
  echo "$p $id" >> "$st/open"; n=$((n+1)); msg+=("$p: errand $id at $at")
done < <(awk -F'\t' '{print $3, $2}' <<<"$all" | sort | awk '!s[$2]++' | sort -r \
  | awk 'NR==FNR {x[$1]; next} !($2 in x)' <(cat "$st/ran" "$st/closed" "$st/open"; printf '%s\n' $skip) -)

untried=$(awk -F'\t' '{print $2}' <<<"$all" | sort -u | grep -vxFf <(cat "$st/ran" <(printf '%s\n' $skip) | sed '/^$/d') | wc -l)
(( ${#msg[@]} )) && printf '%s\n' "${msg[@]}"
echo "$n open; $untried programs never run anywhere"
(( ${#msg[@]} )) && exit 75 || exit 0
