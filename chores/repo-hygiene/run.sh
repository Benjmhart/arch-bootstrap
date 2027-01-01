#!/usr/bin/env bash
# repo-hygiene -- push unpushed commits in ~/projects/* to their upstream, and report what should be tracked
# (station-maintenance beast-arch 134; Ben 2026-11-01: push to GitHub, fpush and pulls bring the machines up to
# date; a report in $OPS that maintenance agents act on). Daily on every machine.
#
# Pushes: every branch with a same-named upstream that is ahead and not behind (after a fetch), never forced, and only when
# the secret scan (gitleaks + tools/secret-scan --paths) finds nothing in the outgoing commits. ~/.dot and ~/secrets are reported, never pushed: they
# move through fpush. On beast-arch it also deletes local branches without an upstream whose every commit is on GitHub or
# GitLab (Ben 2026-12-29), unless checked out, used in the last 14 days or long-lived; the log keeps each one's commit. Writes $OPS/<host>-repo-hygiene-<date>.log. Exit 75 (notify) when something needs a person:
# a push held by the secret scan, a diverged or failed push. REPO_HYGIENE_DRY=1: fetch and report, push nothing.
set -uo pipefail
here=$(dirname "$(readlink -f "$0")")
scan=$here/../../tools/secret-scan
host=$(uname -n)
ops=${OPS:-$HOME/.local/state/ops}; mkdir -p "$ops"
log=$ops/$host-repo-hygiene-$(date +%Y%m%d)${REPO_HYGIENE_DRY:+-dry}.log   # a dry run never overwrites the real one
export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=20" GIT_TERMINAL_PROMPT=0
pushed=0 attention=0 suggest=0
declare -A need=()   # project repo dir -> why, for section 5
declare -A seen=()   # git common dirs whose branches are done: worktrees share them
out() { echo "$*" >> "$log"; }
# on_forge REPO BRANCH: every commit of it is on a GitHub or GitLab remote, as of this run's fetch
on_forge() {
  local r refs=()
  for r in $(git -C "$1" remote); do
    [[ $(git -C "$1" config --get "remote.$r.url") =~ ^[^/]*(//)?([^/@]*@)?(github|gitlab) ]] && refs+=("--remotes=$r")
  done
  (( ${#refs[@]} )) && r=$(git -C "$1" rev-list -1 "refs/heads/$2" --not "${refs[@]}" 2>/dev/null) && [[ -z $r ]]
}
# recent GITDIR BRANCH: committed, moved or checked out (in any worktree) in the last 14 days
recent() {
  local since; since=$(( $(date +%s) - 14 * 86400 ))
  (( $(git --git-dir="$1" log -1 --format=%ct "refs/heads/$2") > since )) && return 0
  (( $(sed -nE '$s/^.*> ([0-9]+) [+-][0-9]{4}.*/\1/p' "$1/logs/refs/heads/$2" 2>/dev/null) + 0 > since )) && return 0
  cat "$1"/logs/HEAD "$1"/worktrees/*/logs/HEAD 2>/dev/null | awk -F'\t' -v s="$since" -v b="$2" '$2 ~ /^checkout: / {
    n = split($1, w, " "); m = split($2, x, " "); if (w[n-1] > s && (x[m] == b || x[m-2] == b)) f = 1 } END { exit !f }'
}
# The push gate: gitleaks for the contents (entropy and keywords: tools/secret-scan's key regex held resume-maker on a
# "...-task-..." slug, station-maintenance fleet, Ben 2026-12-06 "gitleaks for the secret scan"), secret-scan --paths
# for files that must never go out (vaults, ssh keys, browser profiles), which gitleaks does not look for. Without
# gitleaks, the full secret-scan as before. A gitleaks that fails holds the push: never pushed unscanned.
outgoing_secrets() {   # REPO RANGE -> "file: what (n lines)", nothing when clean
  local diff; diff=$(git -C "$1" log -p --no-renames --format= "$2")
  if ! command -v gitleaks >/dev/null; then python3 "$scan" <<< "$diff"; return; fi
  python3 "$scan" --paths <<< "$diff"
  local json err; err=$(mktemp)
  json=$(gitleaks git --no-banner -l error --redact --exit-code 0 -f json -r - --log-opts="$2" "$1" 2>"$err")
  if (( $? )) || [[ -s $err ]]; then echo "gitleaks failed (exit or error output), not pushed unscanned"; rm -f "$err"; return; fi
  rm -f "$err"
  # The fingerprint is what the repo's .gitleaksignore takes when a finding is a false alarm (resume-maker's Gmail
  # thread ids held 196 commits; the CSV of before broke on multi-line commit messages, 2026-12-30).
  python3 -c 'import json, sys
for x in sorted({"%(File)s: gitleaks, line %(StartLine)s, if a false alarm add to .gitleaksignore: %(Fingerprint)s" % f for f in json.load(sys.stdin)}): print(x)' \
    <<< "$json" 2>/dev/null || echo "gitleaks report unreadable, not pushed unscanned"
}
: > "$log"
out "# repo-hygiene $host $(date -Is). PUSHED/HELD/DIVERGED/FAILED = acted on; SUGGEST = for a maintenance agent."

# 1. ~/projects/*: push what is ahead; suggest repos, upstreams, tracking.
for d in "$HOME"/projects/*/; do
  d=${d%/}; p=${d/#$HOME/\~}
  # A folder Ben keeps out of git on purpose carries a .not-a-repo marker (beast-arch 134, 2026-11-11).
  [[ ! -e $d/.git && -e $d/.not-a-repo ]] && continue
  if [[ ! -e $d/.git ]]; then
    out "SUGGEST $p: not a git repository ($(du -sh "$d" 2>/dev/null | cut -f1), last change $(find "$d" -type f -printf '%TY-%Tm-%Td\n' 2>/dev/null | sort | tail -1)) -- make it a repo, or move it out of ~/projects"
    (( suggest++ )); continue
  fi
  g=(git -C "$d")
  # Worktrees of one repo share its branches: fetch and report those once (2026-12-28: dungeon-smash's, some 30 times).
  c=$("${g[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); c=${c:-$d}
  fetched=1
  [[ -n ${seen[$c]:-} ]] || timeout 120 "${g[@]}" fetch -q --all --prune 2>/dev/null || { fetched=; out "FETCH-FAILED $p: fetch failed (no network, or a key that needs a person)"; }
  # station-maintenance only: fast-forward the clone, because every agent reads decisions.md and the task files from
  # it (station-maintenance fleet 53; carbon's was 8 days stale 2026-11-27). Never the system repos (they move
  # through fpush) and never a project repo (its agent's). A dirty or diverged tree is left alone: git refuses.
  if [[ ${d##*/} == station-maintenance && -z ${REPO_HYGIENE_DRY:-} ]]; then
    was=$("${g[@]}" rev-parse --short HEAD)
    "${g[@]}" merge -q --ff-only '@{u}' >/dev/null 2>&1
    now=$("${g[@]}" rev-parse --short HEAD)
    [[ $was != "$now" ]] && out "PULLED $p: $was -> $now"
  fi
  while read -r b wt u; do
    if [[ -z $u ]]; then
      if [[ -n $fetched ]] && on_forge "$d" "$b"; then   # nothing of it is only here: no line, and off beast-arch once unused
        [[ $host == "${REPO_HYGIENE_DELETE_ON:-beast-arch}" && $wt == - ]] || continue
        case $b in main|master|dev|develop|staging|production|trunk) continue ;; esac
        recent "$c" "$b" && continue
        sha=$("${g[@]}" rev-parse "refs/heads/$b")
        if [[ -n ${REPO_HYGIENE_DRY:-} ]]; then out "WOULD-DELETE $p: branch $b ($sha)"
        elif err=$("${g[@]}" branch -q -D -- "$b" 2>&1); then out "DELETED $p: branch $b, all of it on the remote; back with: git -C $p branch $b $sha"
        else out "SUGGEST $p: branch $b could not be deleted: ${err//$'\n'/ }"; (( suggest++ )); fi
        continue
      fi
      out "SUGGEST $p: branch $b has no upstream -- push it to GitHub (git push -u origin $b) or delete it"; (( suggest++ )); continue
    fi
    read -r ahead behind < <("${g[@]}" rev-list --left-right --count "$b...$u" 2>/dev/null) || continue
    (( ahead )) || continue
    if (( behind )); then out "DIVERGED $p: $b is $ahead ahead, $behind behind $u -- rebase or merge, then push"; (( attention++ )); need[$d]+="$b diverged from $u; "; continue; fi
    hits=$(outgoing_secrets "$d" "$u..$b")
    if [[ -n $hits ]]; then out "HELD $p: $b not pushed, the secret scan flagged: ${hits//$'\n'/; }"; (( attention++ )); continue; fi
    remote=${u%%/*}
    # only a branch into its own name: story/6.27 tracking origin/staging pushed unreviewed work into staging (2026-11-30)
    if [[ ${u#*/} != "$b" ]]; then out "SUGGEST $p: $b ($ahead commit(s)) tracks $u, a different branch -- not pushed; its agent pushes it to origin/$b or merges by the repo's convention"; (( suggest++ )); continue; fi
    if [[ -n ${REPO_HYGIENE_DRY:-} ]]; then out "WOULD-PUSH $p: $b ($ahead commit(s)) -> $u"; continue; fi
    if err=$(timeout 120 "${g[@]}" push -q "$remote" "refs/heads/$b:refs/heads/${u#*/}" 2>&1); then
      out "PUSHED $p: $b ($ahead commit(s)) -> $u, now $("${g[@]}" rev-parse --short "$b")"; (( pushed++ ))
    else out "FAILED $p: push of $b -> $u: ${err//$'\n'/ }"; (( attention++ )); fi
  done < <([[ -n ${seen[$c]:-} ]] || "${g[@]}" for-each-ref --format='%(refname:short) %(if)%(worktreepath)%(then)used%(else)-%(end) %(upstream:short)' refs/heads)
  seen[$c]=1
  # git status, not `ls-files -o --directory`: that lists a directory whose only files are ignored (station-maintenance
  # .claude/ holding the ignored scheduled_tasks.lock, flagged 2026-11-11).
  untracked=$("${g[@]}" status --porcelain -unormal | sed -n 's/^?? //p' | while IFS= read -r p_; do
    # Claude Code's Bash sandbox leaves placeholders while a command runs: empty files under .claude/, .mcp.json as a
    # /dev/null node (herdr-queues, 2026-12-26). Only those two, and only with nothing real in them.
    case $p_ in .claude/|.mcp.json) [[ -n $(find "$d/$p_" \( -type f -size +0 -o -type l \) -print -quit 2>/dev/null) ]] || continue ;; esac
    printf '%s\n' "$p_"; done)
  n=$(grep -c . <<<"$untracked")
  (( n )) && { out "SUGGEST $p: $n untracked path(s), not ignored -- track or .gitignore: $(head -5 <<<"$untracked" | tr '\n' ' ')"; (( suggest++ )); need[$d]+="$n untracked path(s); "; }
  n=$("${g[@]}" status --porcelain -uno | wc -l)
  (( n )) && { out "SUGGEST $p: $n tracked file(s) changed, not committed -- commit or discard: $("${g[@]}" status --porcelain -uno | head -5 | cut -c4- | tr '\n' ' ')"; (( suggest++ )); need[$d]+="$n changed file(s) not committed; "; }
done

# 2. The system repos: report only (fpush moves them).
for spec in "dotfiles:git --git-dir=$HOME/.dot --work-tree=$HOME" "secrets:git -C $HOME/secrets"; do
  name=${spec%%:*}; read -r -a g <<<"${spec#*:}"
  "${g[@]}" rev-parse -q --git-dir >/dev/null 2>&1 || continue
  ahead=$("${g[@]}" rev-list --count '@{u}..HEAD' 2>/dev/null || echo "?")
  dirty=$("${g[@]}" status --porcelain -uno 2>/dev/null | wc -l)
  [[ $ahead == 0 && $dirty == 0 ]] || { out "SUGGEST $name: $ahead unpushed commit(s), $dirty changed file(s) -- not pushed here; commit/push by hand or let fpush carry it: $("${g[@]}" status --porcelain -uno | head -5 | cut -c4- | tr '\n' ' ')"; (( suggest++ )); }
done

# 3. Config and scripts the dotfiles do not track, changed in the last 14 days (small text only: caches and
#    browser profiles are big or binary).
dot=(git -C "$HOME" --git-dir="$HOME/.dot" --work-tree="$HOME")
if "${dot[@]}" rev-parse -q --git-dir >/dev/null 2>&1; then
  while read -r f; do
    rel=${f#"$HOME"/}
    [[ -n $("${dot[@]}" ls-files -- "$rel" | head -1) ]] && continue
    # fpush leaves ~/.dot detached at the approved commit, so a file pushed since is in origin/master, not the index.
    [[ -n $("${dot[@]}" ls-tree --name-only origin/master -- "$rel" 2>/dev/null | head -1) ]] && continue
    [[ -L $f && $(readlink -f "$f") == "$HOME"/.local/share/* ]] && continue   # a link into an install (uv tool, plugin)
    [[ -d $f ]] && (( $(du -s "$f" | cut -f1) > 1024 )) && continue
    [[ -f $f ]] && ! grep -Iq . "$f" 2>/dev/null && continue
    # secret-scan reads a diff: present the files as added lines, so a token here turns the advice around.
    if [[ -n $(find "$f" -type f -size -256k -print0 2>/dev/null | xargs -0r awk 'FNR == 1 { print "+++ b/" FILENAME } { print "+" $0 }' 2>/dev/null | python3 "$scan") ]]; then
      out "SUGGEST ~/$rel: changed in the last 14 days, holds credentials (secret scan) -- do NOT add to the dotfiles; secrets repo or vault if it must be kept"
    else out "SUGGEST ~/$rel: changed in the last 14 days, not in the dotfiles -- track it, or note why not"; fi
    (( suggest++ ))
  # Not dotfiles, by decision (2026-11-10, station-maintenance fleet): dconf = the binary gsettings db that
  # theme-gsettings writes every fpush; QtProject.conf = Qt's file-dialog history; procps = toprc only (often empty).
  # Also not (2026-11-16, beast-arch): written by their programs, not by hand -- mimeapps.list (the bootstrap's
  # xdg-mime / xdg-settings), BraveSoftware / microsoft-edge / opera (only Claude Code's browser-extension host
  # manifest), autostart (inert here: .xinitrc starts things, nothing starts xdg-desktop-autostart.target), godot
  # (editor state), herdr-auto-title (runtime state), .keymapp (Keymapp's sqlite), streamdeck-ui (window geometry),
  # tailscale (its own known_hosts); pi and youtube-sync (links into an install / a repo). mlabs holds credentials:
  # the work repos' business, never dotfiles.
  # Also not (2026-11-29, beast-arch 134): voxl (this machine's own password, made at first start), antigravity (agy's
  # sign-in), zoom* (Zoom's own state), io.datasette.llm (llm's plugin state), agent-upgrade (its setup writes env with
  # this machine's herdr socket), parsedmarc (a uv tool link), __pycache__ (Python's bytecode cache).
  # Also not (2026-12-05, beast-arch 134): io.zsa.keymapp (Keymapp's own state), kew (kewrc is kew's generated default;
  # its settings live in kewstaterc), pueue (pueue.yml is its written defaults), .wrangler (wrangler's cache and sign-in),
  # decide (its browsers file is written by bootstrap.sh); links into ~/.local/share (uv tools, agent-decide) are skipped above. ci-condor, gitlab,
  # rclone, castiron-pull and elevenlabs hold credentials (CI and GitHub tokens, the backup remotes, an API key): their
  # owners keep them, never the dotfiles.
  done < <(find "$HOME/.config" "$HOME/bin" "$HOME/.local/bin" -mindepth 1 -maxdepth 1 -mtime -14 \
             -not -name '*.lock' -not -name '*.log' -not -name '*.sock' \
             -not -name dconf -not -name QtProject.conf -not -name procps \
             -not -name mimeapps.list -not -name BraveSoftware -not -name microsoft-edge -not -name opera \
             -not -name autostart -not -name godot -not -name herdr-auto-title -not -name .keymapp \
             -not -name streamdeck-ui -not -name tailscale -not -name pi -not -name youtube-sync \
             -not -name mlabs -not -name voxl -not -name antigravity -not -name 'zoom*' \
             -not -name io.datasette.llm -not -name agent-upgrade -not -name parsedmarc \
             -not -name __pycache__ -not -name io.zsa.keymapp -not -name kew -not -name pueue -not -name .wrangler -not -name decide \
             -not -name ci-condor -not -name gitlab -not -name rclone -not -name castiron-pull -not -name elevenlabs \
             2>/dev/null | sort)
fi

# 4. Loose files in ~ (scratch belongs in $OPS, work in a repo).
while read -r f; do
  out "SUGGEST ~/${f#"$HOME"/}: loose file in ~ -- into a repo, \$OPS, or delete"; (( suggest++ ))
done < <(find "$HOME" -mindepth 1 -maxdepth 1 -type f -not -name '.*' 2>/dev/null | sort)

# 5. Ask the repo's own agent to clean up (station-maintenance fleet 13, Ben 2026-11-08). For each project repo above
#    with work left, an IDLE Claude agent in herdr whose cwd is that repo gets one prompt (agent-prompt: the text plus
#    Alt+Enter, which submits in Ben's keybindings). A busy agent, or a repo with none, gets it in its inbox instead.
prompted=0
hb=$HOME/.local/bin
if (( ${#need[@]} )) && [[ -x $hb/herdr && -x $hb/agent-prompt ]] && agents=$(PATH=$hb:$PATH herdr agent list 2>/dev/null); then
  for d in "${!need[@]}"; do
    pane=$(python3 -c '
import json, sys
d = sys.argv[1]
for a in json.loads(sys.stdin.read())["result"]["agents"]:
    if a.get("agent") == "claude" and a.get("cwd") == d and a.get("agent_status") in ("idle", "done"):
        print(a["pane_id"]); break' "$d" <<<"$agents" 2>/dev/null)
    msg="From the repo-hygiene chore on $host ($(date +%F)): this repo (${d/#$HOME/\~}) has work not committed or pushed: ${need[$d]}Please commit what belongs in the repo, .gitignore what does not (never commit secrets, credentials or personal documents), and push by this repo's own convention. Reply in one line: what you committed and pushed, and anything you left and why. Details: $log"
    if [[ -z $pane ]]; then   # busy or no agent: its inbox, read when its turn ends (Stop hook) or at its next start
      cd_=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir)
      # a submodule's worktree (rodsim-hardening: trstn-meta/.git/modules/rodsim) belongs to the superproject's agent;
      # dirname alone named it "modules", an inbox nobody reads (2026-12-25)
      case $cd_ in */.git/modules/*) top=${cd_%%/.git/modules/*} ;; *) top=$(dirname "$cd_") ;; esac
      sp=$(git -C "$top" rev-parse --show-superproject-working-tree 2>/dev/null)   # trstn-meta/trstn-visualizer/.git
      r=$(basename "${sp:-$top}"); ib=$HOME/projects/station-maintenance/bin/inbox   # (Ben 2026-11-30: "we can nudge agents who are not idle")
      [[ -x $ib ]] || continue
      # a system repo's own work tree (secrets-dev, ab-algo, arch-bootstrap-dev) has no agent of that name: its system
      # repo's mailbox, which station-maintenance reads at every start (dead "unread" bounce, 2026-12-23)
      case $r in secrets-*) r=secrets ;; arch-bootstrap-*|ab-*) r=arch-bootstrap ;; dotfiles-*) r=dotfiles ;; esac
      "$ib" list "$r" 2>/dev/null | grep -q 'repo-hygiene' && continue   # one pending nudge at a time
      if [[ -n ${REPO_HYGIENE_DRY:-} ]]; then out "WOULD-INBOX ${d/#$HOME/\~} -> $r"; continue; fi
      # Sent from station-maintenance, which owns this chore (beast-arch 134): from $HOME the sender was "ben", a mailbox
      # no agent reads, so "unread" notices about a repo with no Claude agent (google-automation is agy) went nowhere
      # and the nudges sat 8 days (Ben 2026-12-09: "messages shouldn't be allowed to go stale like this").
      if err=$(cd "$HOME/projects/station-maintenance" && "$ib" send --to "$r@$host" --sha "$(git -C "$d" rev-parse --short HEAD)" --subject "repo-hygiene: uncommitted or unpushed work ($(date +%F))" <<<"$msg" 2>&1 >/dev/null)
      then out "INBOX ${d/#$HOME/\~}: nudge sent"; (( prompted++ ))
      # a repo whose agent Ben retired (inbox RETIRED) takes no mail: not a failure (contextify, nightly to 2027-01-01)
      elif [[ $err != *"agent is discontinued"* ]]; then out "INBOX-FAILED ${d/#$HOME/\~}: ${err//$'\n'/ }"; fi
      continue
    fi
    if [[ -n ${REPO_HYGIENE_DRY:-} ]]; then out "WOULD-PROMPT ${d/#$HOME/\~}: agent $pane"; continue; fi
    if r=$(PATH=$hb:$PATH agent-prompt "$pane" "$msg" 2>&1); then out "PROMPTED ${d/#$HOME/\~}: agent $pane ($r)"; (( prompted++ ))
    else out "PROMPT-FAILED ${d/#$HOME/\~}: agent $pane: ${r//$'\n'/ }"; fi
  done
fi

# 6. The agent inbox (station-maintenance fleet 27): senders told at 3 days unread, ESCALATE lines at 7 for Ben.
#    Not on micro, which runs no station-maintenance code and takes no mail.
inbox=$HOME/projects/station-maintenance/bin/inbox
if [[ $host != micro && -x $inbox ]] && grep -q cmd_escalate "$inbox"; then
  if [[ -n ${REPO_HYGIENE_DRY:-} ]]; then "$inbox" stale --days 7 >> "$log" 2>&1
  else
    "$inbox" escalate >> "$log" 2>&1; rc=$?
    (( rc == 75 )) && (( attention++ ))
    (( rc != 0 && rc != 75 )) && { out "FAILED inbox escalate exited $rc"; (( attention++ )); }
  fi
fi

summary="$pushed pushed, $prompted agent(s) prompted, $attention need a person, $suggest suggestion(s) -- $log"
out "# $summary"
echo "$summary"
(( attention )) && exit 75
exit 0
