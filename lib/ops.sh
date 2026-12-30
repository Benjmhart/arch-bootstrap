# lib/ops.sh: the shared helpers for every script that asks Ben for a password or reports to him: tools/fleet (fpush)
# and the one-off scripts Claude writes ($OPS/<host>-<topic>-<date>.sh). ~/.local/lib/ops.sh (dotfiles) links here.
#   . ~/.local/lib/ops.sh || exit 1
# Ben's rules (2026-11-14), every script, always:
#  1. Passwords have fixed names (SECRET_NAMES below) and every prompt uses that name, with what it is for.
#  2. Each password is asked once per run (a NEW one, being set, is typed twice to confirm: new_secret) and reused for every machine and step (ask_secret caches it).
#  3. A wrong password is caught and asked again, where that costs nothing. The login password is checked with
#     unix_chkpwd (pam_unix's own helper: no pam_faillock count, unlimited tries) BEFORE it reaches sudo, whose
#     failures lock it (3 in 15 min). The keyring unlock refuses a wrong one without any lockout too.
#  4. Lines that need Ben stand out: green ok, yellow ATTENTION, red FAILED, each with a fixed prefix
#     (ok / !! / !!!) so `grep '!!'` finds them in the log, colour or not. Emoji for fun, progress bars for waits.

# --- 4. output ------------------------------------------------------------------------------------------------------
_ops_colors() { _G=$'\e[1;32m' _Y=$'\e[1;33m' _R=$'\e[1;31m' _B=$'\e[1;36m' _0=$'\e[0m'; }
if [[ -t 1 || -n ${OPS_COLOR:-} ]]; then _ops_colors; else _G="" _Y="" _R="" _B="" _0=""; fi
step()   { printf '\n%s▶  %s  %s%s\n' "$_B" "$(date +%T)" "$*" "$_0"; }
ok()     { printf '%sok   ✅ %s%s\n' "$_G" "$*" "$_0"; }
note()   { printf '     %s\n' "$*"; }
attn()   { _OPS_ATTN=$*; printf '%s!!   ⚠️  ATTENTION: %s%s\n' "$_Y" "$*" "$_0"; }
fail()   { _OPS_FAIL=$*; printf '%s!!!  ❌ FAILED: %s%s\n' "$_R" "$*" "$_0"; exit 1; }
nogo()   { printf '%s!!!  ❌ NO-GO: %s%s\n' "$_R" "$*" "$_0"; }   # a blocker found by a check that goes on to the next (fail stops)
# finish: 🎉 only when nothing asked for attention (2026-12-16: a move ended 🎉 under "not running after 3 min").
finish() { if [[ -n ${_OPS_ATTN:-} ]]; then printf '\n%s⚠️  %s, BUT: %s%s\n' "$_Y" "$*" "$_OPS_ATTN" "$_0"
           else printf '\n%s🎉 %s%s\n' "$_G" "$*" "$_0"; fi; }
# ops_log NAME: everything from here also goes to $OPS/NAME.log, colours kept (read it with `less -R`).
ops_log() { OPS_LOG=$OPS/$1.log; OPS_COLOR=1; _ops_colors; exec > >(tee -a "$OPS_LOG") 2>&1; step "🦄 start (log: $OPS_LOG)"; _ops_about; _ops_upfront; }
# _ops_about: the script's opening comment (what it does and why), shown before anything is asked (Ben 2026-12-17,
# fleet 75: "it should start with a description of what it's doing and why").
_ops_about() {
  local f=$0 l
  [[ -r $f ]] || return 0
  step "📜 what this does and why"
  while IFS= read -r l; do
    [[ $l == '#!'* ]] && continue
    [[ $l == '#'* ]] || break
    l=${l#\#}; note "${l# }"
  done < "$f"
}
# _ops_upfront: every script asks for its rights at its start, then runs unattended (Ben 2026-12-09, fleet 75: "another
# ops script was waiting to ask for credentials. they all need to get authorization upfront"). It reads the script
# itself: root here (sudo, sudo_login) = the sudo ticket now, kept fresh in the background; ops_root_on = the login
# password, checked now and used on every host later; ask_secret/with_secret NAME = that password now. OPS_UPFRONT=0
# turns it off (a script that calls ops_need itself is fine either way).
_ops_upfront() {
  local f=$0 need=() k code
  [[ ${OPS_UPFRONT:-1} == 1 && -r $f ]] || return 0
  # Only what the code uses: comments don't count (Ben 2026-12-17: "ask only for the credentials it needs"; a comment
  # that said "sudo" cost a password before). ops_check is sudo outside a rehearsal.
  code=$(sed -E -e 's/^[[:space:]]*#.*//' -e 's/[[:space:]]#[[:space:]].*//' "$f")
  # A script that names `ops_need ... login` itself gets sudo from that password: no touch first, then the password too.
  if grep -qE '(^|[;&|({[:space:]])(sudo|sudo_login|ops_check)([[:space:]]|$)' <<<"$code" \
     && ! grep -qE '^[[:space:]]*ops_need(.*[[:space:]])?login([[:space:]]|$)' <<<"$code"; then
    step "🔑 root on $(uname -n): it runs sudo here; asking now, so the rest runs unattended"
    sudo_login || fail "no sudo here: nothing done"
    sudo_keepalive
  fi
  # ops_root_on HOST: one touch per host now starts its root helper (fleet 75 A2); a host named by a variable, or a
  # helper that would not start: the login password up front, as before.
  local hosts=() h
  mapfile -t hosts < <(grep -oE '(^|[^_[:alnum:]])ops_root_on[[:space:]]+[^[:space:]]+' <<<"$code" | awk '{print $NF}' | sort -u)
  if (( ${#hosts[@]} )); then
    step "🔑 root on ${hosts[*]}: asking now, so the rest runs unattended: one touch per machine"
    for h in "${hosts[@]}"; do
      [[ $h =~ ^[a-z0-9.-]+$ ]] && ops_root_helper "$h" || need+=(login)
    done
  fi
  for k in $(grep -oE '(ask_secret|with_secret)[[:space:]]+[a-z]+' <<<"$code" | awk '{print $2}' | sort -u); do
    [[ -n ${SECRET_NAMES[$k]:-} ]] && need+=("$k")
  done
  (( ${#need[@]} )) && { step "🔑 the script uses: $(printf '%s ' "${need[@]}" | xargs -n1 | sort -u | xargs); asking now, so the rest runs unattended"; ops_need "${need[@]}"; }
  _OPS_UPFRONT=1
}

# bar CUR TOTAL [LABEL]: a progress bar redrawn in place on the terminal; the finished bar is printed as a normal line
# (so the log keeps it). Without a terminal (tests, cron) only the finished line appears.
# The line is fitted to the terminal's width each time: a line that wraps can't be redrawn in place (\r only goes back
# to the start of the last row), so each redraw would pile up after the previous one (Ben, 2026-11-14).
bar() {
  local c=$1 n=$2 cols w f a b t s; (( n > 0 )) || n=1; (( c > n )) && c=$n
  cols=$( { stty size </dev/tty | cut -d' ' -f2; } 2>/dev/null ); [[ $cols =~ ^[0-9]+$ ]] && (( cols > 0 )) || cols=${COLUMNS:-80}
  t=" $(( c * 100 / n ))%  $c/$n ${3:-}"
  w=$(( cols - 1 - ${#t} )); (( w > 24 )) && w=24; (( w < 5 )) && w=5
  f=$(( c * w / n )); printf -v a '%*s' "$f" ''; printf -v b '%*s' $(( w - f )) ''
  s="${a// /█}${b// /░}$t"; s=${s:0:cols-1}
  { printf '\r\e[K%s' "$s" >/dev/tty; } 2>/dev/null
  if (( c >= n )); then { printf '\r\e[K' >/dev/tty; } 2>/dev/null; printf '%s📊 %s%s\n' "$_B" "$s" "$_0"; fi
}
# bar_clear: wipe the bar's line before printing something else mid-wait.
bar_clear() { { printf '\r\e[K' >/dev/tty; } 2>/dev/null; }

# ci_idle_wait: call before restarting docker or rebooting a machine with CI runners (beast-arch, surfboard). It
# waits while a job runs here: a GitHub Actions job (Runner.Worker) or a GitLab one (docker container runner-*). A
# docker restart SIGKILLs the job's container 10 s later (exit 137): trstn's tests job on surfboard, 2026-11-14 08:31,
# from $OPS/surfboard-kernel-modules-20261114.sh. ponytail: no lock, so a job picked up between the check and the
# restart can still die; stop the runner services first if that ever bites.
# ci_jobs: the jobs running here now, one per line ("github <pid>" / "gitlab <container>"); empty = idle. Exit 2 when
# docker is here but this user can't list it (a GitLab job could hide there: run it as root). Not in the docker group
# (fleet 85): containers are listed through `sudo -n fleet-docker ci-jobs` (bootstrap.sh), or as root directly.
_ci_containers() {
  if [[ $EUID -eq 0 ]]; then docker ps --format '{{.Names}}' --filter name=^runner-
  else sudo -n "${FLEET_DOCKER:-/usr/local/bin/fleet-docker}" ci-jobs; fi
}
ci_jobs() {
  if command -v docker >/dev/null && ! _ci_containers >/dev/null 2>&1; then return 2; fi
  pgrep -x Runner.Worker | sed 's/^/github /'
  if command -v docker >/dev/null; then { _ci_containers 2>/dev/null || true; } | sed 's/^/gitlab /'; fi
  return 0
}
ci_idle_wait() {
  local waited=0
  if command -v docker >/dev/null && ! _ci_containers >/dev/null 2>&1; then
    fail "ci_idle_wait: can't list docker containers as $USER, so a GitLab job could be missed (run it as root)"; fi
  while [[ -n $(ci_jobs) ]]; do
    (( waited++ )) || attn "a CI job is running on $(uname -n): waiting for it to finish (checked every 10 s)"
    sleep "${CI_IDLE_POLL:-10}"
  done
  (( waited )) && ok "no CI job running on $(uname -n) any more"; return 0
}

# --- 1. the names ---------------------------------------------------------------------------------------------------
declare -A SECRET_NAMES=(
  [login]="login password (user ben: sudo and the keyring; the same on every machine)"
  [disk]="disk passphrase (LUKS, at boot)"
  [pin]="YubiKey PIN (FIDO2)"
  [fleetkey]="fleet key passphrase (fpush's ssh key, ~/.ssh/id_ed25519_fleet)"
  [vault]="KeePassXC master password (Passwords.kdbx)"
  [root]="root password (surfboard, media-center: console emergency shell only)"
  [gitlab]="GitLab API token for the trstn agents (scope api: they retry CI; kept on carbon)"
  [gh_castiron]="GitHub token castiron-pull (Benjmhart/castiron: Actions read, Deployments read/write; media-center)"
  [gitlab_ci]="GitLab token ci-condor (personal access token, scope read_api only; beast-arch)"
  [gh_mlabs]="GitHub token ci-condor for mlabs-haskell (confluence-consist: Actions read, Administration read/write)"
  [kuma]="Uptime Kuma password (user admin, https://status.tail3f0ec6.ts.net; AutoKuma logs in with it)"
  [openrouter]="OpenRouter API key 'bench free-llm' (beast-arch free-llm workbench, opencode)"
  [cloudflare_ai]="Cloudflare API token, template Workers AI (beast-arch free-llm workbench, opencode)"
  [groq]="Groq API key 'bench free-llm' (beast-arch free-llm workbench, opencode; free tier)"
  [nvidia]="NVIDIA build.nvidia.com API key (beast-arch free-llm workbench, opencode; sign-up credits)"
  [gemini]="Google AI Studio Gemini API key (beast-arch free-llm workbench, opencode; free tier)"
  [tskey_ci]="Tailscale auth key for a cloud CI node (admin console > Settings > Keys: one-off, pre-approved, tag:ci; tskey-auth-...)"
  [pve]="Proxmox VE bench root password (web UI https://127.0.0.1:8006, user root, realm Linux PAM; beast-arch hermes bench)"
)
declare -A _SECRET=()

# --- 2. asked once --------------------------------------------------------------------------------------------------
# ask_secret NAME [again]: prints nothing; the secret is in "${_SECRET[NAME]}". Asks only if not already known this run.
# Reads $OPS_SECRET_IN (default the terminal; tools/fleet uses stdin, which its tests feed).
# line_mode [TTY]: Enter ends the line again, and keys typed before the prompt are dropped. No-op on a non-tty.
# 2026-12-07/08: three fpushes hung at the login prompt: pre-flight's tests/bar-fit (ffmpeg) left the tty -icanon -icrnl
# (fixed in bar-fit; this guards against the next program that does it). 2026-12-08 00:43 the next fpush took an Enter
# typed during pre-flight as an empty password and stopped: the input is flushed first.
line_mode() {
  test -t 0 <"${1:-/dev/tty}" 2>/dev/null || return 0
  stty icanon icrnl -inlcr -igncr <"${1:-/dev/tty}" 2>/dev/null || true
  python3 -c 'import termios; termios.tcflush(0, termios.TCIFLUSH)' <"${1:-/dev/tty}" 2>/dev/null || true
}
ask_secret() {
  local n=$1 again=${2:-} s
  [[ -n ${SECRET_NAMES[$n]:-} ]] || fail "ask_secret: unknown password name '$n' (add it to SECRET_NAMES)"
  [[ -n ${_SECRET[$n]:-} && -z $again ]] && return 0
  [[ -n ${_OPS_UPFRONT:-} && -z $again ]] && attn "BUG: this script asks for the ${SECRET_NAMES[$n]%% (*} after ops_need: name it there (fleet 75)"
  line_mode "${OPS_SECRET_IN:-/dev/tty}"
  IFS= read -rsp "🔑 ${again:+(again) }${SECRET_NAMES[$n]}: " s <"${OPS_SECRET_IN:-/dev/tty}"; echo >&2
  _SECRET[$n]=$s
}
# new_secret NAME [FOR]: a password being SET (a new disk, a new key): typed twice, and when the two differ it is asked
# again (empty gives up: exit 3). The result is in "${_SECRET[NAME]}". Without a terminal on $OPS_SECRET_IN (tests),
# one line is read and there is no second entry.
new_secret() {
  local n=$1 for=${2:+ for $2} in=${OPS_SECRET_IN:-/dev/tty} a b
  [[ -n ${SECRET_NAMES[$n]:-} ]] || fail "new_secret: unknown password name '$n' (add it to SECRET_NAMES)"
  if ! test -t 0 <"$in"; then IFS= read -r a <"$in" || true; _SECRET[$n]=$a; [[ -n $a ]] && return 0; return 3; fi
  line_mode "$in"
  while :; do
    IFS= read -rsp "🔑 NEW ${SECRET_NAMES[$n]}$for: " a <"$in"; echo >&2
    [[ -n $a ]] || { attn "no new ${SECRET_NAMES[$n]%% (*} given: skipped"; return 3; }
    IFS= read -rsp "🔑 the same again, to confirm: " b <"$in"; echo >&2
    [[ $a == "$b" ]] && { _SECRET[$n]=$a; return 0; }
    attn "the two entries differ: once more, both times (empty to give up)"
  done
}
forget_secrets() { local k; for k in "${!_SECRET[@]}"; do _SECRET[$k]=""; done; _SECRET=(); }
# The script tells the agent that wrote it how it ended, so Ben never goes back to type "script ran" (52 times on
# beast-arch 2026-09-30..11-27; station-maintenance fleet 56). The agent sets OPS_FROM=<its herdr pane, e.g. w2:pA>
# before ops_log (<machine>:<pane> for an agent on another host); agent-prompt submits it there as a new turn.
# No OPS_FROM, no message.
# ops_agent_pane REPO: the herdr pane of the Claude agent working in ~/projects/REPO on this machine, for OPS_FROM (Ben
# 2026-12-19, fleet-control fleet 39: fpush and fleet-reboot tell the fleet-control agent how they ended). Empty when
# there is none, or when stdin is not a terminal: only a run Ben typed tells an agent (tests, CI and agents' own shells
# have no terminal there). OPS_NO_TELL=1 also keeps it quiet.
ops_agent_pane() {
  [[ -t 0 && -z ${OPS_NO_TELL:-} ]] && command -v herdr >/dev/null || return 0
  herdr agent list 2>/dev/null | jq -r --arg d "$HOME/projects/$1" \
    '[.result.agents[]? | select(.agent == "claude" and .cwd == $d) | .pane_id][0] // empty' 2>/dev/null
}
ops_report() {
  [[ -n ${OPS_FROM:-} && -n ${OPS_LOG:-} && -x ~/.local/bin/agent-prompt ]] || return 0
  local how="finished ok"
  [[ -n ${_OPS_ATTN:-} ]] && how="finished with ATTENTION: $_OPS_ATTN"
  (( $1 != 0 )) && how="FAILED (exit $1)${_OPS_FAIL:+: $_OPS_FAIL}"
  # FLEET_REBOOT_OK: a script's own end is no /loop nudge (a failed fleet-reboot leaves its flag fresh)
  FLEET_REBOOT_OK=1 ~/.local/bin/agent-prompt "$OPS_FROM" "[ops] Ben ran ${OPS_WHAT:-\$OPS/$(basename "$OPS_LOG" .log).sh}: $how. Log: $OPS_LOG" >/dev/null 2>&1 \
    && printf '     ↩ told the agent that wrote this script (%s)\n' "$OPS_FROM"
}
# ops_errand_close RC: a run Ben typed (stdin a terminal) that ends 🎉 takes its own errand off his list: every errand on
# this machine naming this script (its file name) is dropped. ops_report already told the agent, so drop, not done
# (Ben 2026-12-19, station-maintenance: errands 37bf and 5b62 stayed on the list after their scripts ended 🎉).
ops_errand_close() {
  (( $1 == 0 )) && [[ -z ${_OPS_ATTN:-} && -n ${OPS_LOG:-} && -t 0 ]] && command -v errands >/dev/null || return 0
  local n f id; n=$(basename "$OPS_LOG" .log).sh
  for f in "${XDG_STATE_HOME:-$HOME/.local/state}"/errands/*.json; do
    [[ -f $f ]] && grep -qF "$n" "$f" || continue
    id=$(basename "$f" .json)
    errands drop "$id" "its script $n ended 🎉" >/dev/null 2>&1 && printf '     ✔ errand %s is off your list\n' "$id"
  done
}
# app_step HOST URL DONE_IF WHAT: a step Ben must take inside an app after this script (a web UI's button). Printed now
# and filed as an errand at the end of a run Ben typed that did not fail, so it can't be lost (Ben 2026-12-23, fleet 39:
# yes; the 12-13 Google script ended on "then in cal: Install" with no errand behind it). The why names the script
# without .sh, so ops_errand_close of a later run does not drop it.
_OPS_APP=()
app_step() { printf '%s👉  then at %s, in %s: %s%s\n' "${_B:-}" "$1" "$2" "$4" "${_0:-}"; _OPS_APP+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"); }
ops_app_errands() {
  (( $1 == 0 && ${#_OPS_APP[@]} )) && [[ -t 0 ]] && command -v errands >/dev/null || return 0
  local e h u d w
  for e in "${_OPS_APP[@]}"; do
    IFS=$'\t' read -r h u d w <<<"$e"
    if errands add --at "$h" --link "$u" --done-if "$d" --why "the step $(basename "${OPS_LOG:-script}" .log) left for you in the app" "$w" >/dev/null 2>&1
    then printf '     📋 on your errands list: %s\n' "$w"
    else attn "could not file the errand, do it yourself: at $h, $u: $w"; fi
  done
}
# set +e and exit $rc: under a script's set -e, a reporting step that fails here (agent-prompt to a pane that is gone,
# an errand drop) ended a run that had printed 🎉 with exit 1 (media-center 2026-12-24, fleet 39).
# A command that stops the script under set -e (no fail()) gets a FAILED line naming it: the log ended mid-run with
# neither 🎉 nor FAILED, and the agent heard only "exit 1" (micro 2026-12-25, fleet 39: an already-done step's
# `cmp && rm` returned 1 through ops_root_on).
# Ctrl-C reached the EXIT trap as 0: "finished ok", its errand dropped (gc1-starter, 2026-12-26). A script's own INT trap wins.
trap '_OPS_FAIL="stopped with Ctrl-C"; exit 130' INT
trap 'rc=$?; set +e; (( rc )) && [[ -z ${_OPS_FAIL:-} ]] && { _OPS_FAIL="exit $rc at: $BASH_COMMAND"; printf "%s!!!  ❌ FAILED: %s%s\n" "${_R:-}" "$_OPS_FAIL" "${_0:-}"; }; _ops_helpers_stop; forget_secrets; touch_wait_off; ops_report $rc; ops_errand_close $rc; ops_app_errands $rc; exit $rc' EXIT

# --- 3. retry -------------------------------------------------------------------------------------------------------
# with_secret NAME TRIES CMD...: runs CMD with the secret on stdin. CMD exits 3 for "wrong password" (asked again, up to
# TRIES times; 0 = until Ben gives up with an empty answer), 0 for success, anything else for another failure (no retry).
with_secret() {
  local n=$1 tries=$2 i=0 rc; shift 2
  ask_secret "$n"
  while :; do
    [[ -z ${_SECRET[$n]} ]] && { attn "no ${SECRET_NAMES[$n]%% (*} given: skipped"; return 3; }
    printf '%s' "${_SECRET[$n]}" | "$@"; rc=$?
    (( rc != 3 )) && return $rc
    i=$((i + 1))
    if (( tries && i >= tries )); then attn "${SECRET_NAMES[$n]%% (*} refused $i time(s): stopping (its limit, to stay clear of a lockout)"; return 3; fi
    printf '%s!!   %s%s\n' "$_Y" "that ${SECRET_NAMES[$n]%% (*} was not accepted: try again (empty to give up)" "$_0"   # not attn: a typo retried ok is no ATTENTION at the end
    ask_secret "$n" again
  done
}

# --- checks that cost nothing ---------------------------------------------------------------------------------------
# check_login [HOST] (secret on stdin): is it the login password, here or on HOST? Exit 0 yes, 3 no, 1 could not check.
# unix_chkpwd is what pam_unix itself runs; called directly it skips pam_faillock, so a wrong one locks nothing.
check_login() {
  local rc
  if [[ -z ${1:-} || $1 == "$(uname -n)" ]]; then { cat; printf '\0'; } | unix_chkpwd "$USER" nullok
  else { cat; printf '\0'; } | ssh -o BatchMode=yes "$1" 'unix_chkpwd "$USER" nullok'; fi
  rc=$?; (( rc == 0 )) && return 0; (( rc == 7 )) && return 3; return 1
}
# login_ok [HOST]: ask for the login password (once per run) until it checks out. Then "${_SECRET[login]}" is right.
login_ok() { with_secret login 0 check_login "${1:-}"; }
# sudo_login: the checked login password into sudo's ticket here (one try, it is already known to be right).
# Not `sudo -k -v`: with -k, sudo checks the password but does NOT store a ticket, so the next sudo asked again (it timed
# out unseen, or a YubiKey touch answered it; micro 2026-11-15, twice). -k alone first drops any old ticket.
# Run from another machine (`ops HOST` there; Ben 2026-12-04: "ops scripts on one system can be invoked from any other
# system with ssh access, and the yubikey from that system will be used"): `ops` forwards that machine's sudo agent
# (its YubiKey sk keys) and sets OPS_VIA=<that machine>. Then sudo here, and on every host ops_root_on reaches, asks
# for a touch on OPS_VIA instead of a password. Not set: this machine's own key (ops_root_on) or the login password.
OPS_VIA=${OPS_VIA:-}
# _FWD: prints the forwarded agent socket holding a key of ben@$1 (newest first), as zsh's sudo-from finds it: sshd puts
# forwarded agents in ~/.ssh/agent/ (or /tmp/ssh-*), and the shell's own SSH_AUTH_SOCK points at the local agent instead.
# Keys keep the comment of the machine they were made on, so a chain (micro -> beast-arch -> surfboard) still names micro.
_FWD='for s in $(ls -t ~/.ssh/agent/s.*.sshd.* /tmp/ssh-*/agent.* 2>/dev/null); do
  SSH_AUTH_SOCK=$s ssh-add -l 2>/dev/null | grep -q "ben@$1 " && { echo "$s"; exit 0; }; done; exit 1'
# _USE_KEY: point sudo on this machine at that key, as `sudo-from $1` does (pam_rssh reads the link; the pin holds it 10 min).
_USE_KEY="s=\$(sh -c '$_FWD' sh \"\$1\") || { echo \"no forwarded key from \$1 on \$(uname -n)\"; exit 1; }
ln -sfn \"\$s\" ~/.ssh/sudo-agent.sock && printf '%s\\n' \"\$1\" > \"\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}/sudo-agent.pin\""
# ops_key: the agent socket (_KEY_SOCK) and machine (_KEY_HOST) whose YubiKey answers sudo in this run.
# Run here without OPS_VIA: the same machine sudo here picks (arch-bootstrap sudo-u2f-skip; Ben 2026-12-08, fleet 64): a
# `sudo-from HOST` pin under 15 minutes, else the machine Ben last typed at (desk-presence's input-from, < 10 min; it
# links ~/.ssh/sudo-agent.sock to that client's forwarded key), else this one's. No key from there: _KEY_SOCK is empty
# and ops_root_on goes straight to the password.
ops_key() {
  _KEY_HOST=$(uname -n) _KEY_SOCK=${XDG_RUNTIME_DIR:-/run/user/$UID}/ssh-sudo-agent.sock
  if [[ -n $OPS_VIA ]]; then _KEY_SOCK=$(sh -c "$_FWD" sh "$OPS_VIA") && _KEY_HOST=$OPS_VIA; return 0; fi
  local r=${XDG_RUNTIME_DIR:-/run/user/$UID} want l h
  want=$(find "$r/sudo-agent.pin" -mmin -15 -exec cat {} \; 2>/dev/null)
  [[ -z $want ]] && want=$(find "$r/input-from" -mmin -10 -exec cat {} \; 2>/dev/null)
  [[ -z $want || $want == here || $want == "$_KEY_HOST" ]] && return 0
  _KEY_HOST=$want _KEY_SOCK=
  [[ $want == password ]] && return 0
  l=$(readlink ~/.ssh/sudo-agent.sock) && h=$(SSH_AUTH_SOCK=$l ssh-add -l 2>/dev/null | grep -m1 -o 'ben@[^ ]*') &&
    [[ ${h#ben@} == "$want" ]] && _KEY_SOCK=$l
  return 0
}
ops_use_key() { [[ -n $OPS_VIA ]] && sh -c "$_USE_KEY" sh "$OPS_VIA"; }
# _touch_alert KEYHOST TARGET: a touch request Ben can't miss (Ben 2026-12-05: "i missed the trim script when it stopped
# to ask for yubikeys ... i'm not necessarily paying attention"; carbon's sudo timed out). The bell, an urgent desktop
# notification when the key is on this machine, and 🔖 on the pane running the script (clears when he focuses it).
# ponytail: no notification when the key is on another machine (OPS_VIA); micro takes no ssh in, so none is sent there.
# touch_wait_on WHAT / touch_wait_off: the lime %yubikey% block in xmobar (dotfiles yubikey-xmobar; Ben 2026-12-09:
# "can xmobar turn lime green when yubikey needs pressing?") while this script waits for a touch on this machine.
touch_wait_on()  { local d=${XDG_RUNTIME_DIR:-/run/user/$UID}/yubikey-touch; mkdir -p "$d" 2>/dev/null && printf '%s\n' "$1" > "$d/$$"; }
touch_wait_off() { rm -f "${XDG_RUNTIME_DIR:-/run/user/$UID}/yubikey-touch/$$" 2>/dev/null; return 0; }
_touch_alert() {
  [[ $1 == "$(uname -n)" ]] && touch_wait_on "sudo on $2"
  printf '\a'
  [[ $1 == "$(uname -n)" ]] && DISPLAY=${DISPLAY:-:0} notify-send -u critical -t 60000 "🔑 touch the YubiKey" \
    "sudo on $2 (${OPS_LOG:+$(basename "$OPS_LOG" .log)})" >/dev/null 2>&1 &
  [[ -n ${HERDR_PANE_ID:-} ]] && herdr-queues revisit "$HERDR_PANE_ID" on >/dev/null 2>&1 &
  return 0
}
# ssh_fwd HOST SOCK [ssh args...]: ssh -t to HOST forwarding agent SOCK (YubiKey keys only) for sudo there. This OpenSSH
# forwards only when its IdentityAgent is a live agent, and a peer stanza with YubiKey peer keys (micro) says
# `IdentityAgent none`, so ForwardAgent did nothing: scripts sat at "touch the YubiKey" with no blink (Ben 2026-12-07,
# fleet 39). That agent can't simply be the IdentityAgent: its YubiKey keys would be offered first and wait for a touch
# (2026-10-21). So no config file: the peer key alone logs in, SOCK is the IdentityAgent, nothing is added to it.
# Checked from micro to surfboard, beast-arch, media-center: peer key offered, no touch, both YubiKey keys forwarded.
ssh_fwd() {
  local h=$1 s=$2 k=${PEER_KEY:-$HOME/.ssh/id_ed25519_peer}; shift 2
  [[ -f $k ]] || { ssh -t -o ControlPath=none -o ForwardAgent="$s" "$h" "$@"; return; }
  ssh -t -F /dev/null -o HostName="$(ssh -G "$h" | awk '$1 == "hostname" {print $2}')" -o HostKeyAlias="$h" \
    -o IdentitiesOnly=yes -i "$k" -o IdentityAgent="$s" -o ForwardAgent="$s" -o AddKeysToAgent=no -o ControlPath=none \
    "$h" "$@"
}
# ops_root_on HOST 'COMMAND': COMMAND (one string, a shell command line) as root on HOST in ONE sudo: one touch on the
# machine ops_key names, said before it asks. No key reachable from there, or no touch (Ctrl-C, or it times out): the
# login password, asked once per run and piped to sudo -S (Ben 2026-12-08: "always allow us to fall back to a password").
# Exit 97 from the remote side = the touch step failed, nothing ran. Its output shows here.
ops_root_on() {
  local h=$1 c=$2 rc
  if [[ -n ${_OPS_HELPER[$h]:-} ]]; then   # the run's root helper on HOST (ops_root_helper): no touch, no password
    ssh -o BatchMode=yes "$h" "sh -c $(printf '%q' "$_HCALL") sh ${_OPS_HELPER[$h]} $(printf '%s' "$c" | base64 -w0)"
    rc=$?; (( rc == 98 )) || return $rc
    unset "_OPS_HELPER[$h]"; attn "the root helper on $h is gone: asking again"
  fi
  ops_key
  if [[ -n ${_OPS_UPFRONT:-} && -n ${_SECRET[login]:-} ]]; then :   # ops_need has it: no touch mid-run
  elif [[ -S $_KEY_SOCK ]]; then
    printf '%s👉 touch the YubiKey on %s when it blinks (sudo on %s); no touch or Ctrl-C: the login password instead%s\n' \
      "${_Y:-}" "$_KEY_HOST" "$h" "${_0:-}"
    _touch_alert "$_KEY_HOST" "$h"
    ssh_fwd "$h" "$_KEY_SOCK" "sh -c $(printf '%q' "$_USE_KEY") sh $(printf '%q' "$_KEY_HOST") || exit 97
      sudo -v || exit 97; sudo -n sh -c $(printf '%q' "$c")"; rc=$?; touch_wait_off
    (( rc == 97 )) || return $rc
    attn "no YubiKey touch at $_KEY_HOST: sudo on $h with the login password"
  else
    attn "no YubiKey from $_KEY_HOST reachable here ($([[ $_KEY_HOST == password ]] && echo "sudo-from password" || echo "not forwarded")): sudo on $h with the login password"
  fi
  login_ok "$h" || return 3
  printf '%s\n' "${_SECRET[login]}" | ssh_fwd "$h" none "sudo -S -p '' sh -c $(printf '%q' "$c")" 2>&1 |
    grep -v -e '^Pseudo-terminal will not be allocated' -e '^Cannot forward agent socket path "none"'
  return "${PIPESTATUS[1]}"
}

# ops_root_helper HOST (Ben 2026-12-11, fleet 75 "A2"): one touch now (ops_root_on's own key or password fallback)
# starts a root helper on HOST for this run; every later ops_root_on HOST goes through it, unattended. sudo's settings
# stay as they are. The helper reads commands from a FIFO in Ben's runtime dir (mode 700), so any of Ben's processes on
# HOST could reach root while it lives: until the script exits (the EXIT trap stops it), after 10 min with no command,
# or 12 h at most. A command finding it gone falls back to the touch, then the password.
declare -gA _OPS_HELPER=()
_HELPER='d=$1; exec 3<>"$d/req"
while read -t "${OPS_HELPER_IDLE:-600}" -r n b <&3 && [ "$n" != stop ]; do
  c=$(printf %s "$b" | base64 -d); bash -c "$c" >"$d/out.$n" 2>&1 </dev/null; echo $? >"$d/rc.$n.t"; mv "$d/rc.$n.t" "$d/rc.$n"
done; rm -rf "$d"'
# _HCALL DIR B64: as Ben on HOST, one command through the helper; its output streams back, its exit code is ours.
# 98 = no helper (gone, or it did not take the command within 5 s).
_HCALL='d=$1 n=$$; [ -p "$d/req" ] && mkfifo "$d/out.$n" || exit 98
timeout 5 sh -c "printf \"%s %s\\n\" $n $2 >\"$d/req\"" || { rm -f "$d/out.$n"; exit 98; }
cat "$d/out.$n"; i=0; until [ -e "$d/rc.$n" ]; do i=$((i+1)); [ $i -gt 100 ] && exit 98; sleep 0.1; done
rc=$(cat "$d/rc.$n"); rm -f "$d/out.$n" "$d/rc.$n"; exit "$rc"'
ops_root_helper() {
  local h=$1 d
  d=$(ssh -o BatchMode=yes "$h" 'd=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ops-root-'$$'; rm -rf "$d"; mkdir -m 700 "$d" && mkfifo "$d/req" && echo "$d"') || return 1
  ops_root_on "$h" "systemd-run --quiet --collect --unit=ops-root-$$ -p RuntimeMaxSec=12h sh -c $(printf '%q' "$_HELPER") sh $d" || return 1
  _OPS_HELPER[$h]=$d; ok "root on $h for this run (helper, ends with the script)"
}
_ops_helpers_stop() {
  local h; for h in "${!_OPS_HELPER[@]}"; do
    ssh -o BatchMode=yes "$h" "timeout 5 sh -c 'echo stop >\"\$1/req\"' sh ${_OPS_HELPER[$h]}" >/dev/null 2>&1
  done; _OPS_HELPER=()
}

# ops_requires up:HOST | file:PATH | run:CMD ... -- "why": what must already be true before the script touches anything
# (fleet 39, Ben 2026-12-14: a script run out of order must stop cleanly, not half-way). Each failed check is named,
# then it stops with "Nothing done." Call it right after ops_log. up: answers tailscale ping (10 s); file: exists;
# run: a read-only command that exits 0.
ops_requires() {
  local why='' a='' bad=''; local -a reqs=()
  for a; do [[ $a == -- ]] && { why=1; continue; }; if [[ -n $why ]]; then why=$a; else reqs+=("$a"); fi; done
  [[ $why == 1 ]] && why=
  for a in "${reqs[@]}"; do case $a in
    up:*)   tailscale ping -c 1 --timeout 10s "${a#up:}" >/dev/null 2>&1 || { nogo "${a#up:} is not up"; bad=1; } ;;
    file:*) [[ -e ${a#file:} ]] || { nogo "missing ${a#file:}"; bad=1; } ;;
    run:*)  bash -c "${a#run:}" >/dev/null 2>&1 || { nogo "check failed: ${a#run:}"; bad=1; } ;;
    *)      fail "ops_requires: unknown check $a" ;;
  esac; done
  [[ -z $bad ]] || fail "not ready${why:+: $why}. Nothing done."
  ok "ready: ${reqs[*]}"
}

# ops_need [root@HOST|login|NAME]...: everything the script will need, asked at its start, then it runs unattended
# (Ben 2026-12-09, fleet 75: "ask for the rights they need upfront so i don't have to wait on a single pane").
# root@HOST: the login password, checked on HOST (that also proves ssh reaches it); NAME: that password. After it,
# sudo_login and ops_root_on use the password, never a mid-run touch, and a later prompt is flagged as a BUG.
ops_need() {
  local a
  _OPS_UPFRONT=   # its own prompts are the up-front ones, not a BUG
  for a; do case $a in
    root@*) login_ok "${a#root@}" || fail "no login password checked on ${a#root@}" ;;
    login) login_ok || fail "no login password" ;;
    *) ask_secret "$a"; [[ -n ${_SECRET[$a]} ]] || fail "no ${SECRET_NAMES[$a]%% (*} given" ;;
  esac; done
  _OPS_UPFRONT=1
}
# sudo_keepalive: renews this run's sudo ticket every minute until the script ends, so a long run's last sudo still
# works (fpush 2026-12-19 09:20: the Tailnet Lock signing after a 2.5 h apply found the ticket gone; fleet 39).
sudo_keepalive() { ( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null; sleep 60; done ) </dev/null >/dev/null 2>&1 & }
sudo_login() {
  [[ -n ${_OPS_UPFRONT:-} ]] && sudo -n true 2>/dev/null && return 0   # the ticket from the start (fleet 75)
  if [[ -z ${_OPS_UPFRONT:-} ]] && ops_use_key; then   # started from another machine: its key, one touch for the whole run
    sudo -k
    printf '%s👉 touch the YubiKey on %s when it blinks (sudo on %s)%s\n' "${_Y:-}" "$OPS_VIA" "$(uname -n)" "${_0:-}"
    _touch_alert "$OPS_VIA" "$(uname -n)"
    sudo -v && sudo -n true 2>/dev/null; local r=$?; touch_wait_off; return $r
  fi
  # At a terminal: sudo's own PAM first, so a YubiKey touch where Ben sits (sudo-u2f-skip names the machine), its
  # password prompt if no touch comes (Ben 2026-12-11: "fewer password prompts in favor of yubikey touches"). Not when
  # ops_need already holds the password (one ask per run), nor without a terminal (tests, OPS_SECRET_IN).
  if [[ -z ${_SECRET[login]:-} && -t 0 ]]; then
    sudo -k; sudo -v && sudo -n true 2>/dev/null && return 0
  fi
  login_ok || return 3
  sudo -k
  printf '%s\n' "${_SECRET[login]}" | sudo -S -p '' -v 2>/dev/null && sudo -n true 2>/dev/null
}

# keyring_unlock HOST (secret on stdin): unlock HOST's login keyring through gnome-keyring's own D-Bus call (what a
# desktop login does). Exit 0 unlocked (or already was), 3 wrong password, 1 other. No lockout: safe to retry.
# Not `gnome-keyring-daemon --unlock`: that starts a second daemon instead of unlocking the running one (2026-11-14).
_KEYRING_PY='import sys
from gi.repository import Gio, GLib
pw = sys.stdin.buffer.read()
bus = Gio.bus_get_sync(Gio.BusType.SESSION)
S, P, C = "org.freedesktop.secrets", "/org/freedesktop/secrets", "/org/freedesktop/secrets/collection/login"
def call(path, iface, method, args, rtype):
    return bus.call_sync(S, path, iface, method, args, GLib.VariantType(rtype), 0, 10000, None).unpack()
if not call(C, "org.freedesktop.DBus.Properties", "Get", GLib.Variant("(ss)", ("org.freedesktop.Secret.Collection", "Locked")), "(v)")[0]:
    sys.exit(0)
_, session = call(P, "org.freedesktop.Secret.Service", "OpenSession", GLib.Variant("(sv)", ("plain", GLib.Variant("s", ""))), "(vo)")
try:
    call(P, "org.gnome.keyring.InternalUnsupportedGuiltRiddenInterface", "UnlockWithMasterPassword",
         GLib.Variant("(o(oayays))", (C, (session, b"", pw, "text/plain"))), "()")
except GLib.Error as e:
    sys.exit(3 if "invalid" in e.message.lower() else 1)
sys.exit(0)'
keyring_unlock() {
  local h=$1 q
  q=$(printf '%q' "$_KEYRING_PY")
  if [[ $h == "$(uname -n)" ]]; then python3 -c "$_KEYRING_PY"
  else ssh -o BatchMode=yes "$h" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus python3 -c $q"; fi
}
keyring_locked() {  # true / false / ?
  ssh -o BatchMode=yes "$1" 'busctl --user get-property org.freedesktop.secrets /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked 2>/dev/null | cut -d" " -f2' 2>/dev/null || echo "?"
}

# --- 6. rehearsal ---------------------------------------------------------------------------------------------------
# OPS_REHEARSE=1 bash $OPS/x.sh: the agent's own dry run, before the script reaches Ben (Ben 2026-12-10: "agents should
# be allowed to run the rehearsals"; two scripts stopped on bugs on 2026-12-09). No root, no password, no touch, no
# report: sudo, sudo_login, ops_root_on, ops_need, the password asks and ops_do print what they would do and succeed.
# Everything else runs for real as the agent's user. So a script keeps every change inside sudo / ops_root_on / ops_do,
# and its read-only guards outside them; a guard that needs root goes in ops_check (as the user in a rehearsal).
# The log is NAME.rehearse.log; `ops` marks a script ✓ when that log ends in 🎉.
ops_do()    { "$@"; }                                                         # a change as the user (moves, links, rm)
ops_check() { if [[ ${OPS_REHEARSE:-} == 1 ]]; then "$@"; else sudo "$@"; fi; }  # a read-only check that wants root
if [[ ${OPS_REHEARSE:-} == 1 ]]; then
  _rh() { printf '%s     [rehearsal] would %s%s\n' "${_Y:-}" "$*" "${_0:-}"; }
  sudo() { case "$*" in -k|-v|"-n true"|"-n -v"|"-n true "*) return 0 ;; esac; _rh "run as root: $*"; }
  export -f sudo _rh   # child shells (bash -c "sudo ...") get it too
  sudo_login()     { _rh "ask for sudo here"; }
  ops_root_on()    { _rh "run as root on $1: $2"; }
  ops_need()       { _rh "ask up front: $*"; _OPS_UPFRONT=1; }
  ask_secret()     { _SECRET[$1]=rehearsal; }
  new_secret()     { _SECRET[$1]=rehearsal; }
  login_ok()       { return 0; }
  keyring_unlock() { _rh "unlock the keyring on $1"; }
  ops_do()         { _rh "$*"; }
  ops_report()     { :; }
  ops_errand_close() { :; }
  ops_app_errands() { local e; for e in "${_OPS_APP[@]}"; do _rh "file the errand: ${e//$'\t'/ | }"; done; }
  _ops_upfront()   { :; }
  ops_log() { OPS_LOG=$OPS/$1.rehearse.log; : > "$OPS_LOG"; OPS_COLOR=1; _ops_colors; exec > >(tee -a "$OPS_LOG") 2>&1
              step "🎭 rehearsal: no root, no passwords (log: $OPS_LOG)"; _ops_about; }
fi
