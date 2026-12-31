#!/usr/bin/env bash
#
# bootstrap.sh -- rebuild a workstation's USER-SPACE environment on top of an Arch
# install that already boots and has working hardware.
#
# Scope:
#   IN  -- user applications, language toolchains, CLI tooling, fonts, dotfiles,
#          secrets checkout, systemd USER units, the WM session.
#   OUT -- kernel, base, microcode, GPU drivers, firmware, bootloader, device-specific
#          networking. Stage 15 DETECTS those and reports; it never blindly installs
#          them, because replaying one machine's driver set onto another is how you
#          break a working graphics stack.
#
# Assumes: Arch is installed, boots, has network and a real (non-root) user account.
# Does NOT do: partitioning, bootloader, user creation, or entering any secret.
#
# CONFIGURATION -- this script ships with NO personal data in it. Remotes and paths
# come from bootstrap.conf (see bootstrap.conf.example). On first run, stage 00 will
# offer to create that file interactively.
#
# Usage:
#   ./bootstrap.sh --list                 show stages and their completion state
#   ./bootstrap.sh --changed              done stages whose code changed since they last ran (fleet-apply runs them)
#   ./bootstrap.sh                        run every incomplete stage in order
#   ./bootstrap.sh --resume               same, but silently skip completed stages
#   ./bootstrap.sh --only dotfiles,xmonad run just those (ignores completion state)
#   ./bootstrap.sh --skip xmonad          run everything except those
#   ./bootstrap.sh --redo packages        clear a stage's completion mark and re-run
#   ./bootstrap.sh --dry-run              print what would happen, change nothing
#   ./bootstrap.sh --yes                  assume yes for optional prompts
#   ./bootstrap.sh --reset-state          forget all completion marks
#
# RESUMABLE vs IDEMPOTENT -- two different properties, and this script has both.
#
#   Resumable: completion is recorded per-stage, so you can Ctrl-C out to another
#   TTY, do something by hand, and re-run -- finished stages will not repeat.
#
#   Idempotent: a full run against an already-provisioned machine changes NOTHING.
#   Every stage checks the state of the world before acting, reports `ok` when it
#   was already correct, and `did` only when it changed something. The run ends
#   with a count of the `did` lines, so "nothing happened" is a fact you read off
#   the last line rather than one you infer.
#
# That second property is what makes it safe to re-run as a routine check that the
# script still reproduces the machine. Packages: with a `repo-date` file (pinned, the fleet's
# way since 2026-10-09) every run moves the machine to exactly that day's package versions from
# the Arch Linux Archive, and nothing newer; the date moves only by a reviewed commit (`fleet
# push`). Without one, a re-run does NOT upgrade: packages are installed only when missing.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# --------------------------------------------------------------------------- config

# Defaults. Everything here is overridable by bootstrap.conf or the environment.
# NOTE: these are deliberately generic -- no usernames, hosts, or repo names.
DOTFILES_REMOTE="${DOTFILES_REMOTE:-}"          # e.g. git@github.com:you/dotfiles.git
SECRETS_REMOTE="${SECRETS_REMOTE:-}"            # optional; leave empty to skip stage 35
DOTFILES_DIR="${DOTFILES_DIR:-$HOME/.dot}"      # bare repo location
SECRETS_DIR="${SECRETS_DIR:-$HOME/secrets}"
WALLPAPERS_REMOTE="${WALLPAPERS_REMOTE:-}"      # optional; the .xinitrc wallpaper source
WALLPAPERS_DIR="${WALLPAPERS_DIR:-$HOME/projects/wallpapers}"
XMONAD_DIR="${XMONAD_DIR:-$HOME/.xmonad}"
OBSIDIAN_VAULT="${OBSIDIAN_VAULT:-}"            # optional; leave empty to skip obsidian
NODE_MAJOR="${NODE_MAJOR:-24}"
KEYXFER_URL="${KEYXFER_URL:-}"                  # optional SSH key-transfer helper binary
CONFIG_HOME_OVERRIDE="${CONFIG_HOME_OVERRIDE:-}" # set if you use a non-standard XDG dir
LOGIN_SHELL="${LOGIN_SHELL:-zsh}"
# 1 = bootstrap.conf is a copy of $SECRETS_DIR/arch-bootstrap/bootstrap.conf,
# adopted as soon as stage 05 can clone the secrets repo. Set by answering only
# the first question on a fresh run. See adopt_config_from_secrets.
CONFIG_FROM_SECRETS="${CONFIG_FROM_SECRETS:-0}"

# sshd. Enabling the daemon is not the same as configuring it, and the config is
# the part that is machine-specific -- so it is parameterised here rather than
# baked in. Both are optional and both default to something safe.
#
# SSHD_LISTEN_ADDRESS defaults to EMPTY, meaning "listen on every interface",
# which is sshd's own default. Do NOT put an address here as a convenience: a
# ListenAddress that does not exist on the machine makes sshd fail to bind, and
# on a headless box that is unrecoverable without console access. Set it only
# when you mean it -- typically to a VPN address, so the host is reachable over
# the tailnet and nowhere else. If you do, stage 60 also writes a systemd drop-in
# ordering sshd after tailscaled, because the address does not exist until the
# interface is up.
#
# The special value `tailscale` means "this machine's own tailnet IPv4, read when
# stage 60 runs". It is what lets ONE bootstrap.conf (the copy in the secrets repo)
# serve every machine, and it follows a node that re-registers and gets a new
# address -- on the next `--redo services`, not by itself. If tailscale has no
# address yet, sshd is left on every interface and the run says so.
SSHD_LISTEN_ADDRESS="${SSHD_LISTEN_ADDRESS:-}"   # an address, `tailscale`, or empty = all interfaces
SSHD_ALLOW_USERS="${SSHD_ALLOW_USERS:-$USER}"    # empty disables the AllowUsers restriction

# Your other machines, by tailnet name (space-separated; this machine is skipped).
# Stage 60 writes a ~/.ssh/config stanza for each, pointing at its MagicDNS FQDN,
# so `ssh carbon` and `herdr --remote carbon` follow the node through address
# changes with no IP written down anywhere. Empty = write nothing.
SSH_PEERS="${SSH_PEERS:-}"
# Stage 75 (tailnet): may the peers' keys (secrets ssh/pubkeys/<peer>.pub) go into THIS machine's
# authorized_keys? "ask" prompts per peer, "no" never adds any. Set "no" on a host that must
# not be reachable (micro, an outbound-only recovery box).
AUTHORIZE_PEERS="${AUTHORIZE_PEERS:-ask}"
# Machines with outbound ssh that get a Host block (pinned host keys) for every cloud box recorded in secrets
# cloud-box/ (tools/cloud-box; stage 60). Ben 2026-11-05: beast-arch, carbon and micro -- never the inbound-only ones.
CLOUD_BOX_CLIENTS="${CLOUD_BOX_CLIENTS:-beast-arch carbon micro}"
# Wifi regulatory country for wireless-regdb (two letters, or 00 = world). See set_wireless_regdom.
WIRELESS_REGDOM="${WIRELESS_REGDOM:-00}"
# This machine's own key for ssh to the peers (stage 75 generates it; never copied
# between machines). The GitHub key stays separate.
PEER_KEY="${PEER_KEY:-$HOME/.ssh/id_ed25519_peer}"
# GitHub repos ("owner/repo ...") this machine pushes to with per-repo deploy keys instead
# of a key on the GitHub account (stage 75, tools/deploy-keys). Set on micro and
# media-center, so neither can reach anything else on the account. Empty = account key.
DEPLOY_REPOS="${DEPLOY_REPOS:-}"
# Project repos to clone into ~/projects/<name> (stage 35): git SSH URLs, space-separated. A
# gitlab.com URL also pins GitLab's host key and needs this machine's account key on GitLab
# (carbon: git@gitlab.com:bhdotrope/trstn-meta.git, which holds trstn as a submodule). Empty = clone nothing.
PROJECT_REPOS="${PROJECT_REPOS:-}"
# Packages the packages stage's `pacman -Syu` must not upgrade, comma-separated (pacman
# --ignore). For holding a kernel inside a test window: beast-arch task 1's RAM watch. Set
# from a machine's ~/.config/fleet/hold (`ignore-pkgs:`) by tools/fleet-apply. Empty = none.
PACMAN_IGNORE="${PACMAN_IGNORE:-}"

# Chores to enable on this machine: names of directories under chores/, each with a
# chore-NAME.timer. See chores/chore-run for the protocol. low-disk, virus-scan (beast-arch 129), repo-hygiene (134),
# clipboard-wipe (145), build-prune (fleet 47) and backup (beast-arch 92) are on everywhere and fleet-due on micro, whatever this says (beast-arch 76);
# the rest are opt-in.
CHORES="${CHORES:-}"

# CastIron, Ben's media server (station-maintenance media-center 7; Ben 2026-11-06), run as a system service beside
# media-system's castbox, which it does not touch: step 1 "Run alongside" of castiron's docs/runbooks/prototype-cutover.md.
# Built from this commit (cloned with the host's castiron deploy key) and moved only by a reviewed commit here. The
# import, device designation and the cut-over are Ben's runbook steps, never this script's (setup_castiron).
CASTIRON_HOSTS="${CASTIRON_HOSTS:-media-center}"
CASTIRON_COMMIT="${CASTIRON_COMMIT:-c0fdb46b73bea66832b9bc206be3a9909c17fe8f}"   # staging "9.5: Parity Sign-off", 2026-11-05, CI green

# /tmp: RAM or disk. systemd's static tmp.mount makes /tmp a tmpfs at size=50% of
# RAM, which is an UNBOUNDED claim on memory that no quota limits -- on a 32 GiB
# box that is a 16 GiB ceiling one runaway `dd` can reach. Setting this to `true`
# masks the unit so /tmp is a plain directory on the root filesystem.
#
# `false` leaves systemd's default alone, and that is the right answer more often
# than it looks: a tmpfs /tmp is faster, it self-cleans at every boot, and on a
# machine with plenty of RAM relative to its workload the ceiling never matters.
# Decide per machine -- a memory-tight desktop and a headless server want
# different answers.
#
# TWO THINGS THIS DOES NOT DO, both learned the expensive way on beast-arch:
#   - It does NOT take effect until the next boot. The tmpfs that is mounted now
#     stays mounted; masking only stops it coming back. Anything verifying this
#     before a reboot is verifying nothing.
#   - It does NOT touch /dev/shm, which is also tmpfs and must stay that way --
#     POSIX shared memory is what it is for. If you use nix, its
#     `sandbox-dev-shm-size` is a separate 50%-of-RAM claim per build sandbox and
#     this setting does not bound it.
TMP_ON_DISK="${TMP_ON_DISK:-false}"              # true = mask tmp.mount so /tmp is on disk

# Disk swap, encrypted with a fresh random key at every boot (nothing to manage,
# contents unrecoverable after power-off; the cost is no hibernation). The value is
# the swap partition's PARTUUID -- `lsblk -no PARTUUID /dev/sdXN` -- NOT its
# filesystem UUID: the random-key layer reformats the partition every boot, so the
# swap UUID and label are gone after the first one. Stage 60 refuses a partition
# that is not currently `swap`, because whatever this names is overwritten. Sits at
# pri=10, behind zram's 100, so it only takes overflow. Empty = no disk swap.
SWAP_PARTUUID="${SWAP_PARTUUID:-}"

# USB media drives (profile media-center). Space-separated
# name:fs-UUID:fstype entries -- `lsblk -no UUID,FSTYPE /dev/sdXN` -- each mounted at
# /srv/media/<name> on first access. Use ntfs3 (the kernel driver) for NTFS, not ntfs.
# Empty = none.
MEDIA_DRIVES="${MEDIA_DRIVES:-}"
# Dual boot with a BIOS/MBR Windows (surfboard): the UUID of the NTFS partition holding bootmgr ("System Reserved").
# setup_boot adds a GRUB "Windows" entry and GRUB_DEFAULT=saved, so `sudo grub-reboot Windows` boots it once
# and the next boot is Arch again. Empty = no Windows entry.
WINDOWS_BOOT_UUID="${WINDOWS_BOOT_UUID:-}"

# earlyoom acts only when available RAM AND free swap are BOTH under threshold, so
# adding disk swap without raising -s means it waits until most of that swap has
# been thrashed through. Written verbatim to /etc/default/earlyoom. Empty = leave
# the packaged file alone.
EARLYOOM_ARGS="${EARLYOOM_ARGS:-}"

# ClamAV on-access scanning of ~/Downloads, ~/Desktop, ~/Documents (clamd + clamonacc; Cyber Essentials A8.2, beast-arch 131). "no" turns it off
# for the host; lean and media-center hosts never get it (clamd holds ~1.5 GB of signatures resident).
CLAMAV_ONACCESS="${CLAMAV_ONACCESS:-yes}"

# Used as the Obsidian sync device name, so the version history says which
# machine a change came from. `hostname` is not installed everywhere (it is in
# inetutils, which is not in the package list); `uname -n` always is.
HOSTNAME_SHORT="${HOSTNAME:-$(uname -n)}"

# ~/.ssh is deliberately NOT tracked in a dotfiles repo, so nothing restores it on
# a rebuild. Stage 05 writes a minimal config instead. How long the agent should
# hold a decrypted key is a judgement call about your own threat model, not a
# default anyone else should pick for you -- `yes` keeps it for the session, which
# is ssh's own behaviour. Set a duration (e.g. 2m, 1h) in bootstrap.conf to expire
# it sooner.
SSH_ADD_KEYS_TO_AGENT="${SSH_ADD_KEYS_TO_AGENT:-yes}"

# The ONE key stage 05 uses for the git host. Empty = ~/.ssh/id_ed25519, or the
# only key in ~/.ssh. Its passphrase (or none) is chosen when it is generated.
SSH_KEY="${SSH_KEY:-}"

# Packages from the shared lists that this MACHINE should not get. One name per
# line, '#' comments allowed. Defaults to pkglist-exclude.txt beside the script;
# point it anywhere (e.g. a private per-host list in another repo).
#
# The package lists describe one reference environment. A second machine usually
# wants most of it and not all of it -- a laptop replicating a command-line
# environment has no use for a video-editing suite. Without this the only options
# are installing everything or maintaining a divergent copy of the lists, and the
# second one rots.
PKG_EXCLUDE_FILE="${PKG_EXCLUDE_FILE:-}"

# Extra roles for this machine, on top of the shared lists: each name adds the
# packages in pkglist-profile-<name>.txt (and any SYSTEM_UNITS they bring). Set it
# per host in bootstrap.conf, e.g.  case "$(uname -n)" in tv) PROFILES="media-center" ;; esac
PROFILES="${PROFILES:-}"
# The LAN package cache (station-maintenance fleet 6): pacoloco on media-center, port 9129, repo "archive" =
# archive.archlinux.org/repos. Clients: the home machines only (a cloud box is off the LAN). The tailnet policy must
# grant these hosts tcp:9129 to media-center. Empty PKG_CACHE_URL turns it off.
PKG_CACHE_URL="${PKG_CACHE_URL-http://media-center:9129/repo/archive}"
PKG_CACHE_HOSTS="${PKG_CACHE_HOSTS-micro beast-arch carbon media-center surfboard}"
# pacoloco's second repo "mirror" = a regular Arch mirror (Ben 2026-12-19, fleet-control fleet 39): the archive crawled
# (~25 s a file, 2026-12-19), a mirror serves the same file while its version is current. The clients name it as a
# CacheServer (package files only, never the databases, so the archive date still decides every version; a 404 moves
# on to the archive). Empty: no mirror repo, no CacheServer.
PKG_MIRROR_URL="${PKG_MIRROR_URL-https://geo.mirror.pkgbuild.com}"

BOOTSTRAP_CONFIG="${BOOTSTRAP_CONFIG:-$SCRIPT_DIR/bootstrap.conf}"

# A path written as "~/BRAIN" -- which is what anyone types at a prompt -- keeps
# its tilde LITERALLY: bash expands a tilde only when it is unquoted in the
# script's own text, never one that arrives inside a quoted value. On 2026-09-30
# that sent OBSIDIAN_VAULT and XDG_CONFIG_HOME to a directory actually named `~`
# under whatever the cwd was (the arch-bootstrap checkout), leaving ~/BRAIN
# missing, the obsidian-sync unit failing on `--path ~/BRAIN` (systemd does not
# expand it either), and an auth token and vault key untracked inside a repo
# meant to be publishable. Expand once, at load, for every path setting.
expand_tilde() {
  local v=$1
  case $v in
    "~")   v=$HOME ;;
    "~/"*) v="$HOME/${v#\~/}" ;;
  esac
  printf '%s' "$v"
}

load_config() {
  # shellcheck disable=SC1090
  if [[ -f $BOOTSTRAP_CONFIG ]]; then . "$BOOTSTRAP_CONFIG"; fi
  local v
  for v in DOTFILES_DIR SECRETS_DIR WALLPAPERS_DIR XMONAD_DIR OBSIDIAN_VAULT \
           CONFIG_HOME_OVERRIDE PKG_EXCLUDE_FILE SSH_KEY; do
    printf -v "$v" '%s' "$(expand_tilde "${!v}")"
  done
  # A non-standard XDG_CONFIG_HOME must be exported BEFORE anything else runs, or
  # applications scatter their config into ~/.config and the dotfiles never take
  # effect. This is the single easiest thing to get wrong.
  if [[ -n $CONFIG_HOME_OVERRIDE ]]; then export XDG_CONFIG_HOME="$CONFIG_HOME_OVERRIDE"; fi
}

load_config
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/arch-bootstrap"
STATE_FILE="$STATE_DIR/completed-stages"

DRY_RUN=0
ASSUME_YES=0
RESUME=0
ONLY=""
SKIP=""
REDO=""

# obsidian runs AFTER services, and only under X: its login and vault binding are
# interactive, and on a raw TTY there is no KeePassXC to copy a password from and
# no second window to work in. From a TTY it is DEFERRED -- not failed, not
# marked done -- and the run ends by saying to resume it from X.
# tailnet is deferred the same way when it would need `tailscale up`: that login is
# a URL to open in a browser. Already on the tailnet, it runs from a TTY too.
STAGES=(preflight ssh packages hardware aur toolchains dotfiles secrets
        session xmonad services obsidian tailnet verify manual)

# --------------------------------------------------------------------------- output

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'
else
  C_RESET=; C_RED=; C_GRN=; C_YEL=; C_BLU=; C_DIM=; C_BOLD=
fi

stage_banner() {
  printf '\n%s== %s %s%s\n' "$C_BOLD$C_BLU" "$1" \
    "$(printf '=%.0s' $(seq 1 $(( 58 - ${#1} > 0 ? 58 - ${#1} : 3 ))))" "$C_RESET"
}
ok()    { printf '%s  ok  %s %s\n' "$C_GRN" "$C_RESET" "$*"; }
info()  { printf '%s  --  %s %s\n' "$C_DIM" "$C_RESET" "$*"; }
warn()  { printf '%s warn %s %s\n' "$C_YEL" "$C_RESET" "$*" >&2; }
# attention: a problem only Ben can clear. fpush lists every one at the end of its run, even on a machine that succeeded.
attention() { printf '%s!!   ⚠️  ATTENTION: %s%s\n' "$C_YEL" "$*" "$C_RESET" >&2; }
die()   { printf '%s FAIL %s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
todo()  { printf '%s  >>  %s %s\n' "$C_BOLD$C_YEL" "$C_RESET" "$*"; }

run() {
  if (( DRY_RUN )); then
    printf '%s  would run:%s %s\n' "$C_DIM" "$C_RESET" "$*"
    return 0
  fi
  # sudo with no terminal cannot ask for a password, and every such attempt still
  # counts as a failure to pam_faillock: three of them lock the account for ten
  # minutes. A non-interactive `--only services` did exactly that on 2026-09-30.
  # Refuse up front unless credentials are already cached (`sudo -n` does not
  # count as an attempt).
  if [[ ${1:-} == sudo ]] && ! have_tty && ! sudo -n true 2>/dev/null; then
    warn "needs sudo and there is no terminal to ask on -- not attempted: $*"
    warn "(each password-less attempt counts toward the faillock lockout)"
    return 1
  fi
  "$@"
}

# Confirmation of something that ACTUALLY happened. Silent under --dry-run, where
# claiming "installed" right after printing "would run" would just be a lie.
#
# The counter is the idempotency test. A run against a machine that is already
# provisioned must finish with DID_COUNT at zero -- every stage reporting `ok`,
# nothing reporting `did`. The summary at the end of main() prints it, so the
# property is checked by running the script rather than by reading it.
#
# Under --dry-run the message is suppressed but the call is still COUNTED. That is
# not a fudge: every `did` sits on a branch chosen by a real read-only check, and
# only the mutation is stubbed out. So a dry run answers "how many things would
# change" honestly, and the idempotency property can be tested without touching a
# working machine.
DID_COUNT=0
did() {
  DID_COUNT=$(( DID_COUNT + 1 ))
  (( DRY_RUN )) && return 0
  ok "$*"
}

confirm() {
  (( ASSUME_YES )) && return 0
  (( DRY_RUN ))    && return 1
  # No controlling terminal (cron, a pipe, ssh without -t): answer NO rather than
  # dying on an unbound $reply under `set -u`. Every caller treats a declined
  # prompt as "leave it alone", so refusing is the safe reading of silence.
  if ! have_tty; then
    warn "no terminal to ask on -- assuming no: $1"
    return 1
  fi
  local reply=""
  read -r -p "$(printf '%s  ?   %s %s [y/N] ' "$C_YEL" "$C_RESET" "$1")" reply </dev/tty || true
  [[ $reply == [yY]* ]]
}

have() { command -v "$1" >/dev/null 2>&1; }

# Is there a controlling terminal we can prompt on?
#
# `[[ -r /dev/tty ]]` is NOT this test: the device node's permission bits are
# readable even in a session with no controlling terminal, so it returns true and
# the redirect then fails with ENXIO. Opening it is the only honest check.
# BOOTSTRAP_UNATTENDED=1 (fleet-apply): no one is at the terminal, even though `script` gives the run a pty. Without
# it stage 75's peer-key confirm() waited forever on media-center and surfboard (fpush 2026-12-13 13:03; fleet 39).
have_tty() { [[ ${BOOTSTRAP_UNATTENDED:-} != 1 ]] && { : </dev/tty; } 2>/dev/null; }

# ------------------------------------------------------------------- exclusions

declare -A PKG_EXCLUDED=()
EXCLUDE_SOURCE=""

load_exclusions() {
  local f="${PKG_EXCLUDE_FILE:-$SCRIPT_DIR/pkglist-exclude.txt}"
  [[ -f $f ]] || return 0
  EXCLUDE_SOURCE="$f"
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%%#*}"                    # trailing comments
    line="${line//[[:space:]]/}"
    [[ -n $line ]] && PKG_EXCLUDED["$line"]=1
  done < "$f"

  # NOT decoration. A `while` loop returns the status of the last command its
  # body ran, and for a comment or blank line that is a FALSE `[[ -n $line ]]`.
  # The loop then returns 1, so does this function, and `set -e` kills the script
  # in main() -- before the first printf, so with exit status 1 and NO OUTPUT AT
  # ALL. Carbon hit this because its exclusion file ends in comment lines.
  return 0
}

# Split a package list into what this machine wants and what it has excluded.
#
# Excluding means "do not install here". It does NOT mean "uninstall": removing
# software because a list changed is a far larger action than declining to add
# it, and not one a bootstrap should take on its own initiative. A machine that
# already has an excluded package keeps it, and the fact is reported so the drift
# is visible rather than silent.
#
# Sets EX_WANT, EX_SKIPPED and EX_SKIPPED_PRESENT in the caller.
partition_by_exclusion() {
  EX_WANT=(); EX_SKIPPED=(); EX_SKIPPED_PRESENT=()
  local p
  for p in "$@"; do
    if [[ -n ${PKG_EXCLUDED[$p]:-} ]]; then
      EX_SKIPPED+=("$p")
      pacman -Qq "$p" >/dev/null 2>&1 && EX_SKIPPED_PRESENT+=("$p")
    else
      EX_WANT+=("$p")
    fi
  done
  # Same trap as load_exclusions: the loop body's last command can be a failing
  # `pacman -Qq ... && ...`, which would make this function return 1 and take the
  # whole script down silently under `set -e`.
  return 0
}

report_exclusions() {
  (( ${#EX_SKIPPED[@]} )) || return 0
  info "${#EX_SKIPPED[@]} excluded for this machine: ${EX_SKIPPED[*]}"
  if (( ${#EX_SKIPPED_PRESENT[@]} )); then
    warn "excluded but ALREADY INSTALLED here -- left alone, not removed:"
    warn "  ${EX_SKIPPED_PRESENT[*]}"
  fi
}

# Set a git config key only if it does not already hold the wanted value, so a
# re-run reports `ok` instead of claiming it configured something.
#   git_config_ensure <label> <key> <value> <git-argv...>
git_config_ensure() {
  local label="$1" key="$2" want="$3"; shift 3
  local cur
  cur="$("$@" config --local --get "$key" 2>/dev/null || true)"
  if [[ $cur == "$want" ]]; then
    ok "$label: $key already '$want'"
  else
    run "$@" config --local "$key" "$want"
    did "$label: $key set to '$want'"
  fi
}

# --------------------------------------------------------------- interactive helpers

# Print a manual instruction and block until the user says they've done it.
# Returns 1 if the user chose to skip, so callers can react.
pause_for() {
  local what="$1"; shift
  printf '\n%s  MANUAL STEP %s %s\n' "$C_BOLD$C_YEL" "$C_RESET" "$what"
  local line
  for line in "$@"; do printf '        %s\n' "$line"; done
  if (( DRY_RUN )); then
    info "(dry run -- would wait for you here)"
    return 0
  fi
  # Same no-terminal guard as confirm(). A manual step nobody can be asked about
  # is a skipped manual step, not a crash.
  if ! have_tty; then
    warn "no terminal to prompt on -- treating as skipped: $what"
    return 1
  fi
  local reply=""
  read -r -p "$(printf '\n%s  ?   %s Done? [Enter=yes / s=skip this step] ' \
    "$C_YEL" "$C_RESET")" reply </dev/tty || true
  [[ $reply == [sS]* ]] && { warn "skipped: $what"; return 1; }
  return 0
}

# Run a command interactively in the user's terminal, tolerating failure so the
# stage can offer a retry instead of aborting the whole bootstrap.
run_interactive() {
  if (( DRY_RUN )); then
    printf '%s  would run (interactive):%s %s\n' "$C_DIM" "$C_RESET" "$*"
    return 0
  fi
  info "running: $*"
  # Fall back to the inherited stdio with no controlling terminal. Redirecting to
  # /dev/tty there fails with ENXIO before the command ever starts, so the caller
  # sees a non-zero exit and reports the TOOL as broken -- which is how a run
  # without a tty produced "sync-status reported a problem" against a daemon that
  # was in fact healthy. A misattributed failure is worse than a missing prompt.
  if have_tty; then
    "$@" </dev/tty >/dev/tty 2>&1 || return $?
  else
    "$@" || return $?
  fi
}

# ------------------------------------------------------------------- state / resume

state_load()      { [[ -f $STATE_FILE ]] && cat "$STATE_FILE" || true; }
state_done()      { grep -qxF "$1" "$STATE_FILE" 2>/dev/null; }
state_mark() {
  (( DRY_RUN )) && return 0
  mkdir -p "$STATE_DIR"
  state_done "$1" || printf '%s\n' "$1" >> "$STATE_FILE"
  print_mark "$1"
}

# A stage's fingerprint (fleet 39, Ben 2026-12-13 "fix this"): its code, every function it calls (transitively) and
# the repo files those name as $SCRIPT_DIR/<path>. An fpush runs only fleet-apply's default stages, so a fix to any other
# stage reached only fresh installs (db8c6d9's chmod never reached micro). `--changed` lists the done stages whose
# fingerprint differs from the one recorded when they last completed; fleet-apply runs those too. No record yet
# counts as changed. ponytail: files named through another variable ($here/x, a glob) are not in the print.
PRINTS_FILE="$STATE_DIR/stage-prints"
stage_print() {
  local -A seen=() ; local todo=("stage_$1") f g body out="" path
  while (( ${#todo[@]} )); do
    f=${todo[0]}; todo=("${todo[@]:1}")
    [[ -n ${seen[$f]:-} ]] && continue
    seen[$f]=1
    body=$(declare -f "$f") || continue
    out+=$body
    for g in $(grep -oE '[A-Za-z_][A-Za-z0-9_]*' <<<"$body" | sort -u); do
      [[ -z ${seen[$g]:-} ]] && declare -F "$g" >/dev/null && todo+=("$g")
    done
    for path in $(grep -oE '\$SCRIPT_DIR/[A-Za-z0-9_./-]+' <<<"$body" | sort -u); do
      path=$SCRIPT_DIR/${path#\$SCRIPT_DIR/}
      [[ -e $path ]] && out+=$(find "$path" -type f -print0 | sort -z | xargs -0 -r sha256sum)
    done
  done
  sha256sum <<<"$out" | cut -c1-16
}
print_mark() {
  local p; p=$(stage_print "$1")
  { grep -v "^$1 " "$PRINTS_FILE" 2>/dev/null || true; echo "$1 $p"; } > "$PRINTS_FILE.new" && mv "$PRINTS_FILE.new" "$PRINTS_FILE"
}
changed_stages() {
  local s
  for s in "${STAGES[@]}"; do
    # Install-time gates, never unattended: preflight, ssh (GitHub key registration / device code; dies with no
    # key, and carbon, media-center and surfboard push with deploy keys only), manual (the checklist).
    [[ $s == preflight || $s == ssh || $s == manual ]] && continue
    state_done "$s" || continue
    [[ $(awk -v s="$s" '$1 == s {print $2}' "$PRINTS_FILE" 2>/dev/null) == "$(stage_print "$s")" ]] || echo "$s"
  done
  return 0
}
state_clear() {
  [[ -f $STATE_FILE ]] || return 0
  (( DRY_RUN )) && return 0
  grep -vxF "$1" "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null || true
  mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# --------------------------------------------------------------------------- 00

# Written on first run so the script itself stays free of personal data.
write_config_interactively() {
  printf '\n%sNo %s found.%s This script ships with no personal data in it, so it\n' \
    "$C_BOLD" "$(basename "$BOOTSTRAP_CONFIG")" "$C_RESET"
  printf 'needs to know where your dotfiles and secrets live.\n\n'

  local dotfiles secrets wallpapers vault confighome shell_pref from_secrets=""
  # One question instead of six, when the answers already live somewhere: the
  # secrets repo carries arch-bootstrap/bootstrap.conf, and stage 05 adopts it the
  # moment GitHub auth works. Nothing personal has to be typed, or remembered, on
  # a machine being rebuilt under pressure. Added 2026-09-30.
  read -r -p "  Secrets repo holding arch-bootstrap/bootstrap.conf (blank: answer the questions here): " \
    from_secrets </dev/tty
  if [[ -n $from_secrets ]]; then
    cat > "$BOOTSTRAP_CONFIG" <<EOF
# arch-bootstrap local configuration -- generated $(date -Iseconds)
# PLACEHOLDER: stage 05 replaces this file with arch-bootstrap/bootstrap.conf
# from the secrets repo below, as soon as it can clone it.
SECRETS_REMOTE="${from_secrets}"
CONFIG_FROM_SECRETS=1
EOF
    chmod 600 "$BOOTSTRAP_CONFIG"
    ok "wrote $BOOTSTRAP_CONFIG -- the rest comes from the secrets repo after stage 05"
    load_config
    return 0
  fi

  read -r -p "  Dotfiles git remote (bare repo, e.g. git@github.com:you/dotfiles.git): " \
    dotfiles </dev/tty
  read -r -p "  Secrets git remote (blank to skip that stage): " secrets </dev/tty
  # Asked for because it was NOT, until 2026-09-30: the generated file had no
  # WALLPAPERS_REMOTE line at all, so stage 35 skipped the clone and the desktop
  # came up blank on a machine whose RUNBOOK said to set it.
  read -r -p "  Wallpapers git remote (blank to skip; the desktop gets no wallpaper): " \
    wallpapers </dev/tty
  read -r -p "  Obsidian vault path, e.g. ~/vault (blank to skip Obsidian stages): " \
    vault </dev/tty
  read -r -p "  Non-standard XDG_CONFIG_HOME (blank for the default ~/.config): " \
    confighome </dev/tty
  read -r -p "  Preferred login shell [zsh]: " shell_pref </dev/tty

  # Written out absolute, so the file says what it means. load_config expands a
  # tilde as well, but a file that holds the literal is a trap for anything else
  # that reads it.
  vault="$(expand_tilde "$vault")"
  confighome="$(expand_tilde "$confighome")"

  cat > "$BOOTSTRAP_CONFIG" <<EOF
# arch-bootstrap local configuration -- generated $(date -Iseconds)
# This file is gitignored. It holds machine- and person-specific values so that
# bootstrap.sh itself can stay publishable.

DOTFILES_REMOTE="${dotfiles}"
SECRETS_REMOTE="${secrets}"
WALLPAPERS_REMOTE="${wallpapers}"
OBSIDIAN_VAULT="${vault}"
CONFIG_HOME_OVERRIDE="${confighome}"
LOGIN_SHELL="${shell_pref:-zsh}"

# Optional: URL of a precompiled SSH key-transfer helper, fetched over plain HTTPS
# in stage 05. It needs no credentials to download, which is what lets it break the
# chicken-and-egg (cloning dotfiles needs a key; getting the key needed the dotfiles).
KEYXFER_URL=""

# Paths (defaults shown)
#DOTFILES_DIR="\$HOME/.dot"
#SECRETS_DIR="\$HOME/secrets"
#XMONAD_DIR="\$HOME/.xmonad"
#NODE_MAJOR="24"
EOF
  chmod 600 "$BOOTSTRAP_CONFIG"
  ok "wrote $BOOTSTRAP_CONFIG (mode 600, gitignored)"

  # Through load_config, not a bare `.`: that also expands the paths. And the old
  # `[[ -n $CONFIG_HOME_OVERRIDE ]] && export ...` as this function's LAST line
  # returned 1 whenever the answer was blank -- harmless while stages ran with
  # errexit off, fatal to preflight now that they do not.
  load_config
}

stage_preflight() {
  stage_banner "00 preflight"

  [[ -f /etc/arch-release ]] || die "not an Arch system (/etc/arch-release missing)"
  ok "Arch Linux confirmed"

  [[ $EUID -ne 0 ]] || die "run as your normal user, not root. Stages that need root call sudo."
  ok "running as $USER (uid $EUID)"

  have sudo || die "sudo not installed"
  if sudo -n true 2>/dev/null; then
    ok "sudo available (cached)"
  else
    info "sudo will prompt for a password during package stages"
  fi
  sudo_timeout_dropin

  if ping -c1 -W3 archlinux.org >/dev/null 2>&1; then
    ok "network reachable"
  else
    die "no network -- cannot fetch packages or clone repos"
  fi

  local f
  for f in pkglist-userspace.txt pkglist-aur.txt; do
    [[ -f "$SCRIPT_DIR/$f" ]] || die "missing $SCRIPT_DIR/$f"
  done
  ok "package lists present ($(wc -l < "$SCRIPT_DIR/pkglist-userspace.txt") user-space, \
$(wc -l < "$SCRIPT_DIR/pkglist-aur.txt") AUR)"

  if [[ ! -f $BOOTSTRAP_CONFIG ]] && ! (( DRY_RUN )); then
    write_config_interactively
  fi

  if [[ -n $DOTFILES_REMOTE ]]; then
    ok "dotfiles remote configured"
  elif (( CONFIG_FROM_SECRETS )); then
    info "the rest of the configuration arrives from the secrets repo at stage 05"
  else
    warn "DOTFILES_REMOTE unset -- stage 30 will be skipped"
  fi
  [[ -n $SECRETS_REMOTE ]] \
    && ok "secrets remote configured" \
    || info "SECRETS_REMOTE unset -- stage 35 will be skipped"
  ok "XDG_CONFIG_HOME=$XDG_CONFIG_HOME"

  if [[ -n $EXCLUDE_SOURCE ]]; then
    ok "${#PKG_EXCLUDED[@]} package(s) excluded for this machine ($EXCLUDE_SOURCE)"
    # A typo in the exclusion file is silent in the worst way: the package you
    # meant to skip gets installed and the line that was supposed to stop it
    # matches nothing. Check every name against the lists it is meant to filter.
    local -a unknown=() e
    for e in "${!PKG_EXCLUDED[@]}"; do
      awk '{print $1}' "$SCRIPT_DIR/pkglist-userspace.txt" "$SCRIPT_DIR/pkglist-aur.txt" 2>/dev/null \
        | grep -qxF "$e" || unknown+=("$e")
    done
    if (( ${#unknown[@]} )); then
      warn "${#unknown[@]} excluded name(s) match nothing in the package lists:"
      warn "  ${unknown[*]}"
      warn "a typo here silently installs the thing you meant to skip"
    fi
  else
    info "no exclusion file -- this machine gets the full package lists"
  fi

  info "stage completion is recorded in $STATE_FILE"
}

# One sudo password lasts an hour per terminal, not Arch's default 5 minutes. A run
# needs sudo across many stages, and on 2026-10-03 (media-center) it asked over and
# over. timestamp_type stays the default (tty), so a cached credential still only
# works in the terminal where the password was typed. sudo re-reads sudoers on every
# call, so the hour applies from the next sudo in this same run. Asking here, at
# stage 00, also puts the first password prompt up front. `visudo -c` checks the
# file before it goes in, because a broken sudoers.d file breaks sudo outright.
sudo_timeout_dropin() {
  local dropin=/etc/sudoers.d/10-timestamp-timeout want='Defaults timestamp_timeout=60' have
  if (( DRY_RUN )); then
    if ! have="$(sudo -n cat "$dropin" 2>/dev/null)" && ! sudo -n true 2>/dev/null; then
      info "cannot check $dropin without sudo (sudo -v first to check)"; return 0
    fi
  else
    have="$(run sudo cat "$dropin" 2>/dev/null)" || have=""
  fi
  if [[ $have == "$want" ]]; then
    ok "sudo credentials last 60 min per terminal ($dropin)"
  elif (( DRY_RUN )); then
    info "(dry run) would write $dropin: $want"
    did "wrote $dropin"
  else
    local tmp; tmp="$(mktemp)"
    printf '%s\n' "$want" > "$tmp"
    if run sudo visudo -cqf "$tmp" && run sudo install -m 440 -o root -g root "$tmp" "$dropin"; then
      did "sudo credentials now last 60 min per terminal ($dropin)"
    else
      warn "could not write $dropin -- sudo keeps its 5-minute timeout"
    fi
    rm -f "$tmp"
  fi
  # The hour is per sudo call, and an AUR build on old hardware can outlast it: refresh the
  # credential every 4 minutes until the run exits (on_exit stops it), so one password covers the
  # whole run (Ben, 2026-10-22, surfboard). `sudo -n` never prompts, so it cannot feed faillock.
  if ! (( DRY_RUN )) && [[ -z ${SUDO_KEEPALIVE_PID:-} ]] && sudo -n true 2>/dev/null; then
    while sleep 240; do sudo -n -v 2>/dev/null || exit 0; done &
    SUDO_KEEPALIVE_PID=$!
  fi
}

# --------------------------------------------------------------------------- 05

stage_ssh() {
  stage_banner "05 ssh -- HARD GATE"

  [[ -d $HOME/.ssh ]] || { run mkdir -p "$HOME/.ssh"; run chmod 700 "$HOME/.ssh"; }

  # Optional helper that copies a key from a machine you still have. Served over
  # UNAUTHENTICATED HTTPS on purpose -- it needs no credentials to obtain, so it
  # can legitimately be the first thing fetched.
  if [[ -n $KEYXFER_URL ]] && ! ssh_auth_works; then
    if confirm "fetch and run the key-transfer helper from $KEYXFER_URL?"; then
      run curl -fsSL "$KEYXFER_URL" -o /tmp/keyxfer
      run chmod +x /tmp/keyxfer
      run_interactive /tmp/keyxfer || warn "key-transfer helper exited non-zero"
    fi
  fi

  # ONE key, used for everything: your own pushes, agents and cron, and the hops
  # between your machines. Whether it has a passphrase is YOUR call, asked when
  # the key is generated (2026-10-01).
  #
  # Until then this stage also made a second, passphrase-less "agent" key, pinned
  # it first for github.com and registered it automatically. On 2026-09-28 a
  # phishing script ran on a git branch change with exactly that key's reach --
  # push access to every repo on the account. A passphrase-less key is still
  # allowed; it is just no longer made for you behind your back.
  local key
  key="$(pick_ssh_key)" || die "several SSH keys in ~/.ssh and no id_ed25519 -- set SSH_KEY in bootstrap.conf to the one to use"
  local key_short="${key/#$HOME/\~}"

  if [[ -f $key ]]; then
    ok "SSH key: $key_short"
  elif (( DRY_RUN )); then
    info "(dry run) would generate $key_short"
  else
    warn "no SSH key at $key_short"
    info "ssh-keygen will ask for a passphrase. It is your choice:"
    info "  a passphrase -- a stolen copy is useless. Unlock once per login (ssh-add);"
    info "                  unattended jobs cannot push while it is locked."
    info "  empty        -- agents and cron push with no prompt. So can ANY script that"
    info "                  runs as you: this key reaches every repo on the account."
    confirm "generate $key_short now?" \
      || die "no SSH key -- nothing below this stage can work"
    run_interactive ssh-keygen -t ed25519 -f "$key" -C "$(whoami)@$(uname -n)"
  fi

  # ssh offers only its default names (id_ed25519, id_rsa, ...) unprompted. A key
  # under any other name must be named for the git host, or it is never tried.
  local sshcfg="$HOME/.ssh/config"
  case $(basename "$key") in
    id_rsa|id_ecdsa|id_ecdsa_sk|id_ed25519|id_ed25519_sk) ;;
    *)
      local host; host="$(ssh_git_host)"
      if [[ -z $host ]] || { [[ -f $sshcfg ]] && grep -qF "$key_short" "$sshcfg"; }; then
        :
      elif (( DRY_RUN )); then
        info "(dry run) would prepend a Host $host stanza for $key_short to $sshcfg"
      else
        # PREPENDED: ssh takes the first value it obtains for each keyword, so a
        # stanza after a `Host *` wildcard would silently do nothing.
        local tmpcfg; tmpcfg="$(mktemp)"
        printf '# Added by bootstrap.sh (stage 05). Keep ABOVE any `Host *` block.\nHost %s\n    IdentityFile %s\n\n' \
          "$host" "$key_short" > "$tmpcfg"
        [[ -f $sshcfg ]] && cat "$sshcfg" >> "$tmpcfg"
        run install -m 600 "$tmpcfg" "$sshcfg"
        rm -f "$tmpcfg"
        did "named $key_short for $host in ~/.ssh/config"
      fi ;;
  esac

  # A machine bootstrapped before 2026-10-01 may still hold the old agent key and
  # a github.com stanza that offers it FIRST. Not removed here -- deleting a key
  # is not this script's call -- but said out loud.
  if [[ -f $HOME/.ssh/id_ed25519_agent && $key != "$HOME/.ssh/id_ed25519_agent" ]]; then
    warn "legacy passphrase-less agent key ~/.ssh/id_ed25519_agent is still here (no longer managed)"
    if [[ -f $sshcfg ]] && grep -q 'id_ed25519_agent' "$sshcfg"; then
      warn "  ~/.ssh/config still offers it for the git host -- delete that line, or the key"
    fi
  fi

  local tries=0 gh_tried=0 wh_tried=0
  while ! ssh_auth_works; do
    (( DRY_RUN )) && { info "(dry run -- skipping the auth gate)"; return 0; }
    (( ++tries > 3 )) && break

    # Easiest: hand the public key to a machine that already has GitHub access,
    # which registers it with its own gh (`adopt-key CODE` there). This machine
    # then needs no GitHub login at all.
    if (( ! wh_tried )) && [[ $(ssh_git_host) == github.com ]]; then
      wh_tried=1
      if confirm "send this key to a machine that already has GitHub access (you run adopt-key there)?"; then
        wormhole_send_key "$key" && continue
        warn "key handoff did not complete -- trying the GitHub device code instead"
      fi
    fi

    # GitHub: log in with a one-time device code and register every key through
    # the API, instead of hand-copying public keys from a raw TTY into a web form
    # (which is what this stage asked for until 2026-09-30, twice per rebuild).
    if (( ! gh_tried )) && [[ $(ssh_git_host) == github.com ]]; then
      gh_tried=1
      if github_register_keys "$key"; then
        continue
      fi
      warn "automatic GitHub key registration did not complete -- falling back to manual"
    fi

    # BEFORE blaming registration: a locked key looks exactly like an
    # unregistered one to the probe, because the probe cannot prompt. Try to
    # unlock first, and only fall through to "register it" if that fails or is
    # declined. Getting this order wrong tells the user to re-register a key that
    # is already registered, repeatedly, and never asks for the passphrase.
    if ssh_try_unlock "$key"; then
      continue
    fi

    printf '\n'
    if [[ -f $key.pub ]]; then
      printf '%s  public key (%s):%s\n' "$C_BOLD" "$(basename "$key.pub")" "$C_RESET"
      sed 's/^/        /' "$key.pub"
    fi

    pause_for "Register that public key with your git host." \
      "GitHub: https://github.com/settings/keys -> New SSH key" \
      "" \
      "If it is ALREADY registered, the problem is not registration -- it is that" \
      "the key is passphrase-protected and not loaded. Answer 'y' to the unlock" \
      "prompt above, or in another terminal run:  ssh-add" \
      "" \
      "If you have no account access because the password is in a vault you" \
      "cannot clone yet, use your account recovery codes. They must be stored" \
      "somewhere that is NOT the vault." || break
  done

  if ssh_auth_works; then
    ok "git host SSH authentication working"
    bootstrap_remote_to_ssh
    adopt_config_from_secrets
    return 0
  fi

  (( DRY_RUN )) && return 0
  cat >&2 <<'EOF'

  Nothing below this stage can work -- the dotfiles and secrets remotes are SSH.

  Fix the key, then re-run. Completed stages will not repeat.
EOF
  die "SSH authentication to the git host failed"
}

# The one key stage 05 manages. SSH_KEY wins if set; otherwise id_ed25519, or the
# only private key in ~/.ssh if there is exactly one. With several and no choice
# made it refuses rather than guesses: registering the wrong one with GitHub --
# say a per-server key -- would give it push access it was never meant to have.
# With none, it names the key to generate.
pick_ssh_key() {
  local -a keys=()
  if [[ -n $SSH_KEY ]]; then printf '%s' "$SSH_KEY"; return 0; fi
  if [[ -f $HOME/.ssh/id_ed25519 ]]; then printf '%s' "$HOME/.ssh/id_ed25519"; return 0; fi
  mapfile -t keys < <(list_private_keys)
  case ${#keys[@]} in
    0) printf '%s' "$HOME/.ssh/id_ed25519" ;;
    1) printf '%s' "${keys[0]}" ;;
    *) return 1 ;;
  esac
}

# Every private key in ~/.ssh, found by pairing with its .pub.
#
# NOT a glob of id_*. That misses any key with a project-specific name
# (github_rsa, work_ed25519, …), and the stage then reports "no SSH private key
# found" on a machine that has one -- offering to generate a second key, and
# afterwards presenting THAT key for registration while the real one sits unused.
list_private_keys() {
  local pub priv
  for pub in "$HOME"/.ssh/*.pub; do
    [[ -e $pub ]] || continue
    priv="${pub%.pub}"
    [[ -f $priv ]] && printf '%s\n' "$priv"
  done
  return 0
}

# An agent this script started, so it can be cleaned up rather than orphaned for
# the rest of the login session holding an unlocked key.
BOOTSTRAP_AGENT_PID=""
SUDO_KEEPALIVE_PID=""
bootstrap_agent_cleanup() {
  [[ -n $BOOTSTRAP_AGENT_PID ]] || return 0
  kill "$BOOTSTRAP_AGENT_PID" 2>/dev/null || true
  BOOTSTRAP_AGENT_PID=""
}

# The single EXIT trap. A second `trap ... EXIT` would replace the first, so agent
# cleanup is called from here rather than trapped on its own.
CURRENT_STAGE=""
# A stage that cannot run in this context (obsidian without X) sets this and
# returns 0: the run carries on, but the stage is NOT marked done.
STAGE_DEFERRED=0
DEFERRED=()
on_exit() {
  local rc=$?
  bootstrap_agent_cleanup
  [[ -n $SUDO_KEEPALIVE_PID ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
  if [[ -n $CURRENT_STAGE ]] && (( rc != 0 )); then
    warn "stage '$CURRENT_STAGE' did not complete cleanly (exit $rc${ERR_AT:+, at $ERR_AT}) -- not marking it done"
    printf '\n%sStopped at stage %s.%s Fix the problem above and re-run:\n\n' \
      "$C_BOLD$C_YEL" "$CURRENT_STAGE" "$C_RESET" >&2
    printf '    %s --resume\n\n' "$0" >&2
    printf 'Completed stages will not repeat.\n' >&2
  fi
}

# A locked key and an unregistered key are indistinguishable to the silent probe,
# because the probe is forbidden from prompting. Offer to load the key instead of
# concluding the key is not registered.
#
# Returns 0 only if something was actually added, so the caller can re-probe.
ssh_try_unlock() {
  local -a keys=("$@")
  (( ${#keys[@]} )) || return 1

  ssh-add -l >/dev/null 2>&1
  local rc=$?      # 0 = agent holds keys, 1 = agent but empty, 2 = no agent

  # If the agent already holds an identity, a locked key is not the problem and
  # unlocking again would not change the answer.
  (( rc == 0 )) && return 1

  if ! have_tty; then
    warn "a key exists but is not loaded, and there is no terminal to unlock it on"
    todo "run this from a real terminal, or: ssh-add"
    return 1
  fi

  info "a key exists but the agent is empty -- the silent probe cannot use it,"
  info "which looks identical to the key not being registered. It may well be."
  confirm "unlock a key now with ssh-add? (you will be asked for its passphrase)" \
    || return 1

  # There may be no agent to add a key TO. Stage 40 is what enables the systemd
  # user agent, and it runs AFTER this gate -- so on a machine that has never been
  # bootstrapped, `ssh-add` here has nothing to talk to and fails with "Could not
  # open a connection to your authentication agent".
  #
  # Adopt the socket if it already exists, otherwise start an agent for the rest
  # of this run. It is exported, so the later stages that clone over SSH reuse the
  # same unlocked key instead of prompting again.
  if (( rc == 2 )); then
    local sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent.socket"
    if [[ -S $sock ]]; then
      info "adopting the systemd user agent at $sock"
      export SSH_AUTH_SOCK="$sock"
      ssh-add -l >/dev/null 2>&1; rc=$?
    fi
    if (( rc == 2 )); then
      info "no ssh-agent running -- starting one for the rest of this run"
      eval "$(ssh-agent -s)" >/dev/null 2>&1 || {
        warn "could not start an ssh-agent"; return 1; }
      BOOTSTRAP_AGENT_PID="${SSH_AGENT_PID:-}"   # on_exit kills it
    fi
  fi

  # Match the configured retention so this does not become the long-lived
  # unlocked key that SSH_ADD_KEYS_TO_AGENT exists to prevent. `yes`/`ask`/etc.
  # are not durations and cannot be passed to -t.
  local -a add=(ssh-add)
  [[ $SSH_ADD_KEYS_TO_AGENT =~ ^(yes|no|ask|confirm)$ ]] \
    || add+=(-t "$SSH_ADD_KEYS_TO_AGENT")

  local k
  for k in "${keys[@]}"; do
    run_interactive "${add[@]}" "$k" && { did "loaded $(basename "$k") into the agent"; return 0; }
    warn "could not load $(basename "$k")"
  done
  return 1
}

# Derive the host from the configured remote so this works for any git host,
# not just GitHub. ssh -T exits non-zero even on success, hence the tolerance.
#
# BatchMode=yes is deliberate and is ONLY safe because ssh_try_unlock exists.
# It makes this a silent probe -- without it, every iteration of the gate loop
# would prompt for a passphrase. But it also means this can NEVER succeed with a
# passphrase-protected key that is not in the agent, so a caller that treats a
# false return as "not registered" is wrong. See stage_ssh.
ssh_auth_works() {
  local host out
  host="$(ssh_git_host)"
  [[ -z $host ]] && return 1
  out="$(ssh -o StrictHostKeyChecking=accept-new -o BatchMode=yes -T "git@$host" 2>&1 || true)"
  grep -qiE 'successfully authenticated|You.ve successfully|logged in as' <<<"$out"
}

# This checkout's own origin, HTTPS -> SSH. The rescue ISO's clone gets an HTTPS origin
# on purpose (chores/rescue-usb/make-rescue-iso): it is all a machine with no registered
# key can fetch. Once the key works, the HTTPS remote is only a liability -- a push asks
# for a username and fails (micro, 2026-10-03), and if the repo is made private, fetch
# would fail too. Leaves any non-GitHub-HTTPS origin alone.
bootstrap_remote_to_ssh() {
  local url new
  url="$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null)" || return 0
  [[ $url == https://github.com/* ]] || return 0
  new="git@github.com:${url#https://github.com/}"
  new="${new%/}"; new="${new%.git}.git"
  run git -C "$SCRIPT_DIR" remote set-url origin "$new"
  did "arch-bootstrap origin: $url -> $new"
}

# The git host to authenticate against, from whichever remote is known. The
# secrets remote counts: when bootstrap.conf comes from the secrets repo, it is
# the ONLY remote known at stage 05.
ssh_git_host() {
  local remote="${DOTFILES_REMOTE:-${SECRETS_REMOTE:-}}" host
  [[ -z $remote ]] && return 0
  host="${remote#*@}"; host="${host%%:*}"
  printf '%s' "$host"
}

# Send the public key by magic-wormhole to a machine running tools/adopt-key, then
# wait for GitHub to accept it. PAKE-authenticated: only the holder of the printed
# code receives it, and the relay cannot swap it. The code is allocated by the
# server -- a hand-picked one collides with strangers' on the public relay.
wormhole_send_key() {
  local pub=$1.pub i
  [[ -f $pub ]] || return 1
  have wormhole || run sudo pacman -S --needed --noconfirm magic-wormhole || return 1
  info "sending $(ssh-keygen -lf "$pub")"
  info "on beast-arch (or any machine with gh logged in), run:  adopt-key <code below>"
  run_interactive wormhole send --no-qr --text "$(cat "$pub")" || return 1
  info "sent -- waiting for GitHub to accept the key (up to 5 minutes)"
  for (( i = 0; i < 60; i++ )); do
    ssh_auth_works && return 0
    sleep 5
  done
  return 1
}

# Is gh logged in to github.com with a scope that can manage SSH keys?
github_cli_ready() {
  have gh || return 1
  local st; st="$(gh auth status --hostname github.com 2>&1 || true)"
  [[ $st == *"Logged in to github.com"* && $st == *"admin:public_key"* ]]
}

# Is this public key already on the GitHub account? Unknown (gh not ready)
# answers no, so callers fall back to asking the human -- the pre-gh behaviour.
github_key_registered() {
  local pub=$1 body
  github_cli_ready || return 1
  body="$(awk '{print $1" "$2}' "$pub")"
  gh api user/keys --jq '.[].key' 2>/dev/null | grep -qxF "$body"
}

# Log in to GitHub with the device flow and register every local public key.
#
# `gh auth login --web` prints a one-time code and a URL. On a raw TTY no browser
# opens -- enter the code at https://github.com/login/device from a phone or any
# other machine. That is the whole of the manual work.
#
# The token gh stores (~/.config/gh/hosts.yml, or the keyring) can manage SSH keys
# on the account. It stays after this stage because gh is used day to day; to drop
# it once the keys are registered:  gh auth logout --hostname github.com
github_register_keys() {
  local k pub title
  if ! have gh; then
    info "installing github-cli (stage 10 has not run yet; this stage needs it now)"
    run sudo pacman -S --needed --noconfirm github-cli || return 1
  fi
  if ! github_cli_ready; then
    if gh auth status --hostname github.com >/dev/null 2>&1; then
      info "gh is logged in without admin:public_key -- asking for that scope"
      run_interactive gh auth refresh --hostname github.com --scopes admin:public_key \
        || return 1
    else
      pause_for "Log in to GitHub with a one-time code." \
        "gh will print a code and a URL. No browser opens on a TTY: enter the code" \
        "at https://github.com/login/device from your phone or another machine." \
        || return 1
      run_interactive gh auth login --hostname github.com --git-protocol ssh \
        --skip-ssh-key --web --scopes admin:public_key || return 1
    fi
    github_cli_ready || { warn "gh login did not take"; return 1; }
  fi
  ok "gh logged in to github.com (can manage SSH keys)"

  for k in "$@"; do
    pub="$k.pub"
    [[ -f $pub ]] || continue
    if github_key_registered "$pub"; then
      ok "$(basename "$pub") already registered on GitHub"
      continue
    fi
    title="$(uname -n) $(basename "$k") $(date +%F)"
    run gh ssh-key add "$pub" --title "$title" || return 1
    did "registered $(basename "$pub") on GitHub as \"$title\""
  done
}

# --------------------------------------------------------------------------- 10

# repo_holds <host>: the packages arch-bootstrap's `holds` file keeps back on <host>, comma-separated.
repo_holds() {
  [[ -f $SCRIPT_DIR/holds ]] || return 0
  awk -v h="$1" '$1 == h && $2 ~ /^[a-z0-9@._+-]+$/ { printf "%s%s", (n++ ? "," : ""), $2 }' "$SCRIPT_DIR/holds"
}

# pin_repo_date <YYYY-MM-DD>: point pacman at the Arch Linux Archive's repos of that day. The
# stock list is kept once as mirrorlist.orig; pacman-mirrorlist upgrades land as .pacnew.
pin_repo_date() {
  local date=$1 want tmp
  [[ $date =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { warn "bad repo-date '$date' (want YYYY-MM-DD)"; return 1; }
  want="# Managed by arch-bootstrap (repo-date). Every package comes from the Arch Linux Archive's
# copy of the repos on $date; moving the date is a reviewed commit (fleet push, on micro).
# The stock list is mirrorlist.orig. Unpin: delete repo-date in arch-bootstrap, restore that.
Server = ${ARCHIVE_URL:-https://archive.archlinux.org/repos}/${date//-//}/\$repo/os/\$arch"
  # The LAN cache first on the home machines (station-maintenance fleet 6, Ben 2026-11-08): media-center's pacoloco
  # fetches each package from the same archive URL once and serves the rest. Same files, same signatures. When it is
  # off or unreachable pacman moves on to the archive line (after 3 failures it skips the cache for that run).
  if [[ -n $PKG_CACHE_URL && " $PKG_CACHE_HOSTS " == *" $(uname -n) "* ]]; then
    want="${want%Server = *}${PKG_MIRROR_URL:+CacheServer = ${PKG_CACHE_URL%/*}/mirror/\$repo/os/\$arch
}Server = $PKG_CACHE_URL/${date//-//}/\$repo/os/\$arch
${want##*$'\n'}"
  fi
  if [[ "$(cat /etc/pacman.d/mirrorlist 2>/dev/null)" == "$want" ]]; then
    ok "repos pinned to the archive of $date"; return 0
  fi
  [[ -e /etc/pacman.d/mirrorlist.orig ]] || run sudo cp -p /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.orig
  tmp=$(mktemp); printf '%s\n' "$want" > "$tmp"
  run sudo install -m 644 "$tmp" /etc/pacman.d/mirrorlist; rm -f "$tmp"
  did "repos pinned to the archive of $date"
}

# synced_since_pin: this machine's sync databases came from the mirrorlist as it is now (so from its pinned date). The
# packages stage runs `pacman -Suu` only after its `-Syy` succeeded, so such a line in pacman.log newer than the
# mirrorlist proves it.
synced_since_pin() {
  local last
  last=$(grep -F "[PACMAN] Running 'pacman -Suu --needed --noconfirm" /var/log/pacman.log 2>/dev/null | tail -1 | cut -d']' -f1 | tr -d '[') || true
  [[ -n $last ]] || return 1
  (( $(date -d "$last" +%s) > $(stat -c %Y /etc/pacman.d/mirrorlist) ))
}

# hold_in_pacman_conf <a,b,c>: the holds as IgnorePkg, so a hand-run `pacman -Syu` or `yay` keeps
# them back too. Until 2026-10-11 they lived only in this script's --ignore. A manual
# `pacman -Syu neofetch` on beast-arch (2026-10-10 15:46) then upgraded the held linux and
# xorg-server (beast-arch 87). The holds file is rewritten every run, so dropping a hold
# takes effect on the next fleet push.
hold_in_pacman_conf() {
  local f=/etc/pacman.d/fleet-holds.conf want tmp pkgs
  pkgs=$(tr , '\n' <<<"$1" | awk 'NF && !seen[$0]++' | paste -sd' ') || true   # a package can be in both hold lists
  want="# Managed by arch-bootstrap: packages held back on this machine (arch-bootstrap holds + ~/.config/fleet/hold).
${pkgs:+IgnorePkg = $pkgs}"
  grep -qxF "Include = $f" /etc/pacman.conf ||
    run sudo sed -i "/^\[options\]/a Include = $f" /etc/pacman.conf || return 1
  [[ "$(cat "$f" 2>/dev/null)" == "$want" ]] && { ok "holds in pacman.conf: ${1:-none}"; return 0; }
  tmp=$(mktemp); printf '%s\n' "$want" > "$tmp"
  run sudo install -m 644 "$tmp" "$f"; rm -f "$tmp"
  did "holds in pacman.conf: ${1:-none}"
}

# host_pkgs FILE...: the package names in package lists, minus lines ending "# only: host[,host]" that do
# not name this machine (steam and the Stream Deck: beast-arch alone), and lines ending "# not: host[,host]" that do
# (zoom, rambox: not on micro, Ben 2026-11-06).
host_pkgs() {
  awk -v h="$(uname -n)" '!/^[[:space:]]*(#|$)/ {
      if (match($0, /# *only: *[^#]*/)) { n = split(substr($0, RSTART, RLENGTH), w, /[:, \t]+/); ok = 0
        for (i = 2; i <= n; i++) if (w[i] == h) ok = 1
        if (!ok) next }
      if (match($0, /# *not: *[^#]*/)) { n = split(substr($0, RSTART, RLENGTH), w, /[:, \t]+/)
        for (i = 2; i <= n; i++) if (w[i] == h) next }
      print $1 }' "$@"
}

# ensure_multilib: the [multilib] repo (32-bit libraries) on, for steam (beast-arch). On everywhere: it only adds
# a database; nothing from it is installed unless a list names it.
ensure_multilib() {
  grep -qx '\[multilib\]' /etc/pacman.conf && { ok "multilib repo on"; return 0; }
  grep -qx '#\[multilib\]' /etc/pacman.conf || { warn "no [multilib] section in /etc/pacman.conf to enable"; return 1; }
  run sudo sed -i '/^#\[multilib\]$/{N;s/^#\[multilib\]\n#Include/[multilib]\nInclude/}' /etc/pacman.conf || return 1
  did "multilib repo on"
}

# Free space on / before pacman or makepkg write to it. beast-arch, 2026-10-31: the archive move (162 upgrades) fitted
# into 2.4G, then every AUR install died on "Partition / too full" and stage 20 stopped. Below ROOT_MIN_FREE_GB it first
# drops what can be refetched (old package versions, uninstalled ones; paccache keeps the installed version), then
# stops the stage BEFORE anything is installed if that was not enough. The pre-flight saw 2.4G and let it pass.
ROOT_MIN_FREE_GB=${ROOT_MIN_FREE_GB:-5}
ensure_root_space() {
  ensure_btrfs_unallocated || return 1
  local free; free=$(df --output=avail -BG / | tail -1 | tr -dc 0-9)
  if (( free >= ROOT_MIN_FREE_GB )); then ok "/ has ${free}G free"; return 0; fi
  warn "/ has ${free}G free (want ${ROOT_MIN_FREE_GB}G): clearing old packages from pacman's cache"
  if have paccache; then run sudo paccache -rqk1 || true; run sudo paccache -rquk0 || true; fi
  free=$(df --output=avail -BG / | tail -1 | tr -dc 0-9) || true
  if (( free >= ROOT_MIN_FREE_GB )); then did "/ now has ${free}G free"; return 0; fi
  (( DRY_RUN )) && return 0   # nothing was cleared, so a dry run cannot tell
  warn "/ still has only ${free}G free -- nothing installed. Look with: sudo du -xh --max-depth=2 / | sort -h | tail"
  return 1
}
# btrfs: df counts free space inside allocated data chunks, but new metadata needs UNALLOCATED space. surfboard,
# 2026-12-16: df said 22G free, unallocated was 1 MiB with metadata 1.42/1.51G; pacman hit ENOSPC mid-transaction after
# removing krb5's files (no sudo, login or sshd until a console repair). Below BTRFS_MIN_UNALLOC_GB, balance mostly
# empty data chunks back to unallocated; stop before pacman if that was not enough.
BTRFS_MIN_UNALLOC_GB=${BTRFS_MIN_UNALLOC_GB:-2}
btrfs_unalloc_gb() { btrfs filesystem usage -b / 2>/dev/null | awk '/Device unallocated/{print int($3/2^30); exit}'; }
ensure_btrfs_unallocated() {
  [[ $(findmnt -no FSTYPE /) == btrfs ]] || return 0
  local u u_; u=$(btrfs_unalloc_gb); [[ -n $u ]] || { warn "btrfs: could not read unallocated space"; return 0; }
  if (( u >= BTRFS_MIN_UNALLOC_GB )); then ok "btrfs / has ${u}G unallocated"; return 0; fi
  warn "btrfs / has ${u}G unallocated (want ${BTRFS_MIN_UNALLOC_GB}G): balancing mostly empty data chunks"
  for u_ in 0 10 25 50; do
    run sudo btrfs balance start -dusage=$u_ / || true
    (( DRY_RUN )) && return 0
    u=$(btrfs_unalloc_gb); (( u >= BTRFS_MIN_UNALLOC_GB )) && { did "btrfs / now has ${u}G unallocated"; return 0; }
  done
  warn "btrfs / still has ${u}G unallocated -- nothing installed (metadata could hit ENOSPC mid-upgrade). Look with: sudo btrfs filesystem usage /"
  return 1
}

# remove_debug_packages: makepkg builds no -debug split packages any more (~/.config/pacman/makepkg.conf !debug), but the
# ones built before stay installed: media-center had 10 (110 MiB on a 7 G-free root, 2026-11-16, station-maintenance
# fleet 39; micro's were removed by hand in micro 19). Nothing depends on a -debug package.
remove_debug_packages() {
  local -a dbg; mapfile -t dbg < <(pacman -Qq | grep -- '-debug$' || true)
  (( ${#dbg[@]} )) || { ok "no -debug packages"; return 0; }
  run sudo pacman -Rn --noconfirm "${dbg[@]}" && did "removed ${#dbg[@]} -debug package(s): ${dbg[*]}" \
    || warn "could not remove the -debug packages: ${dbg[*]}"
  return 0
}

# pacman_cache_on_home: where / is small (install.sh gives a disk under 320 GiB a 32 GiB root: micro, media-center) and
# /home is its own filesystem, pacman's package cache lives on /home. On micro it held 4.8G of the 32G root (Ben
# 2026-11-06, station-maintenance micro 17). paccache reads CacheDir through pacman-conf, so its weekly trim follows.
# 64 since 2026-12-05 (station-maintenance fleet 39): the 45-49G roots of surfboard, beast-arch and carbon each carried
# 7-8G of cache (one copy of every installed package) and surfboard's / was 80% full; /home has 280-490G free on each.
ROOT_SMALL_GB=${ROOT_SMALL_GB:-64}
pacman_cache_on_home() {
  local f=/etc/pacman.d/fleet-cache.conf dir=/home/pacman-cache old=/var/cache/pacman/pkg size
  size=$(df --output=size -BG / | tail -1 | tr -dc 0-9) || true
  if (( size >= ROOT_SMALL_GB )) || ! mountpoint -q /home; then ok "pacman cache stays on / (${size}G root)"; return 0; fi
  (( DRY_RUN )) || run sudo install -d -m 755 "$dir" || return 1
  if put_etc_file "$f" "# Managed by arch-bootstrap (pacman_cache_on_home): / is under ${ROOT_SMALL_GB}G, so the package cache is on /home.
CacheDir = $dir/" "pacman cache on /home"; then :; fi
  if ! grep -qxF "Include = $f" /etc/pacman.conf; then
    run sudo sed -i "/^\[options\]/a Include = $f" /etc/pacman.conf || return 1
    did "pacman.conf includes $f"
  fi
  # paccache.service ships ProtectHome=yes, which hides this cache: "cachedir '/home/pacman-cache/' does not exist", so
  # the weekly trim failed on every small-root host (micro, media-center, 2026-11-09; station-maintenance fleet 18).
  # Show it just this directory.
  if put_etc_file /etc/systemd/system/paccache.service.d/cache-on-home.conf "# Written by arch-bootstrap (pacman_cache_on_home).
[Service]
ProtectHome=tmpfs
BindPaths=$dir" "paccache can see $dir"; then
    run sudo systemctl daemon-reload || true
    run sudo systemctl reset-failed paccache.service 2>/dev/null || true
  fi
  (( DRY_RUN )) && return 0
  # What is still in the old place: packages move over; download-* are leftovers of interrupted downloads.
  if sudo find "$old" -mindepth 1 -maxdepth 1 \( -type f -o -name 'download-*' \) -print -quit | grep -q .; then
    run sudo find "$old" -mindepth 1 -maxdepth 1 -type f -exec mv -t "$dir" {} + || return 1
    run sudo find "$old" -mindepth 1 -maxdepth 1 -type d -name 'download-*' -exec rm -rf {} + || true
    did "moved the old cache from $old to $dir"
  fi
  return 0
}

# kernel-modules-hook (Ben 2026-11-14): its PreTransaction hook copies the running kernel's modules aside before a
# kernel upgrade and puts them back after, so a module first needed after the upgrade (a USB device, a filesystem,
# nftables) still loads before the reboot. Its own transaction, ahead of the -Su: a hook installed in the same
# transaction as the kernel does not run for it. Old modules go to /usr/lib/modules/.old at boot
# (linux-modules-cleanup.service, setup_kernel_modules_hook) and are deleted after 4 weeks (its tmpfiles rule).
kernel_modules_hook_first() {
  pacman -Qq kernel-modules-hook >/dev/null 2>&1 && return 0
  run sudo pacman -S --needed --noconfirm kernel-modules-hook || return 1
  did "kernel-modules-hook installed before the upgrade"
}

setup_kernel_modules_hook() {
  pacman -Qq kernel-modules-hook >/dev/null 2>&1 || return 0
  if systemctl is-enabled --quiet linux-modules-cleanup.service 2>/dev/null; then
    ok "linux-modules-cleanup enabled"
  else
    run sudo systemctl enable linux-modules-cleanup.service || return 1
    did "linux-modules-cleanup enabled (moves old kernels' modules aside at boot)"
  fi
}

stage_packages() {
  stage_banner "10 packages -- user-space only"

  # Also here, not only in preflight: fleet pushes run from stage 10 on, so machines installed
  # before the drop-in existed (beast-arch, carbon) kept the 5-minute timeout. An espanso build
  # outlived it and its install hit a password prompt nobody saw (2026-10-11).
  sudo_timeout_dropin
  pacman_cache_on_home
  ensure_root_space
  remove_debug_packages

  info "installing from pkglist-userspace.txt -- no kernel, microcode, GPU or firmware"

  local -a all=() want=() missing=()
  mapfile -t all < <(host_pkgs "$SCRIPT_DIR/pkglist-userspace.txt")
  local p plist
  for p in $PROFILES; do
    plist="$SCRIPT_DIR/pkglist-profile-$p.txt"
    [[ -f $plist ]] || die "PROFILES names '$p', but there is no ${plist##*/}"
    info "profile $p: adding ${plist##*/}"
    mapfile -t -O "${#all[@]}" all < <(host_pkgs "$plist")
  done
  partition_by_exclusion "${all[@]}"
  want=("${EX_WANT[@]}")
  report_exclusions

  # `pacman -T` prints only what is genuinely unsatisfied and understands provides
  # and virtual packages, which a loop over `pacman -Qq <name>` does not: `sh` is
  # satisfied by bash but has no package of its own, and `-Qq sh` reports it
  # missing forever. -T exits 127 when anything is unsatisfied, hence the `|| true`.
  mapfile -t missing < <(pacman -T "${want[@]}" 2>/dev/null || true)

  # Holds for this machine from the repo (one package per line, beast-arch 76/87), added to
  # PACMAN_IGNORE (fleet-apply's local ~/.config/fleet/hold).
  local ignore=$PACMAN_IGNORE held
  held=$(repo_holds "$(uname -n)")
  [[ -n $held ]] && ignore=${ignore:+$ignore,}$held
  [[ -n $ignore ]] && info "holding back: $ignore"
  hold_in_pacman_conf "$ignore" || return 1
  ensure_multilib || return 1   # before the sync below, so its database comes down with the rest

  local date=""
  [[ -f $SCRIPT_DIR/repo-date ]] && date=$(<"$SCRIPT_DIR/repo-date")
  if [[ -n $date ]]; then
    # Pinned (beast-arch 76): every package comes from the Arch Linux Archive's copy of the repos
    # on $date, so a commit of arch-bootstrap names exact package versions, and every run moves
    # the machine to them -- forward after a reviewed date bump, BACK after a rollback (-uu).
    # The database never changes under a pinned date, so a refresh here is no partial upgrade.
    pin_repo_date "$date" || return 1
    # What `fleet warm` downloaded ahead for this date (fleet-apply prefetch; fleet-control fleet 39, Ben 2026-12-19):
    # one more cachedir, after pacman.conf's own, so pacman finds those files and still downloads into its own. A
    # --cachedir on the command line replaces pacman.conf's, hence those again first.
    local pf=${XDG_CACHE_HOME:-$HOME/.cache}/fleet-pkg/$date c; local -a pfcache=()
    if [[ -d $pf ]]; then
      while read -r c; do pfcache+=(--cachedir "$c"); done < <(pacman-conf CacheDir)
      pfcache+=(--cachedir "$pf"); info "pre-downloaded: $(find "$pf" -name '*.pkg.tar.*' ! -name '*.sig' | wc -l) package(s) in $pf"
    fi
    # -yy, FORCED: pacman downloads a database only when the server's is newer than the local
    # copy, and the archive's copy of a day is OLDER than one fetched later from a live mirror
    # (or from a later day, after a rollback). With -y the first pinned fpush on 2026-10-09 kept
    # the live mirrors' databases on three machines, so nothing was pinned there.
    # The keyring first, in its own transaction (the Arch wiki's fix): a package signed by a
    # packager key newer than the installed keyring otherwise fails "invalid or corrupted
    # package (PGP signature)".
    if run sudo pacman -Syy --needed --noconfirm archlinux-keyring; then
      kernel_modules_hook_first || return 1
      # One retry: a single stalled download ends the transaction with nothing installed ("Operation too slow", chromium
      # from both media-center:9129 and the archive, 2026-11-25 01:29: micro's fpush failed, Ben -2). The files already
      # fetched stay in the cache, so the second try fetches only what failed.
      run sudo pacman -Suu --needed --noconfirm ${pfcache[@]+"${pfcache[@]}"} ${ignore:+--ignore "$ignore"} ${missing[@]+"${missing[@]}"} || {
        # The retry waits out slow downloads (2026-12-01 14:51: beast-arch, carbon, media-center and surfboard all asked
        # media-center's pacoloco for the same 276 changes at once; it fetches each file once from the slow archive while
        # the others' pacman gave up after 10 s at <1 B/s, on both tries: packages failed on three hosts and their later
        # stages, chores among them, never ran; station-maintenance fleet 39).
        warn "pacman's upgrade failed (above); trying once more in 30 s, without the download timeout"; sleep 30
        run sudo pacman -Suu --needed --noconfirm --disable-download-timeout ${pfcache[@]+"${pfcache[@]}"} ${ignore:+--ignore "$ignore"} ${missing[@]+"${missing[@]}"}
      } || return 1
      [[ -d $pf ]] && run rm -rf "$pf"   # installed: its files are no longer needed (other dates: the next prefetch)
      did "packages at the archive of $date${missing[0]:+; installed ${#missing[@]}: ${missing[*]}}"
    elif (( ${#missing[@]} == 0 )) && synced_since_pin; then
      # The archive down (2026-11-21, hours, fleet-wide): a date this machine already holds needs no sync, so an
      # fpush of other changes goes on. A new date, or a package to install, still stops the stage.
      warn "the archive did not answer; this machine already has the archive of $date and installs nothing new: sync skipped"
    else
      return 1
    fi
  elif (( ${#missing[@]} == 0 )); then
    ok "all ${#want[@]} user-space packages already installed"
  else
    info "${#missing[@]} missing: ${missing[*]}"
    # Unpinned (no repo-date): -Syu rather than -S, and only on the path that actually
    # installs something. Installing against a stale sync database is Arch's
    # partial-upgrade trap, so the refresh has to happen; doing it unconditionally would
    # mean a routine re-run silently upgraded the whole system. The keyring first, as above;
    # never on its own, since -Sy without the -Su would leave the trap for a later `pacman -S`.
    run sudo pacman -Sy --needed --noconfirm archlinux-keyring
    kernel_modules_hook_first
    run sudo pacman -Syu --needed --noconfirm ${ignore:+--ignore "$ignore"} "${missing[@]}"
    did "${#missing[@]} user-space package(s) installed"
  fi

  # informant (micro; Ben 2026-12-20, fleet 39 OSS round 9): its pacman hook aborts any install or upgrade while Arch
  # news is unread. The news from before it came counts as read, at once, or the aur stage's first pacman -U would stop
  # on years of items. New items hold the push at pre-flight (tools/fleet: "unread Arch news").
  if pacman -Q informant >/dev/null 2>&1 && [[ ! -e /var/lib/informant.dat ]]; then
    run sudo informant --no-cache read --all && did "informant: the news before today marked read" \
      || { warn "informant: could not mark the old news read (its hook will stop pacman)"; return 1; }
  fi
  # Its read list wheel-writable, so micro's agent marks news read without sudo (Ben 2026-12-24: "take informant off
  # sudo, and have you read it regularly"; chief-sweep lists the unread items). informant rewrites the file in place.
  if [[ -e /var/lib/informant.dat && $(stat -c %G:%a /var/lib/informant.dat) != wheel:664 ]]; then
    run sudo chgrp wheel /var/lib/informant.dat && run sudo chmod 664 /var/lib/informant.dat && did "informant: read list writable by wheel"
  fi

  # Dropping a package from the lists leaves it installed; naming it in pkglist-remove.txt
  # takes it off every machine at the next run (gemini-cli, 2026-10-14). Only installed
  # names reach pacman, so a re-run is a no-op.
  local -a gone=()
  [[ -f $SCRIPT_DIR/pkglist-remove.txt ]] && mapfile -t gone < <(
    host_pkgs "$SCRIPT_DIR/pkglist-remove.txt" | xargs -r pacman -Qq 2>/dev/null || true)
  if (( ${#gone[@]} )); then
    # Stop their system units first, or a removed server keeps running until the next boot
    # behind a dangling enable symlink (jellyfin, 2026-10-15).
    local -a units=()
    mapfile -t units < <(pacman -Qlq "${gone[@]}" | grep -E '^/usr/lib/systemd/system/[^/@]+\.(service|socket|timer)$' | xargs -r -n1 basename)
    (( ${#units[@]} )) && { run sudo systemctl disable --now "${units[@]}" || true; }
    if run sudo pacman -Rns --noconfirm "${gone[@]}"; then
      did "removed ${#gone[@]} dropped package(s): ${gone[*]}"
    else
      warn "could not remove: ${gone[*]} (something still depends on them?)"
    fi
  fi

  if [[ -f $SCRIPT_DIR/pkglist-hardware.txt ]]; then
    info "held back for stage 15 to decide: \
$(tr '\n' ' ' < "$SCRIPT_DIR/pkglist-hardware.txt")"
  fi
}

# --------------------------------------------------------------------------- 15

# Read `lspci -nnk -d ::0280` (wireless controllers) on stdin; print the packages a
# card with no bound kernel driver needs. Warns about unbound cards it cannot map.
wifi_driver_packages() {
  local line dev="" vid="" bound=0 out=()
  flush() {
    [[ -z $dev ]] && return
    if (( ! bound )); then
      case $vid in
        # Arch dropped the prebuilt broadcom-wl; the dkms build needs the headers
        # of every installed kernel (dkms itself comes as a dependency).
        14e4) out+=(broadcom-wl-dkms)
              local k; for k in linux linux-lts linux-zen linux-hardened; do
                pacman -Qq "$k" >/dev/null 2>&1 && out+=("$k-headers")
              done ;;
        *) warn "Wi-Fi card with no kernel driver, vendor [$vid] -- not guessed: $dev" ;;
      esac
    fi
  }
  while IFS= read -r line; do
    if [[ $line != [[:space:]]* ]]; then
      flush
      dev=$line bound=0
      vid="$(grep -oE '\[[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\]' <<<"$line" | tail -1 | tr -d '[]' | cut -d: -f1 | tr 'A-F' 'a-f')"
    elif [[ $line == *"Kernel driver in use:"* ]]; then
      bound=1
    fi
  done
  flush
  printf '%s\n' "${out[@]}" | sort -u | tr '\n' ' ' | sed 's/ $//'
}

stage_hardware() {
  stage_banner "15 hardware -- DETECT, do not replay"

  # `detected` = everything this hardware calls for, installed or not.
  # `suggest`  = the subset not yet installed. Keeping them apart matters: the
  # drift report compares against DETECTED, so an already-installed package is
  # not mistaken for one this box never needed.
  local -a detected=()

  # -- CPU vendor -> microcode ---------------------------------------------
  local vendor ucode=""
  vendor="$(awk -F': ' '/vendor_id/{print $2; exit}' /proc/cpuinfo)"
  case "$vendor" in
    GenuineIntel) ucode=intel-ucode ;;
    AuthenticAMD) ucode=amd-ucode   ;;
    *)            warn "unrecognised CPU vendor '$vendor' -- microcode is a manual call" ;;
  esac
  if [[ -n $ucode ]]; then
    info "CPU: $vendor -> $ucode"
    detected+=("$ucode")
  fi

  # -- GPU -> driver set ---------------------------------------------------
  local gpu
  gpu="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d controller|display controller' || true)"
  if [[ -z $gpu ]]; then
    warn "no GPU found via lspci (VM, or lspci missing) -- deferring to stage 90"
  else
    printf '%s\n' "$gpu" | sed 's/^/      /'
    local n_gpu; n_gpu="$(grep -c . <<<"$gpu")"
    if (( n_gpu > 1 )); then
      warn "MULTIPLE display devices -- hybrid graphics. Deferred to stage 90, not guessing."
    else
      # Match on the PCI VENDOR ID, never on the description text.
      #
      # The previous test was `grep -Eqi 'amd|ati|radeon'` against the whole
      # lspci line. "ati" is a substring of "compATIble" and of "CorporATIon",
      # both of which appear in essentially every line lspci prints -- so that
      # branch matched everything that was not NVIDIA, and the `intel` branch
      # below it was UNREACHABLE. Carbon (Intel UHD 620) was classified AMD and
      # offered vulkan-radeon + xf86-video-amdgpu, with vulkan-intel left out.
      # Beast-arch only ever looked correct because it genuinely is AMD.
      #
      # Vendor IDs are stable, locale-independent, and not substrings of English:
      #   8086 Intel    1002 AMD/ATI    10de NVIDIA
      # `lspci -nn` always emits them as [vendor:device], distinct from the
      # [0300] class code by having a colon.
      local vendor_id
      vendor_id="$(grep -oE '\[[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\]' <<<"$gpu" \
                   | head -1 | tr -d '[]' | cut -d: -f1 | tr 'A-F' 'a-f' || true)"

      case "$vendor_id" in
        10de)
          warn "NVIDIA detected [10de]. Never guessed here -- open vs proprietary vs"
          warn "nouveau is a real decision with real tradeoffs. Deferred to stage 90."
          ;;
        1002)
          info "GPU: AMD/ATI [1002] -> mesa vulkan-radeon xf86-video-amdgpu (or modesetting)"
          detected+=(mesa vulkan-radeon xf86-video-amdgpu)
          if pacman -Qq ollama >/dev/null 2>&1; then
            info "ollama installed and GPU is AMD -> ollama-vulkan is the accelerated variant"
            detected+=(ollama-vulkan)
          fi
          ;;
        8086)
          info "GPU: Intel [8086] -> mesa vulkan-intel (modesetting; xf86-video-intel is worse)"
          detected+=(mesa vulkan-intel)
          ;;
        "")
          warn "could not read a PCI vendor ID from lspci -- deferred to stage 90"
          ;;
        *)
          warn "unrecognised GPU vendor [$vendor_id] -- deferred to stage 90"
          ;;
      esac
    fi
  fi

  # -- Wi-Fi -> driver --------------------------------------------------------
  # Only cards with NO kernel driver bound are acted on; a bound driver means the
  # kernel (and linux-firmware) already covers it. The one common gap is Broadcom:
  # many of its chips (BCM4313, 43142, 4331, 4360 ...) have no open driver, so the
  # live ISO and a fresh install show no Wi-Fi device at all (iwctl device list is
  # empty). broadcom-wl-dkms builds the module and blacklists b43/bcma/ssb, which
  # would otherwise claim the card first.
  local wifi_line wifi_pkgs
  wifi_line="$(lspci -nnk -d ::0280 2>/dev/null || true)"
  if [[ -z $wifi_line ]]; then
    info "Wi-Fi: no PCI wireless controller (none, or USB) -- nothing to add"
  else
    printf '%s\n' "$wifi_line" | grep -v '^[[:space:]]' | sed 's/^/      /'
    wifi_pkgs="$(wifi_driver_packages <<<"$wifi_line")"
    if [[ -n $wifi_pkgs ]]; then
      info "Wi-Fi: unbound Broadcom card -> $wifi_pkgs (loads at next boot, or: sudo modprobe wl)"
      read -ra _w <<<"$wifi_pkgs"; detected+=("${_w[@]}")
    fi
  fi

  # -- audio firmware ------------------------------------------------------
  if grep -qi 'sof' /proc/asound/cards 2>/dev/null; then
    info "audio: SOF-based codec detected -> sof-firmware"
    detected+=(sof-firmware)
  else
    info "audio: no SOF codec detected -- sof-firmware not needed"
  fi

  # -- boot mode -----------------------------------------------------------
  if [[ -d /sys/firmware/efi ]]; then
    info "boot: UEFI -> efibootmgr and memtest86+-efi are meaningful"
    detected+=(efibootmgr memtest86+-efi)
  else
    info "boot: legacy BIOS -> efibootmgr is NOT meaningful here; skipping"
  fi

  # -- bluetooth -----------------------------------------------------------
  if lsusb 2>/dev/null | grep -qi bluetooth || \
     [[ -n "$(lspci -nn 2>/dev/null | grep -i bluetooth || true)" ]] || \
     compgen -G '/sys/class/bluetooth/*' >/dev/null; then
    info "bluetooth adapter present -> bluez bluez-utils"
    detected+=(bluez bluez-utils)
  else
    info "no bluetooth adapter -- bluez not needed"
  fi

  # -- memory tuning -------------------------------------------------------
  local memgb
  memgb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
  info "RAM: ~${memgb} GiB"
  if (( memgb <= 16 )); then
    info "-> zram-generator is worth having at this size"
    detected+=(zram-generator)
  else
    info "-> zram-generator optional above 16 GiB"
  fi

  # -- report --------------------------------------------------------------

  # Drift is measured against DETECTED, not against what is missing -- otherwise an
  # already-installed package reads as "the reference box needed this and we don't".
  if [[ -f $SCRIPT_DIR/pkglist-hardware.txt && ${#detected[@]} -gt 0 ]]; then
    local drift
    drift="$(comm -13 <(printf '%s\n' "${detected[@]}" | sort -u) \
                      <(sort "$SCRIPT_DIR/pkglist-hardware.txt") \
             | grep -vE '^(base|base-devel|linux|linux-firmware)$' || true)"
    [[ -n $drift ]] && \
      info "on the reference box but not called for here: $(tr '\n' ' ' <<<"$drift")"
  fi

  local -a suggest=()
  local p
  for p in $(printf '%s\n' "${detected[@]}" | sort -u); do
    if pacman -Qq "$p" >/dev/null 2>&1; then
      ok "$p already installed"
    else
      suggest+=("$p")
    fi
  done

  if (( ${#suggest[@]} == 0 )); then
    ok "no hardware packages to add -- everything this box calls for is present"
    return 0
  fi

  printf '\n%s  detected hardware needs these, not yet installed:%s %s\n' \
    "$C_BOLD" "$C_RESET" "${suggest[*]}"

  if (( DRY_RUN )); then
    run sudo pacman -S --needed "${suggest[@]}"
    return 0
  fi

  if confirm "install these hardware packages?"; then
    sudo pacman -S --needed "${suggest[@]}"
    did "hardware packages installed"
  else
    warn "skipped -- install by hand, or see stage 90"
  fi
}

# --------------------------------------------------------------------------- 20

# The kept builds (aur_build_pinned) for two weeks: long enough for a machine that missed an fpush or two. built/ is
# absent until the first build, where find exits 1: that stopped stage aur under set -e (micro, fpush 2026-12-12 08:57).
aur_built_prune() {
  find "${XDG_CACHE_HOME:-$HOME/.cache}/aur-pin/built" -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} + 2>/dev/null || true
}

# aur_build_pinned <name> <aur-commit> <pkgbase> <version>: build that commit (from aur-pin's cache) and install
# the one package <name> from it -- a split pkgbase (espanso) builds several. Earned only by pacman then
# reporting exactly <version>.
aur_build_pinned() {
  local name=$1 pin=$2 base=$3 ver=$4 tmp="" f rc=0; local -a pkgs=() files=()
  # Built once (fleet 39, Ben 2026-12-12 "Reliability: all four"): every build's packages stay in built/<base>@<pin>,
  # and fpush sends the other machines what micro built in its apply (micro goes first and alone, and carries every AUR
  # package more than one machine has). Same archive date, generic -march: the files install anywhere. Found there:
  # installed from them, no clone, no makepkg; if that install fails, they are dropped and the package built here.
  local built="${XDG_CACHE_HOME:-$HOME/.cache}/aur-pin/built/$base@$pin"
  if compgen -G "$built/*.pkg.tar.*" >/dev/null; then
    info "$name: $ver from the fleet's build of $base@${pin:0:8}"
    files=("$built"/*.pkg.tar.*)
  else
    # On disk, not /tmp: micro's /tmp is a 1.8 GB tmpfs, and claude-desktop (clone + src + pkg + .zst) filled it
    # mid-compress on 2026-10-17 ("zstd: Disk quota exceeded"), failing a whole fpush.
    tmp=$(mktemp -d -p "${XDG_CACHE_HOME:-$HOME/.cache}/aur-pin" build.XXXXXX)
    if ! git clone -q "${XDG_CACHE_HOME:-$HOME/.cache}/aur-pin/$base.git" "$tmp/$base" || ! git -C "$tmp/$base" checkout -q "$pin"; then
      warn "$name: cannot check out $base@${pin:0:8}"; rm -rf "$tmp"; return 1
    fi
    info "$name: building $ver from $base@${pin:0:8}"
    # PACMAN_AUTH=sudo: makepkg's default is `sudo -k`, which throws the cached credential away, so every
    # package with missing dependencies asked for the password again. Unanswered, each prompt timed out after
    # 5 minutes and three tripped faillock (surfboard, 2026-10-22, journal: `sudo -k /usr/bin/pacman --asdeps`).
    # A signed source (validpgpkeys: eww's git commit, Ben 2026-11-14) is verified, never skipped: the keys the pinned
    # PKGBUILD names are fetched by fingerprint into a keyring of their own (not the user's), kept between builds.
    local gh="" k; local -a fprs=()
    mapfile -t fprs < <(cd "$tmp/$base" && makepkg --printsrcinfo 2>/dev/null | awk '$1 == "validpgpkeys" {print $3}')
    if (( ${#fprs[@]} )); then
      gh="${XDG_CACHE_HOME:-$HOME/.cache}/aur-pin/gnupg"; mkdir -p "$gh"; chmod 700 "$gh"
      for k in "${fprs[@]}"; do
        GNUPGHOME=$gh gpg -q --list-keys "$k" >/dev/null 2>&1 \
          || GNUPGHOME=$gh gpg -q --keyserver hkps://keyserver.ubuntu.com --recv-keys "$k" \
          || warn "$name: cannot fetch PGP key $k (makepkg will refuse the source)"
      done
    fi
    # One retry: makepkg -s installs the dependencies with pacman's download timeout, and one stalled mirror download
    # failed the stage (mindustry-bin's 405 MB JDK from archive.archlinux.org, VM canary 2026-12-07).
    if ( cd "$tmp/$base" && env ${gh:+GNUPGHOME="$gh"} PACMAN_AUTH=sudo makepkg -s --noconfirm ) \
       || { warn "$name: makepkg did not finish; once more in 30 s"; sleep 30
            ( cd "$tmp/$base" && env ${gh:+GNUPGHOME="$gh"} PACMAN_AUTH=sudo makepkg -sf --noconfirm ); }; then
      mkdir -p "$built"
      while IFS= read -r f; do [[ -f $f ]] && mv "$f" "$built/" && files+=("$built/${f##*/}"); done < <(cd "$tmp/$base" && makepkg --packagelist)
    else
      warn "$name: makepkg failed"; rm -rf "$tmp"; return 1
    fi
    rm -rf "$tmp"
  fi
  # <name>, plus every package of the same build that is already installed: a split pkgbase whose halves pin each
  # other's exact version (nvidia-580xx-utils/-dkms) can only move in one transaction. Alone, each broke the
  # other's dependency and surfboard kept 580.178 beside a 580.196 lib32 (fpush 2026-10-31).
  local pn have_name=0
  for f in "${files[@]}"; do
    pn=$(pacman -Qqp "$f" 2>/dev/null)
    if [[ $pn == "$name" ]]; then pkgs+=("$f"); have_name=1
    elif [[ $(pacman -Qq "$pn" 2>/dev/null) == "$pn" ]]; then pkgs+=("$f"); fi   # exact: -Q also matches providers
  done
  if (( have_name )); then run sudo pacman -U --noconfirm "${pkgs[@]}" || rc=1; else warn "$name: its build made no $name package"; rc=1; fi
  if [[ $name == espanso-x11 ]] && (( ! rc )); then
    f=$(printf '%s\n' "${files[@]}" | grep '/espanso-wayland-[0-9]') || true
    espanso_wayland_install "$f" "$ver" || rc=1
  fi
  # A kept build linked against a library this archive dropped installs fine and still cannot run (fleet 39, 2026-12-19)
  (( rc )) || "$SCRIPT_DIR/tools/aur-pin" broken "$name" >&2 || { warn "$name: its build misses the libraries above"; rc=1; }
  if (( rc )) && [[ -z $tmp ]]; then   # the fleet's build did not install here: build it here instead
    warn "$name: the fleet's build of $base@${pin:0:8} did not install; building it here"
    rm -rf "$built"; aur_build_pinned "$@"; return
  fi
  [[ $(pacman -Q "$name" 2>/dev/null | cut -d' ' -f2) == "$ver" ]] || { warn "$name: installed $(pacman -Q "$name" 2>/dev/null | cut -d' ' -f2), pin says $ver"; return 1; }
  did "$name $ver (pinned ${pin:0:8})"
}

# espanso's two builds side by side (station-maintenance beast-arch 91, Ben 2026-10-17). The X11 build is the
# package; the Wayland one panics with NoCompositor outside a Wayland session (micro 2026-10-17) and the X11 one cannot
# see sway's keys, and the two packages conflict (both own /usr/bin/espanso). So the Wayland binary is copied out of
# the espanso-wayland package the same pinned build makes, into ESPANSO_WL, with the capability its post_install
# sets (it reads /dev/input). The dotfiles' espanso-wayland.service runs it; sway starts that, .xinitrc the X11 one.
ESPANSO_WL=/usr/local/lib/espanso-wayland
espanso_wayland_install() {  # <espanso-wayland .pkg.tar.zst> <version>
  local t; t=$(mktemp -d)
  [[ -f $1 ]] && bsdtar -xf "$1" -C "$t" usr/bin/espanso && printf '%s\n' "$2" > "$t/version" \
    && run sudo install -D -m755 "$t/usr/bin/espanso" "$ESPANSO_WL/espanso" \
    && run sudo setcap cap_dac_override+p "$ESPANSO_WL/espanso" \
    && run sudo install -m644 "$t/version" "$ESPANSO_WL/version"
  local rc=$?; rm -rf "$t"
  (( rc )) && { warn "espanso: Wayland build not installed at $ESPANSO_WL (from '${1:-no package}')"; return 1; }
  did "espanso Wayland build $2 at $ESPANSO_WL/espanso"
}

# ascii-rain (`rain`, a toy in dotfiles rice-show; Ben 2026-11-12), built from one pinned upstream commit into
# ~/.local/bin. Not the AUR's ascii-rain-git: a -git PKGBUILD builds upstream HEAD and names the version after it
# (r11.39396de), so it never matched its pin (r4.72ad7b3) and failed stage aur on micro's first fpush with it.
# rain.c read at this commit: curses and signals only, no file, network or process calls.
ASCII_RAIN_URL=https://github.com/nkleemann/ascii-rain.git
ASCII_RAIN_COMMIT=39396dea0a84b4580f0ee5f46de9de4468566ed0
setup_ascii_rain() {
  local bin=$HOME/.local/bin/rain stamp=$HOME/.local/share/ascii-rain.commit tmp
  if [[ -x $bin && $(cat "$stamp" 2>/dev/null) == "$ASCII_RAIN_COMMIT" ]]; then ok "ascii-rain at ${ASCII_RAIN_COMMIT:0:7}"; return 0; fi
  if (( DRY_RUN )); then info "(dry run) would build ascii-rain ${ASCII_RAIN_COMMIT:0:7} into $bin"; return 0; fi
  tmp=$(mktemp -d)
  if git clone -q "$ASCII_RAIN_URL" "$tmp" && git -C "$tmp" checkout -q "$ASCII_RAIN_COMMIT" && mkdir -p "${bin%/*}" "${stamp%/*}" \
     && gcc -O2 -o "$bin" "$tmp/rain.c" -lncurses; then
    echo "$ASCII_RAIN_COMMIT" > "$stamp"; did "ascii-rain ${ASCII_RAIN_COMMIT:0:7} built into $bin"
  else
    warn "ascii-rain did not build"
  fi
  rm -rf "$tmp"
}

stage_aur() {
  stage_banner "20 aur"
  ensure_root_space
  setup_ascii_rain

  # makepkg needs base-devel (fakeroot, debugedit). It is in pkglist-userspace.txt
  # since 2026-09-30; before that the script assumed pacstrap had installed it, and
  # on a rebuild where it had not, makepkg failed with "Cannot find the fakeroot
  # binary" and -- with stage errors ignored at the time -- stage 20 was marked
  # done with nothing from the AUR installed. Checked here too, so a run with
  # `--only aur` or an excluded base-devel fails with the cause, not a symptom.
  if ! pacman -Q base-devel >/dev/null 2>&1; then
    if (( DRY_RUN )); then
      info "(dry run) base-devel is not installed -- a real run would stop here"
    else
      warn "base-devel is not installed -- makepkg cannot build anything without it"
      todo "sudo pacman -S --needed base-devel    (or re-run stage 10: --redo packages)"
      return 1
    fi
  fi

  # Every AUR package is PINNED to a commit of its AUR repo (pkglist-aur.txt; station-maintenance
  # beast-arch 76). Until 2026-10-17 this stage ran `yay -S` for whatever was missing: a new install
  # took the AUR's code of that moment, unreviewed, and nothing installed was ever updated (google-chrome
  # sat a release behind on two machines). Now `tools/aur-pin plan` names every package whose installed
  # version is not its pin's, and each is built from exactly that commit with makepkg -- forward or back,
  # so every machine converges on the reviewed build. yay is just one more pinned package (for hand use).
  local -a all=() want=() plan=() failed=()
  mapfile -t all < <(host_pkgs "$SCRIPT_DIR/pkglist-aur.txt")   # "# only: host" lines: see host_pkgs
  partition_by_exclusion "${all[@]}"
  want=("${EX_WANT[@]}")
  report_exclusions

  mapfile -t plan < <("$SCRIPT_DIR/tools/aur-pin" plan 2>&1; echo "rc=$?")
  if [[ ${plan[-1]} != rc=0 ]]; then
    warn "tools/aur-pin plan failed: ${plan[*]}"
    return 1
  fi
  unset 'plan[-1]'
  local line name pin base ver n=0
  for line in "${plan[@]}"; do
    read -r name pin base ver <<<"$line"
    [[ " ${want[*]} " == *" $name "* ]] || continue
    # Already moved with another package of its build (aur_build_pinned installs the siblings together).
    # (unless a library it links is gone: aur-pin broken exits 1, and plan listed it to be rebuilt)
    if [[ $(pacman -Q "$name" 2>/dev/null | cut -d' ' -f2) == "$ver" ]] && "$SCRIPT_DIR/tools/aur-pin" broken "$name" >/dev/null; then
      ok "$name $ver (installed with its build)"; n=$((n + 1)); continue; fi
    # pacman -U --noconfirm answers a "remove <conflicting package>?" question No, so remove it first.
    # Surfboard's legacy NVIDIA driver: stage 10's nvidia-prime depends on nvidia-utils, so pacman pulls
    # the current 615 build, which conflicts with nvidia-580xx-utils (fpush 2026-10-23 18:14). The 580xx package
    # provides nvidia-utils, vulkan-driver, opengl-driver and nvidia-libgl, so every dependent stays satisfied.
    if [[ $name == nvidia-580xx-utils && $(pacman -Qq nvidia-utils 2>/dev/null) == nvidia-utils ]]; then   # -Q also matches providers
      run sudo pacman -Rdd --noconfirm nvidia-utils
    fi
    if (( DRY_RUN )); then
      printf '%s  would build:%s %s %s (installed: %s) from %s@%s\n' "$C_DIM" "$C_RESET" "$name" "$ver" \
        "$(pacman -Q "$name" 2>/dev/null | cut -d' ' -f2 || echo none)" "$base" "${pin:0:8}"
      n=$((n + 1)); continue
    fi
    if aur_build_pinned "$name" "$pin" "$base" "$ver"; then n=$((n + 1)); else failed+=("$name"); fi
  done
  aur_built_prune
  if (( ${#failed[@]} )); then
    warn "AUR packages not at their pins: ${failed[*]}"
    return 1
  fi
  if (( n )); then did "$n AUR package(s) built at their pins"; else ok "all ${#want[@]} AUR packages at their pins"; fi

  # A machine whose espanso-x11 was already at its pin never went through the copy above: build once more for it.
  if [[ " ${want[*]} " == *" espanso-x11 "* ]] && (( ! DRY_RUN )); then
    ver=$(pacman -Q espanso-x11 2>/dev/null | cut -d' ' -f2) || true
    if [[ $(cat "$ESPANSO_WL/version" 2>/dev/null) != "$ver" || $(getcap "$ESPANSO_WL/espanso" 2>/dev/null) != *cap_dac_override* ]]; then
      read -r _ pin base _ < <(grep -m1 '^espanso-x11 ' "$SCRIPT_DIR/pkglist-aur.txt")
      aur_build_pinned espanso-x11 "$pin" "$base" "$ver" || return 1
    else ok "espanso Wayland build $ver at $ESPANSO_WL"; fi
  fi

  remove_rambox_hooks   # Rambox is off every host (fleet 67, 2026-12-16)
}

# Rambox left every host 2026-12-16 (Ben; station-maintenance fleet 67: Zen replaced it, Rambox runs its pages without
# Chromium's sandbox). pkglist-remove takes the package; this takes what bootstrap added for it: the perms hook (the
# upstream .deb shipped /opt/rambox 0700) and the ctrl+k patch retired 2026-11-11 (hook, script, app.asar backup).
remove_rambox_hooks() {
  local f
  for f in /etc/pacman.d/hooks/rambox-perms.hook /etc/pacman.d/hooks/rambox-ctrlk.hook /etc/pacman.d/rambox-ctrlk.py \
           /opt/rambox/resources/app.asar.orig; do
    [[ -e $f ]] || continue
    if run sudo rm -f "$f"; then did "removed $f (Rambox retired)"; fi
  done
  return 0
}

# --------------------------------------------------------------------------- 25

# stack from ghcup, not pacman (fleet 39, Ben 2026-12-19): pacman's stack held ~190 haskell-* libraries that every
# Arch upgrade re-registered. `ghcup install stack` adds no stack hook (only the installer script does), so stack still
# fetches its own GHC. Linked into ~/.local/bin: non-interactive shells, fpush and beast-arch's X session (PATH
# ~/.local/bin:/usr/local/bin:/usr/bin, no ~/.ghcup/bin) find it there.
stack_from_ghcup() {
  local g=$HOME/.ghcup/bin/ghcup
  if [[ ! -x $HOME/.ghcup/bin/stack ]]; then
    [[ -x $g ]] || { warn "no ghcup -- cannot install stack"; return 1; }
    run "$g" install stack || return 1
    did "stack $("$HOME/.ghcup/bin/stack" --numeric-version 2>/dev/null) installed by ghcup"
  fi
  if [[ $(readlink "$HOME/.local/bin/stack" 2>/dev/null) != "$HOME/.ghcup/bin/stack" ]]; then
    run mkdir -p "$HOME/.local/bin" && run ln -sfn "$HOME/.ghcup/bin/stack" "$HOME/.local/bin/stack" || return 1
    did "stack linked into ~/.local/bin (-> ~/.ghcup/bin/stack)"
  fi
  have stack || export PATH="$HOME/.local/bin:$PATH"
  ok "stack $(stack --numeric-version 2>/dev/null) (ghcup)"
}

stage_toolchains() {
  stage_banner "25 toolchains"

  # rustup / go / ruby / python-pip / luarocks / mise arrive from pacman in
  # stage 10. What they still need is per-user initialisation. ghcup (and the stack it installs) do not come
  # from pacman; it is installed below.

  # stable AND nightly (Ben, 2026-08-24). beast-arch also carries pinned 1.97.1 and
  # 1.98.0; those are deliberately NOT reproduced -- a pin belongs to whatever
  # project needed it, and baking someone's old pin into every future machine is
  # how a toolchain list rots.
  if have rustup; then
    local rust_have tc
    rust_have="$(rustup toolchain list 2>/dev/null || true)"
    for tc in stable nightly; do
      if printf '%s' "$rust_have" | grep -q "^$tc-"; then
        ok "rust: $tc already installed"
      else
        run rustup toolchain install "$tc"
        did "rust: $tc installed"
      fi
    done
    # Set a default ONLY when there is none. An earlier draft forced it to stable
    # and the dry run caught what that costs: beast-arch's default is a pinned
    # 1.98.0, so a re-run would have silently moved it and broken whatever wanted
    # the pin. Installing a toolchain is additive; repointing the default is not,
    # and nobody asked for it.
    if rustup default 2>/dev/null | grep -q '.'; then
      ok "rust: default is already set ($(rustup default 2>/dev/null | head -1))"
    else
      run rustup default stable
      did "rust: default set to stable"
    fi
    # rust-analyzer for Claude Code's rust-analyzer-lsp plugin (dotfiles .claude/settings.json; Ben 2026-11-11).
    if rustup component list --installed 2>/dev/null | grep -q '^rust-analyzer'; then
      ok "rust: rust-analyzer present"
    elif run rustup component add rust-analyzer; then
      did "rust: rust-analyzer added to the default toolchain"
    else
      warn "rust: rust-analyzer could not be added"
    fi
  else
    warn "rustup missing -- did stage 10 run?"
  fi

  # ghcup: GHC and cabal for Haskell work outside xmonad (Ben, 2026-10-01). Not in
  # the Arch repos (only the AUR's ghcup-hs-bin), so the official installer is used,
  # the way nvm is. Non-interactive, it installs the recommended GHC and cabal, and
  # it does NOT edit shell rc files: .zshrc already sources ~/.ghcup/env. NO_STACK
  # keeps the installer from setting up stack with its hook: xmonad's build relies on stack fetching its own GHC (the
  # resolver in ~/.xmonad/stack.yaml, no system-ghc), and ghcup's stack hook would change that. stack_from_ghcup
  # installs stack itself, without the hook.
  if [[ -x $HOME/.ghcup/bin/ghc && -x $HOME/.ghcup/bin/cabal ]]; then
    ok "ghcup: ghc $("$HOME/.ghcup/bin/ghc" --numeric-version) and cabal $("$HOME/.ghcup/bin/cabal" --numeric-version) present"
  else
    info "installing ghcup with the recommended ghc and cabal"
    # pipefail: without it a failed download pipes nothing into sh, which exits 0.
    run env BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_INSTALL_NO_STACK=1 \
      bash -c "set -o pipefail; curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org | sh"
    did "ghcup installed (ghc + cabal)"
  fi
  stack_from_ghcup || warn "stack missing -- the xmonad stage will fail"

  have go && ok "go present ($(go version))" || warn "go missing"

  # nvm is NOT a pacman package -- it is a shell function installed by script.
  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  if [[ -s $NVM_DIR/nvm.sh ]]; then
    ok "nvm present at $NVM_DIR"
  else
    info "installing nvm"
    # The installer REFUSES to run when NVM_DIR is set but the directory does not
    # exist ("You have $NVM_DIR set to ..., but that directory does not exist"),
    # and NVM_DIR is exported just above. On 2026-09-30 that had to be fixed by
    # hand with mkdir; make it here instead.
    run mkdir -p "$NVM_DIR"
    run bash -c 'curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash'
    did "nvm installed"
  fi

  if (( DRY_RUN )) && [[ -s $NVM_DIR/nvm.sh ]]; then
    # Sourcing nvm and asking `nvm ls` is read-only, so the dry run can answer
    # this properly instead of always claiming it would install. It used to print
    # "would run: nvm install 24" on a machine that already had v24.
    set +eu; # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh"
    if nvm ls --no-colors "$NODE_MAJOR" >/dev/null 2>&1; then
      ok "node v$NODE_MAJOR already installed"
    else
      printf '%s  would run:%s nvm install %s\n' "$C_DIM" "$C_RESET" "$NODE_MAJOR"
      did "node v$NODE_MAJOR installed"
    fi
    set -eu
  elif (( DRY_RUN )); then
    printf '%s  would run:%s nvm install %s\n' "$C_DIM" "$C_RESET" "$NODE_MAJOR"
    did "node v$NODE_MAJOR installed"
  elif [[ -s $NVM_DIR/nvm.sh ]]; then
    # nvm is a function, not a binary -- must be sourced, and it trips `set -u`.
    # It trips `set -e` too: its internal helpers return non-zero as ordinary
    # control flow, so errexit is off for this block and each step that matters is
    # checked by hand. Every exit from the block goes through the one `set -eu`
    # below -- returning early with errexit still off would leave it off for the
    # rest of the run, and the failure would be marked done like before.
    set +eu; # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh"
    local nvm_fail=""

    # `nvm install` on an already-installed version is close to a no-op, but it
    # still resolves the version index over the network on every run. Ask locally.
    if nvm ls --no-colors "$NODE_MAJOR" >/dev/null 2>&1; then
      ok "node v$NODE_MAJOR already installed"
    elif nvm install "$NODE_MAJOR"; then
      did "node v$NODE_MAJOR installed"
    else
      nvm_fail="nvm install $NODE_MAJOR"
    fi

    if [[ -n $nvm_fail ]]; then
      :
    elif [[ "$(nvm alias default --no-colors 2>/dev/null)" == *"v$NODE_MAJOR."* ]]; then
      ok "nvm default alias already -> v$NODE_MAJOR"
    elif nvm alias default "$NODE_MAJOR" >/dev/null; then
      did "nvm default alias set to v$NODE_MAJOR"
    else
      nvm_fail="nvm alias default $NODE_MAJOR"
    fi

    if [[ -z $nvm_fail ]]; then
      if nvm use "$NODE_MAJOR" >/dev/null; then
        ok "node $(node --version) active (pinned to v$NODE_MAJOR)"
      else
        nvm_fail="nvm use $NODE_MAJOR"
      fi
    fi

    if [[ -z $nvm_fail && -n $OBSIDIAN_VAULT ]]; then
      if npm ls -g --depth 0 2>/dev/null | grep -q obsidian-headless; then
        ok "obsidian-headless already installed"
      elif npm install -g obsidian-headless; then
        did "obsidian-headless installed"
      else
        nvm_fail="npm install -g obsidian-headless"
      fi
    fi
    set -eu
    [[ -z $nvm_fail ]] || { warn "failed: $nvm_fail"; return 1; }
  fi

  install_npm_globals
  install_pi_pinned

  # NOTE: no gems are installed by default (Ben, 2026-08-24). `ruby` is in the
  # package list and `gem` is only checked for presence. beast-arch carries a
  # large jekyll/github-pages-looking set installed by hand; it belongs to
  # whatever built it, not to every machine, so there is no pkglist-gem.txt and
  # adding one should be a decision rather than a reflex.
  local t
  for t in mise luarocks gem starship; do
    have "$t" && ok "$t present" || warn "$t missing"
  done

  # mise arrives from pacman in stage 10, but nothing ever asked it to install the
  # tools its config DECLARES -- so a rebuild got the manager and none of the
  # toolchains. Added 2026-08-24.
  #
  # It installs what the CONFIG asks for, which is deliberately not the same as
  # what the reference machine happens to have. beast-arch also carries elixir,
  # erlang and postgres under mise, installed by hand and declared in no config
  # file at all; they belong to a project Ben has left (his call, 2026-08-24) and
  # are NOT reproduced. If they are ever wanted, declaring them is the fix --
  # putting them in a package list is not, because mise owns their versions.
  #
  # XDG_CONFIG_HOME is passed explicitly. mise resolves its config through it, and
  # the systemd/PATH notes elsewhere in this script exist because this box's is
  # non-standard; a stage that assumed ~/.config would silently find no tools and
  # report success.
  if have mise; then
    local mise_missing
    mise_missing="$(XDG_CONFIG_HOME="$XDG_CONFIG_HOME" mise ls --missing 2>/dev/null || true)"
    if [[ -z $mise_missing ]]; then
      ok "mise: every declared tool is already installed"
    else
      info "mise: installing declared tools -- $(printf '%s' "$mise_missing" | tr '\n' ' ')"
      run env XDG_CONFIG_HOME="$XDG_CONFIG_HOME" mise install
      did "mise tools installed"
    fi
  fi

  install_self_distributed_binaries
  install_devvm
  install_nono
  install_gvisor
  install_microsandbox
  install_lean
  install_srt_pinned
  install_activitywatch
  install_claude
  install_herdr_integrations
  report_unmanaged_binaries
}

# herdr's agent-state hooks (station-maintenance beast-arch 67, 2026-10-06). The
# dotfiles track ~/.claude/settings.json, which already points at
# ~/.claude/hooks/herdr-agent-state.sh, but the script itself is herdr's to write and
# deliberately untracked -- so a fresh machine had a hook entry for a missing file
# (media-center: "claude: not installed"). `herdr integration install` is idempotent
# and left the tracked settings.json byte-identical when run on media-center.
install_herdr_integrations() {
  have herdr || return 0
  local agent
  for agent in claude pi; do
    have "$agent" || continue
    if herdr integration status 2>/dev/null | grep -q "^$agent: current"; then
      ok "herdr $agent integration current"
    else
      # herdr writes pi's into ~/.pi/agent/extensions and refuses when it is missing, which it is until pi first runs:
      # a fresh machine failed the toolchains stage there (VM canary, station-maintenance fleet 11, 2026-11-10).
      [[ $agent == pi ]] && run mkdir -p "$HOME/.pi/agent/extensions"
      run herdr integration install "$agent"
      did "herdr $agent integration installed"
    fi
  done
  # herdr machines (Ben 2026-11-13): each host's herdr window also lists the other hosts' workspaces and agents. micro is
  # never added: it takes no ssh, by design (Ben: "a feature, not a bug"). </dev/null: with no terminal, herdr cannot be
  # told yes to stopping an incompatible remote server (that would kill its agents). Saved in ~/.local/state/herdr.
  # Only the hosts Ben works at (micro, beast-arch, carbon); media-center and surfboard are viewed, not viewers.
  if have herdr && [[ " ${HERDR_VIEWERS:-micro beast-arch carbon} " == *" $(uname -n) "* ]]; then
    local m saved
    saved=$(herdr machine list 2>/dev/null | awk '{print $3}') || true
    for m in ${HERDR_MACHINES:-beast-arch carbon media-center surfboard}; do
      [[ $m == "$(uname -n)" ]] && continue
      if grep -qxF "$m" <<<"$saved"; then
        ok "herdr machine $m saved"
      elif run timeout 90 herdr machine add "$m" </dev/null >/dev/null 2>&1; then
        did "herdr machine $m added"
      else
        warn "herdr machine $m: could not add (offline?); next run tries again"
      fi
    done
  fi
  # The herdr skill for Claude (~/.claude/skills/herdr/SKILL.md), regenerated from the installed herdr by the dotfiles'
  # hook (it also runs at every Claude SessionStart, since `herdr update` can happen at any time). Ben 2026-11-13.
  if [[ -f $HOME/.claude/hooks/herdr-skill-sync.sh ]]; then
    run bash "$HOME/.claude/hooks/herdr-skill-sync.sh"
    ok "herdr skill for Claude in sync with $(herdr --version 2>/dev/null | head -1)"
  fi
}

# Terminal-tool plugins, kept at their latest release on every run (Ben 2026-10-18: "this should also update by default.
# i don't want to manage these manually"; station-maintenance beast-arch 118/119). Updates are NOT reviewed one by one:
# a plugin is arbitrary code (herdr-navigator v0.3.6 and smart-enter were read on 2026-10-18), Ben's accepted trade-off.
# Keys and settings stay in the dotfiles; plugin code and yazi's package.toml live only on each machine.
# Benjmhart/herdr-queues (Ben's own, 2026-11-13, station-maintenance fleet 25; was herdr-streams until 2026-11-14):
# python3 only, same. Its jumps across machines also need `herdr-queues watch` (dotfiles, started by xmonad/sway).
# Benjmhart/herdr-inandout (Ben's own, 2026-11-14, station-maintenance fleet 29; was herdr-theoldinout until 2026-11-20):
# python3 only, same. vim's jump list across machines; its daemon is `herdr-inandout` (dotfiles, started by xmonad/sway).
# kryptamine/herdr-auto-title (Ben 2026-11-13: "auto title tab names are ok for now, get them on the other machines";
# fleet 24): names tabs and panes after what runs in them. Its build step downloads the release binary and checks its sha256.
# Benjmhart/herdr-machine-icons (Ben's own, 2026-11-15, fleet 25): python3 only. Each machine's icon on its panes
# ($machine_icon in the sidebar rows); the icon list is in the dotfiles (~/.config/herdr/plugins/config/...).
HERDR_PLUGINS="${HERDR_PLUGINS:-thanhdat77/herdr-navigator Benjmhart/herdr-queues Benjmhart/herdr-inandout kryptamine/herdr-auto-title Benjmhart/herdr-machine-icons}"
YAZI_PLUGINS="${YAZI_PLUGINS:-yazi-rs/plugins:smart-enter yazi-rs/plugins:full-border ndtoan96/ouch Rolv-Apneseth/starship yazi-rs/flavors:dracula}"
install_tui_plugins() {
  local repo tag p
  if have herdr && have cargo; then
    for repo in $HERDR_PLUGINS; do
      # A repo not (yet) public makes GitHub ask for a username: no prompt, no askpass window, just no tag.
      tag=$(newest_tag "https://github.com/$repo")
      [[ -n $tag ]] || { warn "herdr plugin $repo: no release tag found -- left as is"; continue; }
      # Reinstalling at the newer tag is also how the plugin's own updater upgrades.
      # The list shows "[github:<repo>@<tag>]"; `grep -w 0.3.6` never matched "@v0.3.6", so every fpush rebuilt it.
      if herdr plugin list 2>/dev/null | grep -qF "[github:$repo@$tag]"; then
        ok "herdr plugin ${repo#*/} at $tag"
      else
        # Idle priority: a plugin with Rust code compiles a release build, which on micro held the machine at load 17
        # while Ben was signing in (2026-11-28 fpush; people first).
        run nice -n 19 ionice -c3 herdr plugin install "$repo" --ref "$tag" --yes && did "herdr plugin ${repo#*/} at $tag"
      fi
    done
  fi
  # herdr-folders is discontinued (Ben 2026-11-22: "we need never speak of it again"); uninstalled by hand on four hosts
  # 2026-11-25, this catches the rest (micro).
  if have herdr && herdr plugin list 2>/dev/null | grep -q '^- benjmhart.folders '; then
    run herdr plugin uninstall benjmhart.folders >/dev/null && did "herdr plugin benjmhart.folders removed (discontinued)"
  fi
  # herdr-streams became herdr-queues (2026-11-14, fleet 25): the old id goes, its state is read by the new one.
  if have herdr && herdr plugin list 2>/dev/null | grep -q '^- benjmhart.streams '; then
    run herdr plugin uninstall benjmhart.streams >/dev/null && did "herdr plugin benjmhart.streams removed (now herdr-queues)"
  fi
  # herdr-theoldinout became herdr-inandout (0.4.0, 2026-11-20): the old id goes, and a running old daemon is swapped for
  # the new one with its display (else prefix+o waits for the next login). The new daemon moves the old history over.
  if have herdr && herdr plugin list 2>/dev/null | grep -q '^- benjmhart.oldinout '; then
    run herdr plugin uninstall benjmhart.oldinout >/dev/null && did "herdr plugin benjmhart.oldinout removed (now herdr-inandout)"
  fi
  local op ev
  for op in $(pgrep -u "$USER" -f '[o]ldinout.py daemon'); do
    [[ -x $HOME/.local/bin/herdr-inandout ]] || break
    ev=$(tr '\0' '\n' < "/proc/$op/environ" | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XAUTHORITY|SWAYSOCK|XDG_RUNTIME_DIR)=' | tr '\n' ' ') || true
    kill "$op" && env $ev setsid -f "$HOME/.local/bin/herdr-inandout" >/dev/null 2>&1 </dev/null \
      && did "herdr-inandout daemon started (was herdr-oldinout)"
  done
  # The fold plugin lives in the dotfiles (~/.config/herdr/fold; Ben 2026-11-01), so it is linked, not installed: the
  # link points at the checkout, and an fpush moving the dotfiles updates it. No cargo needed.
  if have herdr && [[ -f $HOME/.config/herdr/fold/herdr-plugin.toml ]]; then
    if herdr plugin list 2>/dev/null | grep -q '^- local.fold '; then ok "herdr plugin local.fold linked"
    else run herdr plugin link "$HOME/.config/herdr/fold" >/dev/null && did "herdr plugin local.fold linked"; fi
  fi
  # A plugin installed into a running server never gets its startup run (herdr runs those at server start), so
  # herdr-machine-icons tagged no pane until a pane or agent appeared (fleet 25, 2026-11-15). Tagging is idempotent.
  local mi
  mi=$(herdr plugin list --plugin benjmhart.machine-icons --json 2>/dev/null | jq -r '.result.plugins[0].plugin_root // empty' 2>/dev/null || true)
  if [[ -n $mi && -f $mi/machine_icons.py ]] && herdr status server 2>/dev/null | grep -q '^status: running'; then
    (cd "$mi" && python3 machine_icons.py) && ok "herdr machine icons tagged" || warn "herdr machine icons: tagging failed -- next run"
  fi
  # herdr-queues parking on (Ben 2026-11-25: "parking should be an optional setting that is turned on in my config";
  # station-maintenance fleet 51). The setting lives in herdr-queues' synced state, so this only matters on a fleet
  # with none yet; the suggestion stays at its default (3 days, popup only, no sidebar token).
  local qr
  qr=$(herdr plugin list --plugin benjmhart.queues --json 2>/dev/null | jq -r '.result.plugins[0].plugin_root // empty' 2>/dev/null || true)
  if [[ -n $qr && -f $qr/queues.py ]]; then
    if (cd "$qr" && python3 queues.py park 2>/dev/null) | jq -e '.park == true' >/dev/null 2>&1; then ok "herdr-queues parking on"
    else (cd "$qr" && run python3 queues.py park on >/dev/null) && did "herdr-queues parking on" || warn "herdr-queues: park on failed -- next run"; fi
  fi
  # A running server keeps the config.toml it started with, so new key bindings (the navigator's prefix+t) did nothing
  # after an fpush until a reload (station-maintenance beast-arch 118, 2026-10-18).
  if have herdr && herdr status server 2>/dev/null | grep -q '^status: running'; then
    run herdr server reload-config >/dev/null && ok "herdr server config reloaded"
  fi
  if have ya; then
    for p in $YAZI_PLUGINS; do
      grep -qF "use = \"$p\"" "$XDG_CONFIG_HOME/yazi/package.toml" 2>/dev/null \
        || { run ya pkg add "$p" && did "yazi plugin $p"; }
    done
    # A failed upgrade (network) is a warning, not a stopped stage 60.
    if run ya pkg upgrade >/dev/null; then ok "yazi plugins at their latest"; else warn "yazi plugins: upgrade failed -- next run"; fi
  fi
}

# agent-decide (Ben's own, Benjmhart/agent-decide, herdr-decide until 2026-12-05; station-maintenance fleet 62): `decide` shows every agent's pending
# decision on every machine, one at a time, and answers it. Agents write theirs with `decide ask`; the Claude hooks
# (dotfiles settings.json) record AskUserQuestion. Release copy at the newest v* tag, as agent-upgrade; on PATH as decide.
# barva (Ben 2026-12-03): pulses the terminal background in time with the music (`barva pulse-term`; the dotfiles'
# `barva-dracula` uses the theme's colours). Upstream is archived and the AUR package builds a branch that no longer
# exists, so the PyPI release (0.7.0, read 2026-12-03: ~500 lines, numpy + libpulse-simple via ctypes) via uv.
install_barva() {
  have uv || return 0
  if uv tool list 2>/dev/null | grep -q '^barva v0.7.0'; then ok "barva 0.7.0"
  else run uv tool install --quiet barva==0.7.0 && did "barva 0.7.0" || warn "barva: install failed -- next run"; fi
}

# Free GPU CLIs (station-maintenance fleet 82, 2026-12-14): modal (Modal's $30/month credit), kaggle (~30 GPU h/week),
# colab (google-colab-cli, Google's own: `colab usage` reads the compute units). PyPI releases via uv, pinned; each needs
# Ben's one sign-in (modal setup; ~/.kaggle/kaggle.json; colab's OAuth), which bootstrap never does. kaggle 2.2.5 imports
# six without declaring it (ModuleNotFoundError at start): --with six.
GPU_CLIS=(modal==1.7.0 kaggle==2.2.5 google-colab-cli==0.8.1)
install_gpu_clis() {
  have uv || return 0
  local p list; list=$(uv tool list 2>/dev/null)
  for p in "${GPU_CLIS[@]}"; do
    if grep -q "^${p%%==*} v${p##*==}\$" <<<"$list"; then ok "$p"
    else run uv tool install --quiet --force $([[ $p == kaggle* ]] && echo --with six) "$p" && did "$p" || warn "$p: install failed -- next run"; fi
  done
}

# newest_tag URL: URL's newest v* tag (pre-releases below their release: versionsort.suffix=-). On a host in
# PINNED_HOSTS (micro; fleet 39, Ben 2026-12-17 "Pin on micro only": prompt injection) the tag pins-micro.txt names
# instead, and only while it still points at the pinned commit; else empty, and the caller leaves what is installed.
# A pin moves only by a commit to pins-micro.txt (tools/micro-pins bump), which fpush's review and goldfish read.
PINNED_HOSTS="${PINNED_HOSTS:-micro}"
pinned_here() { [[ " $PINNED_HOSTS " == *" $(uname -n) "* ]]; }
newest_tag() {
  local u=${1%.git} n pu t s h
  if pinned_here; then
    read -r n pu t s < <(awk -v u="$u" '$1 !~ /^(#|mkt:)/ { x = $2; sub(/\.git$/, "", x); if (x == u) { print; exit } }' \
      "$SCRIPT_DIR/pins-micro.txt" 2>/dev/null) || true
    [[ -n ${t:-} ]] || { warn "$u: no pin in pins-micro.txt -- left as is (this host takes only reviewed versions)"; return 0; }
    h=$("$SCRIPT_DIR/tools/micro-pins" tag-sha "$1" "$t")
    [[ -n $h ]] || { warn "$u: cannot read tag $t (network?) -- left as is"; return 0; }
    [[ $h == "$s" ]] || { attention "$u: tag $t now points at ${h:0:7}, not the pinned ${s:0:7} -- left as is; look before bumping"; return 0; }
    echo "$t"; return 0
  fi
  # Unreachable = no tag, never a failure: a 300 s hang then rc 128 under pipefail ended beast-arch's services stage
  # (fpush 2026-12-18 17:30, fleet 39); every caller already says "network? -- left as is" on an empty answer.
  { GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true timeout 30 git -c versionsort.suffix=- ls-remote --tags --refs --sort=-v:refname "$1" 'v*' \
    2>/dev/null </dev/null || true; } | sed -n '1s|.*refs/tags/||p'
}
# micro: every Claude plugin marketplace checkout at its pin (tools/micro-pins check). One that is not (a bumped pin,
# or a checkout that moved) is put at the pin, its installed plugins reinstalled from it: until 12-25 only agent-decide
# was, so 9a664fd's browser-steering security pin never reached micro (fleet 39). Failing that, an ATTENTION.
check_micro_pins() {
  pinned_here && have claude || return 0
  local out l n u t s ref p ps c=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins
  out=$("$SCRIPT_DIR/tools/micro-pins" check 2>&1) && { ok "Claude plugin marketplaces at their pins"; return 0; }
  while IFS= read -r l; do
    [[ $l == MOVED* ]] || continue
    n=${l#MOVED }; n=${n%% *}
    read -r _ u t s < <(awk -v m="mkt:$n" '$1 == m' "$SCRIPT_DIR/pins-micro.txt")
    ref=$t; [[ $t == - ]] && ref=$s
    ps=$(jq -r --arg m "@$n" '.plugins | keys[] | select(endswith($m))' "$c/installed_plugins.json" 2>/dev/null) || true   # before remove drops them
    run claude plugin marketplace remove "$n" >/dev/null 2>&1 || true
    if run claude plugin marketplace add "${u#https://github.com/}#$ref" >/dev/null \
       && [[ $(git -C "$c/marketplaces/$n" rev-parse HEAD 2>/dev/null) == "$s" ]]; then
      for p in $ps; do
        run claude plugin install "$p" >/dev/null || attention "$p: reinstall at its pin failed -- next run"
      done
      did "Claude plugin marketplace $n at its pin $t ${s:0:7} (at each session's restart)"
    else attention "Claude plugin marketplace ${l#MOVED }: putting it at the pin failed"; fi
  done <<<"$out"
  return 0
}

# release_checkout NAME DIR URL: DIR checked out at URL's newest v* tag; non-zero (warned) when it could not be.
release_checkout() {
  local n=$1 d=$2 url=$3 tag
  tag=$(newest_tag "$url")
  [[ -n $tag ]] || { warn "$n: no release tag found -- left as is"; return 1; }
  [[ -d $d/.git ]] || run git clone -q "$url" "$d" || { warn "$n: clone failed -- next run"; return 1; }
  [[ $(git -C "$d" remote get-url origin) == "$url" ]] || run git -C "$d" remote set-url origin "$url"   # agent-decide's 2026-12-05 rename
  if [[ $(git -C "$d" describe --tags --exact-match 2>/dev/null) == "$tag" ]]; then ok "$n at $tag"
  else run git -C "$d" fetch -q --tags && run git -C "$d" -c advice.detachedHead=false checkout -q "$tag" \
      && did "$n at $tag" || { warn "$n: checkout of $tag failed -- next run"; return 1; }
  fi
}

install_herdr_decide() {
  local d=$HOME/.local/share/herdr-decide   # folder keeps its old name: the links point into it
  have python3 || return 0
  local was; was=$(git -C "$d" rev-parse HEAD 2>/dev/null) || true
  release_checkout herdr-decide "$d" https://github.com/Benjmhart/agent-decide || return 0
  # agent-next (Ben 2026-12-08, herdr-queues' tool): every agent's next jobs on one screen; needs decide.py beside
  # `decide`; other hosts need nothing (it pipes itself over ssh). Sources: dotfiles ~/.config/agent-next/sources.
  release_checkout agent-next "$HOME/.local/share/agent-next" https://github.com/Benjmhart/agent-next &&
    { [[ $(readlink "$HOME/.local/bin/agent-next") == $HOME/.local/share/agent-next/agent_next.py ]] && ok "agent-next on PATH" ||
      { run ln -sfn "$HOME/.local/share/agent-next/agent_next.py" "$HOME/.local/bin/agent-next" && did "agent-next on PATH"; }; }
  local c   # errands: decide's sibling, Ben's own to-dos at a machine (from 0.3.0; fleet 64)
  # tabs: owned browser tabs (0.6.0; fleet 64). at-desk: the machine Ben is at, freshest X input (0.10.0; fleet 71)
  # decide-broker (0.27.0; fleet 85): the socket sandboxed benches ask and file errands through
  for c in decide errands tabs at-desk decide-broker; do
    local f=$d/${c//-/_}.py
    [[ -f $f ]] || continue
    if [[ $(readlink "$HOME/.local/bin/$c") == "$f" ]]; then ok "$c on PATH"
    else run mkdir -p "$HOME/.local/bin" && run ln -sfn "$f" "$HOME/.local/bin/$c" && did "$c on PATH" || warn "$c: link into ~/.local/bin failed -- next run"; fi
  done
  # The machines decide, tabs and at-desk ask (one "name ssh-target" per line). Without it only herdr's list counts, and
  # media-center and surfboard have none: at-desk there knew only itself (fleet 71, 2026-12-06).
  local mf=$HOME/.config/decide/machines mc=$'# name  ssh target; written by arch-bootstrap (DESK_HOSTS)' m
  # Not micro: it takes no ssh in (ops.sh), as herdr's own list leaves it out.
  # Only the hosts with outbound ssh (CLOUD_BOX_CLIENTS) list peers: the tailnet grants media-center and surfboard none,
  # and media-center's xmobar spent 5 s per peer a minute on "rejected due to acl" (fleet 39, 2026-12-08).
  local dh=${DESK_HOSTS:-beast-arch carbon media-center surfboard}
  [[ " $CLOUD_BOX_CLIENTS " == *" $(uname -n) "* ]] || dh=$(uname -n)
  for m in $dh; do mc+=$'\n'"$m $m"; done
  if [[ $(cat "$mf" 2>/dev/null) != "$mc" ]]; then run mkdir -p "${mf%/*}" && printf '%s\n' "$mc" > "$mf" && did "decide: machines file"; fi
  # tabs: which DevTools ports are Ben's Chromiums (decisions.md "Browsers"), on every machine that has their profiles:
  # carbon runs both too, and had no file (2026-12-06). The mlabs sentinel names its machine (social-browser.sh).
  local bf=$HOME/.config/decide/browsers bc=$'# name  DevTools port  sentinel title (start of the first tab title; decisions.md "Browsers"); written by arch-bootstrap'
  [[ -d $HOME/.config/chromium-personal ]] && bc+=$'\npersonal 9223 PERSONAL BROWSER (Ben)'
  [[ -d $HOME/projects/social-browser && -d $HOME/.config/chromium ]] && bc+=$'\nmlabs 9222 MLABS-BROWSER '"$(uname -n)"
  if [[ $bc == *$'\n'* && $(cat "$bf" 2>/dev/null) != "$bc" ]]; then
    run mkdir -p "${bf%/*}" && printf '%s\n' "$bc" > "$bf" && did "tabs: browsers file"
  fi
  # 0.4.0: decide reaches agents only through connectors on PATH (decide-connector-herdr, -tmux); none = no agents.
  for c in "$d"/connectors/decide-connector-*; do
    [[ -f $c ]] || continue
    [[ $(readlink "$HOME/.local/bin/${c##*/}") == "$c" ]] || { run ln -sfn "$c" "$HOME/.local/bin/${c##*/}" && did "${c##*/} on PATH"; }
  done
  # decide-broker's unit (fleet 85): one socket per bench at $XDG_RUNTIME_DIR/bench/<name>/decide.sock, benches named in
  # ~/.config/decide/benches (read at start; it exits 1 on an empty list, hence the condition). Whatever writes that
  # list restarts the unit: a list made after login starts nothing until then (fleet 89's rollout writes it).
  if [[ -f $d/decide_broker.py ]]; then
    local bu=$HOME/.config/systemd/user/decide-broker.service bw
    bw=$'[Unit]\nDescription=decide-broker: sandboxed benches ask through decide and file errands (agent-decide)\nConditionFileNotEmpty=%h/.config/decide/benches\n\n[Service]\nExecStart=%h/.local/bin/decide-broker\nRestart=on-failure\nRestartSec=30\n\n[Install]\nWantedBy=default.target'
    if [[ $(cat "$bu" 2>/dev/null) == "$bw" ]]; then ok "decide-broker unit up to date"
    elif (( DRY_RUN )); then info "(dry run) would write $bu"
    else mkdir -p "${bu%/*}" && printf '%s\n' "$bw" > "$bu" && systemctl --user daemon-reload && did "wrote $bu"
      systemctl --user try-restart decide-broker.service 2>/dev/null || true; fi
    # a running broker keeps the old release's code: restart it when the checkout moved (herdr-queues, 2026-12-31)
    if [[ -n $was && $was != "$(git -C "$d" rev-parse HEAD 2>/dev/null)" ]]; then
      run systemctl --user try-restart decide-broker.service && did "decide-broker restarted on the new release" || warn "decide-broker: restart failed"
    fi
    (( DRY_RUN )) || systemctl --user enable --now decide-broker.service >/dev/null 2>&1 || warn "could not enable decide-broker"
  fi
  # decide-expire (0.33.0; Ben 2026-12-17, orchestrator brief agent-momentum-2026-12-17 item 1): a card's stated default
  # is taken at its deadline. agent-decide owns the unit: `decide expire install` rewrites it only when it differs.
  if grep -q '"expire"' "$d/decide.py" 2>/dev/null; then
    local eo
    if (( DRY_RUN )); then info "(dry run) would run decide expire install"
    # Through the PATH link, which the unit's ExecStart records: a new tag then leaves the unit as is.
    elif eo=$("$HOME/.local/bin/decide" expire install 2>&1); then [[ $eo == *unchanged* ]] && ok "decide-expire timer on" || did "decide-expire: $eo"
    else warn "decide expire install failed -- next run: $eo"; fi
  fi
  # The Claude plugin (the skill agents read) follows the tools' release: beast-arch's sat at 0.19.2 beside 0.23.0
  # tools, so agents never learned errands --after (herdr-queues inbox 20261216-151735, Ben dream 2026-12-16).
  # Applies at each session's restart. Only where the plugin is installed (dotfiles settings.json enables it).
  local want have_v
  want=$(jq -r .version "$d/.claude-plugin/plugin.json" 2>/dev/null)
  have_v=$(jq -r '.plugins["agent-decide@agent-decide"][0].version // empty' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json" 2>/dev/null)
  if pinned_here; then :   # micro: check_micro_pins puts its marketplace at the pin (pins-micro.txt mkt:agent-decide)
  elif have claude && [[ -n $want && -n $have_v ]]; then
    # at or past the release (the marketplace follows main, which can be ahead of the tag): leave it
    if [[ $(printf '%s\n' "$want" "$have_v" | sort -V | head -1) == "$want" ]]; then ok "agent-decide plugin at $have_v"
    else run claude plugin marketplace update agent-decide >/dev/null && run claude plugin update agent-decide@agent-decide >/dev/null \
      && did "agent-decide plugin $have_v -> $want (at each session's restart)" || warn "agent-decide plugin: update failed -- next run"; fi
  fi
  return 0
}

# agent-upgrade (Ben's own, Benjmhart/agent-upgrade; station-maintenance fleet 40): restarts Claude Code sessions onto
# the installed version gracefully (winds down loops and background work, Remote Control, /loop typed back). Replaced
# chores/claude-restart 2026-11-23 (Ben: "1 thru 4"). The release copy sits at the newest v* tag, as HERDR_PLUGINS do;
# its main moves only on a tagged release. beast-arch drives it from herdr's startup
# loop (`setup herdr`); the others from a systemd timer, a `once` pass every 10 min (`setup systemd`). State stays in
# the chore's folder so its markers carry over. The Claude plugin (dotfiles settings.json) adds the hooks and
# /upgrade-agents; its SessionStart hook keeps <state>/current pointing at it, which setup then prefers.
AGENT_UPGRADE_HERDR_HOSTS="${AGENT_UPGRADE_HERDR_HOSTS:-beast-arch}"
install_agent_upgrade() {
  local d=$HOME/.local/share/agent-upgrade url=https://github.com/Benjmhart/agent-upgrade tag kind=systemd
  # The bash chore shares upgrade.lock but not the heartbeat a systemd pass would stand aside on: never both.
  if systemctl --user is-enabled --quiet chore-claude-restart.timer 2>/dev/null; then
    run systemctl --user disable --now chore-claude-restart.timer && did "chore claude-restart off (agent-upgrade replaces it)"
  fi
  have python3 && have claude || return 0
  tag=$(newest_tag "$url")
  [[ -n $tag ]] || { warn "agent-upgrade: no release tag found -- left as is"; return 0; }
  [[ -d $d/.git ]] || run git clone -q "$url" "$d" || { warn "agent-upgrade: clone failed -- next run"; return 0; }
  if [[ $(git -C "$d" describe --tags --exact-match 2>/dev/null) == "$tag" ]]; then
    ok "agent-upgrade at $tag"
  else
    run git -C "$d" fetch -q --tags && run git -C "$d" -c advice.detachedHead=false checkout -q "$tag" \
      && did "agent-upgrade at $tag" || { warn "agent-upgrade: checkout of $tag failed -- next run"; return 0; }
  fi
  [[ " $AGENT_UPGRADE_HERDR_HOSTS " == *" $(uname -n) "* ]] && kind=herdr
  # An fpush runs over ssh: set the environment setup writes into its env file and units, rather than inherit it.
  local -a e=(env -u AGENT_UPGRADE_TELL -u HERDR_SOCKET_PATH PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
    AGENT_UPGRADE_STATE="$HOME/.local/state/claude-restart" AGENT_UPGRADE_MAX_WAIT=30)
  # No AGENT_UPGRADE_TELL anywhere (Ben 2026-11-25, "is this firing every 10 mins? stop it."): the orchestrator is no
  # longer told after restarts. setup copies the env file's values back in, so an old TELL line goes first.
  [[ -f $HOME/.config/agent-upgrade/env ]] && grep -q '^AGENT_UPGRADE_TELL=' "$HOME/.config/agent-upgrade/env" \
    && { run sed -i '/^AGENT_UPGRADE_TELL=/d' "$HOME/.config/agent-upgrade/env"; did "agent-upgrade: no longer tells the orchestrator"; }
  # setup(write=False) gives the files it would write: rerun it only when one differs (it relinks/re-enables).
  if "${e[@]}" python3 -c 'import os,sys; sys.path.insert(0, sys.argv[1]); import agent_upgrade as a
f = a.setup(sys.argv[2], write=False)
sys.exit(0 if all(os.path.exists(p) and open(p).read() == c for p, c in f.items()) else 1)' "$d" "$kind" 2>/dev/null \
     && if [[ $kind == systemd ]]; then systemctl --user is-enabled --quiet agent-upgrade.timer 2>/dev/null
        else herdr plugin list 2>/dev/null | grep -q '^- benjmhart.agent-upgrade '; fi; then
    ok "agent-upgrade scheduled ($kind)"
  else
    run "${e[@]}" python3 "$d/agent_upgrade.py" setup "$kind" && did "agent-upgrade scheduled ($kind)" \
      || warn "agent-upgrade: setup $kind failed -- next run"
  fi
  # Its Claude plugin (the session hooks): Claude Code never updates it by itself, beast-arch still ran 0.6.1 beside a
  # v0.7.1 copy (herdr-queues, 2026-12-26). As agent-decide's above; micro's marketplace is pinned (pins-micro.txt).
  local have_v
  have_v=$(jq -r '.plugins["agent-upgrade@agent-upgrade"][0].version // empty' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json" 2>/dev/null)
  if pinned_here || [[ -z $have_v ]]; then :
  elif [[ $(printf '%s\n' "${tag#v}" "$have_v" | sort -V | head -1) == "${tag#v}" ]]; then ok "agent-upgrade plugin at $have_v"
  elif run claude plugin marketplace update agent-upgrade >/dev/null && run claude plugin update agent-upgrade@agent-upgrade >/dev/null; then
    did "agent-upgrade plugin $have_v -> ${tag#v} (at each session's restart)"
  else warn "agent-upgrade plugin: update failed -- next run"; fi
}

# agent-refresh (Ben's own, Benjmhart/agent-refresh; station-maintenance fleet 64, inbox 20261205-140902-herdr-queues):
# a pass every 10 min asks a Claude agent below 60% context to save its handoff, then /clear + "Continue from your
# handoff". Imports agent_upgrade from ~/.local/share/agent-upgrade, so it runs after install_agent_upgrade. Newest v*
# tag, like agent-upgrade. Its setup has no dry run: rerun it only when the units don't point at this copy.
# browser-steering (Ben's Claude plugin, herdr-plugins; station-maintenance fleet 64, Ben 2026-12-06 "Plugin, pinned by
# tag"): the image-downscale + browser-budget hooks and the browser skill. Its version on every machine is pins-micro.txt's
# mkt:browser-steering line (Ben 2026-12-28 "Move it": no agent may write settings.json, where it was). The settings entry
# stays as it is: `marketplace add` refuses a ref other than that entry's, and an entry unlike what was added hides the
# marketplace (2.1.358). So it is added at the entry's ref once, then the checkout is moved to the pin, commit checked.
install_browser_steering() {
  local c=${CLAUDE_CONFIG_DIR:-$HOME/.claude} m p=browser-steering@browser-steering tag sha ref was v
  have claude && have jq || return 0
  read -r _ _ tag sha < <(awk '$1 == "mkt:browser-steering"' "$SCRIPT_DIR/pins-micro.txt" 2>/dev/null) || true
  [[ -n ${sha:-} ]] || return 0
  m=$c/plugins/marketplaces/browser-steering
  ref=$(jq -r '.extraKnownMarketplaces["browser-steering"].source.ref // empty' "$c/settings.json" 2>/dev/null) || true
  was=$(jq -r '.["browser-steering"].source.ref // empty' "$c/plugins/known_marketplaces.json" 2>/dev/null) || true
  # the entry's ref changed since the add: hidden, every update says "not found" (carbon + surfboard, 2026-12-31): add again
  if [[ ! -d $m/.git || ( -n $ref && $was != "$ref" ) ]]; then
    run claude plugin marketplace add "Benjmhart/browser-steering#${ref:-$tag}" >/dev/null || { warn "browser-steering: marketplace not added -- next run"; return 0; }
  fi
  if [[ $(git -C "$m" rev-parse HEAD 2>/dev/null) != "$sha" ]]; then
    run git -C "$m" fetch -q --depth 1 origin "+refs/tags/$tag:refs/tags/$tag" || { warn "browser-steering: $tag not fetched (network?) -- left as is"; return 0; }
    (( DRY_RUN )) || [[ $(git -C "$m" rev-parse "$tag^{commit}" 2>/dev/null) == "$sha" ]] || { attention "browser-steering: tag $tag is not the pinned ${sha:0:7} -- left as is; look before bumping"; return 0; }
    run git -C "$m" -c advice.detachedHead=false checkout -q "$tag" || { warn "browser-steering: checkout of $tag failed -- next run"; return 0; }
  fi
  v=$(jq -r --arg p "$p" '.plugins[$p][0].gitCommitSha // empty' "$c/plugins/installed_plugins.json" 2>/dev/null) || true
  if [[ $v == "$sha" ]]; then ok "browser-steering plugin at $tag"
  elif run claude plugin $([[ -n $v ]] && echo update || echo install) "$p" >/dev/null; then did "browser-steering plugin at $tag (at each session's restart)"
  else warn "browser-steering: install at $tag failed -- next run"; fi
}

# point-here (Ben's Claude plugin): off micro nothing updated it, beast-arch sat at 0.3.2 beside a 0.3.4 (agent-upgrade,
# 2026-12-31). Its marketplace follows main, which may be past the pins-micro.txt line: that is fine off micro.
update_point_here() {
  local f=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json sha was now q='.plugins["point-here@point-here"][0].gitCommitSha // empty'
  pinned_here && return 0
  have claude && have jq || return 0
  sha=$(awk '$1 == "mkt:point-here" { print $4 }' "$SCRIPT_DIR/pins-micro.txt" 2>/dev/null) || true
  was=$(jq -r "$q" "$f" 2>/dev/null) || true
  [[ -n $sha && -n $was ]] || return 0   # not installed here
  if [[ $was == "$sha" ]]; then ok "point-here plugin at ${sha:0:7}"; return 0; fi
  if run claude plugin marketplace update point-here >/dev/null && run claude plugin update point-here@point-here >/dev/null; then
    now=$(jq -r "$q" "$f" 2>/dev/null) || true
    if [[ $now == "$was" ]]; then ok "point-here plugin at ${was:0:7} (newest)"
    else did "point-here plugin ${was:0:7} -> ${now:0:7} (at each session's restart)"; fi
  else warn "point-here plugin: update failed -- next run"; fi
}

install_agent_refresh() {
  local d=$HOME/.local/share/agent-refresh url=https://github.com/Benjmhart/agent-refresh tag
  have python3 && have claude && [[ -f $HOME/.local/share/agent-upgrade/agent_upgrade.py ]] || return 0
  tag=$(newest_tag "$url")
  [[ -n $tag ]] || { warn "agent-refresh: no release tag found -- left as is"; return 0; }
  [[ -d $d/.git ]] || run git clone -q "$url" "$d" || { warn "agent-refresh: clone failed -- next run"; return 0; }
  if [[ $(git -C "$d" describe --tags --exact-match 2>/dev/null) == "$tag" ]]; then
    ok "agent-refresh at $tag"
  else
    run git -C "$d" fetch -q --tags && run git -C "$d" -c advice.detachedHead=false checkout -q "$tag" \
      && did "agent-refresh at $tag" || { warn "agent-refresh: checkout of $tag failed -- next run"; return 0; }
  fi
  # An fpush runs over ssh: set the environment setup writes into the unit (PATH), rather than inherit it; the check
  # runs with the same, so a release that changes the unit text is rewritten. setup_systemd(write=False): v0.1.2+.
  local e=(env -u HERDR_SOCKET_PATH PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin")
  if "${e[@]}" python3 -c 'import os,sys; sys.path.insert(0, sys.argv[1]); import agent_refresh as a
f = a.setup_systemd(write=False)
sys.exit(0 if all(os.path.exists(p) and open(p).read() == c for p, c in f.items()) else 1)' "$d" 2>/dev/null \
     && systemctl --user is-enabled --quiet agent-refresh.timer 2>/dev/null; then
    ok "agent-refresh scheduled"
  else
    run "${e[@]}" python3 "$d/agent_refresh.py" setup systemd >/dev/null \
      && run systemctl --user daemon-reload && run systemctl --user enable --now agent-refresh.timer \
      && did "agent-refresh scheduled (every 10 min)" || warn "agent-refresh: setup failed -- next run"
  fi
}

# keybind-find (Benjmhart/keybind-find, public since 2026-10-27): xmonad's mod-/ writes the keymap and starts it
# (station-maintenance beast-arch 108/127). Follows the NEWEST VERSION TAG (Ben, 2026-10-27: "track new releases going
# forward"; 2026-10-31: 1.0 everywhere), so a new version reaches each host at its next run with no commit here and no
# fpush review. KEYBIND_FIND_TAG=<tag> pins it. The tag, not GitHub's release list: cargo builds the tag, and v1.0.0 was
# tagged before its release page existed. versionsort.suffix=- puts v1.0.0-rc.1 below v1.0.0. Into ~/.cargo/bin, which is on
# xmonad's PATH. Every host with a window manager, lean ones too (32 crates, 17 s on carbon); none without one -- a
# server or remote dev box (Ben, 2026-10-25).
KEYBIND_FIND_URL=https://github.com/Benjmhart/keybind-find.git
install_keybind_find() {
  have Xorg || have sway || { info "keybind-find: no window manager here, skipped"; return 0; }
  have cargo || { warn "keybind-find: no cargo -- not installed"; return 0; }
  local tag=${KEYBIND_FIND_TAG:-}
  [[ -n $tag ]] || tag=$(newest_tag "$KEYBIND_FIND_URL")
  [[ -n $tag ]] || { warn "keybind-find: cannot read its newest version tag (network?) -- left as is"; return 0; }
  # || true: not installed yet = grep exits 1, and under set -euo pipefail that silently ended stage 60 (media-center, 2026-10-23).
  local have_kf; have_kf=$(cargo install --list 2>/dev/null | grep '^keybind-find ' || true)
  local mark="$STATE_DIR/keybind-find.tag" v=${tag#v} tmp
  if [[ $have_kf == *"(/"* ]]; then
    # Installed from a local checkout (`cargo install --path .`, beast-arch where it is developed): never replaced.
    ok "keybind-find from a local checkout, left as is: $have_kf"
  elif [[ $(cat "$mark" 2>/dev/null) == "$tag" || ( ! -s $mark && $have_kf == *"?tag=$tag#"* ) ]]; then
    ok "keybind-find at $tag"
  else
    # The release's static musl binary, checked against its SHA256SUMS: a cargo build took 7m42s on micro (fpush
    # 2026-12-17 19:08, fleet 39). No binary on the release (CI still building, or an old tag): build it as before.
    (( DRY_RUN )) && { run "keybind-find $tag: release binary into ~/.cargo/bin"; return 0; }
    tmp=$(mktemp -d)
    local base=https://github.com/Benjmhart/keybind-find/releases/download/$tag f=keybind-find-$v-x86_64-unknown-linux-musl.tar.gz
    if curl -fsSL -o "$tmp/$f" "$base/$f" && curl -fsSL -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" \
      && (cd "$tmp" && grep -F "  $f" SHA256SUMS | sha256sum -c --quiet) && tar xzf "$tmp/$f" -C "$tmp" \
      && install -Dm755 "$tmp/${f%.tar.gz}/keybind-find" "$HOME/.cargo/bin/keybind-find"; then
      rm -rf "$tmp"; mkdir -p "$STATE_DIR"; echo "$tag" > "$mark"
      did "keybind-find at $tag (release binary)"; return 0
    fi
    rm -rf "$tmp"; info "keybind-find: no release binary for $tag -- building it"
    # The package by name: the repo holds a second binary crate (keybind-find-toy) and cargo will not pick one.
    run nice -n 19 ionice -c3 cargo install --locked --force --git "$KEYBIND_FIND_URL" --tag "$tag" keybind-find \
      && { rm -f "$mark"; did "keybind-find at $tag"; } \
      || warn "keybind-find: build failed -- mod-/ writes the keymap but starts nothing"
  fi
}

# Idle terminal games (Ben 2026-11-29: "idle terminal games are my priority"), played beside the agents. Strangers'
# repos, so each is PINNED to a commit read before it went in; a bump is a commit here, so fpush shows it. Hosts with
# a window manager, like keybind-find. Each built with cargo --locked; at idle priority so nobody at the desk feels it.
#  - terminactory (`tfac`, gitlab.com/snipedbywifi/terminactory, 2026-11-15): idle factory. build.rs only embeds the
#    game's .md pages; no network; runs pbcopy/wl-copy/xclip for its Copy button; ratatui, serde, signal-hook, libc.
#    Not wired to Claude's Stop hook (`tfac hook`).
#  - termfarm (idle farming) was here 2026-11-29 .. 2026-12-25: Ben's try verdict "remove it"; uninstalled below.
#  - incrust (github Antiz96, an Arch package maintainer; 2026-11-29, v1.1.2): idle game about compiling. No build.rs,
#    no network; runs `genact` (pkglist-userspace) for its compile animation, if installed; state in XDG state/runtime.
#  - skylode (idle mining) was here 2026-11-29 .. 2026-12-24: Ben's try verdict "its bad remove it"; uninstalled below.
#  - cli-dungeon (github SofusA, 2026-11-29, v0.1.0): idle dice-RPG dungeon crawl; `cli-dungeon play` advances it.
#    Workspace; no build.rs, no network, runs nothing; sqlite (sqlx) in XDG data. 113 s to build on beast-arch.
#  - hoshi (space empire) and pqcli (Progress Quest) were here 2026-12-06 .. 2026-12-30: Ben's try verdict "drop this"; uninstalled below.
#  name crate url rev
IDLE_GAMES=(
  "terminactory terminactory https://gitlab.com/snipedbywifi/terminactory.git 6d76220bddef2ab8d8885a5df85dfe47235f7bb6"
  "incrust incrust https://github.com/Antiz96/incrust.git 7d8f0f3f43e37df49e78821b220a278c8d8db4eb"
  "cli-dungeon cli-dungeon https://github.com/SofusA/cli-dungeon.git f34c07d5a0866a6ea090c7f22a7f09d1222251e2"
)
install_idle_games() {
  have Xorg || have sway || { info "idle games: no window manager here, skipped"; return 0; }
  if [[ $(uv tool list 2>/dev/null) == *"pqcli v"* ]]; then  # dropped 2026-12-30, like hoshi below
    run uv tool uninstall pqcli && did "pqcli removed (dropped)" || warn "pqcli: uninstall failed -- next run"
  fi
  have cargo || { warn "idle games: no cargo -- not installed"; return 0; }
  local g name crate url rev list; list=$(cargo install --list 2>/dev/null || true)
  for crate in skylode-tui termfarm hoshi; do  # dropped by Ben's try verdicts, 2026-12-24, 12-25 and 12-30
    grep -q "^$crate " <<< "$list" || continue
    run cargo uninstall "$crate" >/dev/null && did "$crate removed (dropped)" || warn "$crate: uninstall failed -- next run"
  done
  for g in "${IDLE_GAMES[@]}"; do
    read -r name crate url rev <<< "$g"
    if grep -q "^$crate .*?rev=$rev#" <<< "$list"; then
      ok "$name at ${rev:0:7}"
    else
      run nice -n 19 ionice -c3 cargo install --locked --force --git "$url" --rev "$rev" "$crate" \
        && did "$name at ${rev:0:7}" \
        || warn "$name: build failed -- next run"
    fi
  done
}

# voxl (tembo/voxl, crate voxl-server; station-maintenance fleet 60, Ben 2026-11-28): this machine's screen in a browser
# tab, with input and sound, and screenshots for agents. Served on 127.0.0.1:6901 only, on demand by ~/.local/bin/voxl-start
# (dotfiles); viewers come through ssh (`peek <host>` on micro or carbon), so nothing listens on the tailnet.
# Not on a no-inbound host (micro): it only views. PINNED: a days-old remote-control server moves by a reviewed commit
# here, never by itself. 62 s to build on beast-arch; at idle priority so nobody at the desk feels it. Deps (x264,
# libyuv, opus, libpulse, clang, esbuild) are in pkglist-userspace.txt.
VOXL_VERSION=0.4.0
install_voxl() {
  have Xorg || { info "voxl: no X here, skipped"; return 0; }
  grep -qx '# no-inbound' "$SECRETS_DIR/ssh/authorized_keys/$(uname -n)" 2>/dev/null \
    && { info "voxl: a viewer here (no-inbound), not served"; return 0; }
  have cargo && have esbuild || { warn "voxl: no cargo or esbuild -- not installed"; return 0; }
  if [[ $(cargo install --list --root "$HOME/.local" 2>/dev/null) == *"voxl-server v$VOXL_VERSION:"* ]]; then
    ok "voxl at $VOXL_VERSION"
  else
    run nice -n 19 ionice -c3 cargo install --locked --force --root "$HOME/.local" voxl-server --version "$VOXL_VERSION" \
      && did "voxl at $VOXL_VERSION" \
      || { warn "voxl: build failed -- next run"; return 0; }
  fi
  # Not started here or at login: voxl hides the desk's cursor while it runs (XFixesHideCursor, voxl-server 0.4.0
  # src/desktop.rs:113). peek and voxl-shot start it on demand; it stops itself when idle (dotfiles voxl-start).
}

# The vault's sync is a service: enabled but stopped means notes stop moving. earlyoom killed it on beast-arch
# (2026-10-30 21:56), it exited 0, Restart=on-failure left it down for 14 h, and the next fpush failed verify. Restart=
# always fixes the cause (unit in the dotfiles); this heals a stopped one, and reloads first when the unit file changed,
# since fleet-apply does not reload user units after a dotfiles move.
keep_obsidian_sync_running() {
  [[ -n $OBSIDIAN_VAULT ]] && state_done obsidian || return 0
  systemctl --user is-enabled --quiet obsidian-sync.service 2>/dev/null || return 0
  if [[ $(systemctl --user show -p NeedDaemonReload --value obsidian-sync.service 2>/dev/null) == yes ]]; then
    run systemctl --user daemon-reload
  fi
  if systemctl --user is-active --quiet obsidian-sync.service; then
    ok "obsidian-sync running"
  else
    run systemctl --user start obsidian-sync.service && did "obsidian-sync started (it was stopped)" \
      || warn "obsidian-sync would not start: journalctl --user -u obsidian-sync"
  fi
}

# zathura opens PDFs (Ben, 2026-10-25; it was Chromium). xdg-mime writes only that line of ~/.config/mimeapps.list,
# so each host's other choices (the browser, undecided on micro) stay its own.
set_default_pdf_viewer() {
  have zathura || return 0
  local app=org.pwmt.zathura.desktop
  if [[ $(xdg-mime query default application/pdf 2>/dev/null) == "$app" ]]; then
    ok "PDFs open in zathura"
  else
    run xdg-mime default "$app" application/pdf && did "PDFs open in zathura" \
      || warn "xdg-mime could not make zathura the PDF default"
  fi
}

# qutebrowser is the default browser on a lean host (Ben 2026-11-15, micro: "qutebrowser default on micro - yes";
# Vivaldi was, and is lighter only by not autostarting there). xdg-settings sets text/html and the http(s) handlers in
# ~/.config/mimeapps.list. Other hosts keep their own choice.
set_default_browser_lean() {
  profile_on lean && have qutebrowser || return 0
  local app=org.qutebrowser.qutebrowser.desktop
  if [[ $(xdg-settings get default-web-browser 2>/dev/null) == "$app" ]]; then
    ok "default browser: qutebrowser"
  else
    run xdg-settings set default-web-browser "$app" && did "default browser: qutebrowser" \
      || warn "xdg-settings could not make qutebrowser the default browser"
  fi
}

# Claude Code. Ben's call 2026-08-24 to install it, unlike nono and zed which are
# reported only.
#
# It is a NATIVE build, not the npm package: installs land in
# ~/.local/share/claude/versions/<version> with ~/.local/bin/claude symlinked at
# the current one, which is what this box has. Once present it manages itself --
# `claude update` -- so this only has to solve the fresh-machine case.
#
# The endpoint was VERIFIED rather than remembered (2026-08-24): it returns 200
# and serves a bash script taking [stable|latest|VERSION]. Overridable, because a
# hardcoded vendor URL is exactly the line that rots quietly.
install_claude() {
  [[ -n ${CLAUDE_INSTALL_URL:-} ]] || CLAUDE_INSTALL_URL="https://claude.ai/install.sh"

  if have claude; then
    ok "claude present ($(claude --version 2>/dev/null | head -1))"
    info "it self-updates: run 'claude update' when you want a newer build"
    return 0
  fi

  if (( DRY_RUN )); then
    printf '%s  would run:%s curl -fsSL %s | bash\n' "$C_DIM" "$C_RESET" "$CLAUDE_INSTALL_URL"
    did "claude installed"
    return 0
  fi

  if run bash -c "curl -fsSL '$CLAUDE_INSTALL_URL' | bash"; then
    did "claude installed"
  else
    warn "claude install failed from $CLAUDE_INSTALL_URL"
    todo "install it by hand; see https://claude.com/claude-code"
    return 0
  fi

  # The installer puts claude in ~/.local/bin, which a first run from the console does not have on PATH
  # yet: install_herdr_integrations then skipped claude and verify failed (surfboard, 2026-10-23).
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) : ;;
    *) export PATH="$HOME/.local/bin:$PATH" ;;
  esac
}

# Binaries this machine relies on that NOTHING here installs, and honestly cannot.
# Added 2026-08-24 after a sweep found five of them in ~/.local/bin against one
# (herdr) that the script actually manages.
#
# This function deliberately does NOT install anything. Each of these arrives
# through its vendor's own installer, and none of those endpoints is recorded
# anywhere on this box -- `nono --help` offers pack management, not self-install,
# and its embedded URLs are sandbox-policy examples, not a download host. Writing
# a plausible-looking curl line for any of them would be exactly the confidently
# wrong line this project cannot afford: it would appear to work until the day
# someone rebuilds under pressure.
#
# So it REPORTS. A rebuild that is missing these now says so, instead of coming up
# quietly incomplete, which is the failure this whole sweep was chasing.
#
# Format: <binary>|<what it is, and why its absence matters>
UNMANAGED_BINARIES=(
  "nono|the agent sandbox. Its absence is a SECURITY regression, not a missing convenience -- see beast-arch task 45"
  "zed|editor, vendor installer, lives in ~/.local/zed.app"
)

report_unmanaged_binaries() {
  local entry name why present=0 absent=0

  for entry in "${UNMANAGED_BINARIES[@]}"; do
    IFS='|' read -r name why <<< "$entry"
    if have "$name"; then
      ok "$name present (not managed by this script -- it updates itself)"
      present=$(( present + 1 ))
    else
      warn "$name is NOT installed, and this script cannot install it"
      todo "  $why"
      absent=$(( absent + 1 ))
    fi
  done

  # meetily is deliberately absent from the list above. It was built from source
  # into ~/build for beast-arch task 50, which is closed and whose audio Ben tore
  # down; .xinitrc still autostarts it but guards on the path, so a machine
  # without it is correct rather than broken. Reproducing a retired tool is worse
  # than not reproducing it.

  (( absent )) && info "$absent binary/binaries above need a manual install on a fresh machine"
  return 0
}

# Global npm packages from pkglist-npm.txt. Added 2026-08-24: a sweep found six
# globals on beast-arch and exactly one -- obsidian-headless -- installed by this
# script, so a rebuild silently dropped the rest.
#
# Must run INSIDE the nvm-sourced part of stage 25, against the pinned node.
# Installing globals against a system node puts them somewhere the pinned node
# will not look, which fails in the confusing direction: `npm ls -g` shows them
# and the command is still not found.
install_npm_globals() {
  local list="$SCRIPT_DIR/pkglist-npm.txt"
  [[ -f $list ]] || return 0

  local -a all=() want=() missing=()
  mapfile -t all < <(host_pkgs "$list")   # "# only:" / "# not:" lines, as in the pacman lists
  (( ${#all[@]} )) || { info "npm: nothing listed"; return 0; }

  partition_by_exclusion "${all[@]}"
  want=("${EX_WANT[@]}")
  report_exclusions
  (( ${#want[@]} )) || return 0

  if ! have npm; then
    warn "npm not on PATH -- skipping ${#want[@]} global(s). Did the nvm block run?"
    return 0
  fi

  # Ask npm ONCE and match locally. `npm ls -g <name>` per package is a process
  # spawn each, and on a scoped name it is easy to get a false negative.
  local installed
  # npm ls exits non-zero over any extraneous/invalid dependency; the listing is
  # still complete, and under pipefail + errexit that would kill the stage.
  # "name@version" per line. A list entry "name@version" must match exactly (a pin: a different version is reinstalled
  # at the pinned one); a bare "name" matches any version.
  installed="$(npm ls -g --depth 0 --parseable --long 2>/dev/null | awk -F: 'NR > 1 { print $2 }' || true)"

  local pkg name
  for pkg in "${want[@]}"; do
    name=${pkg%@*}; [[ -n $name ]] || name=$pkg   # "@scope/x" has no version; "@scope/x@1.2.3" does
    if { [[ $name != "$pkg" ]] && printf '%s\n' "$installed" | grep -qxF "$pkg"; } ||
       { [[ $name == "$pkg" ]] && printf '%s\n' "$installed" | awk -v n="$name@" 'index($0, n) == 1 { f = 1 } END { exit !f }'; }; then
      ok "npm: $pkg already installed"
    else
      missing+=("$pkg")
    fi
  done

  if (( ${#missing[@]} == 0 )); then
    ok "npm: all ${#want[@]} global(s) already installed"
    return 0
  fi

  info "npm: ${#missing[@]} missing: ${missing[*]}"
  run npm install -g "${missing[@]}"
  did "${#missing[@]} npm global(s) installed"
}

# pi from its pinned lockfile (npm/pi, written by tools/pi-pin): `npm ci` into ~/.local/share/pi/<version>, linked as
# ~/.local/bin/pi, so pi and every dependency are exactly the hash-checked versions in this repo. Not `npm install -g`:
# from 1.4 pi ships no npm-shrinkwrap.json, so a global install floats every dependency (Ben 2026-11-14: "pin the
# versions"). Its plugins (@ollama/pi-web-search) stay npm globals: pi finds them through `npm root -g`.
install_pi_pinned() {
  local src=$SCRIPT_DIR/npm/pi v dir d
  [[ -f $src/package-lock.json ]] || return 0
  have npm || { warn "npm not on PATH -- pi not installed"; return 0; }
  v=$(jq -r '.packages[""].dependencies["@earendil-works/pi-coding-agent"]' "$src/package-lock.json")
  dir=$HOME/.local/share/pi/$v
  if [[ -x $dir/node_modules/.bin/pi ]] && cmp -s "$src/package-lock.json" "$dir/package-lock.json"; then
    ok "pi $v (pinned) already installed"
  else
    run rm -rf "$dir.new"
    run mkdir -p "$dir.new"
    run cp "$src/package.json" "$src/package-lock.json" "$dir.new/"
    # --ignore-scripts as pi's own installer: no dependency runs code at install time
    if ! (cd "$dir.new" && run npm ci --ignore-scripts --omit=dev --include=optional --no-fund --no-audit); then
      warn "pi $v: npm ci failed -- the pi already here stays"; return 0
    fi
    run rm -rf "$dir"
    run mv "$dir.new" "$dir"
    did "pi $v installed from its lockfile"
  fi
  run mkdir -p "$HOME/.local/bin"
  run ln -sfn "$dir/node_modules/.bin/pi" "$HOME/.local/bin/pi"
  if npm ls -g --depth 0 @earendil-works/pi-coding-agent >/dev/null 2>&1; then
    run npm uninstall -g @earendil-works/pi-coding-agent
    did "the unpinned global pi removed (it came first on PATH)"
  fi
  for d in "$HOME"/.local/share/pi/*/; do [[ ${d%/} == "$dir" ]] || run rm -rf "${d%/}"; done
}

# srt (@anthropic-ai/sandbox-runtime, Apache-2.0): bwrap + a domain-allowlist proxy, the agy benches' sandbox
# (station-maintenance beast-arch 161). beast-arch only. From its lockfile (npm/srt: 5 packages, every one from the
# registry with an sha512 integrity, checked 2026-12-13); bump by regenerating it (npm install --package-lock-only).
# Needs socat (pkglist, beast-arch) and bubblewrap.
install_srt_pinned() {
  [[ $HOSTNAME_SHORT == beast-arch ]] || return 0
  local src=$SCRIPT_DIR/npm/srt v dir
  [[ -f $src/package-lock.json ]] || return 0
  have npm || { warn "npm not on PATH -- srt not installed"; return 0; }
  v=$(jq -r '.packages[""].dependencies["@anthropic-ai/sandbox-runtime"]' "$src/package-lock.json")
  dir=$HOME/.local/share/srt/$v
  if [[ -x $dir/node_modules/.bin/srt ]] && cmp -s "$src/package-lock.json" "$dir/package-lock.json"; then
    ok "srt $v (pinned) already installed"
  else
    run rm -rf "$dir.new"
    run mkdir -p "$dir.new"
    run cp "$src/package.json" "$src/package-lock.json" "$dir.new/"
    if ! (cd "$dir.new" && run npm ci --ignore-scripts --omit=dev --no-fund --no-audit); then
      warn "srt $v: npm ci failed"; return 0
    fi
    run rm -rf "$dir"
    run mv "$dir.new" "$dir"
    did "srt $v installed from its lockfile"
  fi
  run mkdir -p "$HOME/.local/bin"
  run ln -sfn "$dir/node_modules/.bin/srt" "$HOME/.local/bin/srt"
}

# Tools that are neither pacman, AUR, cargo nor npm: single binaries published by
# their upstream and updated in place. Installing them here rather than committing
# them to a dotfiles repo keeps a self-updating binary from leaving the repo
# permanently dirty, and keeps the repo from carrying a large blob per version.
# herdr older than the pin (station-maintenance fleet 26, Ben 2026-11-13: "update herdr everywhere with the next
# fpush with any graceful handling you need"). With a server running: wait until no agent is working (up to 5 min),
# then `herdr update --handoff`, which carries panes and their processes to the new server (rehearsed on beast-arch
# and surfboard; agents keep running). Still busy after 5 min: left for the next run. herdr finds its servers by user,
# not $HOME, so this acts on every running session of this user.
herdr_update() {
  local cur=$1 ver=$2 busy=0 i
  if ! herdr status server 2>/dev/null | grep -q '^status: running'; then
    run herdr update && did "herdr $cur -> $(herdr --version 2>/dev/null | awk '{print $2}')"
    return 0
  fi
  for (( i = 0; i < 30; i++ )); do
    busy=$(herdr agent list 2>/dev/null | python3 -c 'import json,sys; print(sum(a.get("agent_status") == "working" for a in json.load(sys.stdin)["result"]["agents"]))' 2>/dev/null || echo 0)
    (( busy == 0 || DRY_RUN )) && break
    (( i )) || info "herdr $cur -> $ver: waiting for $busy working agent(s) to finish (up to 5 min)"
    sleep 10
  done
  if (( busy && ! DRY_RUN )); then
    warn "herdr $cur -> $ver: $busy agent(s) still working after 5 min -- not updated; next run, or 'herdr update --handoff'"
    return 0
  fi
  if run herdr update --handoff; then
    did "herdr $cur -> $(herdr --version 2>/dev/null | awk '{print $2}'), live handoff (reattach clients with 'herdr')"
  else
    warn "herdr update --handoff failed -- left at $cur"
  fi
  return 0
}

install_self_distributed_binaries() {
  # herdr -- terminal multiplexer. Referenced by xmonad's startup hook
  # (spawnOnOnce "2" "~/bin/term -e herdr"), so a machine without it fails at login
  # with "command not found".
  # Pinned: the release publishes no checksum or attestation, so the sha256 here is
  # the only integrity check (task 76). Bump both together. An installed copy older
  # than the pin is brought up to herdr's latest by herdr_update below (fleet 26);
  # `herdr update` may also move it past the pin at any time.
  local ver=0.9.5 arch sum asset
  case "$(uname -m)" in
    x86_64)         arch=linux-x86_64;  sum=14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d ;;
    aarch64|arm64)  arch=linux-aarch64; sum=17d7536f2da50859523680ef279dffcac8e4a235f4e46fe8da6c2ec44141897c ;;
    *) warn "no herdr build for $(uname -m) -- skipping"; return 0 ;;
  esac
  asset="https://github.com/herdrdev/herdr/releases/download/v$ver/herdr-$arch"

  if have herdr; then
    local cur; cur=$(herdr --version 2>/dev/null | awk '{print $2}')
    if [[ -n $cur && $(printf '%s\n' "$ver" "$cur" | sort -V | head -1) == "$ver" ]]; then
      ok "herdr $cur (pin $ver)"
    else
      herdr_update "$cur" "$ver"
    fi
    return 0
  fi

  if (( DRY_RUN )); then
    printf '%s  would run:%s install herdr %s from %s\n' "$C_DIM" "$C_RESET" "$ver" "$asset"
    return 0
  fi

  mkdir -p "$HOME/.local/bin"
  if curl -fsSL "$asset" -o "$HOME/.local/bin/herdr.tmp" \
     && echo "$sum  $HOME/.local/bin/herdr.tmp" | sha256sum -c --quiet; then
    chmod +x "$HOME/.local/bin/herdr.tmp"
    mv "$HOME/.local/bin/herdr.tmp" "$HOME/.local/bin/herdr"
    ok "herdr installed ($("$HOME/.local/bin/herdr" --version 2>/dev/null | head -1))"
  else
    rm -f "$HOME/.local/bin/herdr.tmp"
    warn "herdr download failed or checksum mismatch from $asset"
  fi

  case ":$PATH:" in
    *":$HOME/.local/bin:"*) : ;;
    *) todo "~/.local/bin is not on PATH -- herdr will not be found until it is" ;;
  esac
}

# devvm (devvm.dev, MIT) over Lima: the pi-local bench's VM sandbox (station-maintenance beast-arch 161, orchestrator
# briefs/bench-sandboxes-2026-12-13.md). beast-arch only. Pins checked 2026-12-13: devvm's SHA256SUMS against its
# minisign key RWSjzFsn7ETaijKJ2y7F4DtZobXmyv+LmdclJwZP/KmAkLUwOCzWF/2b, Lima's SHA256SUMS.asc against Akihiro
# Suda's GPG key C020EA876CE4E06C7AB95AEF49524C6F9F638F1A (Lima isn't in the Arch repos). The sha256s below are the
# integrity check at install; bump version and sum together, after checking the signatures again. Lima goes in
# ~/.local (bin/ + share/lima, as devvm's own installer does). qemu-system-x86 + qemu-img come from pkglist.
install_devvm() {
  [[ $HOSTNAME_SHORT == beast-arch && $(uname -m) == x86_64 ]] || return 0
  local lima_ver=2.3.1 lima_sum=7689effbf7725295236084c620d8f6c53e3a5a8d262f14c92fd2e19459e51f13
  local devvm_ver=0.1.0 devvm_sum=fc939a651614917404766c8bf1c7f64aed8c136605e133e0602c55101a82284c
  local lima_url="https://github.com/lima-vm/lima/releases/download/v$lima_ver/lima-$lima_ver-Linux-x86_64.tar.gz"
  local devvm_url="https://github.com/devvmhq/devvm/releases/download/v$devvm_ver/devvm-$devvm_ver-linux-amd64.tar.gz"
  local have_lima=0 have_devvm=0
  [[ $("$HOME/.local/bin/limactl" --version 2>/dev/null) == "limactl version $lima_ver" ]] && have_lima=1
  [[ $("$HOME/.local/bin/devvm" --version 2>/dev/null) == "$devvm_ver" ]] && have_devvm=1
  if (( have_lima && have_devvm )); then ok "devvm $devvm_ver, Lima $lima_ver"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install Lima %s and devvm %s into ~/.local (pinned sha256)\n' "$C_DIM" "$C_RESET" "$lima_ver" "$devvm_ver"
    return 0
  fi
  local tmp; tmp=$(mktemp -d)
  mkdir -p "$HOME/.local/bin"
  if (( ! have_lima )); then
    if curl -fsSL -o "$tmp/lima.tgz" "$lima_url" && echo "$lima_sum  $tmp/lima.tgz" | sha256sum -c --quiet \
       && tar -xzf "$tmp/lima.tgz" -C "$HOME/.local" ./bin/limactl ./bin/lima ./share/lima; then
      ok "Lima $lima_ver installed"
    else
      warn "Lima $lima_ver: download failed or checksum mismatch: devvm left out"; rm -rf "$tmp"; return 0
    fi
  fi
  if (( ! have_devvm )); then
    if curl -fsSL -o "$tmp/devvm.tgz" "$devvm_url" && echo "$devvm_sum  $tmp/devvm.tgz" | sha256sum -c --quiet \
       && tar -xzf "$tmp/devvm.tgz" -C "$tmp" "devvm-$devvm_ver-linux-amd64/devvm" \
       && install -m755 "$tmp/devvm-$devvm_ver-linux-amd64/devvm" "$HOME/.local/bin/devvm"; then
      ok "devvm $devvm_ver installed"
    else
      warn "devvm $devvm_ver: download failed or checksum mismatch"
    fi
  fi
  rm -rf "$tmp"
}

# nono (nolabs-ai/nono, Apache-2.0): Landlock + seccomp sandbox with a phantom-token proxy: the pi-deepseek bench
# (beast-arch 161). Pin checked 2026-12-13: sha256 = SHA256SUMS.txt, and `gh attestation verify --repo nolabs-ai/nono`
# passed (built by .github/workflows/release.yml at refs/tags/v0.83.0). Bump both lines after the same checks.
# install_gvisor: gVisor's runsc for the free-llm bench (rootless podman --runtime; station-maintenance beast-arch 161).
# Release 20261207.4: the tarball's sha256 is the same in the GitHub release's SHA256SUMS and Google's release bucket;
# upstream publishes no signature or attestation for it. A stamp file says what is installed (runsc not run here).
install_gvisor() {
  [[ $HOSTNAME_SHORT == beast-arch && $(uname -m) == x86_64 ]] || return 0
  local ver=20261207.4 sum=bbec3ad65c71044ef77c5af01a6e963c8800ef9f3898c7310e59353f39c02959 tmp
  local url="https://github.com/google/gvisor/releases/download/release-$ver/gvisor-x86_64.tar.zstd"
  local stamp=$HOME/.local/share/gvisor/version dir=$HOME/.local/share/gvisor/$ver
  # runsc runs its sentry from gvisor-bin/ beside its own (symlink-resolved) path: both go in $dir (2026-12-13: runsc
  # alone failed with sidecar "gvisor_sentry" not usable).
  if [[ -x $dir/gvisor-bin/gvisor_sentry && $(readlink "$HOME/.local/bin/runsc") == "$dir/runsc" ]]; then ok "gVisor runsc $ver"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install gVisor runsc %s into ~/.local/share/gvisor (pinned sha256)\n' "$C_DIM" "$C_RESET" "$ver"
    return 0
  fi
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/gvisor.tar.zstd" "$url" && echo "$sum  $tmp/gvisor.tar.zstd" | sha256sum -c --quiet \
     && rm -rf "$dir" && mkdir -p "$dir" && tar --zstd -xf "$tmp/gvisor.tar.zstd" -C "$dir" runsc gvisor-bin \
     && ln -sfn "$dir/runsc" "$HOME/.local/bin/runsc" && echo "$ver" > "$stamp"; then
    ok "gVisor runsc $ver installed"
  else
    warn "gVisor runsc $ver: download failed or checksum mismatch"
  fi
  rm -rf "$tmp"
}
# install_lean: one Lean 4 toolchain for the bsh-spec bench (station-maintenance beast-arch 161; orchestrator 12-13,
# Benjmhart/bsh-spec 7b62f8f). The release tarball (lean, lake), sha256 from GitHub's asset digest; no elan: the bench
# can't install or update toolchains, so `lake` runs this one directly (read-only inside the bench). Lake fetches
# Batteries from github.com at build time (the bench's srt allowlist).
install_lean() {
  [[ $HOSTNAME_SHORT == beast-arch && $(uname -m) == x86_64 ]] || return 0
  local ver=4.36.0 sum=2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb tmp d=$HOME/.local/share/lean
  local url="https://github.com/leanprover/lean4/releases/download/v$ver/lean-$ver-linux.tar.zst"
  if [[ -x $d/lean-$ver-linux/bin/lake ]]; then ok "Lean $ver"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install Lean %s into ~/.local/share/lean (pinned sha256)\n' "$C_DIM" "$C_RESET" "$ver"
    return 0
  fi
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/lean.tar.zst" "$url" && echo "$sum  $tmp/lean.tar.zst" | sha256sum -c --quiet \
     && mkdir -p "$d" && tar --zstd -xf "$tmp/lean.tar.zst" -C "$tmp" && [[ -x $tmp/lean-$ver-linux/bin/lake ]] \
     && rm -rf "$d/lean-$ver-linux" && mv "$tmp/lean-$ver-linux" "$d/" && ln -sfn "lean-$ver-linux" "$d/current"; then
    ok "Lean $ver installed"
  else
    warn "Lean $ver: download failed or checksum mismatch"
  fi
  rm -rf "$tmp"
}

# install_microsandbox: msb (libkrun microVMs) for the `other` bench (station-maintenance beast-arch 161). v0.8.5: bundle
# sha256 from the release's checksums.sha256; no upstream signature or attestation. Laid out as upstream's install.sh
# does it (its curl|bash is not run): ~/.microsandbox/{bin/msb,lib/libkrunfw.so*} (0700 root), msb linked in ~/.local/bin.
install_microsandbox() {
  [[ $HOSTNAME_SHORT == beast-arch && $(uname -m) == x86_64 ]] || return 0
  local ver=0.8.5 sum=2c1148cdc22d158a12e825fa597dda43234cce50d86134ed1f6d6ab23f630a2b tmp lib d=$HOME/.microsandbox
  local url="https://github.com/superradcompany/microsandbox/releases/download/v$ver/microsandbox-linux-x86_64.tar.gz"
  if [[ -x $d/bin/msb && $(cat "$d/version" 2>/dev/null) == "$ver" ]]; then ok "microsandbox $ver"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install microsandbox %s into ~/.microsandbox (pinned sha256)\n' "$C_DIM" "$C_RESET" "$ver"
    return 0
  fi
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/msb.tgz" "$url" && echo "$sum  $tmp/msb.tgz" | sha256sum -c --quiet \
     && tar -xzf "$tmp/msb.tgz" -C "$tmp" && lib=$(cd "$tmp" && ls libkrunfw.so.*.*.*) \
     && mkdir -p -m700 "$d" && install -D -m755 "$tmp/msb" "$d/bin/msb" && install -D -m644 "$tmp/$lib" "$d/lib/$lib" \
     && ln -sf "$lib" "$d/lib/libkrunfw.so.$(cut -d. -f3 <<<"$lib")" \
     && ln -sf "libkrunfw.so.$(cut -d. -f3 <<<"$lib")" "$d/lib/libkrunfw.so" && ln -sf "$d/bin/msb" "$HOME/.local/bin/msb" \
     && echo "$ver" > "$d/version"; then
    ok "microsandbox $ver installed"
  else
    warn "microsandbox $ver: download failed or checksum mismatch"
  fi
  rm -rf "$tmp"
}
install_activitywatch() {   # SR&ED time records (Ben 2026-12-13; station-maintenance fleet 87). Units in dotfiles.
  [[ $HOSTNAME_SHORT == beast-arch || $HOSTNAME_SHORT == carbon ]] && [[ $(uname -m) == x86_64 ]] || return 0
  local ver=0.14.3 sum=bbe6604aa3db4b18af546b3ec5f57314d193fa4ecc3f05404351f05d6dd2c351 tmp   # = GitHub's asset digest
  local url="https://github.com/ActivityWatch/activitywatch/releases/download/v$ver/activitywatch-v$ver-linux-x86_64.zip"
  local dir=$HOME/.local/share/activitywatch
  if [[ -x $dir/$ver/aw-server-rust/aw-server-rust && $(readlink "$dir/current") == "$ver" ]]; then ok "ActivityWatch $ver"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install ActivityWatch %s into %s (pinned sha256)\n' "$C_DIM" "$C_RESET" "$ver" "$dir"
    return 0
  fi
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/aw.zip" "$url" && echo "$sum  $tmp/aw.zip" | sha256sum -c --quiet \
     && unzip -q "$tmp/aw.zip" -d "$tmp" && rm -rf "${dir:?}/$ver" && mkdir -p "$dir" && mv "$tmp/activitywatch" "$dir/$ver" \
     && ln -sfn "$ver" "$dir/current"; then
    ok "ActivityWatch $ver installed"
    systemctl --user daemon-reload 2>/dev/null; systemctl --user restart aw-server.service 2>/dev/null || true
  else
    warn "ActivityWatch $ver: download failed or checksum mismatch"
  fi
  rm -rf "$tmp"
}

NONO_VER=0.83.0 NONO_SUM=e3e659589a8cfc7676d228c7e0657288f86c8cee83dce3947c7debeccce45aab
fetch_nono() {   # <dir>: the pinned nono, checked, as <dir>/nono
  curl -fsSL -o "$1/nono.tgz" "https://github.com/nolabs-ai/nono/releases/download/v$NONO_VER/nono-v$NONO_VER-x86_64-unknown-linux-gnu.tar.gz" || return 1
  echo "$NONO_SUM  $1/nono.tgz" | sha256sum -c --quiet || return 1
  tar -xzf "$1/nono.tgz" -C "$1" nono
}
install_nono() {
  [[ $HOSTNAME_SHORT == beast-arch && $(uname -m) == x86_64 ]] || return 0
  local tmp
  if [[ $("$HOME/.local/bin/nono" --version 2>/dev/null) == "nono $NONO_VER" ]]; then ok "nono $NONO_VER"; return 0; fi
  if (( DRY_RUN )); then
    printf '%s  would run:%s install nono %s into ~/.local/bin (pinned sha256)\n' "$C_DIM" "$C_RESET" "$NONO_VER"
    return 0
  fi
  tmp=$(mktemp -d)
  if fetch_nono "$tmp" && install -m755 "$tmp/nono" "$HOME/.local/bin/nono"; then
    ok "nono $NONO_VER installed"
  else
    warn "nono $NONO_VER: download failed or checksum mismatch"
  fi
  rm -rf "$tmp"
}

# --------------------------------------------------------------------------- 30

stage_dotfiles() {
  stage_banner "30 dotfiles"

  if [[ -z $DOTFILES_REMOTE ]]; then
    warn "DOTFILES_REMOTE is not set in $BOOTSTRAP_CONFIG -- skipping"
    return 0
  fi

  local dot=(git --git-dir="$DOTFILES_DIR" --work-tree="$HOME")
  local fresh_clone=0

  if [[ -d $DOTFILES_DIR ]]; then
    ok "$DOTFILES_DIR already cloned"
  else
    run git clone --bare "$DOTFILES_REMOTE" "$DOTFILES_DIR"
    did "cloned dotfiles"
    fresh_clone=1
  fi

  if (( DRY_RUN )); then
    printf '%s  would run:%s checkout into $HOME (backing up collisions only on a first clone)\n' \
      "$C_DIM" "$C_RESET"
  else
    dotfiles_checkout "$fresh_clone" || return 1
    (( fresh_clone )) && pin_fresh_clone dotfiles 2 master "${dot[@]}"
  fi

  # core.bare=true makes git ignore --work-tree for index operations, which is
  # why `<alias> ls-files` returns nothing on a bare dotfiles repo. These two
  # settings are what make day-to-day use behave.
  git_config_ensure "dotfiles" status.showUntrackedFiles no "${dot[@]}"
  # A bare clone has no fetch refspec, so origin/master never exists locally and
  # a bare `pull`/`push` fails. Set it so new machines don't inherit that quirk.
  git_config_ensure "dotfiles" remote.origin.fetch \
    '+refs/heads/*:refs/remotes/origin/*' "${dot[@]}"
  # Nor does a bare clone set an upstream, so a bare `pull` says "no tracking
  # information" and `status -sb` shows no ahead/behind (beast-arch, 2026-10-03).
  local br
  if br="$("${dot[@]}" symbolic-ref --short HEAD 2>/dev/null)"; then
    git_config_ensure "dotfiles" "branch.$br.remote" origin "${dot[@]}"
    git_config_ensure "dotfiles" "branch.$br.merge" "refs/heads/$br" "${dot[@]}"
    # The refspec above only takes effect at the next fetch; until origin/$br
    # exists, status reports the upstream as gone.
    "${dot[@]}" rev-parse -q --verify "refs/remotes/origin/$br" >/dev/null \
      || run "${dot[@]}" fetch -q origin
  elif (( DRY_RUN )); then
    info "(dry run) would set the dotfiles branch upstream to origin"
  else
    warn "dotfiles HEAD is detached -- upstream not set"
  fi

  if [[ -n $CONFIG_HOME_OVERRIDE ]]; then
    [[ -d $CONFIG_HOME_OVERRIDE ]] \
      && ok "$CONFIG_HOME_OVERRIDE arrived with the dotfiles" \
      || warn "$CONFIG_HOME_OVERRIDE missing after checkout -- check the tree"
  fi

  # Scripts under ~/.local/bin are commonly referenced by WM configs; a
  # non-executable one fails at login with a confusing "command not found".
  if [[ -d $HOME/.local/bin ]]; then
    local n=0 s
    for s in "$HOME"/.local/bin/*; do
      [[ -f $s && ! -x $s ]] && { run chmod 755 "$s"; n=$(( n + 1 )); }
    done
    (( n )) && did "made $n script(s) in ~/.local/bin executable" \
            || ok "~/.local/bin scripts already executable"
  fi
}

# Check the bare dotfiles repo out into $HOME.
#
# There are two ways `checkout` can fail here and they call for OPPOSITE responses.
# Conflating them is how a routine re-run eats a day of uncommitted work:
#
#   FIRST CLONE -- the collisions are the stock files `useradd` wrote (.bashrc,
#     .bash_profile, commonly tracked). Nobody typed them, moving them aside is
#     right, and it is what makes an unattended first run possible.
#
#   RE-RUN -- the repo was already here, so the checkout that failed had succeeded
#     before. The usual cause is LOCAL MODIFICATIONS to tracked files: your edits.
#     Nothing that runs routinely may move those aside without asking. Stop and
#     report instead, and let the human decide.
#
# git's own error header distinguishes the two, so this reads the header rather
# than inferring intent from the path list.
dotfiles_checkout() {
  local fresh=$1
  local dot=(git --git-dir="$DOTFILES_DIR" --work-tree="$HOME")
  local err f

  if err="$("${dot[@]}" checkout 2>&1)"; then
    ok "dotfiles checked out into \$HOME"
    return 0
  fi

  if grep -q 'Your local changes to the following files' <<<"$err"; then
    warn "checkout refused: you have uncommitted changes to tracked dotfiles."
    printf '%s\n' "$err" | sed 's/^/        /'
    warn "This stage will NOT move them aside -- they are your edits, not stock files."
    todo "review:  git --git-dir=$DOTFILES_DIR --work-tree=\$HOME status"
    todo "then commit or stash them and re-run:  $0 --redo dotfiles"
    return 1
  fi

  if ! grep -q 'untracked working tree files would be overwritten' <<<"$err"; then
    warn "checkout failed in a way this stage does not recognise -- not guessing:"
    printf '%s\n' "$err" | sed 's/^/        /'
    return 1
  fi

  # ---- untracked collisions -------------------------------------------------
  #
  # Build the set of tracked paths from the REPO and use it to validate what we
  # parse out of the error.
  #
  # NOTE the missing --work-tree. core.bare=true makes git ignore --work-tree for
  # index operations, and `ls-tree` then returns ZERO lines with exit status 0 --
  # a silent empty answer, not an error. Passing it here would make every
  # collision look untracked and the guard below would fire on a healthy repo.
  local -A is_tracked=()
  while IFS= read -r f; do
    [[ -n $f ]] && is_tracked["$f"]=1
  done < <(git --git-dir="$DOTFILES_DIR" ls-tree -r --name-only HEAD 2>/dev/null || true)

  if (( ${#is_tracked[@]} == 0 )); then
    warn "could not enumerate tracked paths in $DOTFILES_DIR -- refusing to move anything"
    printf '%s\n' "$err" | sed 's/^/        /'
    return 1
  fi

  # git indents each offending path with a single TAB. Two bugs lived in the old
  # parse of this list, both only reachable on a re-run:
  #
  #   grep -E '^\s+\.'  matched only paths beginning with a dot. 497 of the 623
  #                     paths tracked on the reference box do not -- the whole of
  #                     bin/. They were never moved, the retry failed again, and
  #                     the work tree was left HALF CHECKED OUT.
  #   awk '{print $1}'  truncated any path containing a space at the first space.
  #
  # Take the whole line minus its indent, then keep only what the repo actually
  # tracks.
  local -a collisions=() unknown=()
  while IFS= read -r f; do
    f="${f#"${f%%[![:space:]]*}"}"          # strip leading whitespace
    [[ -z $f ]] && continue
    if [[ -n ${is_tracked[$f]:-} ]]; then
      collisions+=("$f")
    else
      unknown+=("$f")
    fi
  done < <(grep -E '^[[:space:]]' <<<"$err" || true)

  if (( ${#unknown[@]} )); then
    warn "git named ${#unknown[@]} colliding path(s) that are not tracked in HEAD:"
    printf '%s\n' "${unknown[@]}" | sed 's/^/        /'
    warn "that should not happen -- not touching anything"
    return 1
  fi

  if (( ${#collisions[@]} == 0 )); then
    warn "checkout reported a collision but no path could be parsed from it:"
    printf '%s\n' "$err" | sed 's/^/        /'
    return 1
  fi

  if ! (( fresh )); then
    warn "${#collisions[@]} untracked file(s) in \$HOME collide with tracked paths."
    warn "The repo was already cloned, so these are not the stock files useradd made:"
    printf '%s\n' "${collisions[@]}" | sed 's/^/        /'
    confirm "move them into a backup directory and continue?" || {
      warn "left untouched -- resolve by hand, then: $0 --redo dotfiles"
      return 1
    }
  fi

  local backup="$HOME/.dotfiles-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  warn "backing up ${#collisions[@]} colliding file(s) to $backup"
  for f in "${collisions[@]}"; do
    mkdir -p "$backup/$(dirname "$f")"
    mv "$HOME/$f" "$backup/$f"
  done

  if err="$("${dot[@]}" checkout 2>&1)"; then
    did "dotfiles checked out (${#collisions[@]} collision(s) saved in $backup)"
    return 0
  fi

  # Never leave this ambiguous. A half-checked-out $HOME that reports success is
  # worse than either outcome.
  warn "checkout STILL failed after backing up the collisions. \$HOME may now be"
  warn "half checked out. Do not log out until this is resolved."
  printf '%s\n' "$err" | sed 's/^/        /'
  todo "the backed-up files are in $backup -- nothing was deleted"
  return 1
}

# --------------------------------------------------------------------------- 35

# Clone the secrets repo if it is not here yet. Shared by stage 05 (which needs
# bootstrap.conf out of it) and stage 35 (which needs the vault). Remembers that
# THIS run cloned it, so stage 35 still asks for the vault unlock.
# A fresh install from a rescue stick built on micro (`fleet stick`) carries an approved fleet
# snapshot; install.sh writes its three commit ids here (tools/snapshot-pick). A FRESH clone of the
# dotfiles or of secrets is moved to that snapshot's commit, so a rebuild never starts from commits
# nobody reviewed (station-maintenance beast-arch 86). Secrets is pinned right after its clone,
# BEFORE bootstrap.conf is adopted from it -- that file is sourced, so it runs as root.
INSTALL_SNAPSHOT="$HOME/.config/fleet/install-snapshot"
pin_fresh_clone() {  # <label> <field: 2=dotfiles 3=secrets> <branch> <git cmd...>
  local label=$1 field=$2 br=$3 sha; shift 3
  [[ -f $INSTALL_SNAPSHOT ]] || return 0
  sha=$(awk -v f="$field" '{print $f; exit}' "$INSTALL_SNAPSHOT")
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || { warn "$INSTALL_SNAPSHOT has no $label commit -- left at the clone's head"; return 0; }
  if (( DRY_RUN )); then info "(dry run) would pin $label to the install snapshot ${sha:0:7}"; return 0; fi
  if "$@" cat-file -e "$sha^{commit}" 2>/dev/null; then
    run "$@" checkout -q -B "$br" "$sha" && did "$label pinned to the approved snapshot ${sha:0:7} (chosen at install)"
  else
    warn "$label: snapshot commit ${sha:0:7} is not in the clone -- left at the clone's head; review with fpush"
  fi
}

SECRETS_CLONED_THIS_RUN=0
clone_secrets() {
  if [[ -d $SECRETS_DIR ]]; then
    ok "$SECRETS_DIR already cloned"
    return 0
  fi
  run git clone "$SECRETS_REMOTE" "$SECRETS_DIR"
  did "cloned secrets repo"
  SECRETS_CLONED_THIS_RUN=1
  pin_fresh_clone secrets 3 master git -C "$SECRETS_DIR"
}

# Replace bootstrap.conf with the copy kept in the secrets repo. The secrets copy
# is the source of truth while CONFIG_FROM_SECRETS=1: edit it there, commit, and
# the next run picks the change up. It is plain bash, so a value that differs per
# machine can switch on the host:  case "$(uname -n)" in carbon) ... ;; esac
adopt_config_from_secrets() {
  (( CONFIG_FROM_SECRETS )) || return 0
  [[ -n $SECRETS_REMOTE ]] || die "CONFIG_FROM_SECRETS=1 but SECRETS_REMOTE is empty"
  if (( DRY_RUN )) && [[ ! -d $SECRETS_DIR ]]; then
    info "(dry run) would clone $SECRETS_REMOTE and adopt its bootstrap.conf"
    return 0
  fi
  clone_secrets
  local src="$SECRETS_DIR/arch-bootstrap/bootstrap.conf"
  if [[ ! -f $src ]]; then
    warn "$src not found in the secrets repo"
    todo "add it there, or delete $BOOTSTRAP_CONFIG and answer the questions instead"
    return 1
  fi
  grep -q '^CONFIG_FROM_SECRETS=1' "$src" \
    || warn "$src lacks CONFIG_FROM_SECRETS=1 -- later runs will stop following it"
  if cmp -s "$src" "$BOOTSTRAP_CONFIG"; then
    ok "bootstrap.conf matches the secrets repo's copy"
  else
    run install -m 600 "$src" "$BOOTSTRAP_CONFIG"
    did "adopted bootstrap.conf from the secrets repo"
  fi
  load_config
}

stage_secrets() {
  stage_banner "35 secrets"

  if [[ -z $SECRETS_REMOTE ]]; then
    info "SECRETS_REMOTE not set -- skipping"
    return 0
  fi

  clone_secrets
  local fresh_clone=$SECRETS_CLONED_THIS_RUN
  # git checks out at umask 022: the Nomad TLS keys and tokens came out 0644 (fleet 78, 2026-12-11). Owner-only dir.
  [[ -d $SECRETS_DIR ]] && run chmod 700 "$SECRETS_DIR"
  # The age-sealed files (beast-arch 94 step 3): this host's key, its age/<host>.pub, and PATH from each PATH.age
  # sealed to it, before any reader (services' rclone, beszel, nomad; .zshrc). fleet-apply runs it after each move too.
  if (( DRY_RUN )); then info "(dry run) would open the age-sealed secrets (tools/secrets-open)"
  else SECRETS_DIR=$SECRETS_DIR "$SCRIPT_DIR/tools/secrets-open" || warn "tools/secrets-open failed -- sealed secrets not opened"; fi

  (( DRY_RUN )) || {
    local kdbx
    kdbx="$(find "$SECRETS_DIR" -maxdepth 2 -name '*.kdbx' 2>/dev/null | head -1 || true)"
    [[ -n $kdbx ]] && ok "vault found: $(basename "$kdbx")" \
                   || info "no .kdbx found under $SECRETS_DIR"
  }

  have keepassxc && ok "keepassxc installed" || warn "keepassxc not installed"

  # Only on the run that actually cloned the repo. An unconditional prompt here is
  # a blocking manual step on a machine that has been set up for months, which is
  # exactly what stops anyone re-running this as a routine check.
  if (( fresh_clone )); then
    pause_for "Unlock your password vault." \
      "The master password comes from your memory. It is the one step in this" \
      "entire chain that cannot be automated, and everything downstream that" \
      "needs a credential depends on it." || true
  else
    ok "secrets repo was already present -- not prompting for the vault"
  fi

  clone_wallpapers
  clone_projects
}

# The wallpapers moved out of the dotfiles into their own repo on 2026-08-15, and
# .xinitrc now points `feh --bg-fill --randomize` (via wallpaper-rotate) at that path. Nothing
# cloned it, so a machine provisioned before the split -- or a fresh one -- comes
# up with no wallpaper at all and no error that explains why.
#
# It lives here rather than in stage 30 because it is an ordinary (non-bare) clone
# over SSH, same as the secrets repo, and wants the same already-working key.
# Optional: an unset WALLPAPERS_REMOTE just skips it.
clone_wallpapers() {
  if [[ -z $WALLPAPERS_REMOTE ]]; then
    info "WALLPAPERS_REMOTE not set -- skipping (the desktop will have no wallpaper)"
    return 0
  fi

  if [[ -d $WALLPAPERS_DIR/.git ]]; then
    ok "$WALLPAPERS_DIR already cloned"
    return 0
  fi

  # A non-empty directory that is not a checkout is somebody's loose images, not
  # a failed clone. Refuse rather than clone over them.
  if [[ -d $WALLPAPERS_DIR ]]; then
    warn "$WALLPAPERS_DIR exists but is not a git checkout -- leaving it alone"
    todo "move it aside and re-run, or clone $WALLPAPERS_REMOTE by hand"
    return 0
  fi

  run mkdir -p "$(dirname "$WALLPAPERS_DIR")"
  run git clone "$WALLPAPERS_REMOTE" "$WALLPAPERS_DIR"
  did "cloned wallpapers repo"
}

# PROJECT_REPOS: work repos this machine develops in. A missing one is a todo, not a failure:
# a key not yet on the host's account should not stop the rest of the run.
GITLAB_HOSTKEY_FP=SHA256:eUXGGm1YGsMAS7vkcx6JOJdOGHPem5gQp4taiCfCLB8   # docs.gitlab.com/user/gitlab_com, ed25519
clone_projects() {
  local url name dir hk key
  for url in $PROJECT_REPOS; do
    name=${url##*/}; name=${name%.git}; dir=$HOME/projects/$name
    if [[ -d $dir/.git ]]; then ok "$dir already cloned"; continue; fi
    (( DRY_RUN )) && { info "(dry run) would clone $url to $dir"; continue; }
    # Pinned against the published fingerprint, not trusted on first use.
    if [[ $url == git@gitlab.com:* ]] && ! ssh-keygen -F gitlab.com >/dev/null 2>&1; then
      hk="$(ssh-keyscan -T 8 -t ed25519 gitlab.com 2>/dev/null | grep -v '^#' | head -1 || true)"
      if [[ -n $hk && $(ssh-keygen -lf - <<<"$hk" | awk '{print $2}') == "$GITLAB_HOSTKEY_FP" ]]; then
        printf '%s\n' "$hk" >> "$HOME/.ssh/known_hosts"; did "gitlab.com: host key pinned ($GITLAB_HOSTKEY_FP)"
      else
        warn "gitlab.com: host key missing or not $GITLAB_HOSTKEY_FP -- not cloning $name"; continue
      fi
    fi
    if [[ -e $dir ]]; then warn "$dir exists but is not a git checkout -- leaving it alone"; continue; fi
    mkdir -p "$HOME/projects"
    # --recurse-submodules: a plan repo holds its code repos as submodules (carbon's trstn-meta, 2026-10-22).
    if GIT_SSH_COMMAND="ssh -o BatchMode=yes" git clone -q --recurse-submodules "$url" "$dir"; then
      did "cloned $name"
    else
      key="$(pick_ssh_key 2>/dev/null || true)"
      warn "could not clone $url"
      [[ $url == git@gitlab.com:* ]] && todo "add ${key/#$HOME/\~}.pub at https://gitlab.com/-/user_settings/ssh_keys, then re-run"
    fi
  done
}

# --------------------------------------------------------------------------- 40

# oh-my-zsh, and the third-party plugins the dotfiles' .zshrc asks for.
#
# Nothing installed it before 2026-09-30, so a rebuilt machine opened every
# terminal with
#     .zshrc:source:176: no such file or directory: ~/.oh-my-zsh/oh-my-zsh.sh
# and, with none of its lib loaded, no AUTO_CD: typing a directory name or `..`
# answered "permission denied" (zsh tried to EXECUTE the directory).
#
# Cloned, NOT installed with the upstream install.sh: that script replaces
# ~/.zshrc with its template, which would clobber the dotfiles' copy. Plugins are
# cloned only if .zshrc actually names them in its plugins=(...) line.
OMZ_REMOTE="https://github.com/ohmyzsh/ohmyzsh.git"
# oh-my-zsh itself, pinned like its plugins (Ben 2026-12-06, station-maintenance fleet 66): its own updater pulled
# upstream master into every shell on a "[Y/n]" (off in the dotfiles' .zshrc). To update, read the diff, change this.
OMZ_SHA=bb9193fa45531ff70a9beb969ddca40d5f3c8cb3   # 2026-12-04
# "url commit": each plugin is checked out at a pinned commit (Ben 2026-12-04, after the fpush reviewer flagged
# that they load whatever upstream has into every shell). To update, read upstream's diff and change the commit.
declare -A OMZ_EXTERNAL_PLUGINS=(
  [zsh-autosuggestions]="https://github.com/zsh-users/zsh-autosuggestions.git 85919cd1ffa7d2d5412f6d3fe437ebdbeeec4fc5"
  [zsh-syntax-highlighting]="https://github.com/zsh-users/zsh-syntax-highlighting.git 0bfcb582e71d3abe604ce67bc0fe5a21f377507e"
  [fzf-tab]="https://github.com/Aloxaf/fzf-tab.git 24105b15714bfec37989ed5c5b6e60f572253019"   # tab completion through fzf (Ben 2026-12-03)
)

# Zen's containers on every machine with Zen (Ben 2026-12-12, fleet 67: Firefox Sync carries no containers). Zen reads
# /etc/zen/policies/policies.json (SysConfD; MOZ_SYSTEM_POLICIES) INSTEAD of the package's distribution/policies.json,
# so this file is the package's policies plus Containers.Default. Zen uses that list only for a profile that has no
# containers.json yet (a new profile, carbon's first run); an existing profile keeps its own. Names from beast-arch's.
zen_containers() {
  local dist=/opt/zen-browser-bin/distribution/policies.json
  [[ -f $dist ]] || return 0
  put_etc_file /etc/zen/policies/policies.json "$(jq '.policies.Containers = {Default: [
    {name: "MLabs", icon: "fingerprint", color: "gray"},
    {name: "Personal", icon: "fingerprint", color: "blue"},
    {name: "Proda", icon: "fingerprint", color: "yellow"}]}' "$dist")" "Zen policies: the package's + default containers MLabs, Personal, Proda"  || true   # 1 = already in place
  return 0
}

# Ctrl+O opens a file in Zen (Ben 2026-12-15). Zen 1.26 ships Open File (openFileKb) with no key, and gives Ctrl+O to
# Glance's expand, which moves to Ctrl+Alt+O. Written into each profile's customKeys.json (Firefox's about:keyboard
# store, read at start), only for ids not set there yet: a key Ben changes in about:keyboard stays his. Zen's open
# dialog is already yazi: it asks the portal on its own (portals.conf FileChooser=termfilechooser, beast-arch task 72).
zen_keys() {
  local ini=$XDG_CONFIG_HOME/zen/profiles.ini dir f want
  [[ -f $ini ]] || return 0
  while IFS= read -r dir; do
    dir=$XDG_CONFIG_HOME/zen/$dir; f=$dir/customKeys.json
    [[ -f $dir/prefs.js ]] || continue
    want=$(jq -c '{openFileKb: {modifiers: "accel", key: "O"}, "zen-glance-expand": {modifiers: "accel,alt", key: "O"}} + .' \
      "$f" 2>/dev/null || echo '{"openFileKb":{"modifiers":"accel","key":"O"},"zen-glance-expand":{"modifiers":"accel,alt","key":"O"}}')
    if [[ -f $f ]] && [[ $(jq -c . "$f" 2>/dev/null) == "$want" ]]; then ok "Zen keys: Ctrl+O opens a file (${dir##*/})"; continue; fi
    if (( DRY_RUN )); then info "(dry run) would write $f"; continue; fi
    printf '%s\n' "$want" > "$f" && did "Zen keys: Ctrl+O opens a file, Glance expand Ctrl+Alt+O (${dir##*/}; next Zen start)"
  done < <(sed -n 's/^Path=//p' "$ini")
  return 0
}

# Put mozc in fcitx5's input-method group. The group lives in
# $XDG_CONFIG_HOME/fcitx5/profile, which is NOT in the dotfiles: fcitx5 rewrites it
# at runtime. Without mozc in it, the trigger key (Super+`, in the dotfiles'
# fcitx5/config) has nothing to switch to and just types a grave. That is how both
# machines came out of the 2026-09-30 rebuilds. Adds mozc; never removes anything.
fcitx5_add_mozc() {
  pacman -Qq fcitx5-mozc >/dev/null 2>&1 || return 0
  local profile="$XDG_CONFIG_HOME/fcitx5/profile"
  if grep -qx 'Name=mozc' "$profile" 2>/dev/null; then
    ok "fcitx5: mozc is in the input-method group"
    return 0
  fi
  local fc=(busctl --user --json=short call org.fcitx.Fcitx5 /controller org.fcitx.Fcitx.Controller1)
  if "${fc[@]}" CurrentInputMethodGroup >/dev/null 2>&1; then
    # Running: change it through fcitx5, which saves the profile itself. A file
    # written underneath a running fcitx5 is overwritten from memory on exit.
    local group info layout items
    group="$("${fc[@]}" CurrentInputMethodGroup | jq -r '.data[0]')"
    info="$("${fc[@]}" InputMethodGroupInfo s "$group")"
    layout="$(jq -r '.data[0]' <<<"$info")"
    mapfile -t items < <(jq -r '.data[1][] | .[0], .[1]' <<<"$info")
    run busctl --user call org.fcitx.Fcitx5 /controller org.fcitx.Fcitx.Controller1 \
      SetInputMethodGroupInfo 'ssa(ss)' "$group" "$layout" $(( ${#items[@]} / 2 + 1 )) "${items[@]}" mozc ''
  elif [[ ! -e $profile ]]; then
    # Fresh machine, fcitx5 never started: seed the profile it will read.
    if (( ! DRY_RUN )); then
      mkdir -p "${profile%/*}"
      printf '%s\n' '[Groups/0]' 'Name=Default' 'Default Layout=us' 'DefaultIM=mozc' '' \
        '[Groups/0/Items/0]' 'Name=keyboard-us' 'Layout=' '' \
        '[Groups/0/Items/1]' 'Name=mozc' 'Layout=' '' \
        '[GroupOrder]' '0=Default' > "$profile"
    fi
  else
    warn "fcitx5: mozc is not in the input-method group, and fcitx5 is not running to add it"
    todo "re-run this stage from X:  $0 --only session"
    return 0
  fi
  did "fcitx5: mozc added to the input-method group (Super+\` toggles it)"
}

# atuin (station-maintenance beast-arch 139, Ben 2026-11-02): shell history in SQLite with a Ctrl-R search TUI; .zshrc
# binds it (after fzf, up arrow left alone). Imports the existing zsh history once, so the first search is not empty. No
# account and auto_sync off (~/.config/atuin/config.toml in the dotfiles): nothing leaves the machine.
# A stamp, not the database: atuin 18 keeps its database in ~/.atuin/data/ (not ~/.local/share/atuin), and shells record
# into it from the first login, so "the database exists" or "it has entries" says nothing about the import (2026-11-04:
# every host had atuin bound and an empty history).
setup_atuin() {
  have atuin || return 0
  local stamp=${XDG_STATE_HOME:-$HOME/.local/state}/atuin-zsh-imported
  if [[ -f $stamp ]]; then ok "atuin: ~/.zsh_history imported ($(cat "$stamp"))"
  elif (( DRY_RUN )); then info "(dry run) would import ~/.zsh_history into atuin"
  elif run atuin import zsh >/dev/null 2>&1; then mkdir -p "${stamp%/*}"; date -Is > "$stamp"; did "atuin: imported ~/.zsh_history"
  else warn "atuin import zsh failed -- the Ctrl-R search starts without the old history"; fi
}

install_oh_my_zsh() {
  local zdir="${ZSH:-$HOME/.oh-my-zsh}"
  if [[ -f $zdir/oh-my-zsh.sh ]]; then
    ok "oh-my-zsh present at $zdir"
  elif [[ -e $zdir ]]; then
    warn "$zdir exists but has no oh-my-zsh.sh -- leaving it alone"
    todo "move it aside and re-run:  $0 --redo session"
    return 1
  else
    run git clone --depth 1 "$OMZ_REMOTE" "$zdir"
    did "cloned oh-my-zsh into $zdir"
  fi
  if [[ $(git -C "$zdir" rev-parse HEAD 2>/dev/null) == "$OMZ_SHA" ]]; then
    ok "oh-my-zsh at ${OMZ_SHA:0:7}"
  elif run git -C "$zdir" fetch -q --depth 1 origin "$OMZ_SHA" \
       && run git -C "$zdir" -c advice.detachedHead=false checkout -q "$OMZ_SHA"; then
    did "oh-my-zsh at ${OMZ_SHA:0:7} (pinned)"
  else
    warn "oh-my-zsh: could not check out ${OMZ_SHA:0:7} -- next run"
  fi

  local zshrc="$HOME/.zshrc" plugins_line="" name
  [[ -f $zshrc ]] && plugins_line="$(grep -E '^[[:space:]]*plugins=\(' "$zshrc" || true)"
  local url sha
  for name in "${!OMZ_EXTERNAL_PLUGINS[@]}"; do
    [[ " ${plugins_line//[()=]/ } " == *" $name "* ]] || continue
    local pdir="${ZSH_CUSTOM:-$zdir/custom}/plugins/$name"
    read -r url sha <<<"${OMZ_EXTERNAL_PLUGINS[$name]}"
    if [[ $(git -C "$pdir" rev-parse HEAD 2>/dev/null) == "$sha" ]]; then
      ok "oh-my-zsh plugin $name at ${sha:0:7}"
    elif { [[ -d $pdir/.git ]] || run git clone -q "$url" "$pdir"; } \
         && run git -C "$pdir" fetch -q origin "$sha" && run git -C "$pdir" -c advice.detachedHead=false checkout -q "$sha"; then
      did "oh-my-zsh plugin $name at ${sha:0:7} (pinned)"
    else
      warn "oh-my-zsh plugin $name: could not check out ${sha:0:7} -- next run"
    fi
  done
}

# --------------------------------------------------------------------------- 75

# publish_host_key <secrets ssh dir> <host> <"type blob comment">
# Writes pubkeys/<host>.pub. If it held a different key, replaces that key's blob with the
# new one in every authorized_keys/* file, leaving each line's from= as it was.
# Returns 0 when nothing changed, 1 when it wrote. Separate so tests can drive it.
publish_host_key() {
  local dir=$1 host=$2 line=$3 pub="$1/pubkeys/$2.pub" old new f
  [[ "$(cat "$pub" 2>/dev/null)" == "$line" ]] && return 0
  old="$(awk '{print $2}' "$pub" 2>/dev/null || true)"; new="$(awk '{print $2}' <<<"$line")"
  mkdir -p "$dir/pubkeys" && printf '%s\n' "$line" > "$pub"
  if [[ -n $old && $old != "$new" ]]; then
    for f in "$dir"/authorized_keys/*; do
      [[ -f $f ]] && grep -qF "$old" "$f" || continue
      awk -v o="$old" -v n="$new" -v h="$host" '
        { i = index($0 " ", " " o " ") }
        i { $0 = substr($0, 1, i) n " ben@" h }
        { print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    done
  fi
  return 1
}

# Joins the tailnet and wires ssh between this machine and the others in SSH_PEERS.
# Added 2026-10-03 after micro and media-center were each wired by hand: tailscale up,
# a Tailnet Lock signature carried to a signer, host keys, and authorized_keys lines
# carried around by magic-wormhole.
#
# Public keys come from the secrets repo, ssh/pubkeys/<host>.pub -- one per machine.
# GitHub's .keys endpoint cannot be used: it does not say which key is which host's.
#
# Every grant of access is a prompt (y/N), because the right answer is not always yes:
# a recovery box that must stay unreachable, or a peer whose key is suspect. A peer is
# authorized as from="<its tailnet IP>" -- the same restriction beast-arch already
# had on carbon's key -- so a stolen key alone does not get in from elsewhere. If a
# peer re-registers with a new IP, re-run this stage.
#
# The tailnet POLICY (hosts + grants, admin console) is not touched; a new machine
# must be added there by hand, or every port times out while `tailscale ping` works.
stage_tailnet() {
  stage_banner "75 tailnet -- join, sign, and ssh keys with the other machines (needs X to sign in)"

  if ! have tailscale; then
    info "tailscale not installed -- skipping"
    return 0
  fi
  if (( DRY_RUN )); then
    info "(dry run) would: tailscale up if needed, offer the Tailnet Lock sign command,"
    info "  publish this machine's key, and offer peer keys in both directions: $SSH_PEERS"
    return 0
  fi

  # 1. Join. `tailscale up` prints a login URL, i.e. it needs a browser: from a TTY,
  # defer to the run from X (as obsidian does). Already Running needs no login.
  systemctl is-active --quiet tailscaled || run sudo systemctl enable --now tailscaled
  local backend
  backend="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  local ak_changed=0
  if [[ $backend != Running && -z ${DISPLAY:-} ]]; then
    info "not on the tailnet, and no X display to sign in from -- deferring"
    STAGE_DEFERRED=1
    return 0
  fi
  if [[ $backend != Running ]]; then
    info "tailscale is '${backend:-unknown}' -- logging in (open the URL it prints)"
    run_interactive sudo tailscale up || { warn "tailscale up failed"; return 1; }
  fi
  ok "on the tailnet as $(tailscale ip -4 2>/dev/null | head -n1)"

  # 2. Tailnet Lock: a new node is locked out until a trusted node signs it.
  local sign
  sign="$(tailscale lock status 2>/dev/null | grep -o 'tailscale lock sign nodekey:[0-9a-f]* tlpub:[0-9a-f]*' || true)"
  if [[ -n $sign ]]; then
    warn "locked out by Tailnet Lock until a trusted node signs this one"
    if have wormhole && confirm "send the sign command to a trusted node by magic-wormhole?"; then
      run_interactive wormhole send --text "$sign" || true
    else
      printf '\n    on a trusted node (beast-arch, carbon):\n      %s\n\n' "$sign"
    fi
    pause_for "Run that on a trusted node, then press Enter." || true
    tailscale lock status 2>/dev/null | grep -q 'LOCKED OUT' && {
      warn "still locked out -- re-run:  $0 --redo tailnet"; return 1; }
  fi

  # sshd: on a first install stage 60 ran before there was a tailnet address, so it
  # left sshd on every interface (and said so). Now there is one; rebind -- but only if
  # sshd is not already on it. harden_sshd's own check needs sudo to read its 0600
  # drop-in, so calling it unconditionally would ask for a password on every run.
  if [[ $SSHD_LISTEN_ADDRESS == tailscale ]] && systemctl is-active --quiet sshd; then
    local tip; tip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
    if [[ -n $tip ]] && ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qx "$tip:22"; then
      ok "sshd already listens on the tailnet only ($tip:22)"
    else
      harden_sshd
    fi
  fi

  [[ -n $SSH_PEERS ]] || { info "SSH_PEERS not set -- no peers to wire"; return 0; }

  # 3a. This machine's own key for ssh between machines, separate from its GitHub key
  # (task 76): a leaked GitHub key then opens no peer, and the reverse. Generated HERE,
  # never copied; the private half does not leave this machine.
  local self keydir mine
  self="$(uname -n)"; keydir="$SECRETS_DIR/ssh/pubkeys"
  if [[ ! -f $PEER_KEY ]] && have_tty \
     && confirm "generate this machine's own key for ssh to the other machines ($PEER_KEY)?"; then
    run_interactive ssh-keygen -t ed25519 -N '' -f "$PEER_KEY" -C "ben@$self peer" \
      && did "generated $PEER_KEY" || warn "ssh-keygen failed -- peers keep using the old key"
  fi
  ssh_tailnet_peers      # ~/.ssh/config stanzas (name $PEER_KEY once it exists); also stage 60
  # A peer missing from SSH_PEERS gets no stanza, so ssh to it offers the GitHub key,
  # which its tracked file no longer lists once this machine has a peer key.
  local h
  for h in "$keydir"/*.pub; do
    h="${h##*/}"; h="${h%.pub}"
    [[ -f $keydir/$h.pub && $h != "$self" && " $SSH_PEERS " != *" $h "* ]] || continue
    grep -qx '# no-inbound' "$SECRETS_DIR/ssh/authorized_keys/$h" 2>/dev/null && continue
    warn "$h has a key in secrets but is not in SSH_PEERS -- ssh to it will not use $PEER_KEY"
  done

  # 3a'. Deploy keys: this machine's own key per repo in DEPLOY_REPOS. setup publishes
  # the public halves to secrets; beast-arch/carbon register them (tools/deploy-keys
  # register); switch then moves each clone's remote once its key authenticates.
  if [[ -n $DEPLOY_REPOS && -d $SECRETS_DIR ]]; then
    DEPLOY_REPOS=$DEPLOY_REPOS SECRETS_DIR=$SECRETS_DIR "$SCRIPT_DIR/tools/deploy-keys" setup \
      || warn "deploy-keys setup failed -- see above"
    local dk_out dk_line
    dk_out=$(DEPLOY_REPOS=$DEPLOY_REPOS SECRETS_DIR=$SECRETS_DIR "$SCRIPT_DIR/tools/deploy-keys" switch 2>&1) || true
    printf '%s\n' "$dk_out"
    # A key GitHub doesn't accept leaves that repo unpushable from here; only Ben can register it.
    while IFS= read -r dk_line; do
      [[ $dk_line == wait* || $dk_line == *"(auth via "*": no)" ]] || continue
      dk_line=${dk_line#*  }
      attention "deploy key for ${dk_line%%:*} doesn't work on $(uname -n) (GitHub hasn't accepted it): tools/deploy-keys register on beast-arch"
    done <<<"$dk_out"
  fi
  # Only GITHUB_ACCOUNT_HOSTS may reach GitHub as the account; every other machine pushes with per-repo deploy keys
  # (Ben 2026-11-14: "only beast and micro should have account keys (carbon can have one for gitlab)").
  if [[ " ${GITHUB_ACCOUNT_HOSTS:-beast-arch micro} " != *" $(uname -n) "* ]]; then
    local gh_who
    gh_who=$(ssh -o BatchMode=yes -o ConnectTimeout=8 -T git@github.com 2>&1 | grep -o 'Hi [^!]*' | cut -c4-) || true
    if [[ -n $gh_who && $gh_who != */* ]]; then
      attention "$(uname -n) reaches GitHub as the account ($gh_who): only ${GITHUB_ACCOUNT_HOSTS:-beast-arch micro} may; take its key off github.com (per-repo deploy keys only)"
    fi
  fi

  # 3b. Publish this machine's public key to the secrets repo, for the others to read.
  # The peer key only. A changed key is swapped into every peer's tracked file in place (from= kept), so their
  # timers move with it. No peer key means an inbound-only machine (media-center, surfboard): publish nothing, so
  # step 6 offers it nowhere. Until 2026-10-23 this fell back to the GitHub key, and surfboard's run offered itself
  # into beast-arch's authorized_keys (caught before the secrets push).
  local pubsrc="$PEER_KEY.pub"
  if [[ -f $pubsrc ]] && [[ -d $SECRETS_DIR ]]; then
    mine="$(awk -v h="$self" '{print $1, $2, "ben@" h}' "$pubsrc")"
    if publish_host_key "$SECRETS_DIR/ssh" "$self" "$mine"; then
      ok "this machine's key is in secrets ($keydir/$self.pub)"
    else
      did "wrote $keydir/$self.pub, and swapped it into any peer file that listed the old one"
      ak_changed=1
    fi
  fi

  # Inbound access is the tracked file secrets ssh/authorized_keys/<host>, installed as
  # ~/.ssh/authorized_keys by tools/authorized-keys (a checked copy). This stage edits
  # the tracked files and then applies; it never appends to the live file. A file
  # holding the line `# no-inbound` (micro) is never offered keys.
  local akdir="$SECRETS_DIR/ssh/authorized_keys"
  local ak="$akdir/$self"
  if [[ -d $SECRETS_DIR && ! -f $ak ]]; then
    mkdir -p "$akdir"
    printf '%s\n' "# $self: who may ssh in. Installed by arch-bootstrap tools/authorized-keys." \
      '# Every line needs from="<peer tailnet IP>". Edit here, commit, then: tools/authorized-keys apply' > "$ak"
    [[ $AUTHORIZE_PEERS == no ]] && echo '# no-inbound' >> "$ak"
    did "created $ak"; ak_changed=1
  fi
  local peer fqdn ip pub body suffix
  suffix="$(tailscale status --json 2>/dev/null | jq -r '.MagicDNSSuffix // empty' 2>/dev/null || true)"
  for peer in $SSH_PEERS; do
    [[ $peer == "$self" ]] && continue
    fqdn="$peer.$suffix"

    # 4. Host key, pinned under the alias the stanza uses. ONE key type, ONE line: appending
    # raw ssh-keyscan output writes only the first line with a hostname (media-center, 2026-10-03).
    if ! ssh-keygen -F "$peer" >/dev/null 2>&1; then
      local hk
      hk="$(ssh-keyscan -T 8 -t ed25519 "$fqdn" 2>/dev/null | awk -v h="$peer" '!/^#/ {$1=h; print; exit}' || true)"
      if [[ -n $hk ]]; then
        printf '%s\n' "$hk" >> "$HOME/.ssh/known_hosts"
        did "$peer: host key pinned ($(printf '%s\n' "$hk" | ssh-keygen -lf - | awk '{print $2}'))"
      else
        warn "$peer: no host key over the tailnet (offline, or the policy does not allow tcp:22?)"
      fi
    fi

    # 5. Inbound: may $peer ssh in here?
    pub="$keydir/$peer.pub"
    if [[ $AUTHORIZE_PEERS == no ]]; then
      info "$peer: not offered ssh access here (AUTHORIZE_PEERS=no)"
    elif [[ ! -f $pub ]]; then
      info "$peer: no key in secrets ($pub) -- cannot authorize it"
    elif [[ ! -f $ak ]] || grep -qx '# no-inbound' "$ak"; then
      info "$peer: not offered ssh access here (no tracked file, or # no-inbound)"
    else
      body="$(awk '{print $2}' "$pub")"
      if grep -qF "$body" "$ak" 2>/dev/null; then
        ok "$peer may ssh in here (tracked in $ak)"
      else
        ip="$(tailscale ip -4 "$peer" 2>/dev/null | head -n1 || true)"
        if [[ -n $ip ]] && confirm "let $peer ssh into this machine (from=\"$ip\" only)?"; then
          printf 'from="%s" %s\n' "$ip" "$(cat "$pub")" >> "$ak"
          did "$peer added to $ak (from=$ip)"; ak_changed=1
        elif [[ -z $ip ]]; then
          warn "$peer: no tailnet IP -- not authorized"
        fi
      fi
    fi

    # 6. Outbound: can this machine ssh to $peer? If not, offer to add this machine to
    # $peer's tracked file. It takes effect when $peer pulls secrets and applies.
    local pak="$akdir/$peer"
    # A fresh connection (no shared master), so this proves the key works without a prompt.
    if ssh -o BatchMode=yes -o ConnectTimeout=8 -o ControlMaster=no -o ControlPath=none "$peer" true 2>/dev/null; then
      ok "ssh to $peer works (no prompt)"
    elif [[ -z ${mine:-} || ! -f $pak ]] || grep -qx '# no-inbound' "$pak"; then
      info "ssh to $peer does not work; left alone (no tracked file for it, or # no-inbound)"
    elif grep -qF "$(awk '{print $2}' <<<"$mine")" "$pak"; then
      info "ssh to $peer does not work yet, but $pak already lists this machine:"
      info "  on $peer:  git -C ~/secrets pull && ~/projects/arch-bootstrap/tools/authorized-keys apply"
    elif confirm "add this machine to $peer's authorized_keys (tracked in secrets)?"; then
      printf 'from="%s" %s\n' "$(tailscale ip -4 | head -n1)" "$mine" >> "$pak"
      did "this machine added to $pak"; ak_changed=1
      todo "on $peer, after the secrets push:  git -C ~/secrets pull && ~/projects/arch-bootstrap/tools/authorized-keys apply"
    fi
  done

  # 7. Install this machine's tracked file as ~/.ssh/authorized_keys (checks it, backs
  # up the live file, asks before dropping a live key). `enable` also removes the old
  # weekly sync timer: since 2026-10-08 keys change only through a reviewed fleet push.
  if [[ -f $ak ]]; then
    "$SCRIPT_DIR/tools/authorized-keys" enable || warn "authorized_keys not installed -- see above"
  fi
  (( ak_changed )) && todo "commit and push the secrets repo (ssh/authorized_keys changed)"
  return 0
}

stage_session() {
  stage_banner "40 session -- things a fresh Arch install leaves undone"

  # Login shell. archinstall leaves this as /bin/bash regardless of what you
  # installed, and the dotfiles' PATH/XDG setup usually lives in the zsh rc.
  if [[ $SHELL == */$LOGIN_SHELL ]]; then
    ok "login shell is already $LOGIN_SHELL"
  elif have "$LOGIN_SHELL"; then
    local shpath; shpath="$(command -v "$LOGIN_SHELL")"
    if confirm "change login shell to $shpath?"; then
      # Through sudo, so the cached credential covers it: plain chsh asks for the password again.
      run sudo chsh -s "$shpath" "$USER" || warn "chsh failed"
      did "login shell set -- takes effect at next login"
    else
      todo "later:  chsh -s $shpath"
    fi
  else
    warn "$LOGIN_SHELL not installed"
  fi

  install_oh_my_zsh
  fcitx5_add_mozc
  zen_containers
  zen_keys

  # NetworkManager. Not hardware -- the general network stack, and easy to
  # forget because the live ISO's networking is not what the installed system uses.
  if systemctl is-enabled NetworkManager >/dev/null 2>&1; then
    ok "NetworkManager enabled"
  elif have nmcli; then
    if confirm "enable NetworkManager at boot?"; then
      run sudo systemctl enable --now NetworkManager
      did "NetworkManager enabled"
    fi
  fi
  # tailscale0 is tailscaled's, not NetworkManager's. Managed ("connected (externally)"), NM ran its 5-min
  # connectivity probe (ping.archlinux.org:80) out of tailscale0 too, where it can never leave: 48 tailscaled
  # "open-conn-track: timeout" lines an hour on surfboard, 15 on beast-arch (station-maintenance 2026-12-11).
  # tailscaled's DNS goes through resolved or resolv.conf here, never NM (its "dns: [...]" log line), so nothing
  # else changes. Read by NM at its next start; `nmcli general reload conf` applies it live.
  if have nmcli && put_etc_file /etc/NetworkManager/conf.d/tailscale-unmanaged.conf \
      $'[keyfile]\nunmanaged-devices=interface-name:tailscale0' "NetworkManager leaves tailscale0 alone"; then
    (( DRY_RUN )) || run sudo nmcli general reload conf || warn "nmcli general reload conf failed: applies at the next boot"
  fi

  # Font cache. Newly installed fonts are invisible to running apps until this
  # runs, which looks exactly like the font failing to install.
  #
  # Note the missing -f. `-f` forces a full rebuild of every directory whether or
  # not anything changed, so this stage always reported that it had done work.
  # Plain fc-cache re-reads only the directories whose cache is stale, and says
  # which it did, so the report can be honest.
  if have fc-cache; then
    if (( DRY_RUN )); then
      printf '%s  would run:%s fc-cache\n' "$C_DIM" "$C_RESET"
    else
      local fcout
      fcout="$(fc-cache -v 2>&1 || true)"
      if grep -q 'caching, new cache contents' <<<"$fcout"; then
        did "font cache rebuilt ($(grep -c 'caching, new cache contents' <<<"$fcout") dir(s))"
      else
        ok "font cache already up to date"
      fi
    fi
  fi

  # ~/.ssh/config and the agent socket. Neither is restored by anything else:
  # ~/.ssh is deliberately untracked in the dotfiles repo, so on a rebuilt machine
  # these simply do not exist and their absence is silent -- ssh keeps working,
  # it just re-prompts for the passphrase on every single operation.
  if [[ -f $HOME/.ssh/config ]]; then
    if grep -qi '^[[:space:]]*AddKeysToAgent' "$HOME/.ssh/config"; then
      ok "~/.ssh/config present with an AddKeysToAgent setting"
    else
      ok "~/.ssh/config present"
      todo "no AddKeysToAgent line -- consider adding one (see bootstrap.conf)"
    fi
  elif (( DRY_RUN )); then
    printf '%s  would write:%s ~/.ssh/config (AddKeysToAgent %s)\n' \
      "$C_DIM" "$C_RESET" "$SSH_ADD_KEYS_TO_AGENT"
  else
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    cat > "$HOME/.ssh/config" <<EOF
# Written by arch-bootstrap. ~/.ssh is deliberately NOT tracked in the dotfiles
# repo, so this is recreated on a new machine rather than restored.

Host *
    # How long the agent holds a decrypted key. Shorter means more passphrase
    # prompts and a smaller window in which an unattended unlocked session is
    # also an unlocked key. Set SSH_ADD_KEYS_TO_AGENT in bootstrap.conf.
    AddKeysToAgent $SSH_ADD_KEYS_TO_AGENT

# No IdentityFile line on purpose: naming one REPLACES the default search list,
# so a key added later would be silently ignored.
EOF
    chmod 600 "$HOME/.ssh/config"
    did "wrote ~/.ssh/config (AddKeysToAgent $SSH_ADD_KEYS_TO_AGENT)"
  fi

  if systemctl --user is-enabled ssh-agent.socket >/dev/null 2>&1; then
    ok "ssh-agent.socket enabled"
  elif [[ -f /usr/lib/systemd/user/ssh-agent.socket ]]; then
    run systemctl --user enable --now ssh-agent.socket
    did "ssh-agent.socket enabled"
  else
    info "no ssh-agent.socket user unit shipped -- the agent starts some other way here"
  fi

  # Cap the AGENT's key lifetime, not just the clients that add keys.
  #
  # `AddKeysToAgent` above only governs keys that ssh loads from disk while
  # opening a connection. A bare `ssh-add` bypasses it completely and pins the key
  # with NO expiry until the agent process dies -- which, for a systemd user
  # agent, means the whole login session. On beast-arch that kept a key unlocked
  # for three days while the config correctly read 120 seconds, and it was
  # invisible because "the agent already holds the key" is a silent success.
  #
  # `ssh-agent -t` makes it structural: nothing outlives the cap however it was
  # added. Only meaningful when a lifetime was actually chosen -- the default
  # `yes` means "keep for the session", so there is nothing to cap.
  if [[ $SSH_ADD_KEYS_TO_AGENT =~ ^(yes|no|ask|confirm)$ ]]; then
    info "SSH_ADD_KEYS_TO_AGENT=$SSH_ADD_KEYS_TO_AGENT -- no interval to cap the agent at"
  elif [[ ! -f /usr/lib/systemd/user/ssh-agent.service ]]; then
    info "no ssh-agent user service to add a lifetime cap to"
  else
    local agent_dir="$HOME/.config/systemd/user/ssh-agent.service.d"
    local agent_conf="$agent_dir/lifetime.conf"
    local staged_agent; staged_agent="$(mktemp)"
    cat > "$staged_agent" <<EOF
# GENERATED by bootstrap.sh (stage 40). Do not hand-edit; re-run --redo session.
#
# A maximum lifetime on the agent itself. AddKeysToAgent in ~/.ssh/config governs
# only keys that ssh loads while connecting; a bare \`ssh-add\` bypasses it and
# pins the key for the life of the agent. This caps every path.
[Service]
ExecStart=
ExecStart=/usr/bin/ssh-agent -D -t $SSH_ADD_KEYS_TO_AGENT
EOF
    if [[ -f $agent_conf ]] && cmp -s "$staged_agent" "$agent_conf"; then
      rm -f "$staged_agent"
      ok "ssh-agent lifetime cap already set to $SSH_ADD_KEYS_TO_AGENT"
    elif (( DRY_RUN )); then
      printf '%s  would write:%s %s (ssh-agent -t %s)\n' \
        "$C_DIM" "$C_RESET" "$agent_conf" "$SSH_ADD_KEYS_TO_AGENT"
      rm -f "$staged_agent"
      did "ssh-agent lifetime cap written"
    else
      mkdir -p "$agent_dir"
      mv "$staged_agent" "$agent_conf"
      chmod 644 "$agent_conf"
      systemctl --user daemon-reload
      did "ssh-agent capped at $SSH_ADD_KEYS_TO_AGENT ($agent_conf)"
      todo "takes effect when the agent restarts: systemctl --user restart ssh-agent.service"
    fi
  fi

  # X session entry point.
  if [[ -f $HOME/.xinitrc ]]; then
    ok ".xinitrc present ($(grep -cE '^[^#]' "$HOME/.xinitrc" 2>/dev/null || echo 0) active lines)"
  else
    warn "no ~/.xinitrc -- startx will not launch your WM"
    todo "expected it to arrive with the dotfiles; check the tree"
  fi

  # Vimium settings from the dotfiles' backup, written straight into each Chromium-family
  # profile's extension storage (tools/vimium-restore says how). Replaces a manual
  # Options -> Restore in every browser on every machine. It only needs the browser
  # CLOSED, which a first run from a TTY guarantees. From X with a browser open, it
  # says so and leaves a todo rather than failing the stage.
  local vbackup="${XDG_CONFIG_HOME:-$HOME/.config}/vimium-backup/vimium-options.json"
  if [[ ! -f $vbackup ]]; then
    info "no Vimium backup at $vbackup -- skipping restore"
  elif (( DRY_RUN )); then
    python3 "$SCRIPT_DIR/tools/vimium-restore" --backup "$vbackup" --dry-run || true
  else
    local vrc=0
    python3 "$SCRIPT_DIR/tools/vimium-restore" --backup "$vbackup" || vrc=$?
    case $vrc in
      0) did "Vimium settings restored from $vbackup" ;;
      3) warn "a browser is open, so Vimium settings were not restored"
         todo "close it, then:  $SCRIPT_DIR/tools/vimium-restore" ;;
      *) warn "vimium-restore failed (exit $vrc)" ;;
    esac
  fi

  # Linger is enabled in install_chores (the chores' timers must run while logged out; fleet 39, 2026-12-07).
}

# --------------------------------------------------------------------------- 50

# A recompile does not reach the running window manager: xmonad keeps the binary it
# started from until it restarts, so a changed keybinding stayed dead after an fpush
# (micro, 2026-10-17: Win+Shift+K still ran the removed ~/bin/keepass-unlock, two hours
# after the revert landed). Restart it in place -- windows and layouts survive -- on the
# display it runs on, read from its own environment (fleet-apply has no DISPLAY).
xmonad_restart_running() {
  local pid env
  pid=$(pgrep -u "$USER" -o -x xmonad-x86_64-l) || { info "no xmonad running -- the next login starts the new one"; return 0; }
  (( DRY_RUN )) && { info "(dry run) would restart xmonad (pid $pid)"; return 0; }
  env=$(tr '\0' '\n' < "/proc/$pid/environ" | grep -E '^(DISPLAY|XAUTHORITY)=') || { warn "xmonad pid $pid has no DISPLAY -- restart it by hand (mod-q)"; return 0; }
  if env $env "$HOME/.local/bin/xmonad" --restart; then
    did "running xmonad restarted in place (pid $pid)"
    handy_restart_running
  else
    warn "xmonad --restart failed -- restart it by hand (mod-q)"
  fi
}

# The bar reads its config once, at start: a changed ~/.xmobarrc or xmobarrc-for-host stays unseen until xmonad
# restarts, and the xmonad stage restarts it only after a recompile (micro 2026-12-06: the clock fix, dotfiles 720e357,
# shipped and the clock stayed off the screen; Ben counted that fpush failed for DORA). So: restart when either file is
# newer than the running xmobar.
xmobar_restart_if_stale() {
  local pid start f
  pid=$(pgrep -u "$USER" -o -x xmobar) || return 0
  start=$(( $(date +%s) - $(ps -o etimes= -p "$pid") ))
  for f in "$HOME/.xmobarrc" "$HOME/bin/xmobarrc-for-host"; do
    if [[ -f $f ]] && (( $(stat -Lc %Y "$f") > start )); then
      info "${f/#$HOME/~} is newer than the running xmobar (pid $pid)"
      xmonad_restart_running
      return 0
    fi
  done
}

# Handy grabs its dictation key (super+s, dotfiles handy-settings) once, at start. A key the old xmonad held stays
# Handy-less after xmonad lets go of it (mod-s, 2026-11-09: the showcase had it), so a restarted xmonad restarts Handy
# too, on its own display (Ben 2026-11-09: "can the fpush also restart handy?"; station-maintenance fleet 9).
handy_restart_running() {
  local pid env i=0
  pid=$(pgrep -u "$USER" -o -x handy) || return 0
  env=$(tr '\0' '\n' < "/proc/$pid/environ" | grep -E '^(DISPLAY|XAUTHORITY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS)=') \
    || { warn "Handy pid $pid has no DISPLAY -- restart it by hand"; return 0; }
  # Its WebKit children first: left behind when Handy goes, they abort (SIGABRT), and on micro the two core dumps
  # outran systemd-coredump's 5 minutes, failing two units (2026-11-10 23:49; station-maintenance fleet 18).
  pkill -TERM -P "$pid" 2>/dev/null || true
  kill "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && (( i++ < 50 )); do sleep 0.1; done
  sleep 1  # xmonad --restart re-execs; let the new one take its grabs first
  if env $env setsid -f handy --start-hidden >/dev/null 2>&1 </dev/null; then
    did "Handy restarted, so it grabs its key again"
  else
    warn "Handy did not restart -- start it: handy --start-hidden &"
  fi
}

stage_xmonad() {
  stage_banner "50 xmonad"

  if [[ ! -d $XMONAD_DIR ]]; then
    info "$XMONAD_DIR not present -- skipping (not an xmonad setup, or dotfiles not checked out)"
    return 0
  fi
  stack_from_ghcup || die "stack missing -- run the toolchains stage first"
  xmonad_on_path
  xmobar_from_stack || warn "xmobar not built -- the bar stays pacman's xmobar until it is"

  warn "this stage is SLOW. The resolver pins a specific GHC, which stack downloads"
  warn "and builds against from scratch -- budget 20-40 minutes on a cold cache."

  [[ -f $XMONAD_DIR/stack.yaml.lock ]] \
    && ok "stack.yaml.lock present (build is reproducible)" \
    || warn "no stack.yaml.lock -- the build may resolve different package versions"

  # A cold `stack build` is 20-40 minutes, which is enough on its own to stop
  # anyone re-running this script routinely. It is incremental, so a warm re-run
  # is cheap -- but skip it outright when nothing that feeds the build is newer
  # than the binary it produced. -newer is the right test here: the question is
  # "has a source file changed since the last build", not "what did stack decide".
  local built="$XMONAD_DIR/xmonad-$(uname -m)-linux"
  if [[ -x $built ]] && \
     [[ -z "$(find "$XMONAD_DIR" -maxdepth 1 \
                -name '*.hs' -newer "$built" -o \
                -name '*.yaml' -newer "$built" -o \
                -name '*.cabal' -newer "$built" 2>/dev/null)" ]]; then
    # Both the build AND the recompile sit behind this guard, deliberately.
    #
    # `xmonad --recompile` looks like it does its own mtime check, and it does --
    # until a `build` script is present in XMONAD_DIR, at which point xmonad hands
    # the decision to that script and ALWAYS forces ("XMonad recompiling
    # (forced)"). So on a box with a custom build script this stage rewrote the
    # binary on every single run. Cheap, but not nothing, and not idempotent.
    #
    # There is nothing to validate when no input has changed. Force it with
    # `--redo xmonad`, or touch the config.
    ok "xmonad binary is newer than its sources -- nothing to build or recompile"
    xmobar_restart_if_stale
    return 0
  fi

  # The freshness check above runs under --dry-run too, deliberately. It only
  # stats files, and it answers the one question worth knowing before you commit
  # to this stage: whether you are in for 40 minutes or for nothing. The dry run
  # used to return before reaching it and always printed "would run: stack build",
  # which is exactly the case where a prediction has to be right.
  if (( DRY_RUN )); then
    printf '%s  would run:%s stack build && xmonad --recompile in %s\n' \
      "$C_DIM" "$C_RESET" "$XMONAD_DIR"
    warn "sources are newer than the binary -- this WILL rebuild. Budget the time."
    did "xmonad rebuilt"
    return 0
  fi

  # Lean (micro, 3.5 GiB): one package at a time. stack builds as many in parallel as there are cores, and the
  # lts-15.9 -> lts-24.64 move (dotfiles 69b4ebc, 2026-10-23) makes every machine rebuild GHC's whole dependency set cold.
  local jobs=(); profile_on lean && jobs=(-j1)
  ( cd "$XMONAD_DIR" && stack build "${jobs[@]}" )
  did "xmonad config project compiled"

  # The compiled config does --recompile itself (it runs ./build); before the first build there is none, and ./build
  # with the binary's path is what --recompile runs.
  if ( cd "$XMONAD_DIR" && if [[ -x $built ]]; then "$built" --recompile; else ./build "$built"; fi ); then
    did "xmonad --recompile clean"
    xmonad_restart_running
  else
    warn "recompile failed -- see $XMONAD_DIR/xmonad.errors"
    return 1
  fi
}

# xmobar built by stack against ~/.xmonad's resolver, into ~/.local/bin (fleet 39): pacman's xmobar held ~146 haskell-*
# libraries. Not in the snapshot, so stack adds it from Hackage at this version. Cold: 744 s at -j4 (carbon, fleet-run,
# 2026-12-19); on a host whose ~/.stack already built xmonad, less. Default flags: .xmobarrc runs only Com, Date, Locks
# and UnsafeStdinReader.
XMOBAR_VERSION=0.51.1
# pacman's xmobar goes only once this one runs (not pkglist-remove.txt: the packages stage removes before this stage
# builds, and a failed build would leave no bar; xmonad.hs starts bare `xmobar`, so /usr/bin/xmobar serves until then).
xmobar_from_stack() {
  if [[ $("$HOME/.local/bin/xmobar" --version 2>/dev/null | head -1) != "xmobar $XMOBAR_VERSION" ]]; then
    if (( DRY_RUN )); then info "(dry run) would build xmobar $XMOBAR_VERSION with stack, then remove pacman's xmobar"; return 0; fi
    local jobs=(); profile_on lean && jobs=(-j1)
    ( cd "$XMONAD_DIR" && stack install "xmobar-$XMOBAR_VERSION" "${jobs[@]}" --local-bin-path "$HOME/.local/bin" ) || return 1
    did "xmobar $XMOBAR_VERSION built into ~/.local/bin"
  fi
  pacman -Qq xmobar &>/dev/null || return 0
  if run sudo pacman -Rns --noconfirm xmobar; then did "pacman's xmobar removed (and the haskell-* libraries only it held)"
  else warn "could not remove pacman's xmobar (something still depends on it?)"; fi
}

# `xmonad` on PATH without the system package (fleet 39, Ben 2026-12-19): a restart (`--restart`, mod-q, fpush's bar
# reload) makes the running xmonad exec "xmonad" from its PATH (xmonad 0.18 Main.hs: restart "xmonad" True), and
# .xinitrc falls back to it. /usr/bin/xmonad recompiled before every such exec; this runs the compiled config directly,
# as .xinitrc does at login. ~/.local/bin is on every host's X session PATH (beast-arch's is ~/.local/bin:/usr/bin...).
xmonad_on_path() {
  local w=$HOME/.local/bin/xmonad body
  body=$'#!/bin/sh\n# arch-bootstrap stage xmonad: the config ~/.xmonad compiles, in place of the system xmonad package\nexec "$HOME/.xmonad/xmonad-$(uname -m)-linux" "$@"'
  [[ -f $w && $(<"$w") == "$body" && -x $w ]] && return 0
  if (( DRY_RUN )); then info "(dry run) would write $w"; return 0; fi
  if mkdir -p "${w%/*}" && printf '%s\n' "$body" > "$w" && chmod 755 "$w"; then
    did "wrote $w (runs ~/.xmonad's compiled config)"
  else
    warn "could not write $w: a restart finds no xmonad"
  fi
}

# --------------------------------------------------------------------------- 55

stage_obsidian() {
  stage_banner "70 obsidian -- interactive sync setup (needs X)"

  if [[ -z $OBSIDIAN_VAULT ]]; then
    info "OBSIDIAN_VAULT not set -- skipping"
    return 0
  fi

  if [[ -z ${DISPLAY:-} ]] && ! (( DRY_RUN )); then
    info "no X display -- deferring: this stage wants KeePassXC and a second window"
    STAGE_DEFERRED=1
    return 0
  fi

  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  local node_root=""
  if [[ -d $NVM_DIR/versions/node ]]; then
    node_root="$(find "$NVM_DIR/versions/node" -maxdepth 1 -type d \
                   -name "v${NODE_MAJOR}.*" | sort -V | tail -1)"
  fi
  [[ -z $node_root ]] && { warn "no nvm node v${NODE_MAJOR}.x -- run the toolchains stage"; return 0; }

  local ob="$node_root/bin/ob"
  if [[ ! -x $ob ]]; then
    warn "obsidian-headless not installed at $ob"
    todo "npm install -g obsidian-headless   (with node v$NODE_MAJOR active)"
    return 0
  fi
  export PATH="$node_root/bin:$PATH"

  if [[ ! -d $OBSIDIAN_VAULT ]]; then
    warn "vault path $OBSIDIAN_VAULT does not exist yet"
    confirm "create it?" && run mkdir -p "$OBSIDIAN_VAULT"
  fi

  printf '\n%s  BACK UP YOUR VAULT BEFORE THE FIRST SYNC.%s The official docs lead with\n' \
    "$C_BOLD$C_RED" "$C_RESET"
  printf '      this warning, and a first sync against the wrong remote is destructive.\n'

  # 1. login -- writes an auth token under $XDG_CONFIG_HOME/obsidian-headless
  if [[ -f $XDG_CONFIG_HOME/obsidian-headless/auth_token ]]; then
    ok "already logged in (auth token present)"
  else
    pause_for "Log in to your Obsidian account." \
      "About to run:  ob login" \
      "This is interactive and one-time. The token persists on disk at" \
      "$XDG_CONFIG_HOME/obsidian-headless/ -- it is a SECRET and must not be" \
      "committed to your dotfiles." && run_interactive "$ob" login || \
        warn "login skipped or failed"
  fi

  # 2. bind the local path to a remote vault
  if (( DRY_RUN )); then
    info "(dry run -- would run ob sync-list-remote / sync-setup / sync-status)"
    obsidian_sync_unit      # dry-run safe: reports whether the unit would change
    return 0
  fi

  if "$ob" sync-list-local 2>/dev/null | grep -qF "$OBSIDIAN_VAULT"; then
    ok "vault already configured for sync"
  else
    obsidian_sync_setup "$ob" \
      || warn "vault NOT bound -- the daemon has nothing to sync on this machine"
  fi

  run_interactive "$ob" sync-status --path "$OBSIDIAN_VAULT" || \
    warn "sync-status reported a problem -- the daemon may not start cleanly"

  # This used to be an unconditional manual prompt, which meant every re-run
  # blocked on a question the file on disk already answers. Now it reads the file,
  # and offers to fix it rather than only warning about it.
  local core_plugins="$OBSIDIAN_VAULT/.obsidian/core-plugins.json"
  if [[ ! -f $core_plugins ]]; then
    info "no core-plugins.json yet -- the desktop app has not opened this vault"
  elif grep -q '"sync"[[:space:]]*:[[:space:]]*true' "$core_plugins"; then
    obsidian_disable_desktop_sync "$core_plugins"
  else
    ok "desktop app's Sync plugin is disabled for this vault"
  fi

  obsidian_sync_unit
}

# Bind the local vault path to a remote vault.
#
# `ob sync-setup` REQUIRES --vault and does NOT prompt for it. The previous code
# ran `sync-setup --path <p>` and told the operator "it will ask which remote
# vault to connect to", which is not what the command does:
#
#     error: required option '--vault <vault>' not specified
#
# Found on carbon 2026-08-07. The consequences were quiet and bad: the bind
# failed, `sync-status` reported "No sync configuration found", the daemon had
# nothing to sync, and because `sync-list-local` never listed the vault the stage
# stopped for a manual step on EVERY subsequent run. The stage reported a warning
# and carried on, so the run still ended looking broadly successful.
#
# Resolve the vault id from sync-list-remote and pass it explicitly.
obsidian_sync_setup() {
  local ob="$1"
  local -a ids=() names=()
  local id name

  info "remote vaults available to bind to:"
  while IFS=$'\t' read -r id name; do
    [[ -n $id ]] && { ids+=("$id"); names+=("$name"); }
  done < <("$ob" sync-list-remote 2>/dev/null |
           sed -nE 's/^[[:space:]]+([0-9a-fA-F]{16,})[[:space:]]+"([^"]*)".*/\1\t\2/p')

  if (( ${#ids[@]} == 0 )); then
    warn "no remote vaults found to bind to"
    todo "create one first:  ob sync-create-remote"
    return 1
  fi

  local vault="" vname=""
  if (( ${#ids[@]} == 1 )); then
    vault="${ids[0]}"; vname="${names[0]}"
    info "one remote vault: \"$vname\" ($vault)"
  else
    printf '\n%s  remote vaults:%s\n' "$C_BOLD" "$C_RESET"
    local i
    for i in "${!ids[@]}"; do
      printf '        %d) %-34s "%s"\n' "$((i+1))" "${ids[i]}" "${names[i]}"
    done
    have_tty || { warn "several remote vaults and no terminal to choose on"; return 1; }
    local choice=""
    read -r -p "$(printf '%s  ?   %s bind to which vault? [1-%d] ' \
      "$C_YEL" "$C_RESET" "${#ids[@]}")" choice </dev/tty || true
    if ! [[ $choice =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#ids[@]} )); then
      warn "no valid choice made -- not binding"
      return 1
    fi
    vault="${ids[$((choice-1))]}"; vname="${names[$((choice-1))]}"
  fi

  pause_for "Bind $OBSIDIAN_VAULT to remote vault \"$vname\"." \
    "About to run:" \
    "  ob sync-setup --vault $vault --path $OBSIDIAN_VAULT --device-name $HOSTNAME_SHORT" \
    "" \
    "You will be asked for the END-TO-END ENCRYPTION PASSWORD. That is NOT your" \
    "Obsidian account password. It must match what the vault was created with," \
    "and it is not recoverable -- getting it wrong means the sync cannot decrypt." \
    || return 1

  run_interactive "$ob" sync-setup \
      --vault "$vault" \
      --path "$OBSIDIAN_VAULT" \
      --device-name "$HOSTNAME_SHORT" \
    || { warn "sync-setup failed"; return 1; }

  # Confirm the bind landed rather than trusting an exit status. This is the
  # check whose absence let the original bug pass as a mere warning.
  if "$ob" sync-list-local 2>/dev/null | grep -qF "$OBSIDIAN_VAULT"; then
    did "vault bound to \"$vname\" ($vault)"
    return 0
  fi
  warn "sync-setup reported success but the vault is still not listed locally"
  return 1
}

# Two sync clients on one device is explicitly unsupported by Obsidian, and the
# headless daemon this script installs is meant to be the only one. So when the
# desktop app's Sync plugin is enabled, offer to turn it off rather than printing
# a warning the operator has to remember to act on.
#
# This is a PER-MACHINE setting. `ob sync-status` reports "Configs: none (config
# syncing disabled)", so `.obsidian/` does not travel between machines -- setting
# it on one box does nothing for the next one. That is exactly why it belongs in
# the bootstrap instead of in a checklist.
obsidian_disable_desktop_sync() {
  local f="$1"

  warn "the desktop app's Sync plugin is ENABLED for this vault:"
  warn "  $f"
  warn "combined with the headless daemon that is two sync clients on one device."

  # Do not edit a file the desktop app has open: it holds this config in memory
  # and rewrites it on exit, so the edit would look like it worked and then be
  # silently reverted. Match on the process, and exclude the headless daemon --
  # its own command line contains "obsidian-headless".
  local desktop
  desktop="$(pgrep -af -i obsidian 2>/dev/null | grep -vi 'obsidian-headless\|cli\.js' || true)"
  if [[ -n $desktop ]]; then
    warn "the desktop app appears to be running:"
    printf '%s\n' "$desktop" | sed 's/^/        /'
    warn "it would overwrite this change when it exits, so not touching it."
    todo "quit the desktop app, then: $0 --redo obsidian"
    return 0
  fi

  if (( DRY_RUN )); then
    printf '%s  would set:%s "sync": false in %s\n' "$C_DIM" "$C_RESET" "$f"
    did "desktop Sync plugin disabled"
    return 0
  fi

  confirm "set \"sync\": false so the headless daemon is the only sync client?" || {
    warn "left enabled -- do NOT open this vault in the desktop app while it is"
    warn "logged into Sync, or you will have two clients writing to one remote"
    return 0
  }

  cp -a "$f" "$f.bak-$(date +%Y%m%d-%H%M%S)"
  if have jq; then
    jq '.sync = false' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  else
    # core-plugins.json is a flat "plugin-id": bool object in current Obsidian, so
    # a targeted substitution is safe. jq is preferred and is in the package list;
    # this only matters if stage 10 has not run yet.
    sed -i 's/\("sync"[[:space:]]*:[[:space:]]*\)true/\1false/' "$f"
  fi

  # Confirm the edit landed instead of assuming it did.
  if grep -q '"sync"[[:space:]]*:[[:space:]]*false' "$f"; then
    did "desktop Sync plugin disabled in $f"
  else
    warn "tried to disable it but the file still does not say false -- fix by hand"
    return 1
  fi
}

# --------------------------------------------------------------------------- 60

# System-level daemons whose PACKAGE is in the shared lists but whose UNIT nothing
# here ever enabled. Added 2026-08-24 after the weekly catalogue found four of
# them installed by hand on beast-arch and enabled by hand afterwards -- which is
# the same "the command works, the feature does not" gap this script keeps hitting:
# a package list alone reproduces the binary and not the behaviour.
#
# NetworkManager is deliberately NOT here. Stage 45 already enables it, because
# the session stage needs the network up before it, not after.
#
# Format: <package>|<unit>|<what it is for>
SYSTEM_UNITS=(
  "bluez|bluetooth.service|bluetooth radio -- matters most on a laptop"
  "docker|docker.service|container runtime"
  "clamav|clamav-freshclam-once.timer|ClamAV signature updates for chores/virus-scan; a timer, no resident daemon"
  "earlyoom|earlyoom.service|kills a memory hog before the box livelocks"
  "ananicy-cpp|ananicy-cpp.service|renices builds and Docker (configure_ananicy writes its rules; fleet 66)"
  "smartmontools|smartd.service|watches the disks' SMART health; chores/fleet-health reports its warnings (fleet 17); skips itself in a VM"
  "tailscale|tailscaled.service|mesh VPN; joining a tailnet is a separate manual step"
  "openssh|sshd.service|remote shell; harden_sshd() writes the config it needs"
  "fwupd|fwupd-refresh.timer|firmware metadata from LVFS, daily; Ben applies updates by hand (fwupdmgr get-updates / update; fleet 39, 2026-12-05)"
  "pacman-contrib|paccache.timer|weekly: keeps 1 version per package in /var/cache/pacman (root filesystem); see install_system_dropins"
  # Gated on the VLC plugin, not on avahi itself: avahi arrives as a dependency on
  # every host, and mDNS should not be switched on everywhere just because of that.
  "vlc-plugin-avahi|avahi-daemon.service|mDNS for VLC's Chromecast renderer discovery (profile media-center)"
)

# Profile `lean`: old, slow hardware (first: micro, an i3-3227U with 3.5 GiB and a
# spinning disk, 2026-10-03). Units the shared lists enable that a lean host does
# without. enable_system_units skips them; apply_lean_profile turns them OFF where an
# earlier run or the installer already enabled them. docker was the only thing pulling
# in network-online.target, so it and wait-online together were ~15 s of micro's boot.
LEAN_UNITS_OFF=(docker.service docker.socket containerd.service bluetooth.service
                NetworkManager-wait-online.service)

profile_on() { [[ " $PROFILES " == *" $1 "* ]]; }

# A machine nothing may ssh into (micro, a recovery box): AUTHORIZE_PEERS=no, or
# `# no-inbound` in its tracked secrets ssh/authorized_keys/<host>. Its sshd is not
# enabled at all -- an empty authorized_keys behind the tailnet policy still leaves
# a listening daemon, and its attack surface, for nothing.
no_inbound() {
  [[ $AUTHORIZE_PEERS == no ]] \
    || grep -qx '# no-inbound' "$SECRETS_DIR/ssh/authorized_keys/$(uname -n)" 2>/dev/null
}

# Write sshd's configuration, and the boot ordering it needs if it binds a VPN
# address. Called from stage 60 AFTER enable_system_units, so the unit exists.
#
# WHY A DROP-IN AND NOT /etc/ssh/sshd_config
# `Include /etc/ssh/sshd_config.d/*.conf` is line 2 of the shipped Arch config, and
# sshd uses the FIRST value it obtains for each keyword -- so a drop-in wins over
# anything later in the main file, and editing the main file by hand produces a
# config where the effective value is not the one you edited. It also survives
# `pacman -Syu` writing an sshd_config.pacnew.
harden_sshd() {
  pacman -Qq openssh >/dev/null 2>&1 || return 0
  [[ -z ${PKG_EXCLUDED[openssh]:-} ]] || return 0

  local dropin=/etc/ssh/sshd_config.d/10-hardening.conf
  # Post-quantum key exchange only, both ways (Ben 2026-12-05, station-maintenance fleet 65, after the NSA/CISA advisory
  # of 2026-12-02): recorded traffic can't be decrypted later by a quantum computer. OpenSSH 10 already prefers
  # mlkem768x25519; this refuses the classical fallback. Every client and server we use offers it (OpenSSH 10.6 on all
  # five, GitHub, GitLab, AUR: checked 2026-12-05); an ssh older than 8.5 (2021) can no longer connect.
  local PQ_KEX=mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
  # Loopback keeps a classical fallback (Ben 2026-12-07, castiron story 0.21): surfboard's test VMs (127.0.0.1:2223
  # win11, :2224 macos) run an OpenSSH without mlkem/sntrup. Loopback traffic never crosses a wire to be recorded.
  # ssh takes the first value it obtains, so this block must come before the global line.
  put_etc_file /etc/ssh/ssh_config.d/10-pq-kex.conf "# Written by arch-bootstrap (fleet 65).
Match host 127.0.0.1,localhost,::1
  KexAlgorithms mlkem768x25519-sha256,curve25519-sha256
Match all
KexAlgorithms $PQ_KEX" "ssh client: post-quantum key exchange only (loopback: curve25519 fallback)" || true
  # Host certificates (fleet 90 phase a, Ben 2026-12-16): micro's CA signs each host key at fpush (fleet-apply hostcert);
  # ssh here trusts a certificate from it for the peers only (not github & co: a stolen CA key can't pose as them).
  # Pinned keys in ~/.ssh/known_hosts still count, so a missing or expired certificate locks no one out.
  if [[ -n $SSH_PEERS && -s $SCRIPT_DIR/ssh-ca.pub ]]; then
    put_etc_file /etc/ssh/ssh_known_hosts "# Written by arch-bootstrap (fleet 90).
@cert-authority ${SSH_PEERS// /,} $(<"$SCRIPT_DIR/ssh-ca.pub")" "ssh client: trusts micro's host certificates for $SSH_PEERS" || true
  fi
  # User certificates (fleet 90 phase b): sshd also takes a peer's micro-signed certificate when its name is in
  # ~/.ssh/authorized_principals (tools/authorized-keys writes it from the same grants, with the same from=), and refuses
  # what micro's KRL lists (fleet-apply `krl` replaces it; `fleet revoke`). sshd refuses EVERY key when RevokedKeys is
  # unreadable, so the lines go in only once /etc/ssh/revoked.krl exists (empty here the first time).
  local usercerts=""
  if [[ -s $SCRIPT_DIR/ssh-ca.pub ]]; then
    put_etc_file /etc/ssh/ssh-user-ca.pub "$(<"$SCRIPT_DIR/ssh-ca.pub")" "sshd: micro's CA for peer certificates" || true
    if [[ ! -s /etc/ssh/revoked.krl ]] && (( ! DRY_RUN )); then
      local k; k=$(mktemp)
      ssh-keygen -q -k -f "$k" /dev/null && run sudo install -m 644 "$k" /etc/ssh/revoked.krl && did "wrote an empty /etc/ssh/revoked.krl"
      rm -f "$k"
    fi
    [[ -s /etc/ssh/revoked.krl && -s /etc/ssh/ssh-user-ca.pub ]] && usercerts="
TrustedUserCAKeys /etc/ssh/ssh-user-ca.pub
AuthorizedPrincipalsFile .ssh/authorized_principals
RevokedKeys /etc/ssh/revoked.krl"
  fi
  # X11Forwarding (Ben, 2026-10-31, on trial beside xpra): `ssh -X host vivaldi` draws a remote GUI here. Only the
  # peers' keys reach sshd at all (tailnet-only grants, from= on every key), and they could already run anything.
  local want="# Written by arch-bootstrap. Edit bootstrap.conf, not this file.
PasswordAuthentication no
PermitRootLogin no
X11Forwarding yes
KexAlgorithms $PQ_KEX$usercerts"
  [[ -n $SSHD_ALLOW_USERS ]] && want+="
AllowUsers $SSHD_ALLOW_USERS"

  local listen=$SSHD_LISTEN_ADDRESS
  if [[ $listen == tailscale ]]; then
    listen="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
    if [[ -n $listen ]]; then
      info "SSHD_LISTEN_ADDRESS=tailscale -> $listen"
    else
      warn "SSHD_LISTEN_ADDRESS=tailscale, but tailscale has no address (not logged in yet?)"
      warn "  leaving sshd on every interface -- run 'tailscale up', then: $0 --redo services"
    fi
  fi

  # A ListenAddress the machine does not have is the one setting here that can
  # lock you out, so it is checked against reality before being written rather
  # than trusted from config. Warn and write anyway -- a tailnet address is
  # legitimately absent when tailscaled has not started yet -- but say so, because
  # a typo and a not-yet-up interface look identical at this point.
  if [[ -n $listen ]]; then
    if ! ip -o addr show 2>/dev/null | grep -qw "$listen"; then
      warn "ListenAddress $listen is not currently assigned to any interface"
      warn "  if that is a typo, sshd will fail to bind and this box becomes unreachable"
    fi
    want+="
ListenAddress $listen"
  fi

  # The drop-in is installed 0600 root, so a plain `cat` as the user always fails
  # and the comparison always said "differs": every run rewrote it and asked for
  # sudo, and a dry run counted a change that was not there. Read it through
  # cached sudo credentials when there are some; otherwise say it could not be
  # compared rather than claim it is different.
  local have="" readable=1
  if [[ -r $dropin ]]; then
    have="$(cat "$dropin")"
  elif [[ -f $dropin ]]; then
    have="$(sudo -n cat "$dropin" 2>/dev/null)" || readable=0
  fi

  if [[ -f $dropin ]] && (( readable )) && [[ $have == "$want" ]]; then
    ok "sshd hardening already in place ($dropin)"
  elif [[ -f $dropin ]] && (( ! readable && DRY_RUN )); then
    info "$dropin exists but is root-only -- cannot compare without sudo (sudo -v first to check)"
  elif (( DRY_RUN )); then
    info "(dry run) would write $dropin"
    did "wrote $dropin"          # counts only; did() prints nothing under DRY_RUN
  else
    local tmp; tmp="$(mktemp)"
    printf '%s\n' "$want" > "$tmp"
    # Install, THEN validate, then reload -- in that order, and it is safe.
    # `sshd -t` tests the whole effective config including drop-ins, so the
    # candidate has to be on disk to be testable. A running sshd keeps serving the
    # config it already loaded, so a bad file that is removed before any reload
    # never reaches the daemon. What must not happen is reloading first and
    # discovering the problem afterwards.
    run sudo install -m 600 "$tmp" "$dropin"
    rm -f "$tmp"
    if sudo sshd -t 2>/dev/null; then
      did "wrote $dropin"
      systemctl is-active --quiet sshd && run sudo systemctl reload sshd
    else
      warn "sshd -t REJECTED the new config -- removing it and leaving sshd as it was"
      run sudo rm -f "$dropin"
    fi
  fi

  # The boot-order dependency. Only meaningful when sshd binds an address that
  # another service brings up; without it sshd starts first, fails to bind, and
  # the box is unreachable in exactly the situation remote access is for.
  # RestartSec is here because the shipped unit already sets Restart=always --
  # what it lacks is a sane retry interval, not the restart itself.
  # After= alone still lost the race at every boot: tailscaled is "started" seconds
  # before it assigns the address, so sshd failed twice and logged errors before a
  # retry bound (carbon task 11, 2026-10-04). ExecStartPre waits up to 60 s for the
  # address; if it never comes, the start fails and Restart= tries again as before.
  local unitdir=/etc/systemd/system/sshd.service.d
  local unitfile="$unitdir/10-tailnet.conf"
  if [[ -z $listen ]]; then
    return 0
  fi
  local wantunit="[Unit]
After=tailscaled.service
Wants=tailscaled.service

[Service]
RestartSec=5s
ExecStartPre=/usr/bin/timeout 60 /bin/sh -c 'until ip -o addr show | grep -qF \" $listen/\"; do sleep 1; done'"
  if [[ -f $unitfile ]] && [[ "$(cat "$unitfile")" == "$wantunit" ]]; then
    ok "sshd boot ordering already in place ($unitfile)"
  elif (( DRY_RUN )); then
    info "(dry run) would write $unitfile"
    did "wrote $unitfile"        # counts only; did() prints nothing under DRY_RUN
  else
    local tmp2; tmp2="$(mktemp)"
    printf '%s\n' "$wantunit" > "$tmp2"
    run sudo mkdir -p "$unitdir"
    run sudo install -m 644 "$tmp2" "$unitfile"
    rm -f "$tmp2"
    run sudo systemctl daemon-reload
    did "wrote $unitfile (sshd ordered after tailscaled)"
  fi
}

# rclone's remotes (Ben 2026-10-09: "rclone set for my personal drive across all computers"),
# from secrets' rclone/rclone.conf (beast-arch 70). Installed only where there is no config yet:
# rclone rewrites the file itself whenever it refreshes a token, so a machine's own copy is
# always the newer one and must never be overwritten by the snapshot's.
install_rclone_conf() {
  local src="$SECRETS_DIR/rclone/rclone.conf" dst="${XDG_CONFIG_HOME:-$HOME/.config}/rclone/rclone.conf"
  [[ -f $src ]] || { info "no rclone/rclone.conf in secrets -- no rclone remotes"; return 0; }
  if [[ -f $dst ]]; then
    ok "rclone config present ($(grep -c '^\[' "$dst") remote(s); kept, rclone refreshes its tokens there)"
    # rclone's shared Google client retires in 2026 and its quota throttled the backups (station-maintenance micro 12).
    local shared
    shared=$(awk '/^\[/{if(d&&!c)print n; n=substr($0,2,length($0)-2); d=0; c=0} /^type *= *drive *$/{d=1} /^client_id *= *[^ ]/{c=1} END{if(d&&!c)print n}' "$dst" | paste -sd, -)
    [[ -n $shared ]] && todo "rclone remote(s) on the shared Google client: $shared -- from micro: tools/rclone-own-client $(uname -n)"
    return 0
  fi
  run install -d -m 700 "$(dirname "$dst")"
  run install -m 600 "$src" "$dst"
  did "rclone remotes installed from secrets: $(grep -o '^\[.*\]' "$src" | tr '\n' ' ')"
}

# espanso (station-maintenance beast-arch task 91). Config and matches come from the
# dotfiles; ~/.xinitrc STARTS the packaged user unit once X is up. It is deliberately
# not enabled: the unit is WantedBy=default.target, which starts at the TTY login
# before X exists. The first launch opens a wizard whose auto-start page offers
# `espanso service register` -- an enabled unit in ~/.config/systemd/user, exactly
# that -- so mark the wizard done in espanso's key-value store (one file per key
# holding JSON; key names from the 2.4 binary). Verified on beast-arch 2026-10-16.
espanso_skip_wizard() {
  have espanso || return 0
  local kvs="$HOME/.cache/espanso/kvs" k
  [[ -f $kvs/has_completed_wizard ]] && { ok "espanso wizard already done"; return 0; }
  run mkdir -p "$kvs"
  for k in has_completed_wizard has_selected_auto_start_option; do
    (( DRY_RUN )) || printf true > "$kvs/$k"
  done
  did "espanso first-run wizard marked done (xinitrc starts it, not an enabled unit)"
}

# KeePassXC settings (station-maintenance beast-arch task 76). keepassxc.ini itself is NOT
# tracked: KeePassXC writes its KeeShare signing key (an RSA private key) into it, and that
# put the key in the dotfiles from 2022-09-21 (5d9c0c8). The dotfiles track
# keepassxc.defaults.ini, the same settings minus [KeeShare]; copy it into place only when
# keepassxc.ini is missing (a new machine, or the fpush that untracked it), never over it.
keepassxc_seed_config() {
  local d="$HOME/.config/keepassxc"
  [[ -f $d/keepassxc.defaults.ini ]] || return 0
  # Its look follows the Qt style, i.e. Kvantum's Dracula (ApplicationTheme=classic; Ben 2026-11-08). Set in an existing
  # keepassxc.ini too, but only while KeePassXC is closed: it rewrites the file on exit.
  if [[ -e $d/keepassxc.ini ]] && ! grep -q '^ApplicationTheme=classic$' "$d/keepassxc.ini" && ! pgrep -x keepassxc >/dev/null; then
    run sed -i -e '/^ApplicationTheme=/d' -e 's/^\[GUI\]$/[GUI]\nApplicationTheme=classic/' "$d/keepassxc.ini"
    did "KeePassXC follows the Dracula Qt style (ApplicationTheme=classic)"
  fi
  [[ -e $d/keepassxc.ini ]] && { ok "keepassxc.ini present (left as is)"; return 0; }
  run install -m 600 "$d/keepassxc.defaults.ini" "$d/keepassxc.ini"
  did "keepassxc.ini seeded from keepassxc.defaults.ini"
}

# Cursor theme: Bibata-Modern-Dracula-Purple, Bibata Modern Amber's shapes in Dracula purple #bd93f9 (Ben 2026-11-07:
# high visibility, Dracula colours; an hourly purple/green rotation at 40 was tried the same day and dropped for purple
# only at 32). The Amber release, pinned by checksum, is recoloured by tools/cursor-recolor into ~/.local/share/icons
# (libXcursor's default path; X and Wayland both find it). The dotfiles select it (environment.d/90-dracula.conf,
# gtk-3.0/4.0, .icons/default, sway). Earlier themes (Dracula-cursors, Bibata-Modern-Ice, -Green) stay where installed.
# Wallpapers move with fpush (Ben 2026-11-07: the Dracula space set, wallpapers/space): fast-forward a clean checkout
# on its branch, nothing else. stage_secrets only ever cloned it, so a machine kept whatever it first got. Images and
# their credits only (grade.py in it is never run), hence no review step of its own. Local changes: left alone.
update_wallpapers() {
  local w=$WALLPAPERS_DIR before
  [[ -d $w/.git ]] || return 0
  if [[ -n $(git -C "$w" status --porcelain 2>/dev/null) ]] || ! git -C "$w" symbolic-ref -q HEAD >/dev/null; then
    warn "wallpapers: local changes or detached -- not updated"; return 0
  fi
  (( DRY_RUN )) && { info "(dry run) would fast-forward $w"; return 0; }
  before=$(git -C "$w" rev-parse --short HEAD)
  if git -C "$w" pull -q --ff-only 2>/dev/null; then
    [[ $(git -C "$w" rev-parse --short HEAD) == "$before" ]] && ok "wallpapers at $before" || did "wallpapers $before -> $(git -C "$w" rev-parse --short HEAD)"
  else warn "wallpapers: fast-forward failed (offline, or diverged) -- left at $before"; fi
}

# Violet folders (Ben 2026-11-07, Dracula ricing): Papirus-Dark-Dracula in ~/.local/share/icons inherits Papirus-Dark and
# only re-points the folder/home icons from their -blue to their -violet variants, the same symlink swap papirus-folders
# makes, but per user: no sudo, and a Papirus package update cannot undo it. Rebuilt every run (cheap), so new Papirus
# folder icons are picked up. The dotfiles select it (gtk-3.0/4.0, sway).
install_icon_theme() {
  local src=/usr/share/icons dst="$HOME/.local/share/icons/Papirus-Dark-Dracula" n=0 d f t v
  [[ -f $src/Papirus-Dark/index.theme ]] || { warn "Papirus-Dark not installed -- no violet folders"; return 0; }
  (( DRY_RUN )) && { info "(dry run) would build $dst"; return 0; }
  # Rebuilt only when Papirus changes (the tray part's stamp, below): ~1000 readlink/ln took 28-33 s of every fpush
  # (fleet 39, 2026-12-08 timings).
  local pv; pv=$(pacman -Q papirus-icon-theme 2>/dev/null | awk '{print $2}')
  [[ -n $pv && -e $dst/.panel-dracula-$pv ]] && { ok "icon theme Papirus-Dark-Dracula built for Papirus $pv"; return 0; }
  mkdir -p "$dst"
  sed -e 's/^Name=.*/Name=Papirus-Dark-Dracula/' -e 's/^Inherits=.*/Inherits=Papirus-Dark,Papirus,breeze-dark,hicolor/' \
    "$src/Papirus-Dark/index.theme" >"$dst/index.theme"
  for d in "$src"/Papirus/*/places; do
    d=${d%/places}; d=${d##*/}
    mkdir -p "$dst/$d/places"
    for f in "$src/Papirus/$d/places"/*.svg; do
      [[ -L $f ]] || continue
      t=$(readlink "$f"); [[ $t == *-blue* ]] || continue
      v=${t/-blue/-violet}; [[ -e $src/Papirus/$d/places/$v ]] || continue
      ln -sfn "$src/Papirus/$d/places/$v" "$dst/$d/places/${f##*/}"; n=$((n + 1))
    done
  done
  ok "icon theme Papirus-Dark-Dracula: $n folder icons violet"
  # Tray icons in Dracula colours (Ben 2026-11-08: the keyboard, volume, mozc, udiskie... tray icons "are white instead of
  # dracula colors"). XEmbed tray apps that name a themed icon get Papirus's panel set: #dfdfdf glyphs with Material
  # accents. A copy of it here is recoloured: glyph purple, accents to Dracula's cyan/green/red/orange. Every link in it
  # points within its own directory, so cp -a keeps them valid. Rebuilt only when the Papirus package changes.
  local ver p stamp; ver=$(pacman -Q papirus-icon-theme 2>/dev/null | awk '{print $2}'); stamp="$dst/.panel-dracula-$ver"
  if [[ -e $stamp ]]; then ok "icon theme Papirus-Dark-Dracula: tray icons Dracula ($ver)"; return 0; fi
  rm -f "$dst"/.panel-dracula-*
  for p in "$src"/Papirus/*/panel; do
    d=${p%/panel}; d=${d##*/}
    rm -rf "$dst/$d/panel"; mkdir -p "$dst/$d"; cp -a "$p" "$dst/$d/panel"
    find "$dst/$d/panel" -maxdepth 1 -type f -name '*.svg' -exec sed -i \
      -e 's/#dfdfdf/#bd93f9/gI; s/#4285f4/#8be9fd/gI; s/#4caf50/#50fa7b/gI; s/#f44336/#ff5555/gI; s/#ff9800/#ffb86c/gI' {} +
  done
  touch "$stamp"
  did "icon theme Papirus-Dark-Dracula: tray icons recoloured to Dracula ($ver)"
}

# Launcher icons in the theme (Ben 2026-11-08: "theme the items that do have an icon on rofi"). An app whose icon name
# Papirus lacks falls through to its own colours in hicolor; here that name becomes a link to a fitting Papirus icon in
# Papirus-Dark-Dracula, which is searched first. Launchers that name an image file, or no icon, get a user copy of their
# .desktop with a themed name, rewritten every run so it follows the package. Commands on PATH get their icon from
# ~/.local/bin/rofi-path (dotfiles). A new app showing its own colours: add it to `alias` below.
theme_launcher_icons() {
  local src=/usr/share/icons/Papirus dst="$HOME/.local/share/icons/Papirus-Dark-Dracula" apps="$HOME/.local/share/applications"
  local pair name target d f n=0
  [[ -d $dst && -d $src ]] || return 0
  (( DRY_RUN )) && { info "(dry run) would theme launcher icons"; return 0; }
  local -a alias=(espanso:accessories-text-editor handy:audio-input-microphone
    keymapp:preferences-desktop-keyboard rofi:kmenuedit scrcpy:guiscrcpy xpra:krdc yazi:system-file-manager)
  for f in "$apps"/*.desktop; do   # Steam games: an icon name per game (steam_icon_<appid>), all to Steam's
    [[ -f $f ]] || continue   # no .desktop at all: the glob stays literal (VM canary, fleet 11, 2026-11-10)
    name=$(sed -n 's/^Icon=\(steam_icon_[0-9]*\)$/\1/p' "$f"); [[ -n $name ]] && alias+=("$name:steam")
  done
  for pair in "${alias[@]}"; do
    name=${pair%%:*} target=${pair#*:}
    for d in "$src"/*/; do
      d=${d%/}; d=${d##*/}
      f=$(find "$src/$d" -maxdepth 2 -name "$target.svg" -print -quit)   # in apps/ or devices/
      [[ -n $f ]] || continue
      mkdir -p "$dst/$d/apps" && ln -sfn "$f" "$dst/$d/apps/$name.svg" && n=$((n + 1))
    done
  done
  mkdir -p "$apps"
  for pair in xgps:gpsd-logo xgpsspeed:gpsd-logo streamdeck-ui:input-tablet wiremix:pavucontrol \
              xdvi:okular; do
    name=${pair%%:*} target=${pair#*:} f=/usr/share/applications/${pair%%:*}.desktop
    [[ -f $f ]] && grep -v '^Icon=' "$f" | sed "/^\[Desktop Entry\]/a Icon=$target" >"$apps/$name.desktop"
  done
  # Rambox's installer writes its own launcher here, with an image path.
  [[ -f $apps/rambox.desktop ]] && sed -i 's|^Icon=.*|Icon=rambox|' "$apps/rambox.desktop"
  ok "launcher icons themed ($n icon links)"
}

# Tray images that apps bundle (LocalSend's tray_manager PNG, streamdeck-ui's QSystemTrayIcon logo) in Dracula purple
# (Ben 2026-11-08, "yes patch to dracula colors"): no icon theme reaches them. The files are the packages', so a pacman
# hook re-applies the recolour after each install or upgrade, and the run here covers what is installed now. Handy's
# tray icon is compiled into its binary and is left as it is.
setup_dracula_tray_images() {
  local f=/usr/local/lib/arch-bootstrap/dracula-tray-images
  put_etc_file "$f" "$(cat <<'EOF'
# Written by arch-bootstrap (setup_dracula_tray_images). Tray images that apps bundle themselves, recoloured to Dracula
# purple (Ben 2026-11-08: "yes patch to dracula colors"). An icon theme cannot reach these. Brightness becomes opacity
# and every pixel becomes #bd93f9: a white glyph stays, a black backing square disappears (below 30 counts as black:
# streamdeck-ui's square is 12-22 grey, which otherwise stays as a faint box). Run (python3 -I) by the pacman hook
# dracula-tray-images.hook after these packages install or upgrade (which restores the originals), and by fpush.
# An image that is already all purple is left alone, so a rerun changes nothing. Arguments: files instead of the list.
import glob, sys
try:
    from PIL import Image
except ImportError:
    print("dracula-tray-images: python-pillow missing, nothing recoloured"); sys.exit(0)

PURPLE = (0xbd, 0x93, 0xf9)
DEFAULT = ["/opt/localsend/data/flutter_assets/assets/img/logo-32-white.png",  # localsend-bin: its tray icon
           *glob.glob("/usr/lib/python3*/site-packages/streamdeck_ui/logo.png")]  # streamdeck-ui: QSystemTrayIcon

for path in sys.argv[1:] or DEFAULT:
    try:
        im = Image.open(path).convert("RGBA")
    except OSError:
        continue
    px = list(im.get_flattened_data() if hasattr(im, "get_flattened_data") else im.getdata())
    if all(p[:3] == PURPLE for p in px if p[3]):
        print(f"dracula-tray-images: {path} already Dracula"); continue
    im.putdata([PURPLE + (round(a * max(0, max(r, g, b) - 30) / 225),) for r, g, b, a in px])
    try:
        im.save(path)
    except OSError as e:
        print(f"dracula-tray-images: {path}: {e}"); continue
    print(f"dracula-tray-images: {path} recoloured")
EOF
)" "tray image recolour (Dracula)" || true
  put_etc_file /etc/pacman.d/hooks/dracula-tray-images.hook "$(cat <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = localsend-bin
Target = streamdeck-ui

[Action]
Description = Recolouring bundled tray images to Dracula (arch-bootstrap)
When = PostTransaction
Exec = /usr/bin/python3 -I $f
EOF
)" "tray image recolour hook" || true
  (( DRY_RUN )) && return 0
  run sudo python3 -I "$f"
}

install_cursor_theme() {
  local icons="$HOME/.local/share/icons" tmp
  local url=https://github.com/ful1e5/Bibata_Cursor/releases/download/v2.0.7/Bibata-Modern-Amber.tar.xz
  local sum=58b7ac00ed3cb45acb6b917cb9807a553873f1cca5c91348c4abaebe638e5884
  if [[ -f $icons/Bibata-Modern-Dracula-Purple/index.theme ]]; then
    ok "cursor theme Bibata-Modern-Dracula-Purple already installed"
  elif (( DRY_RUN )); then info "(dry run) would build Bibata-Modern-Dracula-Purple in $icons"
  else
    tmp=$(mktemp -d)
    if curl -fsSL -o "$tmp/amber.tar.xz" "$url" && echo "$sum  $tmp/amber.tar.xz" | sha256sum -c --quiet \
       && tar -xJf "$tmp/amber.tar.xz" -C "$tmp"; then
      mkdir -p "$icons"
      python3 -I "$SCRIPT_DIR/tools/cursor-recolor" "$tmp/Bibata-Modern-Amber" "$icons/Bibata-Modern-Dracula-Purple" \
        Bibata-Modern-Dracula-Purple "#bd93f9" >/dev/null && did "cursor theme Bibata-Modern-Dracula-Purple built"
    else
      warn "Bibata Amber: download or checksum failed -- cursor stays the default"
    fi
    rm -rf "$tmp"
  fi
}

# ZSA Keymapp 2 (live Moonlander layers; station-maintenance beast-arch 108/148, Ben 2026-11-28: "we should upgrade to
# keymapp 2"). Not in the AUR (zsa-keymapp-bin stops at 1.3.7, now in pkglist-remove.txt): ZSA's own .deb from
# downloads.zsa.io, PINNED by version and sha256 (ZSA publishes no checksums: this is the hash of the file fetched
# 2026-11-28). The binary goes to ~/.local/bin/keymapp (ahead of /usr/bin on PATH; xmonad's mod-o runs `keymapp`), with
# its .desktop and icons. Only where zsa-udev is installed (beast-arch). Deps (webkit2gtk-4.1, gtk3,
# libayatana-appindicator) are already there; ldd found none missing.
KEYMAPP_VERSION=2.2.0
KEYMAPP_SHA256=0a90de6d4eeb7a90a07ebb493d2f0b0ee02ebf87c127896b10ff3871b8e53cf6
install_keymapp() {
  pacman -Q zsa-udev &>/dev/null || return 0
  local stamp="$HOME/.local/share/keymapp/installed-version" tmp
  if [[ -x $HOME/.local/bin/keymapp && $(cat "$stamp" 2>/dev/null) == "$KEYMAPP_VERSION" ]]; then
    ok "Keymapp at $KEYMAPP_VERSION"; return 0
  fi
  (( DRY_RUN )) && { info "(dry run) would install Keymapp $KEYMAPP_VERSION to ~/.local/bin"; return 0; }
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/k.deb" "https://downloads.zsa.io/files/keymapp/$KEYMAPP_VERSION/Keymapp_${KEYMAPP_VERSION}_amd64.deb" \
     && echo "$KEYMAPP_SHA256  $tmp/k.deb" | sha256sum -c --quiet \
     && bsdtar -xf "$tmp/k.deb" -C "$tmp" && mkdir "$tmp/d" && bsdtar -xf "$tmp"/data.tar.* -C "$tmp/d"; then
    mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications" "${stamp%/*}"
    install -m755 "$tmp/d/usr/bin/keymapp" "$HOME/.local/bin/keymapp"
    sed "s#^Exec=keymapp#Exec=$HOME/.local/bin/keymapp#" "$tmp/d/usr/share/applications/Keymapp.desktop" \
      > "$HOME/.local/share/applications/Keymapp.desktop"
    cp -r "$tmp/d/usr/share/icons/." "$HOME/.local/share/icons/"
    echo "$KEYMAPP_VERSION" > "$stamp"
    did "Keymapp $KEYMAPP_VERSION in ~/.local/bin (restart it: mod-o twice)"
  else
    warn "Keymapp $KEYMAPP_VERSION: download or checksum failed -- the old one stays"
  fi
  rm -rf "$tmp"
}

# Chores: regular jobs as systemd user timers (chores/, beast-arch task 69). chore-run
# and chores go on PATH; every chore shares the chore@.service template, and only the
# timers named in CHORES are enabled. `systemctl --user link` rather than copying, so a
# `git pull` here updates the schedule, and it puts the link wherever THIS user manager
# looks -- not $XDG_CONFIG_HOME, which the manager does not have (the task 58 path trap).
install_chores() {
  local d="$SCRIPT_DIR/chores" c unit
  [[ -d $d ]] || return 0
  for c in chore-run chores; do
    if [[ "$(readlink -f "$HOME/.local/bin/$c" 2>/dev/null)" == "$d/$c" ]]; then
      ok "$c on PATH"
    else
      run mkdir -p "$HOME/.local/bin"
      run ln -sfn "$d/$c" "$HOME/.local/bin/$c"
      did "linked $c into ~/.local/bin"
    fi
  done
  # Chores are user timers: without linger they run only while someone is logged in. surfboard (linger off) ran
  # none from boot at 13:20 to an ssh at 22:03 on 2026-12-07, and low-disk never saw / reach 96 % (fleet 39).
  if [[ $(loginctl show-user "$USER" -p Linger --value 2>/dev/null) == yes ]]; then
    ok "linger on: chores run while logged out"
  elif (( DRY_RUN )); then
    info "(dry run) would enable linger for $USER"
  elif loginctl enable-linger "$USER" 2>/dev/null || run sudo loginctl enable-linger "$USER"; then
    did "linger on: chores run while logged out"
  else
    warn "could not enable linger: chores stop while nobody is logged in"
    todo "sudo loginctl enable-linger $USER"
  fi
  # `link` is idempotent: re-linking the same file is a no-op, so no check first. One call for every unit: one per unit
  # reloaded systemd each time, 29-44 s of every fpush on micro and media-center (fleet 39, 2026-12-08 timings).
  run systemctl --user --quiet link "$d/chore@.service" "$d"/*/chore-*.timer
  # fleet-due, fleet-health and backup only on the fleet controller (tools/fleet's FLEET_SELF_HOST, micro). backup: micro
  # backs up every machine through an append-only tunnel (station-maintenance beast-arch 92, decision 4), so
  # a dirty machine's own timer, enabled by earlier runs, is switched off here.
  local extra=""
  if [[ $(uname -n) == "${FLEET_SELF_HOST:-micro}" ]]; then extra="fleet-due backup fleet-health restore-test status-push ops-waiting chief-sweep aur-pin-test aur-fetch host-down fleet-disk image-updates key-audit try-errands azure-guard tailnet-drift fpush-ready fjobs-auto forgejo-mirrors"   # forgejo-mirrors: fleet 92; fpush-ready, fjobs-auto: fleet 39; tailnet-drift: fleet 90; azure-guard: fleet 82; try-errands: fleet 80; host-down: fleet 64; fleet-disk, image-updates, key-audit: fleet 39; aur-pin-test: fleet 53; aur-fetch: fleet 39; fleet-health: fleet 14; restore-test: fleet 19; status-push: fleet 25; ops-waiting: fleet 46; chief-sweep: fleet 53
  elif systemctl --user is-enabled --quiet chore-backup.timer 2>/dev/null; then
    run systemctl --user disable --now chore-backup.timer
    did "chore backup off here: micro backs this machine up over its tunnel"
  fi
  [[ $(uname -n) == "${FLEET_CANARY_HOST:-beast-arch}" ]] && extra+=" canary"   # the KVM host: the nightly VM canary (fleet 11)
  [[ $(uname -n) == "${TESTVM_HOST:-surfboard}" ]] && extra+=" testvm-idle"   # the shared test VMs: stopped when idle (fleet 37/39)
  command -v steam >/dev/null && extra+=" steam-watch"   # a runaway steamwebhelper is stopped (fleet 39, 2026-11-30)
  timeout 30 nvidia-smi -L >/dev/null 2>&1 && extra+=" gpu-watch"   # an Nvidia GPU off the bus pages Ben (surfboard 13, 2026-12-17)
  [[ $(uname -n) == "${COMMS_CHECK_HOST:-beast-arch}" ]] && extra+=" comms-check"   # the morning /comms-check in the personal-comms pane (fleet 53)
  [[ $(uname -n) == "${IMAGE_BUMP_HOST:-beast-arch}" ]] && extra+=" image-bump"   # Mondays: the station-maintenance agent bumps Nomad images (fleet 78)
  [[ $(uname -n) == beast-arch && -d $HOME/projects/tax-prep/sred ]] && extra+=" sred-week"   # Mondays: the tax-prep agent files the weekly SR&ED check
  if [[ $(uname -n) == "${PROJECT_BOARD_HOST:-beast-arch}" ]]; then extra+=" project-board compute-board"   # BMAD plan/CI/deploy page (fleet 39); HTCondor page (fleet 66)
    systemctl --user is-enabled --quiet project-board-web.service 2>/dev/null && ok "project board on the tailnet (:8780)" \
      || { run systemctl --user enable --now "$d/project-board/project-board-web.service"; did "project board served on the tailnet, port 8780"; }
  fi
  [[ " ${HOME_ONLY_HOSTS:-carbon} " == *" $(uname -n) "* ]] && extra+=" home-only"   # heavy work only at home, on AC (fleet 45)
  [[ $(uname -n) == "${BROWSER_HOST:-beast-arch}" ]] && extra+=" tabs-sweep"   # stale agent tabs (agent-decide tabs; fleet 64)
  [[ $(uname -n) == "${ALERT_DRILL_HOST:-beast-arch}" ]] && extra+=" alert-drill"   # monthly: Kuma test alerts reach ntfy (fleet 81)
  [[ $(uname -n) == "${FLEET_VM_IMAGE_HOST:-beast-arch}" ]] && extra+=" fleet-vm-image"   # monthly fleet-run --vm guest rebuild (fleet 97, Ben 2026-12-23)
  [[ $(uname -n) == "${VERIFY_HOST:-beast-arch}" ]] && extra+=" verify-due"   # each fix re-checked by its symptom (2026-12-11)
  [[ $(uname -n) == "${FREE_USAGE_HOST:-beast-arch}" ]] && extra+=" free-usage"   # free/prepaid AI quota, read-only, for the orchestrator digest (2026-12-14)
  [[ $(uname -n) == "${GH_WATCH_HOST:-beast-arch}" ]] && extra+=" gh-watch"   # upstream threads agents follow -> their inbox (herdr-queues, 2026-12-17)
  [[ $(uname -n) == beast-arch ]] && extra+=" queues-check"   # queues that disagree, old agent plugins -> herdr-queues inbox (herdr-queues, 2026-12-29)
  [[ $(uname -n) == "${SUBS_CANARY_HOST:-beast-arch}" ]] && extra+=" subs-canary"   # castiron's weekly subtitle-site check (not media-center: VPN; 2026-12-17)
  [[ ${CONDOR_ROLE:-} == cm && -n ${CI_CONDOR_REPOS:-} ]] && extra+=" ci-dead"   # every CI job failing, or ci-condor down (beast-arch 161)
  [[ ${CONDOR_ROLE:-} == cm ]] && extra+=" gc1-start"   # starts the GCE node when a job it may run waits; does nothing until ~/.config/gc1-starter exists (fleet 95)
  pacman -Qq opensnitch >/dev/null 2>&1 && extra+=" opensnitch-review"   # learning mode's log -> weekly review mail (beast-arch 162)
  [[ -f $HOME/.local/share/pve/ssh_config ]] && extra+=" hermes-quiet"   # where the Hermes VM lives: its cron gone quiet (beast-arch 161)
  [[ -f $HOME/.local/share/pve/ssh_config ]] && extra+=" mealie-sync"   # Hermes meal plan -> Mealie, pulled from the VM (beast-arch 161)
  castiron_here && [[ -s $HOME/.config/castiron-pull/github-token ]] && extra+=" castiron-pull"   # CI-built castiron deploys (fleet 64)
  for c in low-disk virus-scan repo-hygiene clipboard-wipe vivaldi-theme boot-time reminders tailnet-paths cpu-temp build-prune stuck-check $extra $CHORES; do
    [[ -f $d/$c/chore-$c.timer ]] || { warn "CHORES names '$c', but there is no chores/$c/chore-$c.timer"; continue; }
    if systemctl --user is-enabled --quiet "chore-$c.timer" 2>/dev/null; then
      ok "chore $c scheduled"
    else
      run systemctl --user enable --now "chore-$c.timer"
      did "scheduled chore $c ($(sed -n 's/^OnCalendar=//p' "$d/$c/chore-$c.timer"))"
    fi
  done
}

# ~/.ssh/config stanzas for SSH_PEERS, kept between markers so a re-run replaces
# them rather than stacking copies.
#
# The FQDN (carbon.<tailnet>.ts.net), not the bare name and not an IP. An IP goes
# stale when a node re-registers -- beast-arch's did in the 2026-09-30 rebuild.
# The bare name is worse, because it fails only SOMETIMES: systemd-resolved also
# answers it over the LAN (LLMNR, fe80::/fd41:: addresses), picks between the
# answers per attempt, and over the LAN carbon's sshd refused the key (denied or
# connection reset, on most attempts that hour). Measured 2026-10-01: the FQDN
# connected 10 of 10, five each way between beast-arch and carbon.
# HostKeyAlias keeps known_hosts keyed by the short name.
# pacman upgrades the tailscale package but never restarts tailscaled, so the daemon keeps
# running the old build until a reboot (beast-arch 2026-10-22: client 1.104.2, daemon 1.104.1,
# while the analytics box's link flapped). A restart drops every tailnet connection, and fpush
# reaches this machine over one, so it is scheduled two minutes out rather than run inline.
restart_stale_tailscaled() {
  have tailscale && systemctl is-active --quiet tailscaled || return 0
  local client daemon
  client="$(tailscale version 2>/dev/null | head -n1)"
  daemon="$(tailscale status --json 2>/dev/null | jq -r '.Version // empty' 2>/dev/null | cut -d- -f1)"
  [[ -n $client && -n $daemon && $client != "$daemon" ]] || return 0
  if (( DRY_RUN )); then info "(dry run) would restart tailscaled in 2 min: daemon $daemon, package $client"; return 0; fi
  run sudo systemd-run --quiet --on-active=2min --unit=tailscaled-upgrade-restart systemctl try-restart tailscaled \
    && ok "tailscaled $daemon -> $client: restart scheduled in 2 min (the tailnet drops for a few seconds)" \
    || warn "could not schedule the tailscaled restart: reboot, or \`sudo systemctl restart tailscaled\` at the machine"
}

# sudo_agent: on a machine with YubiKey sk keys (micro's peer keys, tools/unlock-key's unlock keys), a user ssh-agent
# at $XDG_RUNTIME_DIR/ssh-sudo-agent.sock that holds only those (touch-required) keys; ssh_tailnet_peers forwards it.
# Adding an sk key needs no touch and no key plugged in; each signature does. Returns 1 where there are none.
sudo_agent() {
  compgen -G "$HOME/.ssh/id_ed25519_sk_peer_*.pub" >/dev/null || compgen -G "$HOME/.ssh/id_ed25519_sk_unlock_*.pub" >/dev/null || return 1
  local unit=ssh-sudo-agent.service
  local want="# Written by arch-bootstrap (sudo_agent; station-maintenance beast-arch 133).
[Unit]
Description=ssh-agent holding only the YubiKey sk keys, forwarded to tailnet peers for sudo

[Service]
ExecStartPre=-/usr/bin/rm -f %t/ssh-sudo-agent.sock
ExecStart=/usr/bin/ssh-agent -D -a %t/ssh-sudo-agent.sock
ExecStartPost=/bin/sh -c 'until [ -S %t/ssh-sudo-agent.sock ]; do sleep 0.1; done; for k in %h/.ssh/id_ed25519_sk_peer_* %h/.ssh/id_ed25519_sk_unlock_*; do case $\$k in *.pub) ;; *) [ -f $\$k ] && SSH_AUTH_SOCK=%t/ssh-sudo-agent.sock ssh-add -q $\$k ;; esac; done; true'

[Install]
WantedBy=default.target"
  local f="$HOME/.config/systemd/user/$unit"
  if [[ -f $f && "$(cat "$f")" == "$want" ]]; then ok "ssh sudo agent unit up to date"
  elif (( DRY_RUN )); then info "(dry run) would write $f"
  else mkdir -p "${f%/*}"; printf '%s\n' "$want" > "$f"; systemctl --user daemon-reload; did "wrote $f"
    systemctl --user restart "$unit" 2>/dev/null || true; fi
  (( DRY_RUN )) || systemctl --user enable --now "$unit" >/dev/null 2>&1 || warn "could not start $unit"
  return 0
}

ssh_tailnet_peers() {
  [[ -n $SSH_PEERS ]] || return 0
  local suffix
  suffix="$(tailscale status --json 2>/dev/null | jq -r '.MagicDNSSuffix // empty' 2>/dev/null || true)"
  if [[ -z $suffix ]]; then
    warn "SSH_PEERS is set, but tailscale reports no MagicDNS suffix (not on the tailnet yet?)"
    todo "after 'tailscale up', with MagicDNS on: $0 --redo services"
    return 0
  fi

  local begin="# >>> arch-bootstrap: tailnet peers (stage 60 -- edit SSH_PEERS, not this block)"
  local end="# <<< arch-bootstrap: tailnet peers"
  local want="$begin" peer self k sk=(); self="$(uname -n)"
  # $PEER_KEY goes first and has no passphrase: ssh between the machines is passwordless (Ben 2026-10-21, replacing
  # beast-arch 104 gap 5's touch-first order). YubiKey peer keys (micro) stay listed as the fallback.
  for k in "$HOME"/.ssh/id_ed25519_sk_peer_*; do [[ -f $k && $k != *.pub ]] && sk+=("$k"); done
  # sudo over ssh by a touch here (beast-arch 133, see setup_yubikey): a machine with YubiKey sk keys forwards an
  # agent holding only those, never the main agent with its deploy and peer keys.
  local fwd=""; sudo_agent && fwd="\${XDG_RUNTIME_DIR}/ssh-sudo-agent.sock"
  for peer in $SSH_PEERS; do
    [[ $peer == "$self" ]] && continue
    want+=$'\n'"Host $peer"$'\n'"    HostName $peer.$suffix"$'\n'"    HostKeyAlias $peer"
    [[ -f $PEER_KEY ]] && want+=$'\n'"    IdentityFile $PEER_KEY"
    for k in "${sk[@]}"; do want+=$'\n'"    IdentityFile $k"; done
    { (( ${#sk[@]} )) || [[ -f $PEER_KEY ]]; } && want+=$'\n'"    IdentitiesOnly yes"
    # ssh offers agent-held keys before key files, and AddKeysToAgent puts a used YubiKey peer key there: every later
    # connection then waited for a touch ahead of $PEER_KEY, and the agent stalled meanwhile (micro, 2026-10-21).
    (( ${#sk[@]} )) && want+=$'\n'"    IdentityAgent none"
    # Multiplexed for every peer, not only YubiKey ones: a second ssh/scp/rsync to a peer reuses the open connection
    # instead of a new handshake (Ben 2026-11-08). tools/fleet keeps its own sockets.
    want+=$'\n'"    ControlMaster auto"$'\n'"    ControlPath ~/.ssh/cm-%C"$'\n'"    ControlPersist 10m"
    [[ -n $fwd ]] && want+=$'\n'"    ForwardAgent $fwd"
  done
  want+=$'\n'"$end"

  local sshcfg="$HOME/.ssh/config" current=""
  [[ -f $sshcfg ]] && current="$(sed -n "\|^$begin\$|,\|^$end\$|p" "$sshcfg")"
  if [[ $current == "$want" ]]; then
    ok "ssh peer stanzas up to date ($SSH_PEERS)"
    return 0
  elif (( DRY_RUN )); then
    info "(dry run) would write ssh stanzas for: $SSH_PEERS (via .$suffix)"
    did "wrote ssh peer stanzas"
    return 0
  fi
  local tmp; tmp="$(mktemp)"
  if [[ -f $sshcfg ]]; then
    sed "\|^$begin\$|,\|^$end\$|d" "$sshcfg" > "$tmp"
  fi
  printf '\n%s\n' "$want" >> "$tmp"
  run install -m 600 "$tmp" "$sshcfg"
  rm -f "$tmp"
  did "wrote ssh stanzas for tailnet peers: $SSH_PEERS"
  # ssh takes the FIRST value per keyword: a hand-written stanza for the same
  # host earlier in the file still wins over this block.
  for peer in $SSH_PEERS; do
    [[ $peer == "$self" ]] && continue
    if [[ "$(ssh -G "$peer" 2>/dev/null | awk '$1=="hostname"{print $2}')" != "$peer.$suffix" ]]; then
      warn "an earlier stanza in ~/.ssh/config overrides HostName for $peer -- remove it"
    fi
  done
}

# ~/.ssh/config Host blocks and pinned host keys for the cloud boxes recorded in secrets cloud-box/, on
# CLOUD_BOX_CLIENTS only. tools/cloud-box writes them, the same code its create and delete run: one format.
ssh_cloud_boxes() {
  [[ " $CLOUD_BOX_CLIENTS " == *" $(uname -n) "* ]] || return 0
  local out a=(); (( DRY_RUN )) && a=(--dry-run)
  out=$(SECRETS_DIR=$SECRETS_DIR "$SCRIPT_DIR/tools/cloud-box" ssh-config "${a[@]}") \
    || { warn "tools/cloud-box ssh-config failed"; return 0; }
  case $out in
    "up to date: "*) ok "${out#up to date: }" ;;
    *) (( DRY_RUN )) && info "(dry run) $out"; did "$out" ;;
  esac
}

enable_system_units() {
  local entry pkg unit why

  # The resident freshclam daemon competes with clamav-freshclam-once.timer for /var/log/clamav/freshclam.log, so the
  # timer's run fails every night ("Failed to lock the log file"). Found enabled by hand on beast-arch (since
  # 2026-10-23; station-maintenance beast-arch 134's chore failures, 2026-11-02). The timer is the design: turn it off.
  if systemctl is-enabled --quiet clamav-freshclam.service 2>/dev/null; then
    run sudo systemctl disable --now clamav-freshclam.service && did "clamav-freshclam.service (resident) off: the once-timer updates signatures"
  fi

  for entry in "${SYSTEM_UNITS[@]}"; do
    IFS='|' read -r pkg unit why <<< "$entry"

    if profile_on lean && [[ " ${LEAN_UNITS_OFF[*]} " == *" $unit "* ]]; then
      info "$unit: off on lean hosts (PROFILES=lean) -- not enabling"
      continue
    fi
    if [[ $unit == sshd.service ]] && no_inbound; then
      info "$unit: no inbound ssh on this machine -- not enabling (stop_sshd_no_inbound)"
      continue
    fi

    # An excluded package must not have its unit enabled either. Without this the
    # exclusion file would decline to INSTALL something and then this loop would
    # try to start it, which is worse than either behaviour on its own.
    if [[ -n ${PKG_EXCLUDED[$pkg]:-} ]]; then
      info "$unit: $pkg is excluded on this machine -- not enabling"
      continue
    fi

    # Installed-but-not-enabled is the case worth acting on. Not-installed means
    # stage 10 declined or has not run; say so rather than failing on `enable`.
    if ! pacman -Qq "$pkg" >/dev/null 2>&1; then
      info "$unit: $pkg not installed -- skipping"
      continue
    fi

    # ENABLEMENT is what this script controls; RUNNING is not. Conflating them
    # was the first version of this loop and it was wrong: beast-arch has bluez
    # installed and bluetooth.service enabled, but no bluetooth hardware, so
    # systemd skips the unit on ConditionPathIsDirectory=/sys/class/bluetooth and
    # it is `inactive` forever. An "enabled AND active" test would have reported a
    # change on every single run of this box, which is exactly the idempotency
    # property the whole script is built around.
    #
    # So: decide on is-enabled, then REPORT on is-active separately, because an
    # enabled daemon that is not running is still worth saying out loud.
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      ok "$unit already enabled"
    else
      info "enabling $unit -- $why"
      run sudo systemctl enable --now "$unit"
      did "$unit enabled and started"
      continue
    fi

    systemctl is-active --quiet "$unit" 2>/dev/null && continue

    # Not running. Distinguish "systemd deliberately skipped it" from "it died",
    # because only the second one is a fault. ConditionResult=no means the unit's
    # own Condition* checks failed -- absent hardware, usually -- and nothing here
    # can or should fix that.
    if [[ "$(systemctl show -p ConditionResult --value "$unit" 2>/dev/null)" == "no" ]]; then
      info "$unit is enabled but skipped -- its Condition* checks do not hold here"
      info "  (usually the hardware is absent; harmless)"
    else
      warn "$unit is enabled but NOT running -- check: systemctl status $unit"
    fi
  done

  # Two things the unit alone does NOT give you, both deliberately left manual.

  # tailscaled running is not the same as being ON the tailnet. `tailscale up`
  # opens a browser for interactive auth, once per machine, exactly like
  # `ob login` in stage 55. Checked on beast-arch 2026-08-24: the tailnet had
  # beast-arch and one tablet on it and nothing else, so a second workstation
  # does NOT arrive by itself.
  if pacman -Qq tailscale >/dev/null 2>&1 && [[ -z ${PKG_EXCLUDED[tailscale]:-} ]]; then
    if tailscale status >/dev/null 2>&1; then
      ok "tailscale: this machine is on a tailnet"
    else
      todo "tailscale is installed but this machine has not joined a tailnet:"
      todo "    sudo tailscale up        # interactive, once per machine"
    fi
  fi

  # $USER is never in the `docker` group (fleet 85, Ben 2026-12-14: "Docker: Yes, both hosts"). Membership is
  # root-equivalent: `docker run -v ~/.ssh:/m` reads files a Landlock sandbox denies, a demonstrated escape from the
  # agent sandboxing on beast-arch, and any agent session could do it. Docker by hand: `sudo docker`; agents: rootless
  # podman. The three things $USER's tools still need go through /usr/local/bin/fleet-docker (root-owned, NOPASSWD,
  # nothing else): ci-jobs (lib/ops.sh ci_jobs), prune (chores/build-prune), kuma-maint (tools/kuma-maint; runs only the root-owned
  # copy of tools/kuma-maint.js, its arguments on stdin: an open `node -` was root in the Kuma container, goldfish 12-14).
  # Takes effect at the next login: a running session keeps the group until then.
  if getent group docker >/dev/null && id -nG "$USER" 2>/dev/null | grep -qw docker; then
    run sudo gpasswd -d "$USER" docker >/dev/null && did "$USER left the docker group (root-equivalent; fleet 85)"
  fi
  if pacman -Qq docker >/dev/null 2>&1; then
    put_etc_file /usr/local/bin/fleet-docker '#!/bin/sh
# Written by arch-bootstrap (bootstrap.sh, fleet 85): the only docker calls the desk user may make, as root, no password.
[ $# -eq 1 ] || { echo "usage: fleet-docker ci-jobs|prune|kuma-maint" >&2; exit 2; }
case $1 in
  ci-jobs) exec /usr/bin/docker ps --format "{{.Names}}" --filter name=^runner- ;;
  # The legacy builder (no docker-buildx: media-center) knows only --keep-storage; --max-used-space there is exit 125
  # (build-prune failed so 2026-12-12 and 12-19, station-maintenance on media-center).
  prune) f=--max-used-space; /usr/bin/docker builder prune --help 2>/dev/null | grep -q -- "$f" || f=--keep-storage
    /usr/bin/docker image prune -af && exec /usr/bin/docker builder prune -f "$f" 20GB ;;
  kuma-maint) c=$(/usr/bin/docker ps --format "{{.Names}}" | grep -m1 "^uptime-kuma-") &&
    exec /usr/bin/docker exec -i "$c" node -e "$(cat /usr/local/lib/fleet-docker/kuma-maint.js)" ;;
  *) echo "usage: fleet-docker ci-jobs|prune|kuma-maint" >&2; exit 2 ;;
esac' "fleet-docker" || true
    [[ -x /usr/local/bin/fleet-docker ]] || run sudo chmod 755 /usr/local/bin/fleet-docker
    [[ -d /usr/local/lib/fleet-docker ]] || run sudo install -d -m 755 /usr/local/lib/fleet-docker
    put_etc_file /usr/local/lib/fleet-docker/kuma-maint.js "$(cat "$SCRIPT_DIR/tools/kuma-maint.js")" "kuma-maint.js" || true
    local fd=/etc/sudoers.d/22-fleet-docker fdtmp; fdtmp=$(mktemp)
    printf '%s\n' "$USER ALL=(root) NOPASSWD: /usr/local/bin/fleet-docker ci-jobs, /usr/local/bin/fleet-docker prune, /usr/local/bin/fleet-docker kuma-maint" >"$fdtmp"
    if sudo -n cmp -s "$fdtmp" "$fd" 2>/dev/null; then ok "sudo fleet-docker: no password"
    elif run sudo visudo -cqf "$fdtmp" && run sudo install -m 440 -o root -g root "$fdtmp" "$fd"; then
      did "sudo fleet-docker ci-jobs|prune|kuma-maint: no password ($fd)"
    else warn "could not write $fd"; fi
    rm -f "$fdtmp"
  fi
}

# Move /tmp off tmpfs, or leave it alone. Called from stage 60.
#
# WHY MASK AND NOT A DROP-IN. /tmp is not in /etc/fstab on Arch -- it is mounted
# by the static unit /usr/lib/systemd/system/tmp.mount. An fstab entry would be a
# SECOND mechanism racing that unit, so the change has to go through systemd.
# A tmp.mount.d drop-in can only resize the tmpfs; it cannot make it not exist.
# Masking is the supported way to say "do not mount this", and basic.target's own
# comment says so.
#
# WHAT YOU GIVE UP, stated because it is a real trade and not a free win: a tmpfs
# /tmp is emptied by the kernel at every boot. On disk, /tmp persists across
# reboots and cleanup falls to systemd-tmpfiles, which ages files out rather than
# truncating the tree. Expect stale files to accumulate where none did before.
# TMPDIR is ~/.cache/tmp on /home, not /tmp on the root filesystem (dotfiles: .zshenv, environment.d, and
# user-tmpfiles.d/tmp.conf clearing it after 10 days; station-maintenance beast-arch 116). The user instance's clean
# timer is what applies that age; it ships disabled.
user_tmp_cleanup() {
  [[ -f $HOME/.config/user-tmpfiles.d/tmp.conf ]] || return 0
  if systemctl --user is-enabled --quiet systemd-tmpfiles-clean.timer 2>/dev/null; then
    ok "user tmpfiles clean timer on (TMPDIR aged out after 10 days)"
  else
    run systemctl --user enable --now systemd-tmpfiles-clean.timer
    did "user tmpfiles clean timer on"
  fi
}

manage_tmp_storage() {
  local unit=tmp.mount
  local state
  state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"

  if [[ $TMP_ON_DISK != true ]]; then
    # Not our business -- but say what is true, because "I did not configure it"
    # and "it is not a tmpfs" are different facts and only one of them is safe to
    # assume later.
    if [[ $state == masked ]]; then
      warn "$unit is masked but TMP_ON_DISK=false -- /tmp is on disk and this script did not do it"
    else
      info "$unit left alone (TMP_ON_DISK=false) -- /tmp is a tmpfs at systemd's default size=50%"
    fi
    return 0
  fi

  if [[ $state == masked ]]; then
    ok "$unit already masked -- /tmp is on disk from the next boot onward"
  else
    info "masking $unit -- /tmp becomes a plain directory on the root filesystem"
    run sudo systemctl mask "$unit"
    did "$unit masked"
  fi

  # The gap that matters. Masking is a boot-time change; reporting it as done
  # while a 16 GiB tmpfs is still mounted underneath you is exactly the
  # "the command works, the feature does not" failure this script keeps hitting.
  if findmnt -no FSTYPE /tmp 2>/dev/null | grep -qx tmpfs; then
    warn "/tmp is STILL a tmpfs right now -- masking only applies at the next boot"
    warn "  reboot, then check: findmnt /tmp (expect no output) and stat -c '%a %U %G' /tmp (expect 1777 root root)"
  fi
}

# Write a whole root-owned file from a string: compare, then `sudo install`.
# Returns 0 if it wrote (or would write), 1 if the file was already right -- so
# call it in an `if` and restart whatever reads it only on 0.
put_etc_file() {   # <path> <content> <what>
  local path=$1 want=$2 what=$3
  if [[ -f $path ]] && [[ "$(cat "$path")" == "$want" ]]; then
    ok "$what already in place ($path)"
    return 1
  fi
  if (( DRY_RUN )); then
    info "(dry run) would write $path"
    did "wrote $path"            # counts only; did() prints nothing under DRY_RUN
    return 0
  fi
  local tmp; tmp="$(mktemp)"
  printf '%s\n' "$want" > "$tmp"
  if run sudo install -D -m 644 "$tmp" "$path"; then
    rm -f "$tmp"
    did "wrote $path -- $what"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Two drop-ins that lived only in /etc on beast-arch and were lost in the
# 2026-09-30 rebuild. Universal, not per-host: each is cheap anywhere.
#   coredump: without a cap, one crashing multi-GiB process writes a multi-GiB
#     core, and systemd-coredump holds it in memory while compressing it.
#   journald: the default 5-minute sync means a hard freeze loses the last
#     minutes of kernel log -- exactly the minutes that would say why it froze.
install_system_dropins() {
  # fwupd (Ben 2026-12-05, fleet 39) depends on passim, a cache that serves firmware metadata to the LAN on :27500 when
  # D-Bus starts it. Nothing here should listen for strangers: masked, fwupd fetches from LVFS itself.
  if pacman -Qq passim >/dev/null 2>&1 && [[ $(systemctl is-enabled passim.service 2>/dev/null) != masked ]]; then
    run sudo systemctl mask passim.service
    did "passim.service masked (fwupd's LAN metadata cache)"
  fi
  # i2c-dev at boot: ddcutil (desktop monitor brightness, dotfiles bin/brightness) talks DDC/CI through /dev/i2c-*, and
  # nothing else loads the module (station-maintenance beast-arch 148, 2026-11-24). Next boot; `sudo modprobe i2c-dev` now.
  put_etc_file /etc/modules-load.d/i2c-dev.conf \
"# Written by arch-bootstrap.
i2c-dev" "i2c-dev at boot (ddcutil)" || true

  # v4l2loopback at boot as /dev/video10, where dotfiles bin/webcam streams the Canon T8i's live view (station-maintenance
  # beast-arch 97, 2026-12-11). Only where the pkglist installs it. exclusive_caps: Chrome/Zoom list it as a camera only
  # while something writes to it. Next boot; `sudo modprobe v4l2loopback` now.
  if pacman -Qq v4l2loopback-dkms >/dev/null 2>&1; then
    put_etc_file /etc/modules-load.d/v4l2loopback.conf "# Written by arch-bootstrap.
v4l2loopback" "v4l2loopback at boot (webcam)" || true
    put_etc_file /etc/modprobe.d/v4l2loopback.conf "# Written by arch-bootstrap.
options v4l2loopback devices=1 video_nr=10 card_label=\"Canon T8i\" exclusive_caps=1" "v4l2loopback as /dev/video10" || true
  fi

  # rtkit (pkglist) grants PipeWire realtime only to an active session, and PipeWire runs in the user manager, which
  # polkit never counts as active: pkcheck said "Not authorized" on every host (station-maintenance fleet 57, stream
  # audio stutter; Ben 2026-12-05: "yes, make the polkit rule"). RealtimeKit's actions only, this user only; rtkit keeps
  # its own caps (max priority, RLIMIT_RTTIME watchdog). polkitd reads it at once; PipeWire takes it at its next start.
  put_etc_file /etc/polkit-1/rules.d/50-rtkit.rules "// Written by arch-bootstrap (install_system_dropins): realtime audio for $USER's PipeWire.
polkit.addRule(function(action, subject) {
  if (action.id.indexOf('org.freedesktop.RealtimeKit1.') == 0 && subject.user == '$USER')
    return polkit.Result.YES;
});" "polkit: $USER's PipeWire may ask rtkit for realtime" || true

  put_etc_file /etc/systemd/coredump.conf.d/limits.conf \
"# Written by arch-bootstrap.
[Coredump]
ProcessSizeMax=2G
MaxUse=1G" "coredump size limits" || true   # read per crash, nothing to restart

  if put_etc_file /etc/systemd/journald.conf.d/sync.conf \
"# Written by arch-bootstrap.
[Journal]
SyncIntervalSec=10s" "journald 10s sync"; then
    run sudo systemctl restart systemd-journald
  fi

  # Ollama on the GPU through Vulkan (station-maintenance fleet 53, Ben 2026-11-27): ollama-vulkan only uses it with
  # OLLAMA_VULKAN=1, or it runs on the CPU (a Gemma try on beast-arch was too slow). Tested 2026-11-27: qwen3:8b 100 %
  # on the RX 580, ~30 tok/s. The unit is disabled on every host, so only a daemon-reload; a manual `ollama serve`
  # gets the same variable from the dotfiles' .zshenv.
  if pacman -Qq ollama-vulkan >/dev/null 2>&1 && put_etc_file /etc/systemd/system/ollama.service.d/vulkan.conf \
"# Written by arch-bootstrap (install_system_dropins).
[Service]
Environment=OLLAMA_VULKAN=1" "ollama: Vulkan on"; then
    run sudo systemctl daemon-reload
  fi

  # The weekly keyring refresh (Persistent timer) runs the moment a laptop wakes from suspend, before the Wi-Fi is
  # back: network-online.target stays reached across a suspend, so its After= doesn't help. It failed and retried
  # 5 min later (micro 2026-12-01 23:53, a failed unit in fleet-health). Wait up to 2 min for NetworkManager first.
  if pacman -Qq networkmanager >/dev/null 2>&1 && put_etc_file /etc/systemd/system/archlinux-keyring-wkd-sync.service.d/wait-online.conf \
"# Written by arch-bootstrap (install_system_dropins).
[Service]
ExecStartPre=-/usr/bin/nm-online -q -t 120" "keyring refresh waits for the network"; then
    run sudo systemctl daemon-reload
  fi

  # The weekly pacman cache cleanup keeps 1 version per package, not 3, and drops packages no longer installed
  # (Ben 2026-10-17, station-maintenance beast-arch 116: /var/cache/pacman held 5.3 G on a full root). The repos are
  # pinned to the Arch Linux Archive, so any older version can be fetched again for a downgrade.
  if put_etc_file /etc/systemd/system/paccache.service.d/keep-one.conf \
"# Written by arch-bootstrap.
[Service]
ExecStart=
ExecStart=/usr/bin/paccache -rk1
ExecStart=/usr/bin/paccache -ruk0" "paccache keeps 1 version"; then
    run sudo systemctl daemon-reload
  fi
}

# Every browser searches DuckDuckGo (Ben, 2026-10-03; station-maintenance beast-arch
# task 73). Uses *managed* policy, so the setting is locked in the browser's UI. For
# a default that can be changed in the UI, use policies/recommended/ instead.
# Chromium-family browsers merge every file in managed/, so this file sits next to
# any extension policy without needing to know about it. A browser reads policy
# only at launch, so one already running needs a restart. qutebrowser's half is
# in the dotfiles.
install_browser_search_policy() {
  local d chromium_family='{
  "DefaultSearchProviderEnabled": true,
  "DefaultSearchProviderName": "DuckDuckGo",
  "DefaultSearchProviderKeyword": "ddg",
  "DefaultSearchProviderSearchURL": "https://duckduckgo.com/?q={searchTerms}",
  "DefaultSearchProviderSuggestURL": "https://duckduckgo.com/ac/?q={searchTerms}&type=list"
}'
  for d in /etc/vivaldi /etc/chromium /etc/opt/chrome; do
    put_etc_file "$d/policies/managed/search-duckduckgo.json" "$chromium_family" \
      "DuckDuckGo default search" || true
    # No "save password?" dialogs (Ben 2026-11-07: "disable the save password dialogues in all browsers"); passwords
    # live in KeePassXC. PasswordManagerEnabled=false is the "Offer to save passwords" switch, locked; it covers
    # chromium-personal too (same browser, other profile).
    put_etc_file "$d/policies/managed/no-password-saving.json" '{ "PasswordManagerEnabled": false }' \
      "no save-password prompts" || true
    # No "show notifications?" prompts (Ben 2026-11-11: "block all website notifications prompts in vivaldi and
    # chromium on all machines"). 2 = no site may show notifications and none may ask; locked in the UI.
    put_etc_file "$d/policies/managed/no-notifications.json" '{ "DefaultNotificationsSetting": 2 }' \
      "no notification prompts" || true
  done
  # Memory Saver on lean hosts (micro: 3.6 GB, Chromium held 1.75 GB of it; Ben 2026-11-28: "yes to switching on
  # chromium's memory saver"). Background tabs sleep until clicked; 2 = aggressive. Covers every Chromium profile there,
  # the agents' CDP browsers included: a tab an agent left in the background reloads when it is next used.
  # beast-arch too (Ben 2026-12-24 "should we add this to other machines?"): 7 of 31 GB free, memory PSI some 5-7 %,
  # the agents' Chromiums 3.4 GB. Not surfboard (no Chromium, 24 GB free) or media-center (0.8 GB, PSI < 0.5 %).
  if profile_on lean || [[ $(uname -n) == beast-arch ]]; then
    put_etc_file /etc/chromium/policies/managed/memory-saver.json '{ "HighEfficiencyModeEnabled": true, "MemorySaverModeSavings": 2 }' \
      "Chromium Memory Saver (aggressive)" || true
  fi
  # Vivaldi on beast-arch too (Ben 2026-12-25, errand 3391: "set it up on beast arch ... set it up for vivaldi?");
  # balanced (1) as on micro, written there by the lean block.
  if [[ $(uname -n) == beast-arch ]]; then
    put_etc_file /etc/vivaldi/policies/managed/memory-saver.json '{ "HighEfficiencyModeEnabled": true, "MemorySaverModeSavings": 1 }' \
      "Vivaldi Memory Saver (balanced)" || true
  fi
  # Vimium in Vivaldi, fetched from Google's update service by the browser itself on
  # its next start -- no Web Store visit (task 22). normal_installed: installed and
  # kept installed, but it can be disabled. Settings come from tools/vimium-restore.
  # KeePassXC-Browser (oboonakemofpalcgghocfoadofidjkkk): REMOVED by policy (Ben 2026-11-04: "more annoying than no
  # extension at all"; task 100, installed 2026-10-17). "removed" uninstalls it and blocks a reinstall; dropping the entry
  # would leave the normal_installed copy behind as if added by hand. ExtensionSettings is ONE policy, so each browser
  # keeps all its extensions in one file (two files naming it would conflict, not merge).
  local kpxc='"oboonakemofpalcgghocfoadofidjkkk": {
      "installation_mode": "removed"
    }'
  # enhanced-h264ify (omkfmpieigblcllmkgbflkikinpkodlk; Ben 2026-11-10, station-maintenance media-center 8): YouTube
  # serves H.264, which these GPUs decode (VA-API), instead of VP9/AV1, which they cannot (Haswell, Ivy Bridge, Skylake),
  # so the CPU decoded it. Not carbon (Kaby Lake decodes VP9) or beast-arch (fast CPU; H.264 caps YouTube at 1080p).
  local h264=
  case $HOSTNAME_SHORT in media-center|micro|surfboard) h264='"omkfmpieigblcllmkgbflkikinpkodlk": {
      "installation_mode": "normal_installed",
      "update_url": "https://clients2.google.com/service/update2/crx"
    },'
  esac
  # Harper (Ben 2026-12-05, station-maintenance fleet 59): offline grammar checking in every text box, the same engine as
  # harper-cli/harper-ls (pkglist-userspace.txt). Its author's own extension (writewithharper.com); it reads the text of
  # every page, checked on this machine only. Chrome-family ID lodbfhdipoipcjmlebjbgmmgekckhpfb, Firefox harper@writewithharper.com.
  local harper='"lodbfhdipoipcjmlebjbgmmgekckhpfb": {
      "installation_mode": "normal_installed",
      "update_url": "https://clients2.google.com/service/update2/crx"
    },'
  # uBlock Origin Lite (ddkjiahejlhfcafbddmgiahcphecmpfh; Ben 2026-11-08): ads and trackers blocked, the biggest
  # page-load saving on a slow machine. The Lite (MV3) build: rule lists the browser applies itself, no resident script.
  put_etc_file /etc/vivaldi/policies/managed/extensions.json '{
  "ExtensionSettings": {
    "dbepggeogbaibhgnhhndojpepiihcmeb": {
      "installation_mode": "normal_installed",
      "update_url": "https://clients2.google.com/service/update2/crx"
    },
    "ddkjiahejlhfcafbddmgiahcphecmpfh": {
      "installation_mode": "normal_installed",
      "update_url": "https://clients2.google.com/service/update2/crx"
    },
    '"$h264"'
    '"$harper"'
    '"$kpxc"'
  }
}' "Vimium, uBlock Origin Lite, Harper${h264:+, enhanced-h264ify} for Vivaldi (installed by policy); KeePassXC-Browser removed" || true
  put_etc_file /etc/chromium/policies/managed/extensions.json '{
  "ExtensionSettings": {
    '"$harper"'
    '"$kpxc"'
  }
}' "Harper installed, KeePassXC-Browser removed in Chromium (policy)" || true
  # Firefox reads one policies.json, not a directory; nothing else writes it yet. unloadOnLowMemory: Firefox has no
  # Memory Saver timer, only "unload the oldest tabs when memory is low", off on Linux by default (Ben 2026-12-25,
  # errand 3391: "is there a similar tool for firefox?"). Status default: about:config can still turn it off.
  put_etc_file /etc/firefox/policies/policies.json \
    '{ "policies": { "SearchEngines": { "Default": "DuckDuckGo" }, "OfferToSaveLogins": false, "Preferences": { "browser.tabs.unloadOnLowMemory": { "Value": true, "Status": "default" } }, "ExtensionSettings": { "{b743f56d-1cc1-4048-8ba6-f9c2ab7aa54d}": { "installation_mode": "normal_installed", "install_url": "https://addons.mozilla.org/firefox/downloads/latest/dracula-dark-colorscheme/latest.xpi" }, "harper@writewithharper.com": { "installation_mode": "normal_installed", "install_url": "https://addons.mozilla.org/firefox/downloads/latest/private-grammar-checker-harper/latest.xpi" } } } }' \
    "Firefox DuckDuckGo default search, no save-password prompts, tabs unloaded on low memory, Dracula theme (AMO dracula-dark-colorscheme, a static theme), Harper" || true
}

# zram is this machine's ONLY swap: zram configured, no SWAP_PARTUUID, and nothing
# but zram in /proc/swaps. The sysctls below assume exactly that.
zram_only_swap() {
  [[ -f /etc/systemd/zram-generator.conf ]] || return 1
  [[ -z ${SWAP_PARTUUID:-} ]] || return 1
  ! awk 'NR>1 && $1 !~ /^\/dev\/zram/' /proc/swaps | grep -q .
}

# Kernel hardening from the 2026-11-30 lynis audit (station-maintenance fleet 59; Ben: "accept your recommendations").
# Four network protocols nothing here uses, often the home of kernel holes, can't be loaded (install -> /bin/false
# also stops a socket() autoloading them). Sysctls lynis flagged that cost nothing here: no ICMP redirects (carbon on
# public wifi), hardened BPF JIT, kernel pointers hidden from non-root, stricter files in shared sticky dirs, no TTY
# line-discipline autoload. Left alone on purpose: ip_forward and the loose rp_filter (tailscale, docker, the VMs),
# sysrq (Arch's sync-only 16), modules_disabled. A "-" key is skipped where the kernel lacks it.
harden_kernel() {
  put_etc_file /etc/modprobe.d/90-unused-protocols.conf \
"# Written by arch-bootstrap (station-maintenance fleet 59): protocols nothing on this fleet uses.
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false" "unused network protocols (dccp sctp rds tipc) blocked" || true
  if put_etc_file /etc/sysctl.d/90-hardening.conf \
"# Written by arch-bootstrap (station-maintenance fleet 59, lynis 2026-11-30).
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
-net.core.bpf_jit_harden = 2
kernel.kptr_restrict = 1
fs.protected_fifos = 2
fs.protected_regular = 2
dev.tty.ldisc_autoload = 0" "kernel hardening sysctls"; then
    run sudo sysctl -q -p /etc/sysctl.d/90-hardening.conf || warn "sysctl: hardening applies at the next boot"
  fi
}

# Disk stalls on a desktop that also builds CI (station-maintenance fleet 39, 2026-11-26; Ben: "yes go ahead with 1 + 2"):
# CI wrote 113 G to beast-arch's system SSD in 21 h and every fsync/read on the box queued behind it in the drive, where
# bfq's IOWeight can't reach (herdr and Rambox typing, xmonad workspace switches). Two caps:
#  - ci.slice writes to /home (the runners' work dirs) capped at CI_WRITE_CAP (systemd's M is 10^6). systemd resolves
#    /home through dm-crypt to the whole disk (beast-arch: io.max "8:0 wbps=150000000"), which still holds: CI's writes
#    are charged on sda too. Applies to the running slice at daemon-reload (rehearsed 2026-11-26 10:45).
#    Reads too, at CI_READ_CAP (Ben 2026-12-05: a CI Rust build stalled the desk at 12:16 with writes capped; reads
#    were uncapped). ci.slice holds condor (and its docker containers, ci-gitlab-job), so this caps all CI.
#    Both 150M -> 60M (Ben 2026-12-20 "put it in the fpush only"): at 150M castiron's CI (a Rust suite plus Actions
#    runner copies) held sda at ~147 MB/s and io pressure at 72 %; xmobar sat in D state after an xmonad restart.
#  - dirty page cache capped in bytes, not 20 % of RAM (~6 G): shorter stalls when writeback does pile up.
DISK_STALL_HOSTS="${DISK_STALL_HOSTS:-beast-arch}"
CI_WRITE_CAP="${CI_WRITE_CAP:-60M}"
CI_READ_CAP="${CI_READ_CAP:-60M}"
tune_disk_stalls() {
  [[ " $DISK_STALL_HOSTS " == *" $(uname -n) "* ]] || return 0
  if put_etc_file /etc/sysctl.d/90-dirty-bytes.conf \
"# Written by arch-bootstrap (station-maintenance fleet 39). Bytes, not a share of RAM.
vm.dirty_bytes = 536870912
vm.dirty_background_bytes = 134217728" "dirty page cache capped at 512M"; then
    run sudo sysctl -q -p /etc/sysctl.d/90-dirty-bytes.conf || warn "sysctl: dirty limits apply at the next boot"
  fi
  if [[ -f /etc/systemd/system/ci.slice ]] && put_etc_file /etc/systemd/system/ci.slice.d/write-cap.conf \
"# Written by arch-bootstrap (station-maintenance fleet 39): CI reads and writes on /home capped, so the desktop's own
# I/O still reaches the SSD.
[Slice]
IOReadBandwidthMax=/home $CI_READ_CAP
IOWriteBandwidthMax=/home $CI_WRITE_CAP" "ci.slice I/O on /home capped (read $CI_READ_CAP, write $CI_WRITE_CAP)"; then
    run sudo systemctl daemon-reload || warn "daemon-reload failed -- the CI I/O cap applies at the next boot"
  fi
  # The agents' builds wrote 4x what CI did (user.slice 477 G in 21 h, 2026-11-26): the user manager gets the io
  # controller too, so the dotfiles' agents.slice can cap its writes (IOWriteBandwidthMax). Takes effect when user@
  # next starts (the next login), never restarted here.
  if put_etc_file /etc/systemd/system/user@.service.d/delegate-io.conf \
"# Written by arch-bootstrap (station-maintenance fleet 39): io for the user manager, so agents.slice can cap writes.
[Service]
Delegate=cpu memory pids io" "user manager gets the io controller (next login)"; then
    run sudo systemctl daemon-reload || warn "daemon-reload failed -- io delegation applies at the next boot"
  fi

}

# CI yields while Ben is at the desk, or playing (desk-presence counts a game or a stream), on the machines with CI
# runners: beast-arch, and surfboard, where the stream from the bedroom and its CI share one laptop (fleet 57, Ben
# 2026-11-27). Split out of tune_disk_stalls so surfboard gets the yield without beast-arch's disk tuning.
CI_YIELD_HOSTS="${CI_YIELD_HOSTS:-beast-arch surfboard}"
setup_ci_desk_yield() {
  [[ " $CI_YIELD_HOSTS " == *" $(uname -n) "* ]] || return 0
  # CI yields while Ben is at the desk and runs full speed while he is away (Ben 2026-11-27). The dotfiles'
  # desk-presence (his user service) writes 1/0 to $XDG_RUNTIME_DIR/desk-present; this root loop gives ci.slice CPU/IO
  # weight 10 or 100 from it (--runtime). No flag = at the desk. The flag is his user's alone (0700 runtime dir).
  [[ -f /etc/systemd/system/ci.slice ]] || return 0
  local uid desk= new=; uid=$(id -u)
  # beast-arch: at most 10 of its 16 threads for pool jobs while Ben is at the desk (Ben 2026-12-29, beast-arch 82): a
  # weight shares CPU time but keeps no thread free, and herdr took up to 500 ms to answer with all 16 busy.
  [[ $(uname -n) == beast-arch ]] && desk=1000%
  put_etc_file /usr/local/lib/arch-bootstrap/ci-desk-yield \
"# Written by arch-bootstrap (setup_ci_desk_yield; station-maintenance fleet 39). Run by ci-desk-yield.service.
# Too hot (desk-presence's thermal-hot, fleet 73): ci.slice gets CPUQuota a quarter of the machine until it cools.
# At the desk: CPUQuota '$desk' (empty = none; beast-arch 82).
f=/run/user/$uid/desk-present h=/run/user/$uid/thermal-hot last= lastc=unset
q=\$(( \$(getconf _NPROCESSORS_ONLN) * 25 ))%
while :; do
  now=\$(cat \$f 2>/dev/null || echo 1)
  if [ \"\$now\" != \"\$last\" ]; then
    w=10; [ \"\$now\" = 0 ] && w=100
    systemctl set-property --runtime ci.slice CPUWeight=\$w IOWeight=\$w && echo \"ci.slice weight \$w (desk-present \$now)\" && last=\$now
  fi
  hot=\$(cat \$h 2>/dev/null || echo 0)
  c=$desk; [ \"\$now\" = 0 ] && c=; [ \"\$hot\" = 1 ] && c=\$q
  if [ \"\$c\" != \"\$lastc\" ]; then
    systemctl set-property --runtime ci.slice CPUQuota=\$c && echo \"ci.slice CPUQuota '\$c' (desk-present \$now, thermal-hot \$hot)\" && lastc=\$c
  fi
  sleep 15
done" "ci-desk-yield loop" && new=1
  if put_etc_file /etc/systemd/system/ci-desk-yield.service \
"# Written by arch-bootstrap (setup_ci_desk_yield; station-maintenance fleet 39).
[Unit]
Description=CI yields while Ben is at the desk, full speed while he is away (station-maintenance fleet 39)

[Service]
ExecStart=/bin/sh /usr/local/lib/arch-bootstrap/ci-desk-yield
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target" "ci-desk-yield unit"; then
    run sudo systemctl daemon-reload || warn "daemon-reload failed"
  fi
  if systemctl is-enabled -q ci-desk-yield.service 2>/dev/null; then ok "ci-desk-yield enabled"
    if [[ -n $new ]]; then run sudo systemctl restart ci-desk-yield.service && did "ci-desk-yield runs the new loop" || warn "ci-desk-yield did not restart"; fi
  else run sudo systemctl enable --now ci-desk-yield.service && did "CI now follows desk presence" || warn "ci-desk-yield did not start"; fi
}

# Universal, but each part only where it applies. Added 2026-10-03 from micro.
#   bfq: the I/O scheduler built for interactive latency on rotational disks. The
#     rule matches rotational=1 only, so on SSD/NVMe machines it is inert.
#   zram sysctls (ArchWiki "zram"): swappiness 60 is the disk-swap default. With
#     zram as the only swap, compressing idle anonymous memory is far cheaper than
#     dropping page cache, which a spinning disk then has to seek to re-read. NOT
#     applied where disk swap sits behind zram (beast-arch): at 180 the kernel would
#     swap to that disk as eagerly.
ZRAM_FULL_HOSTS="${ZRAM_FULL_HOSTS:-beast-arch}"
tune_storage_and_swap() {
  if put_etc_file /etc/udev/rules.d/60-ioscheduler.rules \
'# Written by arch-bootstrap. bfq on rotational disks only.
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"' \
     "bfq I/O scheduler for rotational disks"; then
    run sudo udevadm control --reload
    run sudo udevadm trigger --subsystem-match=block --action=change
  fi
  # Where CI runners live (beast-arch, surfboard: not bootstrap-managed, so found by their units), SATA SSDs get bfq too:
  # the runners' drop-ins set IOWeight=20 so CI yields the disk to the desk, and only bfq honours it; mq-deadline
  # ignored it while beast-arch's herdr stalled under two CI jobs (2026-11-18, station-maintenance fleet 39). NVMe stays
  # on none (bfq costs more there than it gives).
  if [[ -n $(systemctl list-unit-files --no-legend 'actions.runner.*' gha-runner.service gitlab-runner.service 2>/dev/null) ]] &&
     put_etc_file /etc/udev/rules.d/61-ioscheduler-ci.rules \
'# Written by arch-bootstrap. bfq on SATA SSDs too where CI runners live: their IOWeight works only under bfq.
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="bfq"' \
     "bfq on SATA SSDs (CI runners here)"; then
    run sudo udevadm control --reload
    run sudo udevadm trigger --subsystem-match=block --action=change
  fi

  # zram up to half of RAM. zram-generator's default caps it at 4 GiB: beast-arch's sat at 3.8 of 4 GiB with 7.1 GiB
  # gone to the SSD swap behind it and 21 GiB of RAM free (2026-11-16, station-maintenance fleet 39). Lean hosts get
  # zram as big as RAM instead (apply_lean_profile). The file must exist before zram_only_swap is asked. Next boot.
  # ZRAM_FULL_HOSTS: zram as big as RAM. beast-arch's half (15.6G) filled on 2026-12-24 and the overflow went to the
  # SATA swap behind it (io pressure 92-95 %, the desk stalled; station-maintenance beast-arch 82). At its ~3.7:1 that
  # is ~8G of RAM holding ~2x as much before the disk. Its swappiness stays at the default: the disk swap is still there.
  local zsize="ram / 2" zwhat="Half of RAM, not zram-generator's 4 GiB cap"
  [[ " $ZRAM_FULL_HOSTS " == *" $(uname -n) "* ]] && zsize=ram zwhat="As big as RAM (ZRAM_FULL_HOSTS, beast-arch 82)"
  if ! profile_on lean && put_etc_file /etc/systemd/zram-generator.conf \
"# Written by arch-bootstrap. $zwhat (see tune_storage_and_swap).
[zram0]
zram-size = $zsize
compression-algorithm = zstd" "zram size $zsize"; then
    info "zram size changes at the next boot"
  fi

  if zram_only_swap; then
    if put_etc_file /etc/sysctl.d/99-vm-zram-parameters.conf \
"# Written by arch-bootstrap. zram is the only swap here (see tune_storage_and_swap).
vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0" "zram swap tuning"; then
      run sudo sysctl --system
    fi
  else
    info "zram is not the only swap here -- zram sysctls not applied"
  fi
}

# Profile `lean` (see LEAN_UNITS_OFF). Everything here is reversible by dropping the
# profile and re-running `--redo services`, except the units, which stay disabled
# until enabled by hand.
apply_lean_profile() {
  profile_on lean || return 0
  info "profile lean: turning off ${LEAN_UNITS_OFF[*]}"
  local unit
  for unit in "${LEAN_UNITS_OFF[@]}"; do
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      run sudo systemctl disable --now "$unit"
      did "$unit disabled (lean)"
    else
      ok "$unit already off"
    fi
  done

  # CPU governor follows the power source. schedutil's ramp-up lags bursts of typing
  # on a slow CPU; on AC that is not worth the saved heat. Tested on micro 2026-10-03
  # by unplugging and replugging. `$$` is a literal `$` to udev.
  local rule
  rule="$(cat <<'EOF'
# Written by arch-bootstrap (profile lean). performance on AC, schedutil on battery.
# Fires on plug/unplug (change) and at boot (coldplug add).
SUBSYSTEM=="power_supply", ACTION=="add|change", ATTR{type}=="Mains", ATTR{online}=="1", RUN+="/bin/sh -c 'for f in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do echo performance > $$f; done'"
SUBSYSTEM=="power_supply", ACTION=="add|change", ATTR{type}=="Mains", ATTR{online}=="0", RUN+="/bin/sh -c 'for f in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do echo schedutil > $$f; done'"
EOF
)"
  if put_etc_file /etc/udev/rules.d/61-cpu-governor-ac.rules "$rule" "CPU governor follows AC (lean)"; then
    run sudo udevadm control --reload
    run sudo udevadm trigger --subsystem-match=power_supply --action=change
  fi

  # zram as big as RAM (ArchWiki's suggestion for low-memory machines). The cap is on
  # UNcompressed data; at micro's measured ~3.4:1 a full 3.5 GiB zram holds ~1 GiB of
  # real RAM. At the default (half of RAM) micro's zram sat 97% full. Applies at the
  # next boot: resizing live would mean swapping everything back into RAM first.
  if zram_only_swap && put_etc_file /etc/systemd/zram-generator.conf \
"# Written by arch-bootstrap (profile lean).
[zram0]
zram-size = ram
compression-algorithm = zstd" "zram sized to RAM (lean)"; then
    info "zram size changes at the next boot"
  fi

  # ext4 commits every 60 s, not 5 (Ben 2026-11-08): fewer small writes on micro's spinning disk. The cost: a hard crash
  # can lose up to a minute of writes (fsync'd data, e.g. git and databases, is safe either way). / and /home, ext4
  # lines only, added once; checked with findmnt --verify and put back if it fails; remounted live.
  if awk '$1 !~ /^#/ && $3 == "ext4" && ($2 == "/" || $2 == "/home") && $4 !~ /commit=/ {f=1} END {exit !f}' /etc/fstab; then
    if (( DRY_RUN )); then info "(dry run) would add commit=60 to the ext4 / and /home lines in /etc/fstab"
    else
      run sudo cp -a /etc/fstab /etc/fstab.before-commit60
      sudo awk -v OFS='\t' '$1 !~ /^#/ && $3 == "ext4" && ($2 == "/" || $2 == "/home") && $4 !~ /commit=/ {$4 = $4 ",commit=60"} {print}' \
        /etc/fstab.before-commit60 | sudo tee /etc/fstab.new >/dev/null
      if sudo findmnt --verify --tab-file /etc/fstab.new >/dev/null 2>&1; then
        run sudo mv /etc/fstab.new /etc/fstab
        run sudo systemctl daemon-reload
        run sudo mount -o remount,commit=60 / ; run sudo mount -o remount,commit=60 /home
        did "ext4 / and /home commit every 60 s (lean; /etc/fstab.before-commit60 kept)"
      else
        run sudo rm -f /etc/fstab.new; warn "fstab with commit=60 failed findmnt --verify: left as it was"
      fi
    fi
  else
    ok "ext4 commit=60 already in /etc/fstab (lean)"
  fi

  # The journal capped at 100 MiB (Ben 2026-11-08): 296 MiB on micro, and journald maps its files, 97 MiB resident.
  # Lean hosts only: the others keep weeks of logs that task investigations read back.
  if put_etc_file /etc/systemd/journald.conf.d/lean-size.conf "# Written by arch-bootstrap (profile lean).
[Journal]
SystemMaxUse=100M" "journal capped at 100 MiB (lean)"; then
    run sudo systemctl restart systemd-journald
  fi

  # Background tabs unloaded after a while (Chromium's Memory Saver, which Vivaldi carries: HighEfficiencyModeEnabled,
  # MemorySaverModeSavings 1 = balanced; Ben 2026-11-08). The browser is micro's heaviest program. A managed policy,
  # applied without a restart; check vivaldi://policy and vivaldi://discards.
  put_etc_file /etc/vivaldi/policies/managed/memory-saver.json \
    '{ "HighEfficiencyModeEnabled": true, "MemorySaverModeSavings": 1 }' "Vivaldi Memory Saver on (lean)" || true

  # The browser profile in RAM (profile-sync-daemon; Ben 2026-11-08, beast-arch 127): on micro's spinning disk the
  # browser's constant small writes were the lag. Overlay mode keeps only what changed in RAM (the profile stays on disk
  # underneath). psd.conf (qutebrowser, vivaldi) is in the dotfiles. psd 8 mounts the overlay with fuse-overlayfs as the
  # user: the root helper psd-overlay-helper and its sudoers line are gone (this step waited for that helper, so psd was
  # never enabled after the upgrade: station-maintenance fleet 39, 2026-11-18). The service is enabled, not started:
  # psd will not take a profile while its browser runs, so it begins at the next login.
  if have psd; then
    [[ -e /etc/sudoers.d/30-psd-overlay ]] && run sudo rm -f /etc/sudoers.d/30-psd-overlay &&
      did "removed the psd-overlay-helper sudoers line (psd 8 has no helper)"
    if systemctl --user is-enabled --quiet psd.service 2>/dev/null; then ok "psd (browser profile in RAM) enabled"
    else run systemctl --user enable psd.service; did "psd enabled: the browser profile goes to RAM at the next login"; fi
  fi
}

# A readable kernel-console font. default8x16 at 1920x1080 is tiny; Terminus 12x24
# gives about 160x45. Bold (ter-v24b) since 2026-10-08: crisper on micro's 1366x768
# (Ben chose plain-console improvements over a greeter, station-maintenance beast-arch 71). vconsole.conf also holds KEYMAP, so
# only its FONT= line is touched. The `consolefont` mkinitcpio hook copies the font
# into the initramfs, so the LUKS passphrase prompt only changes after a rebuild.
CONSOLE_FONT="${CONSOLE_FONT:-ter-v24b}"
set_console_font() {
  local f=/etc/vconsole.conf
  if grep -qx "FONT=$CONSOLE_FONT" "$f" 2>/dev/null; then
    ok "console font $CONSOLE_FONT already set"; return 0
  fi
  if [[ ! -e /usr/share/kbd/consolefonts/$CONSOLE_FONT.psf.gz ]] && (( ! DRY_RUN )); then
    warn "$CONSOLE_FONT not installed (terminus-font) -- console font left alone"; return 0
  fi
  if grep -q '^FONT=' "$f" 2>/dev/null; then
    run sudo sed -i "s/^FONT=.*/FONT=$CONSOLE_FONT/" "$f" || return 0
  else
    run sudo sh -c "echo FONT=$CONSOLE_FONT >> $f" || return 0
  fi
  did "console font $CONSOLE_FONT in $f"
  # Used from the next boot. The rebuild is what reaches the passphrase prompt.
  # if, not &&: on a dracut machine (no consolefont hook) a bare && list made this function return 1 and end stage 60.
  if grep -Eq '^HOOKS=.*\<consolefont\>' /etc/mkinitcpio.conf 2>/dev/null; then run sudo mkinitcpio -P; fi
}

# Dracula on the kernel console (every tty: all agetty since kmscon went, 2026-10-17).
# Alacritty's palette (dotfiles alacritty.toml) with two console substitutions: the VT
# uses colour 0 as its background and 7 as its foreground, so those take Alacritty's
# primary background/foreground (282a36, f8f8f2) instead of its black/white.
# setvtrgb rewrites the kernel's default palette, so every VT gets it, from the
# console-palette unit at boot. The LUKS prompt runs before that, so GRUB_10_ARCH puts the same
# colours on the kernel command line too (vt.default_*, 2026-11-08). Change both together.
CONSOLE_PALETTE=(282a36 ff5555 50fa7b f1fa8c bd93f9 ff79c6 8be9fd f8f8f2
                 4d4d4d ff6e67 5af78e f4f99d 40a29d ff92d0 9aedfe e6e6e6)
set_console_palette() {
  local i c r=() g=() b=()
  for c in "${CONSOLE_PALETTE[@]}"; do
    r+=($((16#${c:0:2}))); g+=($((16#${c:2:2}))); b+=($((16#${c:4:2})))
  done
  local IFS=,
  put_etc_file /etc/vtrgb "${r[*]}
${g[*]}
${b[*]}" "console palette (Dracula)" || true
  unset IFS
  put_etc_file /etc/systemd/system/console-palette.service "# Written by arch-bootstrap.
[Unit]
Description=Dracula palette for the kernel console (setvtrgb /etc/vtrgb)
DefaultDependencies=no
After=systemd-vconsole-setup.service
Before=sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/bin/setvtrgb /etc/vtrgb

[Install]
WantedBy=sysinit.target" "console palette unit" && run sudo systemctl daemon-reload
  if ! systemctl is-enabled --quiet console-palette.service 2>/dev/null; then
    run sudo systemctl enable --now console-palette.service \
      && did "console palette on (every VT now; from boot on)"
  fi
  return 0
}

# The console login banner in the palette above (Ben 2026-11-08): the host in pink (colour 5), the system in purple (4),
# the tty in comment grey (8). agetty's \e{name} colour escapes; the filesystem package owns /etc/issue, so an upgrade
# that changes it leaves an /etc/issue.pacnew and this file stands.
set_console_issue() {
  put_etc_file /etc/issue '\e{magenta}\n\e{reset}  \e{blue}\S{PRETTY_NAME} \r\e{reset}  \e{darkgray}\l\e{reset}
' "console login banner in Dracula" || true
}

# kmscon is GONE (Ben 2026-10-17: "i want true ttys when i move to another session"). It ran on tty2-6 from
# 2026-10-04 (beast-arch 71), but a kmscon login sits on a pty, not a VT: neither X (Xorg.wrap: "only console users
# are allowed to run the X server", 2026-10-08) nor sway (micro 2026-10-17, which then needed a hard reboot) can start
# from one. This undoes what setup_kmscon did -- the autovt@ -> kmsconvt@ link, an enabled kmsconvt@tty1, its config,
# the package -- so every tty is agetty again. Ttys kmscon already serves keep it until the next reboot.
remove_kmscon() {
  # autovt@ is what logind starts on tty2-6 when you switch to one, and it exists only as this link: getty@.service's
  # Alias=, written when getty@ is enabled. The first version deleted the kmscon link and left none, so tty2-6 got
  # no login at all (carbon, 2026-10-17: Ctrl+Alt+F2 to a blank screen). Point it back at getty@.
  local link=/etc/systemd/system/autovt@.service target=/usr/lib/systemd/system/getty@.service
  if [[ $(readlink "$link" 2>/dev/null) != "$target" ]]; then
    run sudo ln -sfn "$target" "$link"; run sudo systemctl daemon-reload; did "tty2-6: agetty (autovt@ -> getty@)"
  fi
  if systemctl is-enabled --quiet kmsconvt@tty1.service 2>/dev/null || [[ $(readlink /etc/systemd/system/autovt@tty1.service 2>/dev/null) == */kmsconvt@.service ]]; then
    run sudo systemctl disable kmsconvt@tty1.service; run sudo systemctl enable --force getty@tty1.service; did "tty1: agetty from the next boot"
  fi
  if pacman -Qq kmscon >/dev/null 2>&1; then
    run sudo pacman -Rns --noconfirm kmscon && did "kmscon removed"
  fi
  [[ -e /etc/kmscon ]] && run sudo rm -rf /etc/kmscon
  ok "no kmscon: every tty is agetty"
}

# Boot straight into the `games` session (dotfiles ~/.local/bin/games; station-maintenance surfboard 05; Ben,
# 2026-10-24: "starting 'games' by default ... i want that"). tty1 logs $USER in with no password, and the dotfiles'
# .zprofile runs `games` on tty1 only when this drop-in exists -- one switch. Quitting the session ("Quit to terminal")
# leaves that shell on tty1, where `startx` is the desktop; the other ttys still ask for a password. The disk unlock
# (YubiKey or passphrase) still guards the machine at boot; after it, anyone at the TV is in.
GAMES_AT_LOGIN="${GAMES_AT_LOGIN:-no}"
# User units the dotfiles enable (a *.wants/ link in the repo) only start at the next login: carbon, up since
# 2026-11-25, never ran desk-presence (enabled 2026-11-27), so its desk signal was blind for a week (station-maintenance
# fleet 64, 2026-12-04). Start any that is enabled here and not running; one that ran and stopped (failed) is left
# alone for a person to read.
start_dotfile_user_units() {
  local f u
  [[ -n $(systemctl --user show -p Version --value 2>/dev/null) ]] || { ok "no user manager here: dotfile user units skipped"; return 0; }
  while IFS= read -r f; do
    u=${f##*/}
    [[ -e $HOME/$f ]] || continue
    systemctl --user is-active --quiet "$u" && continue
    systemctl --user is-failed --quiet "$u" && { warn "$u failed: left alone (systemctl --user status $u)"; continue; }
    if (( DRY_RUN )); then info "(dry run) would start $u"
    else systemctl --user start "$u" && did "started $u (enabled by the dotfiles, not running)" || warn "could not start $u"; fi
  done < <(git --git-dir="$DOTFILES_DIR" ls-tree -r --name-only HEAD -- .config/systemd/user 2>/dev/null | grep '\.wants/' || true)
  return 0
}

# HTCondor: the tailnet's job scheduler, the person at each machine first (station-maintenance fleet 64; Ben 2026-12-03
# "lets try HTCondor", 2026-12-04 "let's migrate ci to use condor jobs"). CONDOR_ROLE (bootstrap.conf): cm on the
# central manager, execute on the others, submit = submit only (media-center: its jobs run as nobody), empty = none. CONDOR_CM = the central manager's tailnet address. The 26.0 LTS
# tarball is checked against the OSG 26 signing key's signature and its checksum before root sees it. CONDOR_CI=yes
# also installs the `ci` user and the Actions runner; on the cm, CI_CONDOR_REPOS turns on ci-condor (queued GitHub
# jobs as HTCondor jobs), with the token Ben stored in ~/.config/ci-condor/github-token.
CONDOR_ROLE="${CONDOR_ROLE:-}" CONDOR_CM="${CONDOR_CM:-}" CONDOR_CI="${CONDOR_CI:-no}" CI_CONDOR_REPOS="${CI_CONDOR_REPOS:-}"
CONDOR_FPR=F2F6CDBFE4871F85CF23B9EDE7EE3E794C458860 CONDOR_URL=https://htcss-downloads.chtc.wisc.edu
RUNNER_VERSION=2.338.2 RUNNER_SHA256=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
setup_condor() {
  [[ -n $CONDOR_ROLE ]] || return 0
  [[ -n $CONDOR_CM ]] || { warn "CONDOR_ROLE=$CONDOR_ROLE without CONDOR_CM: HTCondor skipped"; return 0; }
  (( DRY_RUN )) && { info "(dry run) would set up HTCondor ($CONDOR_ROLE)"; return 0; }
  local c=$HOME/.cache/condor g sum rt=
  mkdir -p "$c"; g=$(mktemp -d)
  if curl -fsSL -o "$g/key" $CONDOR_URL/repo/keys/HTCondor-26.0-Key && curl -fsSL -o "$g/sums.gpg" $CONDOR_URL/tarball/26.0/current/sha256sum.txt.gpg &&
     GNUPGHOME=$g gpg -q --import "$g/key" 2>/dev/null &&
     GNUPGHOME=$g gpg --status-fd 1 -o "$g/sums" -d "$g/sums.gpg" 2>/dev/null | grep -q "VALIDSIG $CONDOR_FPR "; then
    sum=$(grep ' condor-[0-9.]*-x86_64_AlmaLinux10-stripped.tar.gz$' "$g/sums" | cut -d' ' -f1) || true
  else warn "HTCondor: the checksums are not signed by $CONDOR_FPR (or the download failed): skipped"; rm -rf "$g"; return 0; fi
  rm -rf "$g"
  echo "$sum  $c/condor.tgz" | sha256sum -c --quiet 2>/dev/null ||
    { curl -fsSL -o "$c/condor.tgz" $CONDOR_URL/tarball/26.0/current/condor-x86_64_AlmaLinux10-stripped.tar.gz &&
      echo "$sum  $c/condor.tgz" | sha256sum -c --quiet; } || { warn "HTCondor tarball: checksum mismatch: skipped"; return 0; }
  if [[ $CONDOR_CI == yes ]]; then
    rt=$c/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz
    echo "$RUNNER_SHA256  $rt" | sha256sum -c --quiet 2>/dev/null ||
      { curl -fsSL -o "$rt" https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz &&
        echo "$RUNNER_SHA256  $rt" | sha256sum -c --quiet; } || { warn "Actions runner: checksum mismatch: CI left out"; rt=; }
  fi
  run sudo bash "$SCRIPT_DIR/condor/setup.sh" "$CONDOR_ROLE" "$CONDOR_CM" "$c/condor.tgz" $rt || { warn "HTCondor setup failed (read above)"; return 0; }
  if [[ $CONDOR_ROLE == cm && -n $CI_CONDOR_REPOS && -s $HOME/.config/ci-condor/github-token ]]; then
    printf '%s\n' $CI_CONDOR_REPOS | tr '|' ' ' | run sudo install -D -m 644 /dev/stdin /etc/ci-condor/repos
    for t in "$HOME"/.config/ci-condor/github-token* "$HOME"/.config/ci-condor/gitlab-token; do  # github-token.<owner>: an org's own token (confluence-consist); gitlab-token: read_api (2026-12-05)
      [[ -f $t ]] && run sudo install -D -m 600 -o ci -g ci "$t" "/etc/ci-condor/${t##*/}"
    done
    run sudo install -D -m 755 "$SCRIPT_DIR/ci/ci-condor" /usr/local/lib/ci/ci-condor
    printf '%s\n' "# Written by arch-bootstrap (setup_condor; station-maintenance fleet 64)" "[Unit]" \
      "Description=ci-condor: queued GitHub Actions jobs as HTCondor jobs" "After=condor.service network-online.target" \
      "[Service]" "User=ci" "ExecStart=/usr/local/lib/ci/ci-condor" "Restart=always" "RestartSec=30" \
      "[Install]" "WantedBy=multi-user.target" | run sudo install -D -m 644 /dev/stdin /etc/systemd/system/ci-condor.service
    run sudo systemctl daemon-reload
    run sudo systemctl enable --now ci-condor.service && run sudo systemctl restart ci-condor.service && did "ci-condor runs ($(printf '%s ' $CI_CONDOR_REPOS | wc -w) repos)"
  fi
  return 0
}

# The standing confluence-consist runner (beast-arch; hand-installed by its agent, mlabs-haskell repo): deploy.yml from
# main only, after Ben's "All three" (2026-12-18, station-maintenance beast-arch 161). It was in the docker group (=
# root) and took every PR's ci.yml (`runs-on: self-hosted`): any pushed branch ran npm postinstall scripts as root-
# equivalent. Now: out of docker (its workflows use none), and the unit sees the filesystem read-only except its own
# home, no other home, no tailnet/LAN/loopback but the resolved stub. Forge deploy needs only the internet.
harden_standing_runner() {
  local unit user d=
  for unit in $(systemctl list-unit-files --no-legend 'actions.runner.mlabs-haskell-confluence-consist.*' 2>/dev/null | awk '{print $1}'); do
    user=$(systemctl show -P User "$unit"); [[ -n $user ]] || continue
    if id -nG "$user" 2>/dev/null | grep -qw docker; then run sudo gpasswd -d "$user" docker >/dev/null && did "$user left docker (root-equivalent)"; fi
    put_etc_file "/etc/systemd/system/$unit.d/70-sandbox.conf" "# Written by arch-bootstrap (harden_standing_runner; station-maintenance beast-arch 161)
[Service]
ProtectSystem=strict
ProtectHome=tmpfs
BindPaths=$(getent passwd "$user" | cut -d: -f6)
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
RestrictSUIDSGID=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
InaccessiblePaths=-/etc/ci-condor
IPAddressAllow=127.0.0.53
IPAddressDeny=localhost link-local multicast 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 fc00::/7" "sandbox for $unit" && d=1
  done
  [[ -n $d ]] || return 0
  run sudo systemctl daemon-reload
  # Restart now unless a job runs (never mid-deploy): Runner.Worker exists only while a job does.
  for unit in $(systemctl list-unit-files --no-legend 'actions.runner.mlabs-haskell-confluence-consist.*' 2>/dev/null | awk '{print $1}'); do
    if pgrep -u "$(systemctl show -P User "$unit")" -x Runner.Worker >/dev/null; then info "$unit busy: sandbox at its next restart"
    elif systemctl is-active -q "$unit"; then run sudo systemctl restart "$unit" && did "$unit restarted in its sandbox"; fi
  done
  return 0
}

# Nomad (station-maintenance fleet 76, Ben 2026-12-09 "yes lets get nomad set up"): hosted services as jobs that the
# cluster places and moves across the fleet, as HTCondor does for compute. Profile "nomad" installs it; every such host
# is a client, and a host whose tailnet address is in NOMAD_SERVERS is a server too (three, so one may be down). All of
# it listens on the tailnet address only; the tailnet policy grants tcp 4646-4648 + udp 4648 between the nomad hosts.
# ACLs are on: nothing runs without a token (the management token is made once by `nomad acl bootstrap`).
# NOMAD_LAN (a CIDR) names the home network as host_network "lan", for jobs that must serve the LAN (DNS on :53).
# mTLS and gossip encryption (Ben 2026-12-10, before any public job runs on it): $SECRETS_DIR/nomad holds ca.pem,
# <host>.pem + <host>-key.pem (server.global.nomad on servers, client.global.nomad on clients, SANs: host + tailnet IP)
# and gossip.key (servers). The CA key is in Ben's vault, never in a repo. A new host's cert, from the vault's CA key:
#   nomad tls cert create -server|-client -days 1825 -ca ca.pem -key ca-key.pem -additional-ipaddress IP -additional-dnsname HOST
# Missing files: nothing is written (a plaintext node cannot join a TLS cluster). Certs end 2031-12-09.
# The HTTP API is TLS too, without client certs (tokens guard it): `nomad` here needs NOMAD_ADDR=https://<ts>:4646
# and NOMAD_CACERT=/etc/nomad.d/tls/ca.pem.
# NOMAD_NOHOST: clients that host no service (node pool "nohost"; Ben 2026-12-10: carbon, a laptop). NOMAD_SMALL: hosts
# that take only small services next to games and CI (Ben: surfboard): Nomad sees 2000 MHz and 3072 MB there in all
# (2048 until 2026-12-17: Ben raised it for changedetection's Chrome, OOM-killed at 1 GiB every 3 h; fleet 39).
NOMAD_SERVERS="${NOMAD_SERVERS:-}" NOMAD_LAN="${NOMAD_LAN:-}" NOMAD_NOHOST="${NOMAD_NOHOST:-}" NOMAD_SMALL="${NOMAD_SMALL:-}"
setup_nomad() {
  have nomad || return 0
  [[ -n $NOMAD_SERVERS ]] || { warn "nomad is installed but NOMAD_SERVERS is empty: not configured"; return 0; }
  local ts s list= server=false n=0 lan= changed=0
  ts=$(tailscale ip -4 2>/dev/null | head -1) || true
  [[ -n $ts ]] || { warn "nomad: no tailnet address yet -- not set up"; return 0; }
  for s in $NOMAD_SERVERS; do list+="\"$s\", "; n=$((n + 1)); [[ $s == "$ts" ]] && server=true; done
  local nd=$SECRETS_DIR/nomad h f; h=$(uname -n)
  for f in ca.pem "$h.pem" "$h-key.pem" $([[ $server == true ]] && echo gossip.key); do
    [[ -s $nd/$f ]] || { warn "nomad: $nd/$f missing -- not configured (mint it: see setup_nomad's comment)"; return 0; }
  done
  # keys: root only (the CA cert: anyone); written when different (sudo cmp: the destination is unreadable to us)
  for f in ca.pem:ca.pem "$h.pem":agent.pem "$h-key.pem":agent-key.pem; do
    sudo cmp -s "$nd/${f%%:*}" "/etc/nomad.d/tls/${f##*:}" 2>/dev/null ||
      { run sudo install -D -m "$([[ $f == ca.pem:* ]] && echo 644 || echo 600)" "$nd/${f%%:*}" "/etc/nomad.d/tls/${f##*:}" &&
        did "nomad: tls/${f##*:}" && changed=1; }
  done
  put_etc_file /etc/profile.d/nomad.sh "# Written by arch-bootstrap (setup_nomad): the nomad CLI talks to this agent over TLS.
export NOMAD_ADDR=https://$ts:4646 NOMAD_CACERT=/etc/nomad.d/tls/ca.pem" "nomad: CLI address (next login)" || true
  if [[ $server == true ]]; then
    local g; g=$(printf 'server {\n  encrypt = "%s"\n}' "$(tr -d '[:space:]' < "$nd/gossip.key")")
    [[ "$(sudo cat /etc/nomad.d/gossip.hcl 2>/dev/null)" == "$g" ]] ||
      { printf '%s\n' "$g" | run sudo install -D -m 600 /dev/stdin /etc/nomad.d/gossip.hcl && did "nomad: gossip key" && changed=1; }
  fi
  list="[${list%, }]"
  [[ -n $NOMAD_LAN ]] && lan=$'\n  host_network "lan" {\n    cidr = "'"$NOMAD_LAN"$'"\n  }'
  [[ " $NOMAD_NOHOST " == *" $h "* ]] && lan+=$'\n  node_pool = "nohost"'
  [[ " $NOMAD_SMALL " == *" $h "* ]] && lan+=$'\n  cpu_total_compute = 2000\n  memory_total_mb   = 3072'
  put_etc_file /etc/nomad.d/nomad.hcl "# Written by arch-bootstrap (setup_nomad; station-maintenance fleet 76). Edit bootstrap.sh / bootstrap.conf, not this.
datacenter = \"home\"
name       = \"$(uname -n)\"
bind_addr  = \"$ts\"

server {
  enabled          = $server
  bootstrap_expect = $n
  server_join {
    retry_join = $list
  }
}

client {
  enabled = true
  servers = $list$lan
  host_network \"loopback\" {
    interface = \"lo\"
  }
}

acl {
  enabled = true
}

tls {
  http                   = true
  rpc                    = true
  ca_file                = \"/etc/nomad.d/tls/ca.pem\"
  cert_file              = \"/etc/nomad.d/tls/agent.pem\"
  key_file               = \"/etc/nomad.d/tls/agent-key.pem\"
  verify_server_hostname = true
  verify_https_client    = false
}

plugin \"docker\" {
  config {
    volumes {
      enabled = true
    }
  }
}" "nomad: $( [[ $server == true ]] && echo server + client || echo client )" && changed=1
  put_etc_file /etc/systemd/system/nomad.service.d/10-arch-bootstrap.conf "# Written by arch-bootstrap (setup_nomad).
# Nomad binds the tailnet address, which exists only once tailscaled is up; docker jobs need docker.
[Unit]
Wants=tailscaled.service docker.service
After=tailscaled.service docker.service
[Service]
ExecStartPre=/usr/bin/timeout 60 /bin/sh -c 'until ip -o addr show | grep -qF \" $ts/\"; do sleep 1; done'
RestartSec=10" "nomad: waits for the tailnet address" && { changed=1; run sudo systemctl daemon-reload; }
  (( DRY_RUN )) && return 0
  if ! systemctl is-enabled --quiet nomad || ! systemctl is-active --quiet nomad; then
    run sudo systemctl enable --now nomad && did "nomad enabled and started"
  elif (( changed )); then   # a client restart leaves its jobs running and reattaches to them
    run sudo systemctl restart nomad && did "nomad restarted (config changed)"
  else ok "nomad running"; fi
  return 0
}

setup_games_at_login() {
  local f=/etc/systemd/system/getty@tty1.service.d/games-autologin.conf
  if [[ $GAMES_AT_LOGIN != yes ]]; then
    [[ -e $f ]] && { run sudo rm -f "$f"; run sudo systemctl daemon-reload; did "tty1: autologin into games off (next boot)"; }
    return 0
  fi
  put_etc_file "$f" \
"# Written by arch-bootstrap (setup_games_at_login, GAMES_AT_LOGIN=yes). Edit bootstrap.sh / bootstrap.conf, not this.
# tty1 logs $USER in; ~/.zprofile then starts \`games\` (it checks for this file).
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\\\u' --noclear --autologin $USER %I \$TERM" \
    "tty1: autologin into games (next boot)" && run sudo systemctl daemon-reload
  return 0
}

# The lid (station-maintenance beast-arch 111; Ben 2026-10-17). On AC a closed lid only LOCKS: the laptop stays up and on
# the network and anything running carries on. On battery it suspends, as before. "shutting the lid should always screen
# lock" -- logind's `lock` action sends the session's Lock signal, which xss-lock (.xinitrc) and swayidle's `lock`
# hook (sway config) answer. Docked counts as AC here: logind's default for it is `ignore`, which would not lock.
# "if i unplug while the lid is shut, the laptop should go to sleep within 5 minutes": logind does that itself -- it
# re-checks the lid when the power changes, and suspended carbon 0.04 s after the plug came out (2026-10-17 21:20:47).
# A first version added a udev rule + lid-unplugged.service for it; they were never needed and are removed here.
# Laptops only (a lid switch in /proc/acpi). logind reads its drop-in at its next start: the next boot.
setup_lid() {
  local f
  for f in /etc/udev/rules.d/90-lid-unplugged.rules /etc/systemd/system/lid-unplugged.service; do
    [[ -e $f ]] && run sudo rm -f "$f" && did "removed $f (lid-suspend handles unplug)"
  done
  compgen -G '/proc/acpi/button/lid/*/state' >/dev/null || { ok "no lid: lid handling skipped"; return 0; }
  # logind suspends at once on a lid close and has no delay setting: carbon slept 19:31-00:20 on 2026-12-07 when its
  # lid shut on battery. logind only locks now; lid-suspend suspends after 5 min shut and off AC (Ben 2026-12-08).
  put_etc_file /etc/systemd/logind.conf.d/50-lid.conf \
"# Written by arch-bootstrap (setup_lid, station-maintenance beast-arch 111). Edit bootstrap.sh, not this file.
# Suspend is lid-suspend.service's: 5 minutes after the lid shuts off AC (Ben 2026-12-08).
[Login]
HandleLidSwitch=lock
HandleLidSwitchExternalPower=lock
HandleLidSwitchDocked=lock" "lid: lock; lid-suspend suspends after 5 min on battery (from the next boot)" || true
  put_etc_file /usr/local/lib/arch-bootstrap/lid-suspend \
"# Written by arch-bootstrap (setup_lid). Run by lid-suspend.service: suspend once the lid has been shut, off AC, 5 min.
n=0
while :; do
  ac=0; for p in /sys/class/power_supply/*; do [ \"\$(cat \$p/type)\" = Mains ] && [ \"\$(cat \$p/online)\" = 1 ] && ac=1; done
  if grep -q closed /proc/acpi/button/lid/*/state && [ \$ac = 0 ]; then n=\$((n + 15)); else n=0; fi
  if [ \$n -ge 300 ]; then echo 'lid shut on battery 5 min: suspend'; systemctl suspend; n=0; sleep 60; fi
  sleep 15
done" "lid-suspend loop" || true
  if put_etc_file /etc/systemd/system/lid-suspend.service \
"# Written by arch-bootstrap (setup_lid).
[Unit]
Description=Suspend after the lid is shut 5 minutes on battery (logind only locks)

[Service]
ExecStart=/bin/sh /usr/local/lib/arch-bootstrap/lid-suspend
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target" "lid-suspend unit"; then
    run sudo systemctl daemon-reload || warn "daemon-reload failed"
  fi
  if systemctl is-enabled -q lid-suspend.service 2>/dev/null; then ok "lid-suspend enabled"
  else run sudo systemctl enable lid-suspend.service && did "lid-suspend enabled (from the next boot)" || warn "lid-suspend not enabled"; fi
  return 0
}

# TLP on the laptops (Ben 2026-11-08): disk link, USB, PCIe, audio and wifi power saving on battery, TLP's defaults.
# tlp-pd answers power-profile requests over D-Bus, so ~/bin/battery-saver (dotfiles) switches to TLP's power-saver
# profile as the user, without sudo. The power-saver profile is tightened here: no turbo, the CPU capped at half
# speed, energy preference "power". TLP wants systemd-rfkill masked (it keeps radio state itself). The lean profile's
# AC/battery governor rule stays: TLP is not told to set a governor. Each _ON_SAV value TLP has no default for needs its
# _ON_PRF and _ON_BAL too (carbon ran at half speed from 2026-12-27 to 12-30, after one battery-saver on and off).
setup_tlp() {
  have tlp || return 0
  put_etc_file /etc/tlp.d/50-arch-bootstrap.conf "# Written by arch-bootstrap (setup_tlp). Edit bootstrap.sh, not this file.
# The power-saver profile (tlpctl / ~/bin/battery-saver): no turbo, at most half speed, prefer power.
CPU_BOOST_ON_SAV=0
CPU_MAX_PERF_ON_SAV=50
# TLP has no default for these two and leaves an unset one alone: without them the limits outlive power-saver.
CPU_BOOST_ON_PRF=1
CPU_BOOST_ON_BAL=1
CPU_MAX_PERF_ON_PRF=100
CPU_MAX_PERF_ON_BAL=100
CPU_ENERGY_PERF_POLICY_ON_SAV=power
PLATFORM_PROFILE_ON_SAV=low-power
WIFI_PWR_ON_SAV=on" "TLP power-saver profile" && { systemctl is-active --quiet tlp.service && run sudo tlp start >/dev/null; }
  local u
  for u in systemd-rfkill.service systemd-rfkill.socket; do
    [[ $(systemctl is-enabled "$u" 2>/dev/null) == masked ]] || { run sudo systemctl mask "$u"; did "$u masked (TLP handles radios)"; }
  done
  if systemctl is-enabled --quiet tlp.service 2>/dev/null; then ok "tlp.service enabled"
  else run sudo systemctl enable --now tlp.service; did "tlp.service enabled"; fi
  # tlp-pd is NOT enabled: D-Bus starts it on the first tlpctl call (its system-services files name
  # SystemdService=tlp-pd.service). Enabled, it ran at every boot after multi-user.target, +4.4 s on micro's way to
  # graphical.target (2026-11-15: userspace 21.7 s -> 27.2 s from the boot it arrived).
  if systemctl is-enabled --quiet tlp-pd.service 2>/dev/null; then
    run sudo systemctl disable tlp-pd.service; did "tlp-pd.service disabled (D-Bus starts it on demand)"
  else ok "tlp-pd.service on demand (D-Bus)"; fi
}

# Pointer speed under X, every machine: the maximum (Ben 2026-10-17: +30%, then +30% more, then "max it out on all
# systems"). libinput's AccelSpeed runs -1..1, 0 the default. Mice and trackpoints (MatchIsPointer) AND touchpads
# (MatchIsTouchpad): the first version matched pointers only, and micro's touchpad stayed at the default (its Xorg log:
# only "libinput touchpad catchall" applied). Sway has the same numbers in its config (dotfiles). Next X start.
# micro's and carbon's touchpads scroll from the right edge with one finger, 1.5x as fast (pixel distance 10, the
# driver's minimum; default 15). micro's two-finger scroll drops the second finger, which presses as lightly as the
# phantom contact below (station-maintenance micro 13, measured 2026-10-18; Ben: "edge scrolling seems to work really
# well"); carbon by Ben's choice ("can we also set edge scroll for carbon?").
POINTER_ACCEL="${POINTER_ACCEL:-1.0}"
setup_pointer() {
  local edge="" tpaccel=$POINTER_ACCEL
  # micro's X131e touchpad at 0.3, not the maximum (Ben 2026-11-08): at 1.0 a resting finger's wobble moved the pointer
  # enough to miss buttons. Tried live at 0.3: "greatly reduced". Finger pressure was not the cause (one finger: median
  # 85, max 102, against the 56:54 quirk; hands off: no contact at all; $OPS/micro-touchpad-jitter-20261108.log).
  [[ $(cat /sys/class/dmi/id/product_version 2>/dev/null) == "ThinkPad X131e" ]] && tpaccel=0.3
  case $(cat /sys/class/dmi/id/product_version 2>/dev/null) in "ThinkPad X131e"|"ThinkPad X1 Carbon 6th") edge="

Section \"InputClass\"
    Identifier \"touchpad: edge scroll\"
    MatchIsTouchpad \"on\"
    Driver \"libinput\"
    Option \"ScrollMethod\" \"edge\"
    Option \"ScrollPixelDistance\" \"10\"
EndSection" ;; esac
  put_etc_file /etc/X11/xorg.conf.d/40-pointer.conf \
"# Written by arch-bootstrap (setup_pointer). Edit bootstrap.sh, not this file.
Section \"InputClass\"
    Identifier \"pointer speed\"
    MatchIsPointer \"on\"
    Driver \"libinput\"
    Option \"AccelSpeed\" \"$POINTER_ACCEL\"
EndSection

Section \"InputClass\"
    Identifier \"touchpad speed\"
    MatchIsTouchpad \"on\"
    Driver \"libinput\"
    Option \"AccelSpeed\" \"$tpaccel\"
EndSection$edge" "pointer speed $POINTER_ACCEL, touchpad $tpaccel under X${edge:+, edge scroll} (next X start)" || true
}

# Caps Lock is Escape under X, for every keyboard including hotplugged ones. `.xinitrc`'s `setxkbmap -option caps:escape`
# reaches only the devices present at login: a keyboard-class device added later (a YubiKey replug, the MSI board's
# Mystic Light HID re-enumerating) gets only these xorg.conf.d options, and once it sends a key X switches to its keymap,
# so Caps was Caps_Lock again on beast-arch 2026-11-02 (YubiKey replugged 10:18/10:24). Later files win per option, so this
# replaces 00-keyboard.conf's XkbOptions: terminate:ctrl_alt_bksp is carried over (localectl's default here).
# ponytail: a host with other localectl XkbOptions loses them; merge from 00-keyboard.conf if one ever has any.
setup_caps_escape() {
  put_etc_file /etc/X11/xorg.conf.d/10-caps-escape.conf \
"# Written by arch-bootstrap (setup_caps_escape). Edit bootstrap.sh, not this file.
Section \"InputClass\"
    Identifier \"caps is escape\"
    MatchIsKeyboard \"on\"
    Option \"XkbOptions\" \"terminate:ctrl_alt_bksp,caps:escape\"
EndSection" "Caps Lock = Escape for every keyboard under X, hotplugged too (next X start)" || true
}

# micro's touchpad (ThinkPad X131e, SynPS/2 Synaptics) reports a phantom contact with nobody touching it: pressure
# 48-52, ~20 samples/s, charger in or out; a real finger presses 76 median, up to 152 (measured 2026-10-17 23:15).
# libinput's default threshold counts the phantom as a finger, so the cursor jittered at rest and a real finger read as
# "2 fingers" (a gesture), so the pad looked dead about half the time (Ben). A touch now has to press above 56 to
# start and ends below 54 (60:55 first: the jitter stopped but light swipes went missing, Ben 2026-10-17). The match (model + device name) keeps it to that laptop; the file is inert anywhere else.
# libinput reads quirks when it starts: the next X or sway start.
setup_touchpad_quirks() {
  put_etc_file /etc/libinput/local-overrides.quirks \
"# Written by arch-bootstrap (setup_touchpad_quirks). Edit bootstrap.sh, not this file.
[micro ThinkPad X131e touchpad: phantom contact at pressure ~50]
MatchName=SynPS/2 Synaptics TouchPad
MatchDMIModalias=dmi:*svnLENOVO:*pvrThinkPadX131e:*
AttrPressureRange=56:54" "touchpad pressure threshold for the ThinkPad X131e (next X/sway start)" || true
}

# micro's ThinkPad X131e: F8/F9 carry the brightness icons but send plain F8/F9 (Fn+F8/F9 send nothing; 2026-11-08).
# .xinitrc remapped them with xmodmap, but a keyboard plugged in later (a YubiKey is one) resets the X keymap, and F8
# typed "~" in the terminal (Ben 2026-11-11). Remapped in the kernel's keymap instead: scancodes 0x42/0x43 become
# KEY_BRIGHTNESSDOWN/UP for the built-in keyboard, so X, sway and the console all see brightness keys and no hotplug can
# undo it. Inert on any other model. Applied at once (hwdb update + a change event on the input devices).
setup_x131e_brightness_keys() {
  if put_etc_file /etc/udev/hwdb.d/90-x131e-brightness.hwdb \
"# Written by arch-bootstrap (setup_x131e_brightness_keys). Edit bootstrap.sh, not this file.
evdev:atkbd:dmi:bvn*:bvr*:bd*:svnLENOVO*:pn*:pvrThinkPadX131e:*
 KEYBOARD_KEY_42=brightnessdown
 KEYBOARD_KEY_43=brightnessup" "F8/F9 as brightness keys on the ThinkPad X131e" && (( ! DRY_RUN )); then
    run sudo systemd-hwdb update || warn "systemd-hwdb update failed"
    run sudo udevadm trigger --subsystem-match=input --action=change || warn "udevadm trigger failed"
  fi
}

# Host firewall (beast-arch task 76, 2026-10-03): none was active on beast-arch,
# carbon or micro. Inbound is dropped except loopback, the tailnet (tailscale0 --
# the tailnet policy is the access control there), docker's bridges, ICMP,
# tailscale's direct UDP port, mDNS (cast discovery) and DHCP replies.
# FIREWALL_LAN_TCP / FIREWALL_LAN_UDP open ports to the LAN; profile media-center
# adds 8010/8011 (Jellyfin's 8096 and 7359 went with it, 2026-10-15), every host but a no-inbound one adds
# LocalSend's 53317 (tcp+udp; beast-arch 96). catt serves
# the media stream (8010) and the subtitle file (8011)
# over HTTP and the TV connects IN to fetch them (media-system catt cast).
#
# Its own table only, never `flush ruleset`, so a reload leaves the tables docker
# and tailscaled maintain alone. It does NOT cover docker-published ports: those
# are DNATed in prerouting and never reach the input hook, so a container
# published on 0.0.0.0 stays reachable. Bind those to 127.0.0.1 in compose.
# Tested 2026-10-03 across two user+net namespaces: LAN :8096 open, :22 and
# :56379 dropped, tailscale0 open, ping answered, a foreign table survived reload.
FIREWALL="${FIREWALL:-yes}"
FIREWALL_LAN_TCP="${FIREWALL_LAN_TCP:-}"
FIREWALL_LAN_UDP="${FIREWALL_LAN_UDP:-}"
setup_firewall() {
  if [[ $FIREWALL != yes ]]; then
    info "FIREWALL=$FIREWALL -- host firewall left alone"; return 0
  fi
  pacman -Qq nftables >/dev/null 2>&1 || { warn "nftables not installed -- no firewall"; return 0; }
  # A kernel upgraded but not yet booted has no modules on disk, so nft_ct cannot
  # load and `ct state` fails nft -c with ENOENT (carbon, 2026-10-04).
  [[ -d /lib/modules/$(uname -r) ]] || {
    warn "kernel $(uname -r) is running but its modules are gone (upgraded, not rebooted) -- reboot, then --only services for the firewall"; return 0; }
  local tcp=$FIREWALL_LAN_TCP udp=$FIREWALL_LAN_UDP extra="" lo=""
  profile_on media-center && tcp+=" 8010 8011"
  # CastIron's API and /stream/* (the Chromecasts fetch from it); the tailnet is open already (media-center 7).
  castiron_here && tcp+=" 8420"
  # LocalSend (beast-arch 96; Ben 2026-10-18: "open port 53317 to the home network"): discovery (UDP multicast) and
  # transfers (TCP) both arrive on 53317. Not on a no-inbound host (micro): it sends only.
  no_inbound || { tcp+=" 53317"; udp+=" 53317"; }
  tcp="$(echo $tcp | tr ' ' ',')"; udp="$(echo $udp | tr ' ' ',')"
  # libvirt's NAT network: its guests ask dnsmasq on virbr0 for DHCP and DNS, which the drop policy refused (the
  # castiron Windows CI VM on beast-arch fell back to 169.254.x, 2026-10-23; arch-bootstrap inbox from castiron).
  # AdGuard Home (setup_adguardhome): DNS from the home network only; the VPN interfaces stay shut, the tailnet is open.
  pacman -Qq adguardhome >/dev/null 2>&1 && extra+="
    ip saddr 192.168.0.0/16 meta l4proto { tcp, udp } th dport 53 accept"
  # keepalived (setup_dns_vip): the DNS_VIP holders' VRRP adverts, from the home network only.
  pacman -Qq keepalived >/dev/null 2>&1 && extra+="
    ip saddr 192.168.0.0/16 ip protocol vrrp accept"
  pacman -Qq libvirt >/dev/null 2>&1 && extra+="
    iifname \"virbr0\" udp dport { 53, 67 } accept
    iifname \"virbr0\" tcp dport 53 accept"
  [[ -n $tcp ]] && extra+="
    tcp dport { $tcp } accept"
  [[ -n $udp ]] && extra+="
    udp dport { $udp } accept"

  # The credentials proxy's own address (setup_cred_proxy): nothing else answers there. A sandbox let through to it
  # (bench pi-deepseek) would otherwise reach every wildcard listener, e.g. condor's 9618 (fleet 86, Ben 2026-12-31).
  case $HOSTNAME_SHORT in beast-arch|media-center) lo="
    ip daddr 127.0.0.86 tcp dport 8786 accept
    ip daddr 127.0.0.86 reject" ;; esac

  local rules="#!/usr/bin/nft -f
# Written by arch-bootstrap. Edit bootstrap.sh / bootstrap.conf, not this file.
# Only this table: no flush ruleset, which would wipe docker's and tailscaled's.
table inet hostfw
delete table inet hostfw
table inet hostfw {
  chain input {
    type filter hook input priority filter; policy drop;
    ct state established,related accept
    ct state invalid drop$lo
    iif \"lo\" accept
    iifname \"tailscale0\" accept
    iifname \"docker0\" accept
    iifname \"br-*\" accept
    meta l4proto { icmp, ipv6-icmp } accept
    udp dport 41641 accept
    udp dport 5353 accept
    udp sport 67 udp dport 68 accept
    udp sport 547 udp dport 546 accept$extra
  }
  # Forwarded TCP (containers, VMs) asks for an MSS that fits the route out: through media-center's cryptostorm
  # WireGuard (MTU 1420) a container's 1460 MSS blackholed ntfy.sh's TLS replies, so Kuma's alerts never left
  # (fleet 81, 2026-12-13). Accept policy: it only rewrites SYNs, it filters nothing.
  chain forward {
    type filter hook forward priority mangle; policy accept;
    tcp flags syn tcp option maxseg size set rt mtu
  }
}"
  # Syntax-check before it goes near /etc: a private user+net namespace gives nft
  # the capability it needs for -c without sudo.
  local tmp; tmp="$(mktemp)"
  printf '%s\n' "$rules" > "$tmp"
  if unshare -rn true 2>/dev/null && ! unshare -rn nft -c -f "$tmp" >/dev/null; then
    rm -f "$tmp"; warn "generated firewall rules fail nft -c -- not installed"; return 0
  fi
  rm -f "$tmp"

  if put_etc_file /etc/nftables.conf "$rules" "host firewall" \
     || ! systemctl is-enabled --quiet nftables 2>/dev/null; then
    run sudo systemctl enable nftables
    run sudo nft -f /etc/nftables.conf
    did "host firewall loaded and enabled (LAN tcp: ${tcp:-none}, udp: ${udp:-none})"
  fi
  # Docker beside libvirt: docker sets iptables FORWARD to DROP, so the guests' forwarded traffic dies there. Docker
  # leaves DOCKER-USER for this and rebuilds it at every start, hence a drop-in that runs after it.
  if pacman -Qq libvirt docker >/dev/null 2>&1; then
    put_etc_file /etc/systemd/system/docker.service.d/libvirt-forward.conf \
"# Written by arch-bootstrap (setup_firewall). Edit bootstrap.sh, not this file.
# libvirt guests (virbr0) through docker's FORWARD DROP.
[Service]
ExecStartPost=/usr/bin/iptables -I DOCKER-USER -i virbr0 -j ACCEPT
ExecStartPost=/usr/bin/iptables -I DOCKER-USER -o virbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" \
      "docker: libvirt guests past FORWARD DROP (next docker start)" && run sudo systemctl daemon-reload
  fi
  # Published ports default to loopback (Ben 2026-12-10, fleet 77): `-p 5432:5432` had put multiclip's Postgres and
  # Redis on the LAN past this firewall. Wider needs an explicit `-p 0.0.0.0:...`. Read at docker's next start (boot):
  # no restart here, it would kill running CI containers.
  if pacman -Qq docker >/dev/null 2>&1; then
    put_etc_file /etc/docker/daemon.json '{ "ip": "127.0.0.1" }' "docker: published ports on 127.0.0.1 unless named (next docker start)" || true   # 1 = already in place
  fi
  return 0   # put_etc_file returns 1 for "already in place": without this, every run after the first ended stage 60 (beast-arch, 2026-10-24)
}

# LLMNR answers name queries from anyone on the LAN on tcp/udp 5355; nothing here
# uses it (mDNS covers .local, the tailnet has MagicDNS). Found listening on every
# interface on beast-arch and carbon, 2026-10-03 (task 76).
disable_llmnr() {
  put_etc_file /etc/systemd/resolved.conf.d/no-llmnr.conf \
"# Written by arch-bootstrap.
[Resolve]
LLMNR=no" "LLMNR off" && run sudo systemctl restart systemd-resolved
  return 0
}

# wireless-regdb's udev helper, set-wireless-regdom, exits 1 at every boot while no
# country is uncommented in its conf file (carbon task 11, 2026-10-04). "00" is the
# world domain: no fixed country, so right for a machine that travels, and Intel
# cards with self-managed regulatory (LAR) pick the real country from nearby APs
# anyway. WIRELESS_REGDOM picks another country (Ben: CA, 2026-10-04, in the secrets
# bootstrap.conf). A line this function wrote (marked "# arch-bootstrap") follows the
# setting; a country chosen by hand is left alone.
set_wireless_regdom() {
  local f=/etc/conf.d/wireless-regdom cur
  [[ -f $f ]] || return 0
  [[ $WIRELESS_REGDOM =~ ^[A-Z0-9]{2}$ ]] \
    || { warn "WIRELESS_REGDOM='$WIRELESS_REGDOM' is not two letters or 00 -- not set"; return 0; }
  local want="WIRELESS_REGDOM=\"$WIRELESS_REGDOM\"   # arch-bootstrap"
  cur="$(grep '^WIRELESS_REGDOM=' "$f" | tail -1 || true)"
  if [[ $cur == "$want" ]]; then
    ok "wireless regdom $WIRELESS_REGDOM already in $f"
  elif [[ -n $cur && $cur != *'# arch-bootstrap'* ]]; then
    ok "wireless regdom set by hand ($cur) -- left alone"
  else
    run sudo sed -i '/^WIRELESS_REGDOM=.*# arch-bootstrap/d' "$f" \
      && run sudo sh -c "printf '%s\n' '$want' >> $f" \
      && did "wireless regdom $WIRELESS_REGDOM in $f, from the next boot"
  fi
  return 0
}

# Beszel agent (fleet 39/77, Ben 2026-12-10: "lets set up beszel", agents on every host): beszel-agent-bin (AUR pin)
# connects OUT to the hub https://beszel.tail3f0ec6.ts.net (Nomad job beszel, tag:monitor: every host reaches its 443)
# over WebSocket; DISABLE_SSH=true, so it listens on nothing. Only where $SECRETS_DIR/beszel/agent.env exists (KEY="..."
# and TOKEN=... from the hub, written by Ben). The drop-in takes away what the package grants for SMART and GPUs:
# CAP_SYS_ADMIN/RAWIO/PERFMON and the raw block devices (its user is in group disk: raw reads of the opened LUKS
# volumes). SMART stays with smartd. Disk use and I/O still come from statfs and /proc.
setup_beszel_agent() {
  local env=$SECRETS_DIR/beszel/agent.env conf=/etc/beszel-agent.conf want
  [[ -r $env ]] || return 0
  pacman -Q beszel-agent-bin >/dev/null 2>&1 || { warn "beszel: secrets present but beszel-agent-bin not installed (AUR stage) -- not set up"; return 0; }
  want="$(grep -E '^(KEY|TOKEN)=' "$env")
HUB_URL=https://beszel.tail3f0ec6.ts.net
DISABLE_SSH=true"
  if [[ "$(sudo cat "$conf" 2>/dev/null)" == "$want" ]]; then ok "beszel: $conf in place"
  else printf '%s\n' "$want" | run sudo install -D -m 640 -o root -g beszel /dev/stdin "$conf" && did "beszel: wrote $conf (KEY, TOKEN, hub)" \
         && run sudo systemctl try-restart beszel-agent.service; fi
  put_etc_file /etc/systemd/system/beszel-agent.service.d/10-fleet.conf "# arch-bootstrap setup_beszel_agent: no raw devices, no capabilities (SMART stays with smartd)
[Service]
PrivateDevices=yes
AmbientCapabilities=
CapabilityBoundingSet=" "beszel-agent lockdown drop-in" && run sudo systemctl daemon-reload && run sudo systemctl try-restart beszel-agent.service
  systemctl is-enabled --quiet beszel-agent.service || { run sudo systemctl enable --now beszel-agent.service && did "beszel: agent enabled"; }
  return 0
}

# A LUKS partition labelled "store" for bulky rebuildable data: VM disks and build caches (fleet 39; Ben 2026-12-09:
# "mount it and get it encrypted ... use it for VM's and build caches"). The bootstrap never formats it: a one-off
# script does (luksFormat --label store, key in /etc/cryptsetup-keys.d/store.key on the encrypted root), and this only
# runs where that key exists. Opened at boot, mounted at /srv/store; STORE_CACHES under ~/.cache become links to
# /srv/store/$USER/<name>. The key is not backed up: the contents are caches, and a rebuilt root means a fresh format.
# crypttab and fstab lines are appended, never rewritten (as for the encrypted swap).
STORE_CACHES="${STORE_CACHES:-vm-rehearsal fleet-run sccache}"
setup_store() {
  sudo test -s /etc/cryptsetup-keys.d/store.key 2>/dev/null || return 0
  local uuid t ct fs c d
  # udev's by-label link. Not `blkid -s TYPE -U`: -U prints the device, never the type (beast-arch 2026-12-09: the store
  # was encrypted, then "no LUKS partition labelled store" on every run).
  read -r t uuid < <(lsblk -dno FSTYPE,UUID /dev/disk/by-label/store 2>/dev/null)
  [[ -n ${uuid:-} && ${t:-} == crypto_LUKS ]] \
    || { warn "store: key present but no LUKS partition labelled store -- not set up"; return 0; }
  ct="store UUID=$uuid /etc/cryptsetup-keys.d/store.key luks,discard,nofail"
  fs="/dev/mapper/store /srv/store ext4 nofail,noatime,x-systemd.device-timeout=10s 0 2"
  if grep -qxF "$ct" /etc/crypttab; then ok "store: opened at boot (/etc/crypttab)"
  elif grep -qE '^[[:space:]]*store[[:space:]]' /etc/crypttab; then warn "/etc/crypttab has a 'store' line that is not this one -- not touching it"; return 0
  else printf '%s\n' "$ct" | run sudo tee -a /etc/crypttab >/dev/null && did "store: added to /etc/crypttab"; fi
  if grep -qxF "$fs" /etc/fstab; then ok "store: mounted at /srv/store (/etc/fstab)"
  elif grep -qE '[[:space:]]/srv/store[[:space:]]' /etc/fstab; then warn "/etc/fstab has a /srv/store line that is not this one -- not touching it"; return 0
  else run sudo install -d -m 755 /srv/store && printf '%s\n' "$fs" | run sudo tee -a /etc/fstab >/dev/null \
         && run sudo systemctl daemon-reload && did "store: added to /etc/fstab"; fi
  mountpoint -q /srv/store || { run sudo systemctl start srv-store.mount || { warn "store: /srv/store did not mount"; return 0; }; }
  [[ -d /srv/store/$USER ]] || { run sudo install -d -o "$USER" -g "$(id -gn)" -m 700 "/srv/store/$USER" && did "store: /srv/store/$USER made"; }
  for c in $STORE_CACHES; do
    d=/srv/store/$USER/$c
    if [[ $(readlink "$HOME/.cache/$c") == "$d" ]]; then ok "store: ~/.cache/$c is on the store"
    elif [[ -e $HOME/.cache/$c ]]; then warn "store: ~/.cache/$c is still on /home -- move it (the store setup script does)"
    else run mkdir -p "$d" && run ln -s "$d" "$HOME/.cache/$c" && did "store: ~/.cache/$c -> $d"; fi
  done
  return 0
}

# Random-key encrypted swap on SWAP_PARTUUID. See the config comment for why
# PARTUUID. Lines are appended to /etc/crypttab and /etc/fstab, never rewritten:
# both hold this machine's other filesystems.
setup_encrypted_swap() {
  [[ -n $SWAP_PARTUUID ]] || return 0
  local dev=/dev/disk/by-partuuid/$SWAP_PARTUUID
  local ct="swap  PARTUUID=$SWAP_PARTUUID  /dev/urandom  swap,cipher=aes-xts-plain64,size=512,sector-size=4096,nofail"
  local fs="/dev/mapper/swap  none  swap  defaults,pri=10,nofail  0 0"

  # An unreadable file makes every "already there?" grep below say no, and each
  # run would append another copy.
  local f
  for f in /etc/crypttab /etc/fstab; do
    [[ ! -e $f || -r $f ]] || { warn "$f is not readable -- cannot check it, so not adding disk swap"; return 0; }
  done

  if grep -qxF "$ct" /etc/crypttab; then
    ok "encrypted swap already in /etc/crypttab"
  elif grep -qE '^[[:space:]]*swap[[:space:]]' /etc/crypttab; then
    warn "/etc/crypttab already maps a 'swap' that is not this one -- not touching it"
    return 0
  else
    # The safety check. The `swap` option reformats the device at every boot, so
    # a wrong PARTUUID destroys a filesystem. Only a partition that is swap NOW
    # and not in use is accepted. Done once: after the first boot the partition
    # reads as random data, and the crypttab line above is the proof it was ours.
    local fstype mnt
    fstype="$(lsblk -no FSTYPE "$dev" 2>/dev/null || true)"
    mnt="$(lsblk -no MOUNTPOINTS "$dev" 2>/dev/null || true)"
    if [[ ! -b $dev ]]; then
      warn "SWAP_PARTUUID=$SWAP_PARTUUID: no such partition -- no disk swap"
      return 0
    elif [[ $fstype != swap ]]; then
      warn "REFUSING disk swap: $dev is '${fstype:-unformatted}', not swap -- it would be overwritten every boot"
      return 0
    elif [[ -n $mnt ]]; then
      warn "REFUSING disk swap: $dev is in use ($mnt) -- swapoff it first"
      return 0
    fi
    printf '%s\n' "$ct" | run sudo tee -a /etc/crypttab
    did "encrypted swap added to /etc/crypttab ($dev)"
  fi

  if grep -qxF "$fs" /etc/fstab; then
    ok "encrypted swap already in /etc/fstab"
  elif grep -qE '^[[:space:]]*/dev/mapper/swap[[:space:]]' /etc/fstab; then
    warn "/etc/fstab already has a /dev/mapper/swap line that is not this one -- not touching it"
  else
    printf '%s\n' "$fs" | run sudo tee -a /etc/fstab
    did "encrypted swap added to /etc/fstab (pri=10, behind zram)"
  fi

  # Same boot-time gap as manage_tmp_storage: written is not active.
  if [[ -e /dev/mapper/swap ]] && grep -q "^$(realpath /dev/mapper/swap) " /proc/swaps; then
    ok "encrypted swap is active"
  else
    warn "encrypted swap is NOT active yet -- it comes up at the next boot; check: swapon --show"
  fi
}

# MEDIA_DRIVES at /srv/media/<name> (added 2026-10-03 for media-center).
# exFAT and NTFS store no Unix ownership, so the mount options ARE the permissions:
# the login user owns everything (read/write/delete), the group can read but not
# write, and root bypasses the masks. The group is jellyfin where that group exists
# (media-center's fstab lines use it, and pacman -R leaves a package's group behind),
# else the user's own.
# nofail + x-systemd.automount: an absent drive does not hold up boot, and one
# plugged in later mounts when the path is touched.
# udiskie would otherwise mount it first under /run/media/$USER, which is 750 root
# plus an ACL for the user only, so the group cannot read it there; a udev rule
# marks these UUIDs UDISKS_IGNORE. fstab lines are appended, never rewritten, as
# for the encrypted swap.
# An optional 4th field is the PARTUUID of a LUKS2 partition with a DETACHED header
# (station-maintenance media-center 04): a crypttab line opens it as media-<name> at boot
# from /etc/luks-media/<name>.hdr and /etc/cryptsetup-keys.d/media.key. The fstab line is
# unchanged: the filesystem UUID inside is the same, now on /dev/mapper/media-<name>. The
# bootstrap never encrypts a drive; it only writes the line when header and key are there.
# They are backed up, age -p encrypted, in $SECRETS_DIR/luks/<host>.tar.gz.age as volume keys
# plus restore.sh, which rebuilds the headers (steps in $SECRETS_DIR/luks/README).
# FlareSolverr for Jackett (media-center) is the Nomad job infra/nomad/jobs/flaresolverr.nomad.hcl since station-maintenance
# fleet 76: the official container, not the PyInstaller bundle, whose own NSS libraries made Chrome abort (media-center 9).

setup_media_drives() {
  [[ -n $MEDIA_DRIVES ]] || return 0
  [[ -r /etc/fstab ]] || { warn "/etc/fstab is not readable -- media drives not added"; return 0; }
  local gid
  gid="$(getent group jellyfin | cut -d: -f3)"
  [[ -n $gid ]] || gid="$(id -g)"

  local entry name uuid fstype luks ct mp line where rules="# Written by arch-bootstrap (MEDIA_DRIVES). Mounted by fstab, not udisks/udiskie."
  local -a units=()
  for entry in $MEDIA_DRIVES; do
    IFS=: read -r name uuid fstype luks <<< "$entry"
    if [[ -z $name || -z $uuid || -z $fstype || $name == */* ]]; then
      warn "MEDIA_DRIVES entry '$entry' is not name:uuid:fstype[:luks-partuuid] -- skipped"
      continue
    fi
    if [[ -n $luks ]]; then
      ct="media-$name PARTUUID=$luks /etc/cryptsetup-keys.d/media.key luks,header=/etc/luks-media/$name.hdr,nofail"
      if grep -qxF "$ct" /etc/crypttab 2>/dev/null; then
        ok "$name: encrypted, opened at boot (/etc/crypttab)"
      elif grep -qE "^media-${name}[[:space:]]" /etc/crypttab 2>/dev/null; then
        warn "/etc/crypttab already has a media-$name line that is not this one -- not touching it"
      elif ! sudo test -s "/etc/luks-media/$name.hdr" || ! sudo test -s /etc/cryptsetup-keys.d/media.key; then
        warn "$name: LUKS header or key missing -- restore: see $SECRETS_DIR/luks/README"
      else
        printf '%s\n' "$ct" | run sudo tee -a /etc/crypttab
        did "media drive $name added to /etc/crypttab (detached header)"
      fi
    fi
    mp=/srv/media/$name
    line="UUID=$uuid  $mp  $fstype  nofail,x-systemd.automount,x-systemd.device-timeout=10s,uid=$(id -u),gid=$gid,dmask=0027,fmask=0137  0 0"
    rules+=$'\n'"SUBSYSTEM==\"block\", ENV{ID_FS_UUID}==\"$uuid\", ENV{UDISKS_IGNORE}=\"1\""

    if grep -qxF "$line" /etc/fstab; then
      ok "$mp already in /etc/fstab"
    elif grep -qE "^[^#]*[[:space:]]$mp[[:space:]]" /etc/fstab || grep -qE "^[[:space:]]*UUID=$uuid[[:space:]]" /etc/fstab; then
      warn "/etc/fstab already has a line for $mp or UUID=$uuid that is not this one -- not touching it"
      continue
    else
      run sudo install -d -m 755 "$mp"
      printf '%s\n' "$line" | run sudo tee -a /etc/fstab
      did "media drive $name added to /etc/fstab ($mp, $fstype)"
    fi
    units+=("$(systemd-escape -p --suffix=automount "$mp")")

    # Mounted elsewhere already (udiskie got there first): a second mount of the
    # same device would not take these options. Say so rather than unmount it.
    where="$(findmnt -rno TARGET -S "UUID=$uuid" 2>/dev/null | grep -vxF "$mp" || true)"
    [[ -z $where ]] || warn "$name is mounted at $where -- unmount it (udisksctl unmount -b $(findmnt -rno SOURCE -S "UUID=$uuid" | head -1)), then: ls $mp"
  done

  if put_etc_file /etc/udev/rules.d/61-media-drives-udisks-ignore.rules "$rules" "udisks ignores the media drives"; then
    run sudo udevadm control --reload
  fi
  (( ${#units[@]} )) || return 0
  run sudo systemctl daemon-reload
  run sudo systemctl start "${units[@]}"
  ok "media drives on automount: ${units[*]}"
}

# CastIron (CASTIRON_HOSTS / CASTIRON_COMMIT above; station-maintenance media-center 7).
castiron_here() { [[ " $CASTIRON_HOSTS " == *" $(uname -n) "* ]]; }

# Where it listens, space-separated: the IPv4 addresses of the physical NICs (those with /sys/class/net/<if>/device,
# so not tailscale0, docker0, a VPN or a bridge) and then the tailnet's. Fails without both: hardware check H14
# allows the LAN and tailnet addresses only, so castiron's own "auto" (every private address) is never used.
castiron_listen() {
  local d ts; local -a a=()
  for d in /sys/class/net/*/device; do
    [[ -e $d ]] || continue
    d=${d%/device}
    a+=($(ip -4 -o addr show dev "${d##*/}" scope global | awk '{ sub("/.*", "", $4); print $4 }'))
  done
  ts=$(tailscale ip -4 2>/dev/null | head -n1) || true
  (( ${#a[@]} )) && [[ -n $ts ]] || return 1
  echo "${a[*]} $ts"
}

# Build CASTIRON_COMMIT as the login user (rust at the version the repo's mise.toml pins, through rustup), install
# /usr/local/bin/castiron (where packaging/systemd/castiron.service expects it), a `castiron` system user, the repo's
# unit plus a drop-in, and /etc/castiron/castiron.toml; enable it. Restarted only when the binary, config or unit
# changed. Roots, collections and devices are NOT in the config: castiron keeps them in its database, designated
# through its API by Ben (runbook step 1); nothing here designates, imports or plays (the runbook forbids plays
# before the import). catt comes from the AUR (pkglist-aur.txt, media-center only); deno is not installed: only a
# deno plugin needs it and none is enabled.
# castiron's data lives on /home (Ben 2026-11-23: "clean this up. move things to home"; station-maintenance
# media-center 11): / is 32G, and at 4.8G this was the biggest thing on it. A bind mount puts it back at
# /var/lib/castiron, so castiron.toml, castiron-deploy and the castiron user's home keep that path. The copy runs once,
# with castiron stopped; the setup_castiron block after this starts it again.
castiron_data_home() {
  local home=/home/castiron data=/var/lib/castiron
  if put_etc_file /etc/systemd/system/var-lib-castiron.mount "# Written by arch-bootstrap (castiron_data_home; station-maintenance media-center 11).
[Unit]
Description=castiron's data, kept on /home
RequiresMountsFor=/home

[Mount]
What=$home
Where=$data
Type=none
Options=bind

[Install]
WantedBy=local-fs.target" "castiron data: bind mount from $home"; then
    run sudo systemctl daemon-reload
  fi
  if mountpoint -q "$data"; then ok "castiron data on $home (bind-mounted at $data)"; return 0; fi
  (( DRY_RUN )) && { info "(dry run) would move $data to $home and bind-mount it back"; return 0; }
  if [[ ! -d $home ]]; then
    run sudo systemctl stop castiron
    if ! { run sudo rsync -aHAX "$data/" "$home.new/" && run sudo mv "$home.new" "$home"; }; then
      run sudo rm -rf "$home.new"; warn "castiron data: the copy to $home failed; left on /"; return 0
    fi
    run sudo mv "$data" "$data.moved" && run sudo install -d -m 750 -o castiron -g castiron "$data"
  fi
  if run sudo systemctl enable --now var-lib-castiron.mount && mountpoint -q "$data"; then
    [[ -d $data.moved ]] && run sudo rm -rf "$data.moved"
    did "castiron data moved to $home, bind-mounted at $data"
  else
    warn "castiron data: the bind mount failed; castiron reads the empty $data until fixed (data in $home, old copy $data.moved)"
  fi
  return 0
}

# castiron first on the disks (Ben 2026-12-24: "give castiron priority access to the drives"; fleet-control fleet 39).
# The media disks run bfq, which splits a busy disk by cgroup weight, parent first: system.slice vs user.slice (deluged,
# slskd, media-pipeline: on 12-24 their seeks held seagate2 at 100 % and castiron's startup sweep there took 40-600 s).
# So user.slice drops to 25 (system.slice gets 80 % of a contended disk) and castiron to bfq 1000 inside system.slice:
# systemd maps IOWeight 1-100-10000 onto bfq's 1-100-1000 (IOWeight=1000 was bfq 181, seen 12-24), so 10000.
# Weights only matter under contention: an idle disk is still all Deluge's. A weight needs a daemon-reload, no restart.
castiron_io_first() {
  local c=0
  put_etc_file /etc/systemd/system/castiron.service.d/40-io-first.conf \
"# Written by arch-bootstrap (castiron_io_first). Edit bootstrap.sh, not this file.
[Service]
IOWeight=10000" "castiron: I/O weight 10000 (bfq 1000)" && c=1
  put_etc_file /etc/systemd/system/user.slice.d/40-castiron-first.conf \
"# Written by arch-bootstrap (castiron_io_first): user sessions (torrents, media-pipeline) yield the disks to castiron.
[Slice]
IOWeight=25" "user.slice: I/O weight 25, castiron first" && c=1
  (( c )) && { run sudo systemctl daemon-reload || warn "daemon-reload failed -- castiron's I/O weight applies at the next boot"; }
  return 0
}

# castiron writes into video and music folders only (Ben 2026-12-17, castiron decide "16.6": subtitle fetch puts .srt
# next to the video; Ben 2026-12-30, castiron decide "music names": album folder renames, story 1.45). The sandbox opens
# every media root (the /srv/media mounts in fstab) and keeps the other folders read-only: castiron is in jellyfin, so
# for those the sandbox is the only guard.
# A new video collection needs nothing here; a new non-video folder name goes in ro_dirs.
# Unix side: an ACL entry for castiron (plus a default one, so new subfolders inherit it) on each of those folders.
# Folders moved in with mv keep their own ACL, so each run adds it wherever it is missing.
# Returns 0 when the drop-in changed (castiron restarts to load it).
castiron_media_write() {
  local roots r top d rw="" ro="" ro_dirs="audiobooks books ebooks Comics downloads _tosort lost+found" n changed=1
  roots=$(findmnt --fstab -rno TARGET | grep '^/srv/media/' || true)
  [[ -n $roots ]] || return 1
  for r in $roots; do
    rw+=" -$r"
    for d in $ro_dirs; do ro+=" -$r/$d"; done
  done
  # "-": a drive that is absent does not stop castiron starting.
  put_etc_file /etc/systemd/system/castiron.service.d/30-media-write.conf \
"# Written by arch-bootstrap (castiron_media_write; castiron story 16.6). Edit bootstrap.sh, not this file.
[Service]
ReadWritePaths=${rw# }
ReadOnlyPaths=${ro# }" "castiron sandbox: video and music folders writable, the rest read-only" || changed=0
  for r in $roots; do
    mountpoint -q "$r" || { warn "castiron: $r is not mounted -- its folders' ACLs not checked"; continue; }
    local tops=() lacks='getfacl -pc "$1" 2>/dev/null | grep -q "^default:user:castiron:rwx"'
    for top in "$r"/*/; do
      top=${top%/}; [[ " $ro_dirs " == *" ${top##*/} "* ]] || tops+=("$top")
    done
    (( ${#tops[@]} )) || continue
    # counted in one batch (music alone is ~7000 folders); the one-by-one search below only runs when some lack it
    n=$(( $(find "${tops[@]}" -type d -printf . | wc -c) - $(find "${tops[@]}" -type d -print0 | xargs -0 -r getfacl -pc 2>/dev/null | grep -c "^default:user:castiron:rwx") )) || true
    (( n )) || { ok "castiron may write in $r's ${#tops[@]} video and music folders"; continue; }
    find "${tops[@]}" -type d ! -exec sh -c "$lacks" _ {} \; -print0 | run sudo xargs -0 -r setfacl -m u:castiron:rwx,d:u:castiron:rwx \
      && did "castiron may write in $r's video and music folders ($n folders given the ACL)" || warn "castiron: ACL on $r's folders failed"
  done
  return $(( ! changed ))
}

setup_castiron() {
  castiron_here || return 0
  local src=$HOME/.local/share/castiron-src pin=$CASTIRON_COMMIT bin=/usr/local/bin/castiron changed=0 listen rust b
  if ! listen=$(castiron_listen); then
    warn "castiron: needs a LAN and a tailnet IPv4 address, has neither or one -- not set up (tailscale up?)"; return 0
  fi
  # The deployer itself comes from here since 2026-11-16 (tools/castiron-deploy; it was a one-off $OPS install of
  # 2026-11-07/08). Only replaced, never first installed: its sudoers line is still Ben's setup script's
  # (station-maintenance fleet 39).
  if [[ -x /usr/local/sbin/castiron-deploy ]] && ! cmp -s "$SCRIPT_DIR/tools/castiron-deploy" /usr/local/sbin/castiron-deploy; then
    run sudo install -m 755 "$SCRIPT_DIR/tools/castiron-deploy" /usr/local/sbin/castiron-deploy \
      && did "castiron-deploy updated from tools/castiron-deploy" || warn "castiron-deploy: could not update"
  fi
  # Once castiron's own deployer is installed, it owns the binary: every commit merged to castiron's staging runs here
  # (owner decision 2026-11-06; /usr/local/sbin/castiron-deploy, log /var/log/castiron-deploy.log). The pin is only the
  # first install. The 2026-11-07 16:14 fpush built the pin c0fdb46 and installed it over the deployed 207c4a9, nine
  # commits back (media-center 7). The user, unit, config and service below stay managed here.
  local deployed=""
  if [[ -x /usr/local/sbin/castiron-deploy && -x $bin ]]; then
    deployed=$(sed -n 's/^[^ ]* deployed \([0-9a-f]\{40\}\) .*/\1/p' /var/log/castiron-deploy.log 2>/dev/null | tail -1)
    ok "castiron binary is castiron-deploy's (last deployed ${deployed:0:7}${deployed:+, }not the pin ${pin:0:7}) -- left as is"
  elif (( DRY_RUN )) && [[ $(git -C "$src" rev-parse HEAD 2>/dev/null) != "$pin" ]]; then
    info "(dry run) would clone/fetch castiron into $src, build ${pin:0:7} and install it at $bin"
    did "castiron ${pin:0:7} built and installed"
  elif (( ! DRY_RUN )); then
    [[ -d $src/.git ]] || run git clone -q git@github-castiron:Benjmhart/castiron.git "$src" \
      || { warn "castiron: clone failed (deploy key, Host github-castiron in ~/.ssh/config) -- not set up"; return 0; }
    if [[ $(git -C "$src" rev-parse HEAD) != "$pin" ]]; then
      { run git -C "$src" fetch -q origin && run git -C "$src" checkout -q --detach "$pin"; } \
        || { warn "castiron: cannot check out ${pin:0:7} -- not set up"; return 0; }
    fi
    rust=$(sed -n 's/^rust = { version = "\([0-9.]*\)".*/\1/p' "$src/mise.toml")
    [[ -n $rust ]] || { warn "castiron: no rust version in mise.toml at ${pin:0:7} -- not built"; return 0; }
    # cargo rebuilds only what changed, so an unmoved pin costs a second here.
    { rustup toolchain list | grep -q "^$rust-" || run rustup toolchain install "$rust" --profile minimal; } \
      && ( cd "$src" && run rustup run "$rust" cargo build -q --release --locked -p castiron ) \
      || { warn "castiron: build of ${pin:0:7} failed -- service left as it was"; return 0; }
  fi
  if [[ ! -x /usr/local/sbin/castiron-deploy && -x $src/target/release/castiron && $(git -C "$src" rev-parse HEAD 2>/dev/null) == "$pin" ]] \
     && ! cmp -s "$src/target/release/castiron" "$bin"; then
    run sudo install -m 755 "$src/target/release/castiron" "$bin" && did "castiron ${pin:0:7} installed at $bin" && changed=1
  fi

  put_etc_file /etc/sysusers.d/castiron.conf 'u castiron - "CastIron media server" /var/lib/castiron' "castiron system user" || true
  getent passwd castiron >/dev/null || { run sudo systemd-sysusers /etc/sysusers.d/castiron.conf && did "castiron system user created"; }

  if git -C "$src" cat-file -e "$pin:packaging/systemd/castiron.service" 2>/dev/null; then
    put_etc_file /etc/systemd/system/castiron.service "$(git -C "$src" show "$pin:packaging/systemd/castiron.service")" \
      "castiron unit (from ${pin:0:7})" && changed=1
  else
    info "(dry run) would install castiron's unit from ${pin:0:7} at /etc/systemd/system/castiron.service"
  fi
  # The tailnet address appears seconds after tailscaled starts (see harden_sshd), so wait for every listen address
  # rather than fail to bind at boot. The data dir holds the token hashes and everyone's history: not world-readable.
  put_etc_file /etc/systemd/system/castiron.service.d/10-arch-bootstrap.conf \
"# Written by arch-bootstrap (setup_castiron; station-maintenance media-center 7). Edit bootstrap.sh, not this file.
[Unit]
After=tailscaled.service
Wants=tailscaled.service
# its data is bind-mounted from /home (castiron_data_home)
RequiresMountsFor=/var/lib/castiron

[Service]
StateDirectoryMode=0750
ExecStartPre=/usr/bin/timeout 60 /bin/sh -c 'for a in $listen; do until ip -o addr show | grep -qF \" \$\$a/\"; do sleep 1; done; done'" \
    "castiron: boot ordering after the tailnet" && changed=1
  castiron_media_write && changed=1
  castiron_io_first

  local cfg="# Written by arch-bootstrap (setup_castiron; station-maintenance media-center 7). Edit bootstrap.sh, not this file.
# Roots, collections, devices and profiles are not configured here: castiron keeps them in its database (its API).
[server]
# LAN and tailnet only (castiron hardware check H14); not loopback, so the CLI here needs --server http://${listen%% *}:8420
listen = [$(printf '"%s", ' $listen | sed 's/, $//')]
port = 8420

[auth]
# Open reads on the LAN and tailnet (castiron decide Q20, Ben 2026-12-17: no token on the LAN; off-LAN users get one by
# QR, castiron Epic 20). \"token\" (2111dbd) gave the TV receiver's browse screens 401: web/receiver sends none until
# story 8.11. Back to \"token\" only with a public listener (castiron refuses one with open reads) or Funnel.
reads = \"open\"

[paths]
data_dir = \"/var/lib/castiron\"

[binaries]"
  for b in ffmpeg ffprobe catt mpv ssh; do
    [[ -x /usr/bin/$b ]] || warn "castiron: /usr/bin/$b is missing (ffmpeg/ffprobe: the service will not start; others: that backend fails)"
    cfg+=$'\n'"$b = \"/usr/bin/$b\""
  done
  put_etc_file /etc/castiron/castiron.toml "$cfg" "castiron config (listen: $listen)" && changed=1
  castiron_data_home

  if (( changed )); then run sudo systemctl daemon-reload; fi
  local started=0
  if ! systemctl is-enabled --quiet castiron 2>/dev/null; then
    run sudo systemctl enable --now castiron && did "castiron enabled and started"; started=1
  elif ! systemctl is-active --quiet castiron; then
    run sudo systemctl restart castiron && did "castiron restarted"; started=1
  elif (( changed )); then
    # Never restart under a viewer (castiron owner rule, as tools/castiron-deploy's busy()): when something is playing,
    # a transient unit restarts castiron once nothing is (10 s poll, 12 h cap), and this fpush goes on.
    local a=${listen%% *} busy
    busy="$bin --server http://$a:8420 --token-file $HOME/.castiron-token --json playback list 2>/dev/null | grep -Eq '\"state\":\"(starting|playing|paused)\"'"
    if [[ -r $HOME/.castiron-token ]] && bash -c "$busy"; then
      run sudo systemd-run --unit=castiron-restart-when-idle --collect /bin/bash -c \
        "w=0; while $busy && (( w < 43200 )); do sleep 10; w=\$((w + 10)); done; systemctl restart castiron" \
        && warn "castiron: something is playing -- restart deferred until idle (castiron-restart-when-idle.service)"
    else
      run sudo systemctl restart castiron && did "castiron restarted"; started=1
    fi
  else
    ok "castiron ${pin:0:7} running (listen: $listen)"
  fi
  # Type=exec: "active" at once, but castiron sweeps every root before it listens (15 s on media-center, 2026-11-07). The
  # 16:14 fpush's verify ran inside that window and failed both API checks on a healthy server. Wait for the API here.
  if (( started && ! DRY_RUN )); then
    local a=${listen%% *} t0=$SECONDS
    if timeout 120 bash -c "until curl -fsS -m 2 http://$a:8420/api/v1/health >/dev/null 2>&1; do sleep 1; done"; then
      ok "castiron answering on $a:8420 after $(( SECONDS - t0 ))s"
    else
      warn "castiron did not answer on $a:8420 within 120 s -- see: journalctl -u castiron"
    fi
  fi
  return 0
}

# ananicy-cpp (Ben 2026-12-05, station-maintenance fleet 66): agents' builds and Docker run at low CPU and I/O priority,
# so the desktop stays responsive under them. Our own short rule set, not CachyOS's (cachyos-ananicy-rules 1.1.50, read
# 2026-12-05): its 30k rules name no compiler or linker, and they put every `node` (agents' tests, dev servers) at
# SCHED_IDLE. nice 10 + idle-ish I/O, never SCHED_IDLE: a build still runs while anything else does, only behind it.
# Names are the process's comm (15 characters: build-script-build is "build-script-b").
# AdGuard Home (Ben 2026-12-05, station-maintenance fleet 66; profile media-center): DNS ad and tracker blocking for
# every device at home, once the router hands out this host's LAN address as DNS. adguardhome/AdGuardHome.yaml is
# SEEDED here only when there is no config: AdGuard Home owns the file after that (its UI, on 127.0.0.1:3000 only, no
# login: ssh -L 3000:127.0.0.1:3000 media-center). It listens on this host's LAN and tailnet addresses, filled in at
# seeding: systemd-resolved holds 127.0.0.53:53, so 0.0.0.0 fails (tried 2026-12-05). Started only after seeding: a first
# start without a config opens the setup wizard to whoever reaches :3000. A changed address is reported, not rewritten.
# OpenSnitch (PROFILES opensnitch; station-maintenance beast-arch 162, Ben 2026-12-16). opensnitch/rules/ allows what was
# seen and expected in two weeks of learning mode; anything else asks Ben, and is blocked if he does not answer (2026-12-28).
# - FlushConnsOnStart=false: the packaged true drops every open connection (agents' streams, ssh) when opensnitchd starts.
# - The packaged DefaultAction is allow and QueueBypass true (traffic flows if the daemon dies): kept.
# - An unanswered prompt blocks that program for 5 minutes, not longer: the same setting (default_duration) also fills the
#   duration box when Ben answers himself, so a lasting yes means picking "forever". While one prompt is open, opensnitchd
#   drops every other unmatched connection without logging it.
# - With no UI running, opensnitchd falls back to its own DefaultAction: allow. So the UI is a unit that restarts (dotfiles).
opensnitch_ui_asks() {   # <settings.conf>: pop-ups on, no answer = blocked for 5 min, UI restarted as its unit
  local kv
  [[ $(systemctl --user show -p LoadState --value opensnitch-ui.service) == loaded ]] || systemctl --user daemon-reload
  [[ $(systemctl --user show -p LoadState --value opensnitch-ui.service) == loaded ]] || return 1
  systemctl --user stop opensnitch-ui.service; pkill -u "$(id -u)" -x opensnitch-ui; sleep 1   # it writes its settings as it runs
  for kv in default_action=0 default_duration=2 default_timeout=30 disable_popups=false; do
    if grep -q "^${kv%=*}=" "$1"; then sed -i "s/^${kv%=*}=.*/$kv/" "$1"; else sed -i "/^\[global\]/a $kv" "$1"; fi
  done
  systemctl --user start opensnitch-ui.service; sleep 5
  systemctl --user is-active --quiet opensnitch-ui.service
}
setup_opensnitch() {
  pacman -Qq opensnitch >/dev/null 2>&1 || return 0
  local f=/etc/opensnitchd/default-config.json tmp ui="$HOME/.config/opensnitch/settings.conf"
  if ! sudo jq -e '.Internal.FlushConnsOnStart == false' "$f" >/dev/null 2>&1; then
    tmp=$(mktemp)
    if sudo jq '.Internal.FlushConnsOnStart = false' "$f" >"$tmp" && [[ -s $tmp ]]; then
      run sudo install -m 644 "$tmp" "$f" && did "opensnitch: FlushConnsOnStart off ($f)"
    else warn "opensnitch: could not edit $f"; fi
    rm -f "$tmp"
  else ok "opensnitch: FlushConnsOnStart already off"; fi
  if [[ ! -e $ui ]]; then
    if (( ! DRY_RUN )); then
      mkdir -p "${ui%/*}" && printf '[global]\ndefault_action=0\ndefault_duration=2\ndefault_timeout=30\ndisable_popups=false\n' >"$ui"
    fi
    did "opensnitch: UI seeded (asks; no answer blocks for 5 min: $ui)"
  fi
  # The UI's connection log defaults to an in-memory database: learning mode's record vanished at every restart (found
  # 2026-12-18, beast-arch 162). On disk instead, 30 days kept. Added once when the file has no database section yet.
  if [[ -e $ui ]] && ! grep -q '^\[database\]' "$ui"; then
    if (( ! DRY_RUN )); then
      mkdir -p "$HOME/.local/share/opensnitch"
      printf '\n[database]\ntype=1\nfile=%s\npurge_oldest=true\nmax_days=30\n' "$HOME/.local/share/opensnitch/opensnitch.sqlite3" >>"$ui"
    fi
    did "opensnitch: UI keeps its connection log on disk, 30 days ($ui)"
  fi
  # No notifications (Ben 2026-12-19, fleet-control: "the opensnitch alerts are very annoying"): with pop-ups off,
  # opensnitch-ui 1.7 raises an "allow action applied" notification for every new connection instead. The log and the
  # weekly review stay; only the notifications go.
  if [[ -e $ui ]] && ! grep -q '^\[notifications\]' "$ui"; then
    (( DRY_RUN )) || printf '\n[notifications]\nenabled=false\n' >>"$ui"
    did "opensnitch: UI notifications off ($ui; restart opensnitch-ui to apply)"
  fi
  # 2 days, not 30: the log grew 440 MB a day on beast-arch (2026-12-19). chores/opensnitch-review keeps what each program
  # reached in a small file of its own, daily, so the UI's database is only the raw feed.
  if [[ -e $ui ]] && grep -q '^max_days=30$' "$ui"; then
    (( DRY_RUN )) || sed -i 's/^max_days=30$/max_days=2/' "$ui"
    did "opensnitch: UI log kept 2 days ($ui; restart opensnitch-ui to apply)"
  fi
  # Rules: allow needs precedence (1.7 walks them by name and returns the first match that denies or has precedence, else
  # the LAST match). A rule file no longer wanted goes in `retired` (deleted).
  local r retired="000-learning-allow-all.json" learn=/etc/opensnitchd/rules/999-learning-allow-all.json lost=""
  # A changed rule is written in place (cp), never replaced (install, put_etc_file): 1.7.2 answers a file's removal by
  # deleting that rule's file BY NAME, the new one with it. On 2026-12-31 four of six changed rules went that way, the
  # allow-all after them, and browsers, python and curl were blocked on beast-arch, CI included.
  for r in "$SCRIPT_DIR"/opensnitch/rules/*.json; do
    if [[ -e /etc/opensnitchd/rules/${r##*/} ]] && ! cmp -s "$r" "/etc/opensnitchd/rules/${r##*/}"; then
      run sudo cp "$r" "/etc/opensnitchd/rules/${r##*/}" && did "opensnitch rule ${r##*/} updated"
    else put_etc_file "/etc/opensnitchd/rules/${r##*/}" "$(<"$r")" "opensnitch rule ${r##*/}" || true; fi
  done
  (( DRY_RUN )) || sleep 2   # let opensnitchd react before looking
  for r in "$SCRIPT_DIR"/opensnitch/rules/*.json; do
    (( DRY_RUN )) || [[ -e /etc/opensnitchd/rules/${r##*/} ]] || lost+=" ${r##*/}"
  done
  [[ -z $lost ]] || attention "opensnitch: rules missing after the update:$lost -- what they allow is asked about, then blocked"
  for r in $retired; do
    if [[ -e /etc/opensnitchd/rules/$r ]]; then run sudo rm -f "/etc/opensnitchd/rules/$r" && did "opensnitch: retired rule $r removed"; fi
  done
  # The switch, once, while learning mode's allow-all is still there; after it, the UI's settings are Ben's. The UI hands
  # opensnitchd its default action only when it connects, so it restarts BEFORE the allow-all goes.
  if [[ -e $learn ]]; then
    if (( DRY_RUN )); then did "opensnitch: would ask from now on (learning mode ends)"
    elif [[ -n $lost ]]; then warn "opensnitch: still in learning mode until every rule is in place"
    elif opensnitch_ui_asks "$ui"; then
      run sudo rm -f "$learn" && did "opensnitch: learning mode is over: a new kind of connection asks you, and is blocked for 5 min without an answer"
    else warn "opensnitch: the UI did not restart as opensnitch-ui.service -- still in learning mode, the next run tries again"; fi
  fi
  if ! systemctl is-enabled --quiet opensnitchd 2>/dev/null; then
    run sudo systemctl enable --now opensnitchd && did "opensnitchd enabled and started"
  else ok "opensnitchd already enabled"; fi
}

# The credentials proxy (fleet-control fleet 86; Ben 2026-12-31 "Prototype a small one"): nono as a service under its own
# user puts the DeepSeek key into requests, so agents never hold it. Off until root puts the key in /etc/cred-proxy/deepseek.
# Its nono is root's own copy: ~/.local/bin/nono can be replaced by anything running as ben.
setup_cred_proxy() {
  case $HOSTNAME_SHORT in beast-arch|media-center) ;; *) return 0 ;; esac
  local bin=/usr/local/lib/cred-proxy/nono token=$HOME/.config/cred-proxy/token changed=0 tmp
  if [[ $("$bin" --version 2>/dev/null) != "nono $NONO_VER" ]]; then
    if (( DRY_RUN )); then info "(dry run) would install nono $NONO_VER for the credentials proxy"
    else
      tmp=$(mktemp -d)
      if fetch_nono "$tmp" && run sudo install -D -o root -g root -m755 "$tmp/nono" "$bin"; then did "nono $NONO_VER for the credentials proxy"; changed=1
      else warn "credentials proxy: nono $NONO_VER not installed (download or checksum)"; rm -rf "$tmp"; return 0; fi
      rm -rf "$tmp"
    fi
  fi
  if (( ! DRY_RUN )); then
    [[ -s $token ]] || ( umask 077; mkdir -p "${token%/*}"; od -An -N24 -tx1 /dev/urandom | tr -d ' \n' > "$token" )
    if ! sudo cmp -s "$token" /etc/cred-proxy/token; then
      run sudo install -d -m700 /etc/cred-proxy && run sudo install -m600 "$token" /etc/cred-proxy/token && did "credentials proxy: its token" && changed=1
    fi
  fi
  put_etc_file /etc/cred-proxy.json "$(<"$SCRIPT_DIR/cred-proxy/profile.json")" "credentials proxy: services" && changed=1
  put_etc_file /etc/systemd/system/cred-proxy.service "$(<"$SCRIPT_DIR/cred-proxy/cred-proxy.service")" "credentials proxy unit" && changed=1
  (( changed )) && run sudo systemctl daemon-reload
  systemctl is-enabled --quiet cred-proxy.service 2>/dev/null || run sudo systemctl enable cred-proxy.service
  if (( DRY_RUN )); then return 0; fi
  if ! sudo test -s /etc/cred-proxy/deepseek; then info "credentials proxy: no key yet, so it stays off (/etc/cred-proxy/deepseek)"; return 0; fi
  if (( changed )) || ! systemctl is-active --quiet cred-proxy.service; then run sudo systemctl restart cred-proxy.service; fi
  systemctl is-active --quiet cred-proxy.service && ok "credentials proxy running" || warn "credentials proxy is not running"
}

setup_adguardhome() {
  pacman -Qq adguardhome >/dev/null 2>&1 || return 0
  local d=/var/lib/adguardhome f=/var/lib/adguardhome/AdGuardHome.yaml dev lan ts tmp
  dev=$(ip route show default | awk '{print $5; exit}') || true
  lan=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{print $4; exit}') || true; lan=${lan%/*}
  ts=$(tailscale ip -4 2>/dev/null | head -1) || true
  [[ -n $lan && -n $ts ]] || { warn "adguardhome: no LAN ($dev) or tailnet address yet -- not set up"; return 0; }
  # DNS_VIP (setup_dns_vip) is bound too, before keepalived brings it here: ip_nonlocal_bind allows that.
  local bind="    - $lan"$'\n'"    - $ts"
  [[ -n ${DNS_VIP_PRIORITY:-} && -n ${DNS_VIP:-} ]] && bind+=$'\n'"    - $DNS_VIP"
  put_etc_file /etc/systemd/system/adguardhome.service.d/10-arch-bootstrap.conf '# Written by arch-bootstrap (setup_adguardhome).
# It binds the tailnet address, which exists only once tailscaled is up: wait for it, and retry a failed bind.
[Unit]
Wants=tailscaled.service
After=tailscaled.service
[Service]
Restart=on-failure
RestartSec=10' "adguardhome: after tailscaled, restart on failure" && run sudo systemctl daemon-reload
  if ! sudo test -f "$f"; then
    tmp=$(mktemp)
    awk -v b="$bind" '$0 == "@BIND@" { print b; next } { print }' "$SCRIPT_DIR/adguardhome/AdGuardHome.yaml" >"$tmp"
    if ! /usr/bin/adguardhome --check-config --no-permcheck -c "$tmp" -w "$(dirname "$tmp")" >/dev/null 2>&1; then
      rm -f "$tmp"; warn "adguardhome: the seeded config fails --check-config -- not set up"; return 0
    fi
    run sudo install -d -o adguardhome -g adguardhome -m 750 "$d" \
      && run sudo install -o adguardhome -g adguardhome -m 600 "$tmp" "$f" && did "adguardhome: config seeded ($lan, $ts)"
    rm -f "$tmp"
  elif ! sudo grep -qx -- "    - $lan" "$f" || ! sudo grep -qx -- "    - $ts" "$f"; then
    warn "adguardhome: bind_hosts in $f are not this host's addresses now ($lan, $ts): edit them, then restart it"
  fi
  # A config seeded before DNS_VIP (media-center, 2026-12-06): add it under the LAN address.
  if [[ -n ${DNS_VIP_PRIORITY:-} && -n ${DNS_VIP:-} ]] && sudo grep -qx -- "    - $lan" "$f" && ! sudo grep -qx -- "    - $DNS_VIP" "$f"; then
    run sudo sed -i "s/^    - ${lan//./\\.}\$/&\\n    - $DNS_VIP/" "$f" && did "adguardhome: also binds $DNS_VIP" \
      && { ! systemctl is-active --quiet adguardhome || run sudo systemctl restart adguardhome; }
  fi
  # Containers ask from 172.16.0.0/12 when this host itself holds DNS_VIP (elsewhere docker masquerades them): AdGuard Home
  # drops a client not in allowed_clients without a word, so beast-arch's containers had no DNS (fleet 39, 2026-12-30).
  # An empty list allows everyone: left alone.
  local acl; acl=$(sudo sed -n '/^  allowed_clients:$/,/^  [a-z]/p' "$f") || true
  if grep -qx -- '    - 100.64.0.0/10' <<<"$acl" && ! grep -qx -- '    - 172.16.0.0/12' <<<"$acl"; then
    run sudo sed -i '/^  allowed_clients:$/,/^  [a-z]/s|^    - 100\.64\.0\.0/10$|&\n    - 172.16.0.0/12|' "$f" && did "adguardhome: answers this host's containers" \
      && { ! systemctl is-active --quiet adguardhome || run sudo systemctl restart adguardhome; }
  fi
  if ! systemctl is-enabled --quiet adguardhome || ! systemctl is-active --quiet adguardhome; then
    run sudo systemctl enable --now adguardhome && did "adguardhome enabled and started"
  else ok "adguardhome running"; fi
  return 0
}

# The home network's DNS on a floating address (station-maintenance fleet 66, Ben 2026-12-08): the router can hand out
# only one DNS server, so DNS_VIP moves between the "dns" profile hosts. keepalived (VRRP, router id 53) gives it to the
# highest DNS_VIP_PRIORITY whose AdGuard Home is active; a gratuitous ARP moves the house over in a few seconds, and the
# first host takes it back when it returns. AdGuard binds DNS_VIP on every holder (ip_nonlocal_bind), so it answers the
# moment the address arrives. The firewall lets VRRP in from the home network (setup_firewall).
# A host whose AdGuard gets no answers from its upstreams gives the address up (adguardhome/dns-probe; media-center,
# 2026-12-31 14:35: no upstream for 2 min, the house had no DNS, and beast-arch's AdGuard worked all along). That check
# only lowers the priority, by more than the widest gap (150 to 50): if every host fails (the internet is out), the order
# stays and one still holds the address. Slow to come back (6 good probes), so a shaky link does not move the house to and fro.
# ponytail: each holder's AdGuard config drifts on its own (seeded alike; UI changes stay on one host). A sync if it bites.
# Adverts go by unicast between DNS_VIP_HOSTS (2026-12-29, station-maintenance surfboard 14): wifi sends multicast without
# retries, and after a 04:00 reconnect surfboard missed most of them and took the address ~600 times an hour. The LAN
# addresses are DHCP but have not moved since 2026-12-01. A host not in the list gets no keepalived: it hears no advert and
# takes the address beside the real holder (beast-arch, left out at first: two holders 2026-12-29 21:44 to 12-30, and the
# containers on it had no DNS after a reboot).
DNS_VIP_HOSTS="${DNS_VIP_HOSTS:-192.168.1.90 192.168.1.74 192.168.1.88}"   # media-center, beast-arch, surfboard
setup_dns_vip() {
  [[ -n ${DNS_VIP_PRIORITY:-} && -n ${DNS_VIP:-} ]] || return 0
  pacman -Qq keepalived adguardhome >/dev/null 2>&1 || { warn "dns: keepalived or adguardhome not installed (pkglist-profile-dns.txt)"; return 0; }
  local dev changed=0 h lan="" peers="" unicast=""
  dev=$(ip route show default | awk '{print $5; exit}') || true
  [[ -n $dev ]] || { warn "dns: no default route -- keepalived not set up"; return 0; }
  for h in $DNS_VIP_HOSTS; do
    if ip -4 -o addr show dev "$dev" | grep -qF " $h/"; then lan=$h; else peers+="    $h"$'\n'; fi
  done
  if [[ -n $lan && -n $peers ]]; then unicast=$'\n'"  unicast_src_ip $lan"$'\n'"  unicast_peer {"$'\n'"$peers  }"
  else
    warn "dns: this host's address on $dev is not in DNS_VIP_HOSTS ($DNS_VIP_HOSTS): keepalived off, or two hosts hold $DNS_VIP"
    run sudo systemctl disable --now keepalived
    return 0
  fi
  put_etc_file /etc/sysctl.d/60-dns-vip.conf '# Written by arch-bootstrap (setup_dns_vip): AdGuard Home binds DNS_VIP before keepalived brings it here.
net.ipv4.ip_nonlocal_bind = 1' "dns: nonlocal bind for DNS_VIP" && run sudo sysctl -q -p /etc/sysctl.d/60-dns-vip.conf
  put_etc_file /usr/local/lib/arch-bootstrap/dns-probe "$(<"$SCRIPT_DIR/adguardhome/dns-probe")" "dns: the upstream check" || true
  put_etc_file /etc/keepalived/keepalived.conf "# Written by arch-bootstrap (setup_dns_vip). Edit bootstrap.sh / bootstrap.conf, not this file.
global_defs {
  enable_script_security
  script_user root
}
vrrp_script adguard {
  script \"/usr/bin/systemctl is-active --quiet adguardhome\"
  interval 5
  fall 2
  rise 2
}
vrrp_script upstream {
  script \"/usr/bin/python3 -I /usr/local/lib/arch-bootstrap/dns-probe $lan\"
  interval 10
  timeout 6
  fall 2
  rise 6
  weight -110
}
vrrp_instance DNS {
  state BACKUP
  interface $dev
  virtual_router_id 53
  priority $DNS_VIP_PRIORITY
  advert_int 1$unicast
  virtual_ipaddress {
    $DNS_VIP/24
  }
  track_script {
    adguard
    upstream
  }
}" "dns: keepalived holds $DNS_VIP at priority $DNS_VIP_PRIORITY on $dev" && changed=1
  if ! systemctl is-enabled --quiet keepalived || ! systemctl is-active --quiet keepalived; then
    run sudo systemctl enable --now keepalived && did "keepalived enabled and started"
  elif (( changed )); then
    run sudo systemctl reload keepalived && did "keepalived reloaded"
  else ok "keepalived running"; fi
  return 0
}

configure_ananicy() {
  pacman -Qq ananicy-cpp >/dev/null 2>&1 || return 0
  local changed=0 rules="" n
  put_etc_file /etc/ananicy.d/ananicy.conf '# Written by arch-bootstrap (configure_ananicy, station-maintenance fleet 66). Not edited by hand.
check_freq = 15
cgroup_load = false
type_load = true
rule_load = true
apply_nice = true
apply_latnice = false
apply_ionice = true
apply_sched = false
apply_oom_score_adj = false
apply_cgroup = false
loglevel = warn
log_applied_rule = false
cgroup_realtime_workaround = false' "ananicy-cpp: config" && changed=1
  put_etc_file /etc/ananicy.d/fleet.types '{ "type": "FleetBuild", "nice": 10, "ioclass": "best-effort", "ionice": 7 }' \
    "ananicy-cpp: the FleetBuild type" && changed=1
  for n in rustc cargo build-script-b cc1 cc1plus cc as ld ld.bfd ld.gold ld.lld ld.mold mold clang clang++ lld \
           sccache make ninja cmake go dockerd containerd containerd-shim; do
    rules+="{ \"name\": \"$n\", \"type\": \"FleetBuild\" }"$'\n'
  done
  put_etc_file /etc/ananicy.d/fleet.rules "${rules%$'\n'}" "ananicy-cpp: builds and Docker at low priority" && changed=1
  if (( changed )) && systemctl is-active --quiet ananicy-cpp; then run sudo systemctl restart ananicy-cpp; fi
  return 0
}

configure_earlyoom() {
  [[ -n $EARLYOOM_ARGS ]] || return 0
  pacman -Qq earlyoom >/dev/null 2>&1 || return 0
  [[ -z ${PKG_EXCLUDED[earlyoom]:-} ]] || return 0
  if [[ $EARLYOOM_ARGS == *'"'* ]]; then
    warn "EARLYOOM_ARGS contains a double quote -- use single quotes inside it; not written"
    return 0
  fi
  # systemd splits $EARLYOOM_ARGS and honours single quotes, so --avoid/--prefer
  # regexes survive as one argument each (checked against `ps` on beast-arch).
  if put_etc_file /etc/default/earlyoom \
"# Written by arch-bootstrap. Edit EARLYOOM_ARGS in bootstrap.conf, not this file.
EARLYOOM_ARGS=\"$EARLYOOM_ARGS\"" "earlyoom thresholds"; then
    systemctl is-active --quiet earlyoom && run sudo systemctl restart earlyoom
  fi
  return 0
}

# smartd (station-maintenance fleet 17): every disk it can read, with -n standby so a spun-down disk (media-center's USB
# drives) is skipped rather than woken every 30 minutes. It logs to the journal; chores/fleet-health on micro reports
# any warning from the last day. No mail: the fleet has no mailer. A retired disk (failing, kept unmounted, data left
# on it) is skipped by its /dev/disk/by-id name (fleet 39). Self-tests (beast-arch 2026-12-10, after surfboard's games HDD
# went 8 -> 1448 pending sectors unseen between reads, and a read error on media-center's old sde): short daily 02:00,
# long Saturdays 03:00; -n standby still skips a sleeping disk.
configure_smartd() {
  pacman -Qq smartmontools >/dev/null 2>&1 || return 0
  local ign=""
  case $HOSTNAME_SHORT in   # surfboard's games HDD: 1448 pending sectors, unmounted 2026-12-09 (surfboard 11)
    surfboard) ign=$'/dev/disk/by-id/ata-ST1000LM035-1RK172_WKP9C14P -d ignore\n' ;;
  esac
  if put_etc_file /etc/smartd.conf "# Written by arch-bootstrap (configure_smartd). Not edited by hand.
${ign}DEVICESCAN -a -n standby,q -s (S/../.././02|L/../../6/03)" "smartd: all disks but retired ones, spun-down ones left asleep, self-tests"; then
    systemctl is-active --quiet smartd && run sudo systemctl reload smartd
  fi
  return 0
}

# ClamAV on access (station-maintenance beast-arch 131; Cyber Essentials A8.2 wants files scanned when opened or
# downloaded, which the weekly chores/virus-scan alone is not). clamd holds the signatures; clamonacc watches $HOME
# through fanotify and hands each opened file to clamd (--fdpass: clamd runs as clamav and cannot open ben's files).
# Watched: where files ARRIVE (Downloads, Desktop, Documents), not all of $HOME. On $HOME, beast-arch 2026-10-23: the
# walk over ~90k directories hit a Chromium scratch dir that vanished mid-walk ("ClamInotif: can't exclude
# .../chromium-headless/scoped_dir..."), and after it nothing was scanned at all, ~/Downloads included (EICAR stayed).
# ponytail: files that reach $HOME some other way (git, rsync) wait for the weekly chores/virus-scan.
# A hit is moved to /root/quarantine (the packaged unit's --move), logged by VirusEvent, and raised as a critical
# desktop notification by clamav-alert.service. Detect and quarantine, no blocking: OnAccessPrevention stays off, as a
# stalled open() freezes whatever reads the file.
setup_clamav_onaccess() {
  pacman -Qq clamav >/dev/null 2>&1 || return 0
  if [[ $CLAMAV_ONACCESS != yes ]] || profile_on lean || profile_on media-center; then
    systemctl is-enabled --quiet clamav-clamonacc.service 2>/dev/null \
      && run sudo systemctl disable --now clamav-clamonacc.service clamav-alert.service clamav-daemon.service
    info "ClamAV on-access: off here (CLAMAV_ONACCESS=$CLAMAV_ONACCESS, PROFILES=$PROFILES); the weekly scan stays"
    return 0
  fi
  local d incl="" changed=0
  for d in Downloads Desktop Documents; do
    run install -d "$HOME/$d"   # clamonacc stops at a missing include path
    incl+="OnAccessIncludePath $HOME/$d"$'\n'
  done
  put_etc_file /etc/clamav/clamd.conf "# Written by arch-bootstrap (setup_clamav_onaccess, beast-arch 131); edit there, not here.
LogFile /var/log/clamav/clamd.log
LogTime yes
PidFile /run/clamav/clamd.pid
TemporaryDirectory /tmp
LocalSocket /run/clamav/clamd.ctl
User clamav
VirusEvent /usr/local/lib/arch-bootstrap/clamav-virus-event
${incl}OnAccessExcludeUname clamav
OnAccessExcludeRootUID yes
OnAccessExtraScanning yes" "clamd with on-access paths" && changed=1
  if put_etc_file /usr/local/lib/arch-bootstrap/clamav-virus-event '#!/bin/sh
# Written by arch-bootstrap. clamd (as clamav) runs this on every detection; clamav-alert.service shows it.
exec logger -t clamav-virus-event -p auth.alert "$CLAM_VIRUSEVENT_VIRUSNAME in $CLAM_VIRUSEVENT_FILENAME"' "ClamAV detection log hook"; then
    run sudo chmod 755 /usr/local/lib/arch-bootstrap/clamav-virus-event
  fi
  put_etc_file /etc/systemd/system/clamav-clamonacc.service.d/arch-bootstrap.conf '# Written by arch-bootstrap (beast-arch 131)
[Service]
ExecStartPre=/usr/bin/install -d -m 700 /root/quarantine
ExecStart=
ExecStart=/usr/sbin/clamonacc -F --fdpass --log=/var/log/clamav/clamonacc.log --move=/root/quarantine' \
    "clamonacc passes file descriptors" && changed=1
  put_etc_file /etc/systemd/system/clamav-alert.service "# Written by arch-bootstrap (beast-arch 131): each ClamAV detection as a critical notification for $USER, once: clamonacc
# hands one opened file to clamd several times (EICAR: 4 scans, several notifications), so a line repeating the last
# one within 60 s is skipped, and so is each '(deleted)' line (the moved file's leftover copies). %%s: systemd's % specifiers.
[Unit]
Description=ClamAV detections to the desktop
After=clamav-daemon.service
[Service]
ExecStart=/bin/sh -c 'journalctl -f -n0 -o cat -t clamav-virus-event | while read -r l; do case \$\$l in *\"(deleted)\") continue;; esac; n=\$\$(date +%%s); [ \"\$\$l\" = \"\$\$p\" ] && [ \$\$((n - t)) -lt 60 ] && continue; p=\$\$l; t=\$\$n; systemd-run -q --machine=$USER@.host --user notify-send -u critical ClamAV \"\$\$l (moved to /root/quarantine)\"; done'
Restart=always
[Install]
WantedBy=multi-user.target" "ClamAV desktop alerts" && changed=1
  (( changed )) && run sudo systemctl daemon-reload
  # clamd will not start without signatures (its unit has a Condition on them); fetch them once on a new machine.
  compgen -G "/var/lib/clamav/main.c[lv]d" >/dev/null || run sudo systemctl start clamav-freshclam-once.service
  run sudo systemctl enable --now clamav-daemon.service clamav-clamonacc.service clamav-alert.service
  (( changed )) && run sudo systemctl restart clamav-daemon.service clamav-clamonacc.service clamav-alert.service
  ok "ClamAV on-access scanning ~/Downloads, ~/Desktop, ~/Documents (detections: journalctl -t clamav-virus-event; files in /root/quarantine)"
}


# ZSA keyboards (station-maintenance beast-arch 108): Keymapp reads the board over USB/hidraw. zsa-udev's rules give
# group plugdev, which nobody is in; uaccess gives the seat user alone. Every host: it only matches ZSA's vendor id.
setup_zsa() {
  if put_etc_file /etc/udev/rules.d/70-zsa-uaccess.rules \
'# Written by arch-bootstrap: ZSA keyboards (Keymapp) for the seat user (beast-arch 108).
ACTION=="add|change", SUBSYSTEM=="usb|hidraw", ATTRS{idVendor}=="3297", TAG+="uaccess"' "ZSA keyboard access"; then
    run sudo udevadm control --reload; run sudo udevadm trigger --subsystem-match=usb --subsystem-match=hidraw
  fi
}

# YubiKeys (station-maintenance beast-arch 88). The password stays the fallback everywhere.
#  - udev: the seat user may reach a YubiKey's OTP interface (ykman otp, KeePassXC
#    challenge-response). systemd's 60-fido-id.rules grants the FIDO interface only.
#  - sudo by touch: pam_u2f, `sufficient`, ahead of the password, for the keys in secrets
#    yubikey/u2f_mappings. One origin (pam://fleet) for every machine, so one file serves all.
#    No PIN: whoever reaches sudo is already logged in. A guard skips the key, straight to the
#    password, when sudo reads a pipe (sudo -S: fleet push, scripts) or runs under ssh, where
#    the key is at the other end; otherwise it would wait out a touch nobody can give.
#  - screen lock (xsecurelock) by touch: Enter, then touch; the password when no key is plugged in.
#  - tty login: the password only since 2026-11-07 (touch OR password from 11-01, beast-arch 133). A touch login
#    left gnome-keyring locked, since it unlocks from the typed password.
#  - sudo over ssh by a touch at the CLIENT (beast-arch 133): micro, beast-arch and carbon run a second ssh-agent
#    holding only their YubiKey sk keys and forward it to the peers (ssh_tailnet_peers); the remote shell links it to
#    ~/.ssh/sudo-agent.sock (dotfiles .zshenv) and pam_rssh asks it to sign -- only when that sudo runs under ssh, or
#    `sudo-from <host>` (.zshrc) pinned a client: at the machine's own keyboard the local key is asked (2026-11-07,
#    fleet 3). Every sudo prints the machine whose key it wants. Accepted keys = the remote-unlock set,
#    all touch-required: ssh/fleet/micro-peer-*.pub + ssh/unlock/*.pub. pam_rssh does NOT check the signature's
#    user-presence flag (1.2.1, src/sign_verify.rs), so that set must never hold a no-touch-required (-nt) key.
setup_yubikey() {
  if put_etc_file /etc/udev/rules.d/70-yubikey-uaccess.rules \
'# Written by arch-bootstrap: YubiKey OTP interface for the seat user (beast-arch 88).
ACTION=="add|change", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1050", TAG+="uaccess"' "YubiKey OTP access"; then
    run sudo udevadm control --reload; run sudo udevadm trigger --subsystem-match=hidraw
  fi

  local map="$SECRETS_DIR/yubikey/u2f_mappings" pamfile=/etc/pam.d/sudo
  local guard=/usr/local/lib/arch-bootstrap/sudo-u2f-skip
  if [[ ! -s $map ]]; then info "no $map -- sudo stays password-only"; return 0; fi
  [[ -f /usr/lib/security/pam_u2f.so ]] || { warn "pam-u2f not installed -- sudo stays password-only"; return 0; }
  put_etc_file /etc/u2f_mappings "$(cat "$map")" "YubiKeys allowed for sudo" || true
  local gtext; gtext=$(cat <<'GUARD'
#!/bin/sh
# Written by arch-bootstrap. pam_exec (seteuid, as root) runs this from /etc/pam.d/sudo; exit 0 skips the next module.
# Whose YubiKey (Ben 2026-12-08, fleet 64): a `sudo-from` pin under 15 minutes first (<host>, here, or password = no
# key); else the machine Ben last typed at in the last 10 minutes (desk-presence's input-from: this one's keyboard or a
# herdr client, whose forwarded agent desk-presence links to ~/.ssh/sudo-agent.sock); else, as before, the client's
# key under ssh and this machine's own at its keyboard. Every line says which machine; the password is always last.
#   pipe   stdin is not a terminal (sudo -S: the password is already on stdin): every YubiKey is skipped.
#   agent  the forwarded key (pam_rssh).
#   (none) the key plugged in here (pam_u2f).
h=$(uname -n) p=$PPID
case $(readlink "/proc/$p/fd/0") in /dev/pts/*|/dev/tty*) ;; *) exit 0 ;; esac
[ "$1" = pipe ] && exit 1
ssh=0
while [ "$p" -gt 1 ]; do
  case $(cat "/proc/$p/comm") in sshd*) ssh=1; break ;; esac
  p=$(sed "s/.*) //" "/proc/$p/stat" | cut -d" " -f2)
done
home=$(getent passwd "$PAM_USER" | cut -d: -f6) run=/run/user/$(id -u "$PAM_USER")
# Both live in /run/user (tmpfs): a reboot clears them.
pin=$(find "$run/sudo-agent.pin" -mmin -15 -exec cat {} \; 2>/dev/null)
typed=$(find "$run/input-from" -mmin -10 -exec cat {} \; 2>/dev/null)
pw="sudo-from password: the login password instead"
if [ "$1" = agent ]; then
  case $pin in here|password) exit 0 ;; esac
  if [ -z "$pin" ]; then
    if [ -n "$typed" ]; then [ "$typed" = "$h" ] && exit 0
    else [ $ssh = 1 ] || exit 0; fi
  fi
  from=$(SSH_AUTH_SOCK=$home/.ssh/sudo-agent.sock timeout 3 ssh-add -l 2>/dev/null | awk '$3 ~ /@/ {sub(/.*@/, "", $3); print $3; exit}')
  want=${pin:-$typed}
  if [ -z "$from" ] || { [ -n "$want" ] && [ "$from" != "$want" ]; }; then
    echo "sudo on $h: no forwarded YubiKey from ${want:-a client} reachable"; exit 0
  fi
  why="you typed there"; [ -n "$pin" ] && why="sudo-from $pin"
  echo "sudo on $h: touch the YubiKey at $from ($why; no touch, or $pw)"; exit 1
fi
[ "$pin" = password ] && { echo "sudo on $h: login password (sudo-from password)"; exit 0; }
if [ "$pin" != here ]; then
  [ -n "$pin" ] && { echo "sudo on $h: no YubiKey answered at $pin -- login password"; exit 0; }
  [ -n "$typed" ] && [ "$typed" != "$h" ] && { echo "sudo on $h: no YubiKey answered at $typed -- login password"; exit 0; }
  [ -z "$typed" ] && [ $ssh = 1 ] && { echo "sudo on $h: over ssh, no key here -- password"; exit 0; }
fi
echo "sudo on $h: touch the YubiKey plugged into $h (no touch, or $pw)"; exit 1
GUARD
)
  if put_etc_file "$guard" "$gtext" "sudo: which YubiKey to ask, and saying so"; then
    run sudo chmod 755 "$guard"
  fi

  # /etc/pam.d/sudo: the YubiKey lines are this function's own. Every earlier form is dropped (they changed on 2026-11-07:
  # the forwarded key only under ssh or after sudo-from, and each sudo names the machine it wants a touch at) and the
  # current set goes in front of the first auth line, so a re-run converges instead of stacking. pam_exec "stdout" shows
  # the guard's line; "quiet" keeps its exit 1 (= use the next module) from being reported as an error.
  local u2f="pam_u2f.so authfile=/etc/u2f_mappings origin=pam://fleet appid=pam://fleet cue nouserok"
  local f keys="" stack=()
  for f in "$SECRETS_DIR"/ssh/fleet/micro-peer-*.pub "$SECRETS_DIR"/ssh/unlock/*.pub; do [[ -f $f ]] && keys+="$(cat "$f")"$'\n'; done
  if [[ ! -f /usr/lib/security/pam_rssh.so ]]; then warn "pam_rssh not installed -- sudo over ssh stays password-only"
  elif [[ -n $keys ]]; then
    put_etc_file /etc/sudo-agent-keys "${keys%$'\n'}" "YubiKey ssh keys accepted for sudo over ssh" || true
    # sudo -S skips all four lines after it (the password is already on stdin); then the client's forwarded key.
    stack+=("auth\t\t[success=4 default=ignore]\tpam_exec.so quiet seteuid $guard pipe"
            "auth\t\t[success=1 default=ignore]\tpam_exec.so quiet stdout seteuid $guard agent"
            "auth\t\tsufficient\tpam_rssh.so auth_key_file=/etc/sudo-agent-keys ssh_agent_addr=/home/\${user}/.ssh/sudo-agent.sock cue [cue_prompt=Touch it now]")
  fi
  stack+=("auth\t\t[success=1 default=ignore]\tpam_exec.so quiet stdout seteuid $guard" "auth\t\tsufficient\t$u2f")
  local ptmp; ptmp=$(mktemp)
  awk -v add="$(printf '%b\n' "${stack[@]}")" '/sudo-u2f-skip|pam_rssh\.so|pam_u2f\.so authfile=\/etc\/u2f_mappings/ {next}
    /^auth/ && !d {print add; d=1} {print}' "$pamfile" > "$ptmp"
  if ! grep -qxF "$(printf '%b' "auth\t\tsufficient\t$u2f")" "$ptmp"; then warn "could not place the YubiKey lines in $pamfile -- left untouched"
  elif cmp -s "$ptmp" "$pamfile"; then ok "sudo: YubiKey lines already in place ($pamfile)"
  elif (( DRY_RUN )); then info "(dry run) would rewrite the YubiKey lines of $pamfile"
  else run sudo install -m 644 "$ptmp" "$pamfile" && did "sudo: YubiKey lines ($pamfile)"; fi
  rm -f "$ptmp"
  # tty login: the password only (Ben, 2026-11-07, "lets require the password at login then"). A touch login left the
  # GNOME keyring locked, since pam_gnome_keyring unlocks it with the login password. Touch or password from
  # 2026-11-01 to 11-07; its line is taken out here.
  local login_u2f; login_u2f="$(printf '%b' "auth\t\tsufficient\t$u2f")"
  if [[ -f /etc/pam.d/login ]] && grep -qxF "$login_u2f" /etc/pam.d/login; then
    local ltmp; ltmp=$(mktemp); grep -vxF "$login_u2f" /etc/pam.d/login > "$ltmp"
    run sudo install -m 644 "$ltmp" /etc/pam.d/login && did "tty login: password only, YubiKey line removed (/etc/pam.d/login)"
    rm -f "$ltmp"
  fi
  # xsecurelock, every machine (Ben 2026-11-04, after the micro trial; beast-arch 132, micro 16): its own PAM service, the same touch-or-password
  # stack (Arch builds it for system-auth, which has no YubiKey). ~/.local/bin/lock uses it wherever it is installed.
  if [[ -x /usr/bin/xsecurelock ]]; then
    put_etc_file /etc/pam.d/xsecurelock "#%PAM-1.0
# Written by arch-bootstrap (setup_yubikey). XSECURELOCK_PAM_SERVICE=xsecurelock in ~/.local/bin/lock.
auth		sufficient	$u2f
auth		include		system-local-login
account		include		system-local-login" "xsecurelock: YubiKey touch, password fallback" || true
  fi
  # polkit (Ben 2026-12-07): KeePassXC quick unlock, pkexec and udisks prompts take a touch too, password fallback, as
  # sudo already does. /etc/pam.d/polkit-1 overrides the package's /usr/lib/pam.d/polkit-1 (system-auth only), whose
  # four lines it repeats under the YubiKey's.
  put_etc_file /etc/pam.d/polkit-1 "#%PAM-1.0
# Written by arch-bootstrap (setup_yubikey). Overrides /usr/lib/pam.d/polkit-1.
auth		sufficient	$u2f
auth		include		system-auth
account		include		system-auth
password	include		system-auth
session		include		system-auth" "polkit: YubiKey touch, password fallback" || true
  # Touch or password for swaylock, the sway session's locker (station-maintenance beast-arch 44).
  [[ -f /etc/pam.d/swaylock ]] && pam_prepend /etc/pam.d/swaylock "sway screen lock: YubiKey touch, password fallback" "auth\t\tsufficient\t$u2f"
  return 0
}

# Wake from suspend (station-maintenance surfboard 04, Ben 2026-11-01): a host listed in secrets wake/hosts wakes on a
# Wi-Fi magic packet, which tools/wake has the LAN peers send. NetworkManager arms WoWLAN at suspend for connections
# with wake-on-wlan set. A changed connection takes it at its next activation; not reapplied here, because fpush
# reaches this machine over that Wi-Fi.
setup_wake() {
  local mac c t n=0
  mac=$(awk -v h="$(uname -n)" '$1 == h { print $2 }' "$SECRETS_DIR/wake/hosts" 2>/dev/null || true)
  [[ -n $mac ]] && have nmcli || return 0
  ip -o link | grep -qi "link/ether $mac" || warn "wake/hosts gives $mac for this machine, but no interface has it -- tools/wake will miss it"
  while IFS=: read -r c t; do
    # -g prints the flags in hex: 0x1 = "default" (off), magic = 0x8.
    [[ $t == 802-11-wireless ]] && ! (( $(nmcli -g 802-11-wireless.wake-on-wlan c show "$c") & 0x8 )) || continue
    run sudo nmcli c modify "$c" 802-11-wireless.wake-on-wlan magic && n=$((n + 1))
  done < <(nmcli -t -f UUID,TYPE c show)
  if (( n )); then did "Wi-Fi wake on magic packet: $n connection(s), live at their next activation (a reboot)"
  else ok "Wi-Fi wake on magic packet"; fi
  # Light sleep (s2idle), not deep (S3): in S3 the platform cuts the Wi-Fi card's power, so nothing hears the packet
  # (surfboard, ThinkPad P50, 2026-11-04: "iwlwifi: Can't resume, device_powered_off() was called during wowlan"; the
  # same wake worked from s2idle, set by hand). Costs more battery asleep. Read at each suspend: no reboot needed.
  local f=/etc/systemd/sleep.conf.d/50-wake.conf want=$'[Sleep]\nMemorySleepMode=s2idle'
  if [[ $(cat "$f" 2>/dev/null) == "$want" ]]; then ok "suspend uses s2idle (Wi-Fi stays powered for wake)"
  elif printf '%s\n' "$want" | run sudo install -D -m 644 /dev/stdin "$f"; then did "suspend uses s2idle: $f"
  else warn "could not write $f: suspend stays as it was"; fi
}

# Boot (Ben, 2026-10-16: "one setup everywhere, one boot path"; station-maintenance beast-arch 95):
# GRUB -> kernel + dracut initramfs on every machine. dracut's systemd initramfs unlocks / with a FIDO2
# YubiKey (PIN + touch) or the passphrase; mkinitcpio builds only the fallback image (busybox `encrypt`,
# cryptdevice=). The menu comes from /etc/grub.d/10_arch (GRUB_10_ARCH below), which reads the UUIDs and
# the enrolled keys each time grub-mkconfig runs, so enrolling a key (tools/luks-fido2, by hand) changes
# the menu without a bootstrap run. The generated entries -- 10_linux, the UKI (15_uki on beast-arch and
# carbon), Xen, EFI BootNext (two dozen firmware entries on carbon) -- are switched off. A grub upgrade
# reinstalls 10_linux executable; the next run here switches it off again.
# Both pacman hooks keep working on kernel updates: dracut's writes /boot/initramfs-linux.img, mkinitcpio's
# the fallback; the entries name those files, so grub.cfg never needs regenerating for a kernel.
# Remote unlock (station-maintenance surfboard 04; Ben, 2026-10-31: unlock beast-arch, media-center, carbon and
# surfboard from micro, carbon or beast-arch, at home or away; micro itself stays excluded). The initramfs gets online,
# joins the tailnet as "<host>-boot" (tag:unlock) and runs sshd; `tools/unlock <host>` answers the passphrase prompt
# after a YubiKey touch (sk keys only). The dracut module is dracut/90remote-unlock; its inputs go to /etc/remote-unlock
# (root 0600). On only where tools/remote-unlock-enroll has made the boot node (tailscaled.state): no bootstrap.conf
# setting. Wi-Fi profiles ($SECRETS_DIR/wifi/*.psk) go in only where this machine's network is Wi-Fi. The YubiKey and
# the keyboard at the machine work as before. Sets REMOTE_UNLOCK_CHANGED=1 when the image must be rebuilt.
REMOTE_UNLOCK_CHANGED=0 REMOTE_UNLOCK_ON=0
setup_remote_unlock() {
  local c=/etc/remote-unlock mod=/usr/lib/dracut/modules.d/90remote-unlock tmp f p pass keys="" wifi=""
  # put_root <path> <mode> <content>: install only when it differs (sudo cmp: /etc/remote-unlock is root-only). An
  # argument, not stdin: piped into, it would run in a subshell and REMOTE_UNLOCK_CHANGED would be lost.
  put_root() { tmp=$(umask 077; mktemp); printf '%s\n' "$3" >"$tmp"
    # The mode too: remote-unlock-wifi sat at 644 in git, the image could not run it, and a content-only compare
    # would never have reinstalled it once fixed (surfboard's first unlock boot, 2026-11-01).
    if sudo cmp -s "$tmp" "$1" 2>/dev/null && [[ $(sudo stat -c %a "$1") == "$2" ]]; then rm -f "$tmp"; return 0; fi
    run sudo install -D -m "$2" "$tmp" "$1" && REMOTE_UNLOCK_CHANGED=1 && did "remote-unlock: $1"; rm -f "$tmp"; }
  # The Wi-Fi-only first version (2026-10-31, surfboard; a fixed LAN address, micro's passwordless key): gone.
  if sudo test -e /etc/dracut.conf.d/wifi-unlock.conf -o -e /usr/lib/dracut/modules.d/90wifi-unlock -o -e /etc/wifi-unlock; then
    run sudo rm -rf /etc/dracut.conf.d/wifi-unlock.conf /usr/lib/dracut/modules.d/90wifi-unlock /etc/wifi-unlock \
      && REMOTE_UNLOCK_CHANGED=1 && did "remote-unlock: the Wi-Fi-only version removed"
  fi
  if ! sudo test -f $c/tailscaled.state; then
    if sudo test -f /etc/dracut.conf.d/remote-unlock.conf; then
      run sudo rm -f /etc/dracut.conf.d/remote-unlock.conf && REMOTE_UNLOCK_CHANGED=1
    fi
    info "remote-unlock: not enrolled here (tools/remote-unlock-enroll from micro)"; return 0
  fi
  # Who may unlock: YubiKey (sk) keys only -- micro's peer keys and the unlock keys made on carbon and beast-arch.
  for f in "$SECRETS_DIR"/ssh/fleet/micro-peer-*.pub "$SECRETS_DIR"/ssh/unlock/*.pub; do
    [[ -r $f ]] || continue
    p=$(cut -d' ' -f1-2 "$f"); [[ $p == sk-ssh-ed25519@openssh.com\ * ]] || continue
    keys+="restrict,pty,command=\"/usr/bin/unlock-prompt\" $p"$'\n'
  done
  [[ -n $keys ]] || { warn "remote-unlock: no YubiKey keys in $SECRETS_DIR/ssh -- not built"; return 0; }
  for f in "$SCRIPT_DIR"/dracut/90remote-unlock/*; do
    local mode=644; [[ -x $f ]] && mode=755
    put_root "$mod/${f##*/}" "$mode" "$(cat "$f")"
  done
  put_root $c/authorized_keys 600 "${keys%$'\n'}"
  # Wi-Fi only where the network is Wi-Fi (the default route's interface): the psk, never the passphrase (on stdin).
  local dev; dev=$(ip -o route get 1.1.1.1 2>/dev/null | grep -o 'dev [^ ]*' | cut -d' ' -f2)
  if [[ -n $dev && -e /sys/class/net/$dev/wireless ]] && have wpa_passphrase; then
    for f in "$SECRETS_DIR"/wifi/*.psk; do
      [[ -r $f ]] || continue
      pass=$(sed -n 's/^Passphrase=//p' "$f"); p=${f##*/}; p=${p%.psk}
      if [[ -n $pass ]]; then wifi+="$(printf '%s\n' "$pass" | wpa_passphrase "$p" 2>/dev/null | grep -v '^[[:space:]]*#psk=')"$'\n'; fi
    done
    unset pass
  fi
  if [[ -n $wifi ]]; then put_root $c/wpa_supplicant.conf 600 "${wifi%$'\n'}"
  elif sudo test -f $c/wpa_supplicant.conf; then run sudo rm -f $c/wpa_supplicant.conf && REMOTE_UNLOCK_CHANGED=1; fi
  if ! sudo test -f $c/ssh_host_ed25519_key; then
    run sudo ssh-keygen -q -t ed25519 -N '' -C "$(uname -n)-initramfs" -f $c/ssh_host_ed25519_key \
      && REMOTE_UNLOCK_CHANGED=1 && did "remote-unlock: initramfs host key"
  fi
  put_etc_file /etc/dracut.conf.d/remote-unlock.conf \
'# Written by arch-bootstrap (setup_remote_unlock, station-maintenance surfboard 04).
add_dracutmodules+=" remote-unlock "' "dracut: remote-unlock" && REMOTE_UNLOCK_CHANGED=1
  # A boot through an image without remote-unlock-netclean left networkd's state in /run, and timesyncd on the real
  # root (NetworkManager, networkd off) reads it: ONLINE_STATE=offline, never syncs, verify fails (surfboard,
  # 2026-11-01). Clear it on the running system; the image cleans up after itself from now on.
  if ! systemctl -q is-active systemd-networkd && [[ -e /run/systemd/netif/state ]]; then
    run sudo rm -rf /run/systemd/netif && run sudo systemctl restart systemd-timesyncd \
      && did "remote-unlock: cleared the boot image's stale network state; timesyncd restarted"
    timeout 30 bash -c 'until [[ $(timedatectl show -p NTPSynchronized --value) == yes ]]; do sleep 1; done' \
      || warn "timesyncd has not synced 30 s after the restart"
  fi
  REMOTE_UNLOCK_ON=1
  ok "remote-unlock: node $(uname -n)-boot, $(grep -c . <<<"$keys") YubiKey key(s)${wifi:+, Wi-Fi}"
}

# Dracula GRUB theme (github.com/dracula/grub at a pinned commit, checksum-checked; Ben 2026-11-07, Dracula ricing):
# copied to /boot/grub/themes/dracula and named in GRUB_THEME, which grub-mkconfig's header then loads (gfxterm).
# setup_boot regenerates and checks the menu right after this. A theme GRUB cannot load costs only the looks: it
# falls back to the plain menu. Called from setup_boot only, so /boot is known to be this machine's GRUB.

install_grub_theme() {
  local url=https://github.com/dracula/grub/archive/0e721d99dbf0d5d6c4fd489b88248365b7a60d12.tar.gz
  local sum=1dc94774d7e0fb149ca7123fbcf99f2a5baa94e7a7cbe26734091167ea120180
  local dst=/boot/grub/themes/dracula line='GRUB_THEME="/boot/grub/themes/dracula/theme.txt"' tmp src
  local ttf=/usr/share/fonts/TTF/FiraCode-Regular.ttf px=28
  tmp=$(mktemp -d); src=$tmp/grub-0e721d99dbf0d5d6c4fd489b88248365b7a60d12/dracula
  if curl -fsSL -o "$tmp/g.tar.gz" "$url" && echo "$sum  $tmp/g.tar.gz" | sha256sum -c --quiet \
     && tar -xzf "$tmp/g.tar.gz" -C "$tmp" && [[ -f $src/theme.txt ]]; then
    # Bigger text (Ben 2026-11-07, "can we increase the GRUB fontsize?"): the theme's Unifont 16 becomes Fira Code at
    # $px px, built here by grub-mkfont (deterministic, so the compare below still settles), and the menu is widened to
    # fit. 00_header loads every .pf2 in the theme directory. Without the TTF the stock theme goes in unchanged.
    if [[ -f $ttf ]] && grub-mkfont -s "$px" -o "$src/fira-code-$px.pf2" "$ttf"; then
      sed -i -e "s/\"Unifont Regular 16\"/\"Fira Code Regular $px\"/" \
        -e 's/left = 50%-240/left = 50%-360/' -e 's/width = 480/width = 720/' -e 's/item_height = 32/item_height = 48/' \
        -e "s/  id = \"__timeout__\"/  id = \"__timeout__\"\n  font = \"Fira Code Regular $px\"/" "$src/theme.txt"
    fi
    # The countdown label sits at 82%, inside the menu's box (top 60% + height 30% = 90%): with enough entries
    # "Booting in N seconds" drew over them (beast-arch, Ben 2026-11-08). Below the box, at 92%.
    sed -i 's/top = 82%/top = 92%/' "$src/theme.txt"
    if sudo diff -rq "$src" "$dst" >/dev/null 2>&1; then
      ok "GRUB theme in place ($dst)"
    else
      run sudo mkdir -p "${dst%/*}" && run sudo cp -rT "$src" "$dst" && did "GRUB theme installed ($dst)"
    fi
  else
    warn "Dracula GRUB theme: download or checksum failed -- menu stays plain"
  fi
  rm -rf -- "$tmp"
  sudo test -f "$dst/theme.txt" || return 0
  if grep -qx "$line" /etc/default/grub; then ok "GRUB_THEME set"
  elif grep -q '^#\?GRUB_THEME=' /etc/default/grub; then
    run sudo sed -i "s|^#\?GRUB_THEME=.*|$line|" /etc/default/grub && did "GRUB_THEME set"
  else
    printf '%s\n' "$line" | run sudo tee -a /etc/default/grub >/dev/null && did "GRUB_THEME set"
  fi
}

setup_boot() {
  if [[ $(findmnt -nvo SOURCE /) != /dev/mapper/root ]]; then info "/ is not LUKS /dev/mapper/root -- boot setup skipped"; return 0; fi
  local rebuild=0 f cfg=/boot/grub/grub.cfg img=/boot/initramfs-linux.img
  # /boot is root-only (vfat fmask 0077), so every look inside it is through sudo.
  if ! have dracut || ! have grub-mkconfig || ! sudo test -f /boot/vmlinuz-linux || ! sudo test -f "$cfg"; then
    warn "dracut, grub, /boot/vmlinuz-linux or $cfg missing -- boot setup skipped"; return 0
  fi
  put_etc_file /etc/dracut.conf.d/arch-bootstrap.conf \
'# Written by arch-bootstrap (station-maintenance beast-arch 95): systemd initramfs, LUKS unlock by a FIDO2 YubiKey
# (PIN + touch) or the passphrase. GRUB loads the microcode image itself, so no early microcode here.
hostonly="yes"
hostonly_cmdline="no"
add_dracutmodules+=" systemd systemd-cryptsetup fido2 "
install_items+=" /etc/systemd/system/systemd-cryptsetup@.service.d/50-console-notices.conf "
early_microcode="no"
compress="zstd"' "dracut: systemd initramfs with FIDO2 unlock" && rebuild=1
  # The unlock says what it wants on the screen (Ben 2026-11-09: "it just prompts for a pin and then the yubikey starts
  # flashing"). systemd-cryptsetup logs "Please confirm presence on security token to unlock." at notice level, but only
  # to the journal: quiet/loglevel=3 keep it off the console. This copies its notices to the console, under the PIN
  # prompt, without un-quieting the rest of the boot (station-maintenance fleet 1). In the image via install_items.
  put_etc_file /etc/systemd/system/systemd-cryptsetup@.service.d/50-console-notices.conf \
'# Written by arch-bootstrap (setup_boot): the notices of systemd-cryptsetup ("Please confirm presence on security token")
# on the console as well as in the journal.
[Service]
Environment=SYSTEMD_LOG_TARGET=console SYSTEMD_LOG_LEVEL=notice
StandardError=journal+console' "systemd-cryptsetup: notices on the console" && rebuild=1
  put_etc_file /etc/mkinitcpio.d/linux.preset \
'# Written by arch-bootstrap (station-maintenance beast-arch 95): dracut builds /boot/initramfs-linux.img; mkinitcpio
# only the passphrase-only fallback (busybox `encrypt`, reads cryptdevice=), offered by GRUB as "fallback initramfs".
ALL_kver="/boot/vmlinuz-linux"
PRESETS=('"'"'fallback'"'"')
fallback_image="/boot/initramfs-linux-fallback.img"
fallback_options="-S autodetect"' "mkinitcpio: fallback image only" && rebuild=1
  # A spare kernel (Ben 2026-12-05, station-maintenance fleet 66): linux-lts, its own GRUB entry, for when an update
  # breaks `linux`. dracut's pacman hook builds /boot/initramfs-linux-lts.img with the same config (FIDO2, remote
  # unlock); this preset, written before the package arrives, keeps mkinitcpio from writing two images over it (/boot
  # is 1 GiB, surfboard's images are 250 MB each).
  put_etc_file /etc/mkinitcpio.d/linux-lts.preset \
'# Written by arch-bootstrap (setup_boot, station-maintenance fleet 66): dracut builds /boot/initramfs-linux-lts.img;
# mkinitcpio builds nothing for this kernel.
ALL_kver="/boot/vmlinuz-linux-lts"
PRESETS=()' "mkinitcpio: no images for linux-lts" || true
  # DKMS (Ben's surfboard, 2026-12-24, fleet-control fleet 39): dracut's own hook fires on usr/src/*/dkms.conf, but its
  # script rebuilds only for a kernel's pkgbase, so an nvidia-580xx-dkms update left /boot/initramfs-linux.img with the
  # old module: after the reboot the kernel ran 580.196.07 under 580.196.11 userspace (nvidia-smi: version mismatch).
  # This rebuilds every kernel's dracut image after the DKMS hook (70) has built the new modules.
  # Only package-owned kernels: kernel-modules-hook keeps the running kernel's directory, pkgbase included, until the
  # reboot. micro 2026-12-26: 7.3.9 (kept) sorted after 7.3.10 and overwrote initramfs-linux.img; no disk at the next boot.
  # ponytail: a kernel update with a DKMS change in one transaction builds that image twice (~1 min); fine.
  put_etc_file /etc/pacman.d/hooks/91-dracut-dkms.hook \
'# Written by arch-bootstrap (setup_boot): dracut images after a DKMS module change (dracut-install skips those).
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Operation = Remove
Target = usr/src/*/dkms.conf

[Action]
Description = Rebuilding the dracut images for the new DKMS modules (arch-bootstrap)
When = PostTransaction
Depends = dracut
Exec = /bin/sh -c '"'"'for f in /usr/lib/modules/*/pkgbase; do pacman -Qqo "$f" >/dev/null 2>&1 || continue; k=${f%/pkgbase}; k=${k##*/}; read -r p < "$f"; dracut --force -L 3 "/boot/initramfs-$p.img" --kver "$k" || exit 1; done'"'"'' \
    "pacman: dracut images rebuilt after a DKMS module change" || true
  # Plymouth was tried on 2026-11-07 and retired the same day (Ben: "call this a loss"; station-maintenance carbon 12):
  # on carbon it hung with no prompt, or showed a prompt with no text (label-freetype), then hung again with
  # label-pango. pkglist-remove.txt takes the package off; this takes off what setup_boot wrote for it.
  for f in /etc/dracut.conf.d/90-no-plymouth.conf /etc/dracut.conf.d/91-plymouth-pango.conf /etc/plymouth/plymouthd.conf \
           /etc/plymouth/plymouthd.conf.pacsave \
           /usr/share/plymouth/themes/dracula; do
    if [[ -e $f ]]; then run sudo rm -rf "$f" && did "plymouth leftover removed: $f" && rebuild=1; fi
  done
  if (( DRY_RUN )); then info "(dry run) would build the images and regenerate $cfg if needed"; return 0; fi
  setup_remote_unlock; if (( REMOTE_UNLOCK_CHANGED )); then rebuild=1; fi

  # The images.
  # The listing goes into a variable first: piped into `grep -q`, lsinitrd dies of SIGPIPE at the first match
  # and pipefail makes that a failure (micro, 2026-10-16 20:43: a good image refused).
  # dracut_ok IMG KVER: dm-mod and dm-crypt of that kernel. micro's 7.3.10 image held 7.3.9's (the DKMS hook above), so
  # neither the key nor the passphrase opened / (2026-12-27); two applies had called it "in place".
  dracut_ok() { local l m="usr/lib/modules/$2/kernel/drivers/md"; l=$(sudo lsinitrd "$1" 2>/dev/null) || return 1
    grep -q libcryptsetup-token-systemd-fido2 <<<"$l" && grep -q 'systemd-cryptsetup$' <<<"$l" \
      && grep -qF "$m/dm-mod.ko" <<<"$l" && grep -qF "$m/dm-crypt.ko" <<<"$l" \
      && grep -q 'systemd-cryptsetup@.service.d/50-console-notices.conf$' <<<"$l" \
      && { (( ! REMOTE_UNLOCK_ON )) || grep -q 'usr/bin/unlock-prompt$' <<<"$l"; }; }
  # dkms_newer IMG KVER: a DKMS module built after IMG (surfboard 2026-12-24: the image kept nvidia 580.196.07).
  dkms_newer() { [[ -n $(sudo find "/usr/lib/modules/$2/updates" -name '*.ko*' -newer "$1" -print -quit 2>/dev/null) ]]; }
  local kver; kver=$(grep -m1 '/vmlinuz$' <<<"$(pacman -Qlq linux)"); kver=${kver%/vmlinuz}; kver=${kver##*/}
  if (( rebuild )) || ! dracut_ok "$img" "$kver" || dkms_newer "$img" "$kver" || ! sudo test -f /boot/initramfs-linux-fallback.img; then
    run sudo dracut --force "$img" "$kver" && run sudo mkinitcpio -p linux \
      || { warn "building the boot images failed -- the old menu stays"; return 1; }
    dracut_ok "$img" "$kver" || { warn "$img lacks the FIDO2 token module, systemd-cryptsetup, or dm-mod or dm-crypt of $kver -- the old menu stays"; return 1; }
    did "boot images: dracut $img, mkinitcpio fallback ($kver)"
  else
    ok "boot images in place (dracut with FIDO2, mkinitcpio fallback)"
  fi
  # The spare kernel (preset above): installed only with room for it; its one image checked like the main one.
  if ! pacman -Qq linux-lts >/dev/null 2>&1; then
    local free; free=$(df --output=avail -m /boot | tail -1 | tr -d ' ')
    if (( free >= 300 )); then
      run sudo pacman -S --needed --noconfirm linux-lts && did "linux-lts installed: the spare kernel"
    else warn "linux-lts not installed: /boot has $free MB free, it needs 300"; fi
  fi
  local lts=/boot/initramfs-linux-lts.img
  if pacman -Qq linux-lts >/dev/null 2>&1; then
    local lkver; lkver=$(grep -m1 '/vmlinuz$' <<<"$(pacman -Qlq linux-lts)"); lkver=${lkver%/vmlinuz}; lkver=${lkver##*/}
    if (( rebuild )) || ! dracut_ok "$lts" "$lkver" || dkms_newer "$lts" "$lkver"; then
      if run sudo dracut --force "$lts" "$lkver" && dracut_ok "$lts" "$lkver"; then did "boot image: dracut $lts ($lkver)"
      else warn "$lts failed its checks -- the LTS entry stays out of the menu"; run sudo rm -f "$lts"; fi
    else ok "LTS image in place (dracut with FIDO2)"; fi
    if sudo test -e /boot/initramfs-linux-lts-fallback.img; then
      run sudo rm -f /boot/initramfs-linux-lts-fallback.img && did "mkinitcpio's linux-lts fallback image removed"
    fi
  fi

  # The menu: generate, check, and install only when it differs.
  if put_etc_file /etc/grub.d/10_arch "$GRUB_10_ARCH" "GRUB: the Arch entries"; then :; fi
  [[ -x /etc/grub.d/10_arch ]] || run sudo chmod 755 /etc/grub.d/10_arch
  if [[ -n $WINDOWS_BOOT_UUID ]]; then
    # BIOS only: GRUB's ntldr loads bootmgr from the partition itself. ponytail: a UEFI Windows needs a
    # chainloader /EFI/Microsoft/Boot/bootmgfw.efi entry instead; add it when a machine has one.
    put_etc_file /etc/grub.d/35_windows "#!/bin/sh
# Written by arch-bootstrap (WINDOWS_BOOT_UUID; station-maintenance surfboard 04); edit setup_boot there, not this file.
# Both entries leave GRUB's graphics mode first: the 2026-10-23 boot through ntldr from gfxterm hung on a torn
# screen (surfboard 06). 'Windows (chainload)' is the other legacy hand-off: the partition's own boot sector, with
# its disk swapped to BIOS drive 0 as bootmgr sees it when the firmware boots it. Keep whichever 06 proves.
cat <<'EOF'
menuentry 'Windows' --class windows --class os {
	insmod part_msdos
	insmod ntfs
	insmod ntldr
	search --no-floppy --fs-uuid --set=root $WINDOWS_BOOT_UUID
	set gfxpayload=text
	terminal_output console
	ntldr /bootmgr
}
menuentry 'Windows (chainload)' --class windows --class os {
	insmod part_msdos
	insmod ntfs
	insmod chain
	insmod drivemap
	search --no-floppy --fs-uuid --set=root $WINDOWS_BOOT_UUID
	set gfxpayload=text
	terminal_output console
	drivemap -s (hd0) \${root}
	chainloader +1
}
EOF" "GRUB: the Windows entries" || true
    [[ -x /etc/grub.d/35_windows ]] || run sudo chmod 755 /etc/grub.d/35_windows
    if grep -qx 'GRUB_DEFAULT=saved' /etc/default/grub; then
      ok "GRUB_DEFAULT=saved (grub-reboot Windows boots it once)"
    else
      run sudo sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub && did "GRUB_DEFAULT=saved"
    fi
    # `sudo reboot-windows` with no password, so an agent can boot the machine into Windows over ssh (Ben, 2026-10-24:
    # "remotely trigger a reboot into windows"). Only this root-owned script, which takes no arguments, gets NOPASSWD.
    put_etc_file /usr/local/bin/reboot-windows "#!/bin/sh
# Written by arch-bootstrap (setup_boot, WINDOWS_BOOT_UUID). The next boot only goes to GRUB's 'Windows' entry; then Arch.
[ \$# -eq 0 ] || { echo 'reboot-windows takes no arguments' >&2; exit 2; }
/usr/bin/grub-reboot Windows && exec /usr/bin/systemctl reboot" "reboot-windows" || true
    [[ -x /usr/local/bin/reboot-windows ]] || run sudo chmod 755 /usr/local/bin/reboot-windows
    local rw=/etc/sudoers.d/20-reboot-windows rwtmp; rwtmp=$(mktemp)
    printf '%s\n' "$USER ALL=(root) NOPASSWD: /usr/local/bin/reboot-windows \"\"" >"$rwtmp"
    if sudo -n cmp -s "$rwtmp" "$rw" 2>/dev/null; then
      ok "sudo reboot-windows: no password"
    elif run sudo visudo -cqf "$rwtmp" && run sudo install -m 440 -o root -g root "$rwtmp" "$rw"; then
      did "sudo reboot-windows: no password ($rw)"
    else
      warn "could not write $rw"
    fi
    rm -f "$rwtmp"
  fi
  install_grub_theme
  # 5 minutes at the menu, then the default (the YubiKey entry; password or remote unlock on media-center and surfboard): time to choose the unlock, and a power cut still
  # ends at a prompt `unlock` can answer (Ben 2026-11-09, station-maintenance fleet 1; 10 s since 2026-11-07).
  if grep -qx 'GRUB_TIMEOUT=300' /etc/default/grub; then ok "GRUB menu waits 5 min"
  else run sudo sed -i 's/^#\?GRUB_TIMEOUT=.*/GRUB_TIMEOUT=300/' /etc/default/grub && did "GRUB menu waits 5 min"; fi
  # grubenv: where reboot-to-unlock leaves skip_menu=1 for one boot.
  sudo test -f /boot/grub/grubenv || { run sudo grub-editenv /boot/grub/grubenv create && did "GRUB environment block created"; }
  # `sudo reboot-to-unlock` with no password, as reboot-windows: tools/reboot-unlock reboots a machine for a remote
  # unlock with no touch for sudo (Ben 2026-11-09: "a single script that reboots AND THEN unlocks"). It takes no
  # arguments: it can only skip the menu once and reboot, into the default (password / remote) entry.
  put_etc_file /usr/local/bin/reboot-to-unlock "#!/bin/sh
# Written by arch-bootstrap (setup_boot). Reboot without the 5-minute GRUB menu, once, into the default entry: the
# passphrase prompt that unlock <host> answers from another machine (tools/reboot-unlock).
[ \$# -eq 0 ] || { echo 'reboot-to-unlock takes no arguments' >&2; exit 2; }
/usr/bin/grub-editenv /boot/grub/grubenv set skip_menu=1 && exec /usr/bin/systemctl reboot" "reboot-to-unlock" || true
  [[ -x /usr/local/bin/reboot-to-unlock ]] || run sudo chmod 755 /usr/local/bin/reboot-to-unlock
  local ru=/etc/sudoers.d/21-reboot-to-unlock rutmp; rutmp=$(mktemp)
  printf '%s\n' "$USER ALL=(root) NOPASSWD: /usr/local/bin/reboot-to-unlock \"\"" >"$rutmp"
  if sudo -n cmp -s "$rutmp" "$ru" 2>/dev/null; then ok "sudo reboot-to-unlock: no password"
  elif run sudo visudo -cqf "$rutmp" && run sudo install -m 440 -o root -g root "$rutmp" "$ru"; then
    did "sudo reboot-to-unlock: no password ($ru)"
  else warn "could not write $ru"; fi
  rm -f "$rutmp"
  for f in 10_linux 15_uki 20_linux_xen 31_efi_bootnext; do
    [[ -x /etc/grub.d/$f ]] && { run sudo chmod 644 "/etc/grub.d/$f"; did "GRUB: $f switched off"; }
  done
  local new; new=$(mktemp)   # grub-mkconfig -o would make it root-only (umask 077); stdout keeps it readable
  if ! sudo grub-mkconfig 2>/dev/null >"$new" || ! grub-script-check "$new" \
     || (( $(grep -c "^menuentry 'Arch Linux" "$new") < 2 )) || grep -qE '^[[:space:]]*(uki|submenu)' "$new"; then
    warn "the generated GRUB menu failed its checks ($new kept) -- $cfg untouched"; return 1
  fi
  if sudo cmp -s "$new" "$cfg"; then
    ok "GRUB menu up to date: $(grep -c "^menuentry 'Arch Linux" "$new") Arch entries"
  else
    run sudo cp -a "$cfg" "$cfg.pre-arch-bootstrap" 2>/dev/null || true
    run sudo install -m 600 "$new" "$cfg"
    did "GRUB menu: $(grep "^menuentry 'Arch Linux" "$new" | cut -d"'" -f2 | paste -sd, | sed 's/,/, /g')"
  fi
  rm -f "$new"

  # The UKI that beast-arch and carbon booted before; nothing points at it once the menu above is in.
  if sudo test -e /boot/EFI/Linux/arch-linux.efi || sudo test -e /boot/EFI/Linux/arch-linux-fallback.efi; then
    run sudo rm -f /boot/EFI/Linux/arch-linux.efi /boot/EFI/Linux/arch-linux-fallback.efi && did "old UKI removed"
  fi
  [[ -f /etc/kernel/cmdline ]] && run sudo rm -f /etc/kernel/cmdline && did "/etc/kernel/cmdline removed (UKI only)"
  # --dump-json-metadata: the plain dump hands each FIDO2 token to systemd's plugin, which prints past stdout,
  # so a grep saw only the first token (beast-arch, 2026-10-16: 3 keys enrolled, "1" counted).
  grep -q systemd-fido2 <<<"$(sudo cryptsetup luksDump --dump-json-metadata \
    "$(sudo cryptsetup status root | awk '$1=="device:"{print $2}')" 2>/dev/null)" || todo "no YubiKey enrolled for / here: sudo $SCRIPT_DIR/tools/luks-fido2"
  return 0
}

GRUB_10_ARCH='#!/bin/sh
# Written by arch-bootstrap (station-maintenance beast-arch 95); edit setup_boot there, not this file.
# The Arch entries, read fresh at every grub-mkconfig. Ben chooses, with no timer after the menu (2026-11-09: "i'"'"'d
# really like to be able to CHOOSE whether i unlock by key or by password without a timer"; station-maintenance fleet 1):
#   Arch Linux: YubiKey on this machine     dracut: waits for the key (token-timeout=0), PIN, then touch
#   Arch Linux: password or remote unlock   dracut, no key step: the passphrase prompt waits, typed here or
#                                           by `unlock <host>` from another machine (its YubiKey derives the secret)
#   Arch Linux (fallback)                   mkinitcpio image, busybox `encrypt`, passphrase
# The first is the default (Ben 2026-11-10), except on REMOTE_FIRST hosts (media-center, surfboard, and any headless
# ssh box added later), where "password or remote unlock" comes first. The menu waits 5 minutes (GRUB_TIMEOUT=300), then
# boots the default: after a power cut a REMOTE_FIRST host reaches a prompt a remote unlock can answer; any other host
# waits for its key (beast-arch included: Ben accepted that). A remote reboot (tools/reboot-unlock) sets skip_menu=1 in
# grubenv for one boot: no wait, and always the password/remote entry, whatever the default.
# SYSTEMD_CRYPTSETUP_USE_TOKEN_MODULE=0: systemd-cryptsetup'"'"'s own FIDO2 code waits for the key
# (token-timeout) before it asks for the PIN. The libcryptsetup token module asks for the PIN first and
# waits forever, so a boot without the key never reached the passphrase (carbon, 2026-10-16 18:40).
# token-timeout=3s, was 20s (Ben 2026-11-07: "i really hate the 20 second timer"). 0 would mean wait forever.
# A plugged-in key is enumerated before systemd-cryptsetup starts (carbon 1.57 s vs 2.1 s, beast-arch 1.37 s vs 1.64 s).
set -e
if mountpoint -q /boot; then p=; else p=/boot; fi
boot_uuid=$(grub-probe --target=fs_uuid /boot)
boot_fs=$(grub-probe --target=fs /boot)
boot_pm=$(grub-probe --target=partmap /boot)
root_uuid=$(findmnt -no UUID /)
root_fs=$(findmnt -no FSTYPE /)
luks_dev=$(cryptsetup status root | awk '"'"'$1=="device:"{print $2}'"'"')
luks_uuid=$(blkid -s UUID -o value "$luks_dev")
[ -n "$boot_uuid" ] && [ -n "$root_uuid" ] && [ -n "$luks_uuid" ] || { echo "10_arch: could not read a UUID (not root?)" >&2; exit 1; }
keys=$(cryptsetup luksDump --dump-json-metadata "$luks_dev" | grep -o "\"type\": *\"systemd-fido2\"" | wc -l)
ucode=
for u in intel-ucode.img amd-ucode.img; do if [ -f "/boot/$u" ]; then ucode="$ucode$p/$u "; fi; done
# btrfs root (install.sh since 2026-10-09): the subvolume by name, as root-rollback replaces @ by name. Without it
# the kernel mounts the top level and boot fails (surfboard, the first btrfs machine to reach this, 2026-10-23).
rootflags=
if [ "$root_fs" = btrfs ]; then sv=$(findmnt -no FSROOT /); [ "$sv" = / ] || rootflags=" rootflags=subvol=${sv#/}"; fi
# zswap off: every machine swaps to zram.
common="root=UUID=$root_uuid rw rootfstype=$root_fs$rootflags zswap.enabled=0"
# The console palette from the first line of boot, so the disk-unlock prompt has it too (Ben 2026-11-08): the same
# 16 colours as CONSOLE_PALETTE (set_console_palette), whose setvtrgb unit runs only after the initramfs. Keep in step.
common="$common vt.default_red=40,255,80,241,189,255,139,248,77,255,90,244,64,255,154,230 vt.default_grn=42,85,250,250,147,121,233,248,77,110,247,249,162,146,237,230 vt.default_blu=54,85,123,140,249,198,253,242,77,103,142,157,157,208,254,230"
rd="rd.luks.name=$luks_uuid=root systemd.setenv=SYSTEMD_CRYPTSETUP_USE_TOKEN_MODULE=0"
tail=${GRUB_CMDLINE_LINUX_DEFAULT-loglevel=3 quiet}

entry() { # title, message, kernel options, image[, kernel: vmlinuz-linux]
  cat <<EOF
menuentry '"'"'$1'"'"' --class arch --class gnu-linux --class os {
	insmod all_video
	set gfxpayload=keep
	insmod gzio
	insmod part_$boot_pm
	insmod $boot_fs
	search --no-floppy --fs-uuid --set=root $boot_uuid
	echo '"'"'$2'"'"'
	linux $p/${5:-vmlinuz-linux} $3
	initrd $ucode$p/$4
}
EOF
}

REMOTE_FIRST="media-center surfboard"
pw="Arch Linux: password or remote unlock"; [ "$keys" -gt 0 ] || pw="Arch Linux"
# One boot without the menu, when tools/reboot-unlock asked for it, into the password/remote entry by title, whichever
# entry is the default; the flag clears itself (save_env needs the vfat /boot).
cat <<EOF
if [ "\${skip_menu}" = 1 ]; then
  set timeout=0
  set default="$pw"
  set skip_menu=
  save_env skip_menu
fi
EOF
pw_entry() { entry "$pw" "Passphrase prompt (no timer): type it here, or run: unlock <host> from another machine" \
  "$common $rd $tail" initramfs-linux.img; }
key_entry() { entry "Arch Linux: YubiKey on this machine" "Plug in the YubiKey (it waits for it): enter the PIN, then touch the key when asked" \
  "$common $rd rd.luks.options=$luks_uuid=fido2-device=auto,token-timeout=0 $tail" initramfs-linux.img; }
if [ "$keys" -eq 0 ]; then
  entry "$pw" "Passphrase unlock (no YubiKey enrolled here)" "$common $rd $tail" initramfs-linux.img
elif case " $REMOTE_FIRST " in *" $(uname -n) "*) true ;; *) false ;; esac; then
  pw_entry; key_entry
else
  key_entry; pw_entry
fi
if [ -f /boot/initramfs-linux-fallback.img ]; then
  entry "Arch Linux (fallback)" "Fallback image (mkinitcpio), passphrase unlock" \
    "$common cryptdevice=UUID=$luks_uuid:root $tail" initramfs-linux-fallback.img
fi
# A root shell without PAM (Ben 2026-12-16, fleet 39): only where root has a password (surfboard, media-center by his
# decision; `passwd -S` = P). surfboard 2026-12-16: a half-done upgrade removed krb5, pam_unix could not load, and no
# login, sudo or ssh worked; GRUB edits by hand at the console took many tries. emergency.target asks sulogin for the
# root password (no PAM), with only / mounted.
if [ "$(passwd -S root 2>/dev/null | cut -d" " -f2)" = P ]; then
  entry "Arch Linux: emergency shell (root password)" \
    "Repairs: unlock (here or unlock <host>), then the root password from KeePassXC. Only / is mounted" \
    "$common $rd systemd.unit=emergency.target" initramfs-linux.img
fi
# The spare kernel (fleet 66): the same dracut image type, so password or remote unlock, as the main entry offers.
if [ -f /boot/vmlinuz-linux-lts ] && [ -f /boot/initramfs-linux-lts.img ]; then
  entry "Arch Linux LTS (spare kernel): password or remote unlock" \
    "The LTS kernel, for when the main one fails: passphrase prompt, or unlock <host> from another machine" \
    "$common $rd $tail" initramfs-linux-lts.img vmlinuz-linux-lts
fi'

# pam_prepend <pam file> <what> <line>...: put the lines ahead of the file's first auth line (PAM_AT: the first
# line matching that regex instead), once: skipped when the last line is already there. A PAM file written from a
# bad match can lock you out, so it installs only when every line landed and the original line is still there.
pam_prepend() {
  local f=$1 what=$2 at=${PAM_AT:-^auth}; shift 2
  if grep -qxF "$(printf '%b' "${!#}")" "$f"; then ok "$what already in place ($f)"; return 0; fi
  if (( DRY_RUN )); then info "(dry run) would add to $f: $what"; return 0; fi
  local tmp first l; tmp="$(mktemp)"; first=$(grep -m1 -E "$at" "$f")
  awk -v add="$(printf '%b\n' "$@")" -v at="$at" '$0 ~ at && !d { print add; d=1 } { print }' "$f" > "$tmp"
  local ok=1
  for l in "$@"; do grep -qxF "$(printf '%b' "$l")" "$tmp" || ok=0; done
  [[ -n $first ]] && grep -qxF "$first" "$tmp" || ok=0
  if (( ok )); then run sudo install -m 644 "$tmp" "$f"; did "$what ($f)"
  else warn "could not place $what in $f -- left untouched"; fi
  rm -f "$tmp"
}

# The rescue-usb chore upgrades Ventoy on its stick itself (Ben, 2026-10-01; station-maintenance beast-arch 84) through
# this root-owned helper, which `sudo -n` may run with no password. The serial is baked in here, from bootstrap.conf at an
# fpush-reviewed run, so nothing running as $USER can aim a root disk-writer at another device. VentoyWorker.sh -u asks
# one y/n question, and any answer but y is exit 0: the chore re-reads the version afterwards instead of trusting rc.
setup_rescue_ventoy_upgrade() {
  [[ -n ${RESCUE_USB_SERIAL:-} ]] || return 0
  [[ $RESCUE_USB_SERIAL =~ ^[A-Za-z0-9_.-]+$ ]] || { warn "RESCUE_USB_SERIAL has unexpected characters -- no Ventoy upgrades"; return 0; }
  local bin=/usr/local/bin/rescue-ventoy-upgrade
  put_etc_file "$bin" "#!/bin/sh
# Written by arch-bootstrap (setup_rescue_ventoy_upgrade, RESCUE_USB_SERIAL). Moves Ventoy on the rescue stick, and only
# that stick, up to the installed ventoy-bin.
[ \$# -eq 0 ] || { echo 'rescue-ventoy-upgrade takes no arguments' >&2; exit 2; }
disk=\$(lsblk -dno PATH,SERIAL,TRAN | awk '\$2==\"$RESCUE_USB_SERIAL\" && \$3==\"usb\" {print \$1}')
[ -n \"\$disk\" ] || { echo 'rescue stick not plugged in' >&2; exit 75; }
for p in \$(lsblk -lnpo PATH,MOUNTPOINT \"\$disk\" | awk 'NF==2 {print \$1}'); do umount \"\$p\" || exit 1; done
echo y | /usr/bin/ventoy -u \"\$disk\"" "rescue-ventoy-upgrade" || true
  [[ -x $bin ]] || run sudo chmod 755 "$bin"
  # The chore runs from the user manager, which polkit never counts as the active session, so udisks wants a password
  # to mount VTOYEFI (failed 2026-11-16 00:28; the data partition only worked because the desktop had automounted it).
  # This stick alone, by serial, for this user.
  put_etc_file /etc/polkit-1/rules.d/50-rescue-usb-mount.rules "// Written by arch-bootstrap (setup_rescue_ventoy_upgrade): the rescue-usb chore mounts the rescue stick unattended.
polkit.addRule(function(action, subject) {
  if ((action.id == 'org.freedesktop.udisks2.filesystem-mount' ||
       action.id == 'org.freedesktop.udisks2.filesystem-mount-other-seat') &&
      subject.user == '$USER' && action.lookup('drive.serial') == '$RESCUE_USB_SERIAL')
    return polkit.Result.YES;
});" "polkit: $USER mounts the rescue stick without a password" || true
  local sf=/etc/sudoers.d/20-rescue-ventoy-upgrade tmp; tmp=$(mktemp)
  printf '%s\n' "$USER ALL=(root) NOPASSWD: $bin \"\"" >"$tmp"
  if sudo -n cmp -s "$tmp" "$sf" 2>/dev/null; then
    ok "sudo rescue-ventoy-upgrade: no password"
  elif run sudo visudo -cqf "$tmp" && run sudo install -m 440 -o root -g root "$tmp" "$sf"; then
    did "sudo rescue-ventoy-upgrade: no password ($sf)"
  else
    warn "could not write $sf"
  fi
  rm -f "$tmp"
}

# rootctl (station-maintenance fleet 55, Ben 2026-11-27: "the root helper is ok"): the routine root steps an agent may
# take without Ben -- read logs, SMART, failed units, restart units on a fixed list, prune caches. Its whole allowlist
# lives in the root-owned copy (/usr/local/bin/rootctl, from root/rootctl here); `sudo rootctl` is the only NOPASSWD.
setup_rootctl() {
  local src="$SCRIPT_DIR/root/rootctl" bin=/usr/local/bin/rootctl sf=/etc/sudoers.d/22-rootctl tmp
  [[ -f $src ]] || { warn "rootctl: $src missing"; return 0; }
  if sudo -n cmp -s "$src" "$bin" 2>/dev/null; then
    ok "rootctl in place ($bin)"
  elif (( DRY_RUN )); then
    info "(dry run) would install $bin"
  elif run sudo install -m 755 -o root -g root "$src" "$bin"; then
    did "installed $bin"
  else
    warn "could not install $bin"; return 0
  fi
  tmp=$(mktemp)
  printf '%s\n' "$USER ALL=(root) NOPASSWD: $bin" >"$tmp"
  if sudo -n cmp -s "$tmp" "$sf" 2>/dev/null; then
    ok "sudo rootctl: no password"
  elif (( DRY_RUN )); then
    info "(dry run) would write $sf"
  elif run sudo visudo -cqf "$tmp" && run sudo install -m 440 -o root -g root "$tmp" "$sf"; then
    did "sudo rootctl: no password ($sf)"
  else
    warn "could not write $sf"
  fi
  rm -f "$tmp"
}

# gh-dash (Ben 2026-11-08): PRs and issues across repos in one terminal dashboard, as a gh extension from its author's
# repo (dlvhdr/gh-dash; the AUR copies have 2-3 votes). Only where gh is logged in: it is useless without a token,
# and tokens stay off the dirty machines (beast-arch 94). Kept on the latest release, as the herdr plugins are.
# Its Dracula theme is in the dotfiles (~/.config/gh-dash/config.yml).
setup_gh_dash() {
  have gh && gh auth status >/dev/null 2>&1 || return 0
  if gh extension list 2>/dev/null | grep -q 'dlvhdr/gh-dash'; then
    gh extension upgrade gh-dash >/dev/null 2>&1 && ok "gh-dash on its latest release" || warn "gh-dash: upgrade failed (offline?)"
  else
    run gh extension install dlvhdr/gh-dash && did "gh-dash installed (gh dash)"
  fi
}

# log-purge (every machine; Ben 2026-11-08: "purges login logs in case i accidentally reveal a password"): a password
# typed into a username field is kept by the failed-login record (/var/log/btmp, `lastb`) and by the journal (sshd's
# "Invalid user ...", PAM's user=). On the 1st and 15th at 03:00 (or at the next boot after a missed one) it empties
# btmp and drops journal entries older than 14 days. By hand: `sudo log-purge`, or `sudo log-purge --all` right after a
# slip, which also drops every journal file but the one being written. Shell history (zsh, atuin) is not touched.
# The cost: no machine keeps more than ~2 weeks of journal, which task investigations used to read back further.
setup_log_purge() {
  put_etc_file /usr/local/sbin/log-purge '#!/bin/sh
# Written by arch-bootstrap (setup_log_purge). Empties the failed-login record and ages out the journal.
# log-purge        : btmp emptied, journal entries older than 14 days dropped (what the timer runs)
# log-purge --all  : btmp emptied, and every journal file but the one being written now dropped
set -e
[ "$(id -u)" = 0 ] || { echo "log-purge: run it as root (sudo log-purge)" >&2; exit 1; }
: > /var/log/btmp
journalctl --rotate >/dev/null
if [ "${1:-}" = --all ]; then journalctl --vacuum-time=1s >/dev/null 2>&1; else journalctl --vacuum-time=14d >/dev/null 2>&1; fi
echo "log-purge: btmp emptied; journal $(journalctl --disk-usage | sed "s/.*take up //")"' "log-purge (btmp + journal age-out)" || true
  [[ -x /usr/local/sbin/log-purge ]] || run sudo chmod 755 /usr/local/sbin/log-purge
  put_etc_file /etc/systemd/system/log-purge.service "# Written by arch-bootstrap (setup_log_purge).
[Unit]
Description=Purge login logs: empty btmp, drop journal entries older than 14 days

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/log-purge" "log-purge unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/log-purge.timer "# Written by arch-bootstrap (setup_log_purge).
[Unit]
Description=Purge login logs on the 1st and 15th of each month

[Timer]
OnCalendar=*-*-01,15 03:00
Persistent=true

[Install]
WantedBy=timers.target" "log-purge timer (1st and 15th)" && run sudo systemctl daemon-reload
  if systemctl is-enabled --quiet log-purge.timer 2>/dev/null; then ok "log-purge timer on (1st and 15th)"
  else run sudo systemctl enable --now log-purge.timer; did "log-purge timer on: btmp emptied, journal kept to 14 days, 1st and 15th"; fi
}

# setup_docker_prune (station-maintenance fleet 39, 2026-12-07): on CI hosts (user ci: condor execute, surfboard and
# beast-arch) Docker lives on /, and nothing ever removed what CI left: surfboard held 38 unused volumes (11G, the
# nihongo postgres service containers) and 10.6G of images, 21G of a 47G root that filled and blocked fpush. Weekly:
# stopped containers, images unused for a week, every unused volume, build cache. Running containers keep theirs.
setup_docker_prune() {
  have docker && id ci >/dev/null 2>&1 || return 0
  put_etc_file /etc/systemd/system/docker-prune.service "# Written by arch-bootstrap (setup_docker_prune, fleet 39).
[Unit]
Description=Remove what CI left in Docker: stopped containers, week-old unused images, unused volumes, build cache
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=-/usr/bin/docker container prune -f
ExecStart=-/usr/bin/docker image prune -af --filter until=168h
ExecStart=-/usr/bin/docker volume prune -af
ExecStart=-/usr/bin/docker builder prune -af --filter until=168h" "docker-prune unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/docker-prune.timer "# Written by arch-bootstrap (setup_docker_prune, fleet 39).
[Unit]
Description=Weekly Docker prune on a CI host

[Timer]
OnCalendar=Sun 04:30
Persistent=true

[Install]
WantedBy=timers.target" "docker-prune timer (weekly)" && run sudo systemctl daemon-reload
  if systemctl is-enabled --quiet docker-prune.timer 2>/dev/null; then ok "docker-prune timer on (weekly)"
  else run sudo systemctl enable --now docker-prune.timer; did "docker-prune timer on: CI's Docker leftovers removed weekly"; fi
}

# setup_ci_cache_cap (station-maintenance fleet 74, 2026-12-27): surfboard's /home fell to 12 G free under CI's and
# fleet-run's caches, whose own caps never look at the disk. Hourly, as root, on hosts with those users: root/ci-cache-cap
# drops the oldest caches when space runs low. `sudo ci-cache-cap -n` says what it would remove.
setup_ci_cache_cap() {
  local src="$SCRIPT_DIR/root/ci-cache-cap" bin=/usr/local/bin/ci-cache-cap
  id ci >/dev/null 2>&1 || id fleetjob >/dev/null 2>&1 || return 0
  [[ -f $src ]] || { warn "ci-cache-cap: $src missing"; return 0; }
  if cmp -s "$src" "$bin"; then ok "ci-cache-cap in place ($bin)"
  elif (( DRY_RUN )); then info "(dry run) would install $bin"
  elif run sudo install -m 755 -o root -g root "$src" "$bin"; then did "installed $bin"
  else warn "could not install $bin"; return 0; fi
  put_etc_file /etc/systemd/system/ci-cache-cap.service "# Written by arch-bootstrap (setup_ci_cache_cap, fleet 74).
[Unit]
Description=Drop the oldest CI and fleet-run caches when their disk runs low

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=$bin" "ci-cache-cap unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/ci-cache-cap.timer "# Written by arch-bootstrap (setup_ci_cache_cap, fleet 74).
[Unit]
Description=Hourly CI cache cap

[Timer]
OnBootSec=10min
OnCalendar=hourly
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target" "ci-cache-cap timer (hourly)" && run sudo systemctl daemon-reload
  if systemctl is-enabled --quiet ci-cache-cap.timer 2>/dev/null; then ok "ci-cache-cap timer on (hourly)"
  else run sudo systemctl enable --now ci-cache-cap.timer; did "ci-cache-cap timer on: the oldest CI caches go when the disk runs low"; fi
}

# setup_disk_report (station-maintenance fleet 74, Ben 2026-12-09): agents run as ben and see 4 K for every dir they
# cannot read (/home/ci, /root, runner homes), so finding what filled surfboard's /home on 2026-12-09 took two root
# scripts and two YubiKey touches, and one wrong guess. Daily, as root: each local filesystem's usage and its largest
# dirs (depth 3) to /var/lib/disk-report/du.txt, readable by all: names and sizes only. low-disk quotes it.
setup_disk_report() {
  put_etc_file /usr/local/lib/disk-report.sh '#!/bin/bash
# Written by arch-bootstrap (setup_disk_report, fleet 74). Run by disk-report.service as root.
set -u
out=/var/lib/disk-report/du.txt; mkdir -p "${out%/*}"; tmp=$(mktemp "$out.XXXX")
x=(-x tmpfs -x devtmpfs -x efivarfs -x squashfs -x overlay -x iso9660 -x vfat)
{
  echo "disk-report $(uname -n) $(date -Is)"
  df -h --local --output=pcent,avail,size,target "${x[@]}" | { read -r h; echo "$h"; sort -u -k4; }
  df --local --output=target "${x[@]}" | tail -n +2 | sort -u | while read -r m; do
    case $m in /run/media/*|/srv/media/*) continue ;; esac
    echo; echo "== $m"
    du -xh --max-depth=3 "$m" 2>/dev/null | sort -h | tail -25
  done
} > "$tmp"
chmod 644 "$tmp"; mv "$tmp" "$out"' "disk-report script" || true
  put_etc_file /etc/systemd/system/disk-report.service "# Written by arch-bootstrap (setup_disk_report, fleet 74).
[Unit]
Description=Daily: each filesystem's largest dirs, as root, to /var/lib/disk-report/du.txt for agents

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=/bin/bash /usr/local/lib/disk-report.sh" "disk-report unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/disk-report.timer "# Written by arch-bootstrap (setup_disk_report, fleet 74).
[Unit]
Description=Daily disk report

[Timer]
OnBootSec=20min
OnCalendar=*-*-* 05:10
Persistent=true

[Install]
WantedBy=timers.target" "disk-report timer (daily)" && run sudo systemctl daemon-reload
  if systemctl is-enabled --quiet disk-report.timer 2>/dev/null; then ok "disk-report timer on (daily)"
  else run sudo systemctl enable --now disk-report.timer; did "disk-report timer on: /var/lib/disk-report/du.txt daily"; fi
}

# setup_config_drift (Ben 2026-12-20, fleet 39 OSS round 9: "aconfmgr - as a drift detector only"): aconfmgr, at a
# pinned commit (its AUR package, aconfmgr-git, builds upstream's head), never applies anything. After each apply's
# verify, fleet-drift snapshot saves what aconfmgr sees (packages; files under /etc, /usr, /boot, /opt that no package
# owns or that differ from their package); daily, fleet-drift check saves again and writes what changed since to
# /var/lib/fleet-drift/report: a change no apply made. Root-only copies (files may hold secrets); the report names
# paths and packages only. Report-only until its ignores are tuned on the five machines; then a drift fails.
ACONFMGR_URL=https://github.com/CyberShadow/aconfmgr.git
ACONFMGR_COMMIT=85d645b99201baa6c9a493adf1084ea6a043d750   # 2026-11-22; read: bash, saves only with `save`
setup_config_drift() {
  local d=/usr/local/lib/aconfmgr tmp
  if [[ $(sudo git -C "$d" rev-parse HEAD 2>/dev/null) == "$ACONFMGR_COMMIT" ]]; then ok "aconfmgr at ${ACONFMGR_COMMIT:0:7}"
  elif (( DRY_RUN )); then info "(dry run) would check out aconfmgr ${ACONFMGR_COMMIT:0:7} into $d"
  else
    tmp=$(mktemp -d)
    if git clone -q "$ACONFMGR_URL" "$tmp/a" && git -C "$tmp/a" checkout -q "$ACONFMGR_COMMIT"; then
      if run sudo rm -rf "$d" && run sudo cp -r "$tmp/a" "$d" && run sudo chown -R root:root "$d"; then did "aconfmgr ${ACONFMGR_COMMIT:0:7} in $d"
      else warn "aconfmgr: could not install into $d"; fi
    else warn "aconfmgr: clone of ${ACONFMGR_COMMIT:0:7} failed -- next run"; fi
    rm -rf "$tmp"
  fi
  put_etc_file /usr/local/bin/fleet-drift '#!/bin/bash
# Written by arch-bootstrap (setup_config_drift, fleet 39). fleet-drift snapshot|check, as root. See bootstrap.sh.
set -uo pipefail; umask 077
d=/var/lib/fleet-drift; mkdir -p "$d"; chmod 755 "$d"
exec 9> "$d/lock"; flock 9
# The copies live on /home: three at once (base, new, the aconfmgr tmp) took / on beast-arch from 9.0G to 5.0G free (2026-12-27).
w=/home/.fleet-drift; mkdir -p "$w"; chmod 700 "$w"; a=/usr/local/lib/aconfmgr
failed() { echo "FAIL aconfmgr save (log $w/save.log)" > "$d/report.tmp"; chmod 644 "$d/report.tmp"; mv "$d/report.tmp" "$d/report"; exit 1; }
save() {   # an empty aconfmgr config but for the ignores: 99-unsorted.sh is the system as aconfmgr sees it
  rm -rf "$1"; mkdir -p "$1"
  { echo "IgnorePath \"*/__pycache__/*\""
    # only /etc, /usr, /boot, /opt: the aconfmgr find crosses mounts and copies every unowned file (docker, media, snapshots)
    for p in /* /.[!.]*; do case $p in /etc|/usr|/boot|/opt|/bin|/lib|/lib64|/sbin) ;; *) echo "IgnorePath \"$p\"";; esac; done
    # unpacked downloads, not config: 1 GB copied per snapshot on beast-arch, two copies at once, / down to 3G (2026-12-26)
    echo "IgnorePath \"/opt/actions-runner/*\""; echo "IgnorePath \"/opt/condor-*\""
    echo "IgnorePath \"/etc/pacman.d/gnupg/*\""; echo "IgnorePath \"/etc/ld.so.cache\""
    # its own tmp; what every fpush rewrites on its own (ssh KRL, host certificate)
    echo "IgnorePath \"$a\""; echo "IgnorePath \"/etc/ssh/revoked.krl\""; echo "IgnorePath \"/etc/ssh/ssh_host_ed25519_key-cert.pub\""
    # a replaced kernel, kept until the reboot: no package owns it, 17700 of the 19200 files on beast-arch, each some forks
    for p in /usr/lib/modules/*/; do pacman -Qqo "$p" >/dev/null 2>&1 || echo "IgnorePath \"$p*\""; done
    # after the reboot it sits in .old, which the glob above skips: 26500 of the 26531 report lines on surfboard (2026-12-28)
    echo "IgnorePath \"/usr/lib/modules/.old\""
    # rebuilt by systemd at the first boot after an update
    echo "IgnorePath \"/etc/udev/hwdb.bin\""; echo "IgnorePath \"/etc/.updated\""
  } > "$1/10-ignores.sh"
  rm -rf "$a/tmp"; mkdir -p "$w/tmp"; ln -s "$w/tmp" "$a/tmp"
  # from its own dir: elsewhere aconfmgr sources /usr/lib/aconfmgr, the package path, and fails (fpush 12-23 12:56)
  (cd "$a" && exec nice -n 19 ionice -c 3 ./aconfmgr -c "$1" --yes save) > "$w/save.log" 2>&1; local rc=$?
  rm -rf "$w/tmp"; return $rc; }
case ${1:-} in
  snapshot) save "$w/new" || failed
            rm -rf "$w/base"; mv "$w/new" "$w/base"; date -Is > "$d/snapshot-at"; chmod 644 "$d/snapshot-at"
            rm -rf "$d/base" "$d/new" "$d/save.log" ;;   # the copies it kept on / until 2026-12-27
  check)    [[ -d $w/base ]] || exec "$0" snapshot
            save "$w/new" || failed
            { echo "fleet-drift $(uname -n) $(date -Is): changes since the snapshot of $(cat "$d/snapshot-at" 2>/dev/null)"
              diff "$w/base/99-unsorted.sh" "$w/new/99-unsorted.sh" | grep "^[<>] *[^<># ]"   # not its dated comments
              diff -rq --no-dereference "$w/base/files" "$w/new/files" 2>/dev/null | sed "s|$w/base/files||g; s|$w/new/files||g"
            } > "$d/report.tmp"; chmod 644 "$d/report.tmp"; mv "$d/report.tmp" "$d/report"
            rm -rf "$w/new" ;;
  *) echo "usage: fleet-drift snapshot|check" >&2; exit 2 ;;
esac' "fleet-drift script" && run sudo chmod 755 /usr/local/bin/fleet-drift
  # Nice only ranks processes within one cgroup, and system.slice weighs the same as user.slice: the save took a whole core
  # from the desktop for up to 6 h after each apply (micro 2026-12-26). A top-level slice of its own yields to both.
  put_etc_file /etc/systemd/system/fleetidle.slice "# Written by arch-bootstrap (setup_config_drift, fleet 39).
[Unit]
Description=Fleet jobs that run only on CPU nobody else wants

[Slice]
CPUWeight=idle
IOWeight=1
MemoryHigh=1G" "fleetidle.slice (idle CPU weight)" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/fleet-drift-snapshot.service "# Written by arch-bootstrap (setup_config_drift, fleet 39).
[Unit]
Description=Config drift: aconfmgr snapshot of this machine as the apply left it

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
Slice=fleetidle.slice
ExecStart=/usr/local/bin/fleet-drift snapshot" "fleet-drift snapshot unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/fleet-drift-check.service "# Written by arch-bootstrap (setup_config_drift, fleet 39).
[Unit]
Description=Config drift: what changed since the last apply, to /var/lib/fleet-drift/report

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
Slice=fleetidle.slice
ExecStart=/usr/local/bin/fleet-drift check" "fleet-drift check unit" && run sudo systemctl daemon-reload
  put_etc_file /etc/systemd/system/fleet-drift-check.timer "# Written by arch-bootstrap (setup_config_drift, fleet 39).
[Unit]
Description=Daily config drift check

[Timer]
OnCalendar=*-*-* 04:40
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target" "fleet-drift check timer (daily)" && run sudo systemctl daemon-reload
  # --now and is-active: enabled only, it waited for a reboot, and four hosts never checked at all (12-23 to 12-27)
  if systemctl is-enabled --quiet fleet-drift-check.timer 2>/dev/null && systemctl is-active --quiet fleet-drift-check.timer; then ok "fleet-drift check timer on (daily)"
  elif run sudo systemctl enable --now fleet-drift-check.timer; then did "fleet-drift check timer on: /var/lib/fleet-drift/report daily"
  else warn "fleet-drift check timer not enabled"; fi
}

# setup_ci_subvols (fleet 39, Ben 2026-12-07): on a btrfs root with snapper (surfboard), Docker's and containerd's data
# become their own subvolumes, which snapper's snapshots of / skip: on 2026-12-07 ten snapshots held CI's deleted images
# and volumes, so a prune freed nothing and / filled. Recreated EMPTY, not copied: it is all cache (CI pulls the images
# again; the weekly prune drops unused volumes anyway), and a copy would break a btrfs storage driver's own subvolumes.
# Only while no CI runs (no process of user ci, no container); otherwise the next run does it.
setup_ci_subvols() {
  have docker && id ci >/dev/null 2>&1 || return 0
  [[ $(findmnt -no FSTYPE /) == btrfs ]] || return 0
  local d todo=()
  for d in /var/lib/docker /var/lib/containerd; do
    [[ -d $d && $(stat -c %i "$d") != 256 ]] && todo+=("$d")
  done
  (( ${#todo[@]} )) || { ok "Docker data in its own btrfs subvolumes (out of /'s snapshots)"; return 0; }
  (( DRY_RUN )) && { info "(dry run) would recreate ${todo[*]} as empty btrfs subvolumes"; return 0; }
  if pgrep -u ci >/dev/null || [[ -n $(sudo docker ps -q 2>/dev/null) ]]; then
    info "CI is running: ${todo[*]} become subvolumes at the next run"; return 0
  fi
  run sudo systemctl stop docker.socket docker.service containerd.service
  for d in "${todo[@]}"; do
    if run sudo mv "$d" "$d.old" && run sudo btrfs subvolume create "$d" >/dev/null; then
      run sudo rm -rf "$d.old" || warn "$d.old left behind: remove it by hand"
      did "$d is its own btrfs subvolume now (empty: CI pulls its images again)"
    else
      warn "$d: could not make it a subvolume"; [[ -d $d ]] || run sudo mv "$d.old" "$d" || warn "$d is at $d.old"
    fi
  done
  run sudo systemctl start docker.service || warn "docker did not start again: sudo systemctl start docker"
}

# One DHCP client per NIC (station-maintenance beast-arch 147, 2026-11-08). archinstall left systemd-networkd enabled on
# beast-arch beside NetworkManager, so enp3s0 held two leases (.69 networkd, .74 NM) and every tailnet peer alternated
# between them: 155 of micro's 157 real path moves on 2026-11-07. Stage 60, not 40, and no prompt, so an fpush applies it
# (Ben: "doesn't the fpush turn off the second dhcp client?"). Guarded for a machine reached over the network: networkd
# goes only when NetworkManager has every link networkd configures connected, so no link is left without a manager.
# Only the unit goes: dracut copies /etc/systemd/network/*.network into the initramfs (the remote-unlock network).
single_dhcp_client() {
  systemctl -q is-enabled NetworkManager 2>/dev/null && systemctl -q is-enabled systemd-networkd 2>/dev/null || return 0
  local l nm
  nm=$(nmcli -t -f DEVICE,STATE device 2>/dev/null)
  for l in $(networkctl list --no-legend 2>/dev/null | awk '$5=="configured"{print $2}'); do
    if ! grep -qx "$l:connected" <<<"$nm"; then
      warn "systemd-networkd and NetworkManager both enabled, but NetworkManager has not connected $l: left alone"
      return 0
    fi
  done
  # Disable only, from the next boot. `disable --now` failed the fpush on beast-arch (2026-11-08 18:51, Ben -2):
  # networkd's four other sockets (varlink, varlink-metrics, resolve-hook) were still active and systemd cancelled the
  # stop ("Job for systemd-networkd.socket canceled"), exit 1, which ended stage 60 before ssh, boot and the rest ran.
  # The disable itself had gone through. No live stop: this runs over the network on the machine it would cut off.
  local en; en=$(systemctl list-unit-files --no-legend --state=enabled 'systemd-networkd*' 2>/dev/null | awk '{print $1}')
  # shellcheck disable=SC2086 # unit names, one word each
  if run sudo systemctl disable $en; then did "systemd-networkd disabled from the next boot (NetworkManager manages every link it had)"
  else warn "could not disable systemd-networkd ($en): left as it is"; fi
  return 0
}

# pacoloco on the media-center profile: a pull-through cache of the Arch Linux Archive for the home machines
# (station-maintenance fleet 6, Ben 2026-11-08). Clients reach it through pin_repo_date's first Server line.
# Files unused for 30 days are purged by pacoloco itself.
setup_package_cache() {
  profile_on media-center || return 0
  have pacoloco || { warn "pacoloco not installed (pkglist-profile-media-center.txt)"; return 0; }
  # The cache lives on the home drive (Ben 2026-11-13: / is 32G and filled to 4.2G free; /home has 120G). The unit
  # waits for that mount; the old /var/cache/pacoloco is moved over once (station-maintenance fleet 6).
  local cache=/home/pacoloco restart=0
  if [[ -d $cache ]]; then ok "pacoloco cache dir $cache"
  else run sudo install -d -o pacoloco -g pacoloco -m 755 "$cache" && did "pacoloco cache dir $cache"; fi
  if [[ -d /var/cache/pacoloco/pkgs && ! -e $cache/pkgs ]]; then
    run sudo systemctl stop pacoloco.service
    run sudo mv /var/cache/pacoloco/pkgs "$cache/pkgs" && did "pacoloco cache moved to $cache ($(du -sh "$cache/pkgs" 2>/dev/null | cut -f1))"
    restart=1
  fi
  if put_etc_file /etc/systemd/system/pacoloco.service.d/home.conf "# Written by arch-bootstrap (setup_package_cache): the cache is on /home.
[Unit]
RequiresMountsFor=$cache" "pacoloco waits for /home"; then
    run sudo systemctl daemon-reload
    restart=1
  fi
  if put_etc_file /etc/pacoloco.yaml "# Written by arch-bootstrap (setup_package_cache, station-maintenance fleet 6).
cache_dir: $cache
port: 9129
download_timeout: 3600
purge_files_after: 2592000
repos:
  archive:
    url: https://archive.archlinux.org/repos${PKG_MIRROR_URL:+
  mirror:
    url: $PKG_MIRROR_URL}" "pacoloco config (the archive, and a mirror for current files)"; then
    restart=1
  fi
  if (( restart )); then
    run sudo systemctl restart pacoloco.service && did "pacoloco restarted on $cache"
  fi
  if ! systemctl -q is-enabled pacoloco.service 2>/dev/null; then
    run sudo systemctl enable --now pacoloco.service && did "pacoloco serving the package cache on :9129"
  fi
  return 0
}

stage_services() {
  stage_banner "60 services -- system and user units"

  enable_system_units
  single_dhcp_client
  setup_package_cache
  harden_sshd
  stop_sshd_no_inbound
  ssh_tailnet_peers
  ssh_cloud_boxes
  restart_stale_tailscaled
  install_chores
  setup_log_purge
  setup_docker_prune
  setup_disk_report
  setup_ci_cache_cap
  setup_config_drift
  setup_ci_subvols
  setup_gh_dash
  install_rclone_conf
  espanso_skip_wizard
  keepassxc_seed_config
  install_cursor_theme
  install_keymapp
  install_icon_theme
  theme_launcher_icons
  setup_dracula_tray_images
  update_wallpapers
  # Vivaldi's Dracula theme (tools/vivaldi-theme; Ben 2026-11-07, "option 2"). Vivaldi must be closed: it rewrites
  # its Preferences on exit, so a run with it open writes nothing and leaves a todo; the next fpush tries again.
  local vtrc=0
  if (( DRY_RUN )); then python3 -I "$SCRIPT_DIR/tools/vivaldi-theme" --dry-run || true
  else
    python3 -I "$SCRIPT_DIR/tools/vivaldi-theme" || vtrc=$?
    case $vtrc in
      0) ok "Vivaldi theme: Dracula" ;;
      3) info "Vivaldi is open: chore vivaldi-theme sets its Dracula theme once it is closed (every 10 min, and at login)" ;;
      *) warn "vivaldi-theme failed (exit $vtrc)" ;;
    esac
  fi
  manage_tmp_storage
  user_tmp_cleanup
  install_system_dropins
  setup_rescue_ventoy_upgrade
  setup_rootctl
  setup_yubikey
  setup_zsa
  setup_wake
  setup_atuin     # services, not stage_session: fpush never runs stage_session (the 11-03 import never happened)
  setup_boot
  install_browser_search_policy
  tune_storage_and_swap
  tune_disk_stalls
  harden_kernel
  start_dotfile_user_units
  setup_condor
  harden_standing_runner
  setup_nomad
  setup_ci_desk_yield
  apply_lean_profile
  set_console_font
  set_console_palette
  set_console_issue
  remove_kmscon
  setup_games_at_login
  setup_lid
  setup_pointer
  setup_tlp
  setup_kernel_modules_hook
  setup_caps_escape
  setup_touchpad_quirks
  setup_x131e_brightness_keys
  setup_firewall
  disable_llmnr
  set_wireless_regdom
  setup_encrypted_swap
  setup_media_drives
  setup_store
  setup_beszel_agent
  setup_castiron
  configure_earlyoom
  configure_ananicy
  setup_adguardhome
  setup_cred_proxy
  setup_dns_vip
  setup_opensnitch
  configure_smartd
  setup_clamav_onaccess

  # ---- login keyring auto-unlock (added 2026-08-23) ---------------------------
  #
  # Without this the login keyring stays LOCKED for the whole session: git's
  # libsecret credential helper cannot store anything, and Emacs/Forge cannot read
  # a token back out. This box logs in on a TTY and then runs startx, so
  # /etc/pam.d/login is the stack that actually runs. A display-manager setup would
  # need that DM's own PAM file instead -- do not assume this one covers it.
  #
  # `auth` captures the login password. When the keyring daemon is not up yet,
  # gkr-pam stashes it and unlocks at `session` open, so that race resolves itself
  # -- "unable to locate daemon control file" in the journal is normal, not a fault.
  # `password` keeps the keyring password in step when the login password changes.
  #
  # The keyring password must EQUAL the login password or the unlock fails silently.
  # This does NOT repair a keyring created earlier under a different password: for
  # that, delete ~/.local/share/keyrings/login.keyring and let the next login make a
  # new one. Be aware that deleting it leaves NO collection until that next login,
  # during which clients report "object does not exist" rather than "locked".
  local pamfile=/etc/pam.d/login
  if [[ ! -f $pamfile ]]; then
    warn "$pamfile missing -- skipping keyring auto-unlock"
  elif grep -q 'pam_gnome_keyring' "$pamfile"; then
    ok "pam_gnome_keyring already wired into $pamfile"
  elif (( DRY_RUN )); then
    info "(dry run) would add pam_gnome_keyring lines to $pamfile"
  else
    local tmppam; tmppam="$(mktemp)"
    awk '
      { print }
      /^auth[[:space:]]+include[[:space:]]+system-local-login/ && !a {
        print "auth       optional     pam_gnome_keyring.so"; a=1 }
      /^session[[:space:]]+include[[:space:]]+system-local-login/ && !s {
        print "session    optional     pam_gnome_keyring.so auto_start"; s=1 }
      /^password[[:space:]]+include[[:space:]]+system-local-login/ && !p {
        print "password   optional     pam_gnome_keyring.so"; p=1 }
    ' "$pamfile" > "$tmppam"

    # Refuse to install anything that did not gain all three lines. A PAM file
    # written from a partial match can lock you out of the console, and that is a
    # far worse failure than a locked keyring.
    if [[ $(grep -c 'pam_gnome_keyring' "$tmppam") -eq 3 ]]; then
      run sudo install -m 644 "$tmppam" "$pamfile"
      did "wired pam_gnome_keyring into $pamfile"
      # PAM runs at LOGIN. The session this bootstrap runs in logged in before
      # these lines existed, so it has no login keyring -- and the first app that
      # asks for one under X gets a "create a new keyring" prompt instead. On
      # 2026-09-30 that made a second keyring, `Default_Keyring`, the default, and
      # it stayed locked at every later login.
      todo "log out and back in BEFORE startx, so PAM creates the login keyring"
    else
      warn "could not place all three pam_gnome_keyring lines -- $pamfile left untouched"
      warn "add them by hand: auth/session(auto_start)/password optional pam_gnome_keyring.so"
    fi
    rm -f "$tmppam"
  fi

  # Only the keyring named `login` is unlocked by PAM. If the default alias names
  # any other, apps store their secrets where nothing unlocks them and prompt at
  # every login. tools/keyring-to-login moves the items (backup, copy, read back,
  # switch the alias, then delete originals). It needs the session's D-Bus and both
  # keyrings unlocked, so it runs only under X; exit 3 (locked / no login keyring)
  # becomes a todo. install.sh now wires PAM at install time, so new machines should
  # not reach this branch; beast-arch, carbon and micro all did.
  local kdefault="${XDG_DATA_HOME:-$HOME/.local/share}/keyrings/default"
  if [[ -f $kdefault ]] && [[ "$(cat "$kdefault")" != login ]]; then
    warn "default keyring is '$(cat "$kdefault")', not 'login' -- it will not unlock at login"
    if [[ -z ${DISPLAY:-} ]]; then
      todo "from X:  $SCRIPT_DIR/tools/keyring-to-login"
    elif (( DRY_RUN )); then
      python3 "$SCRIPT_DIR/tools/keyring-to-login" --dry-run || true
    else
      local krc=0
      python3 "$SCRIPT_DIR/tools/keyring-to-login" || krc=$?
      case $krc in
        0) did "keyring items moved into 'login', default switched -- log out and back in to check" ;;
        3) todo "unlock both keyrings (seahorse), then:  $SCRIPT_DIR/tools/keyring-to-login" ;;
        *) warn "keyring-to-login failed (exit $krc) -- backup in ~/keyrings-backup-*.tar.gz" ;;
      esac
    fi
  elif [[ -f $kdefault ]]; then
    ok "default keyring is 'login'"
  fi

  # NOTE: user units live in ~/.config/systemd/user. systemd does NOT honour
  # XDG_CONFIG_HOME for unit lookup, so this path stays .config even on a box
  # with a non-standard config root. This bites people constantly.
  local unit_dir="$HOME/.config/systemd/user"
  run mkdir -p "$unit_dir"

  # The obsidian-sync unit is generated by the obsidian stage (obsidian_sync_unit),
  # which runs AFTER this one and only under X -- a unit for a vault that is not
  # bound yet would just crash-loop.

  # herdr's update (graceful, live handoff) and its integrations, machines and skill: also here, since toolchains is
  # not an fpush stage and the 0.9.5 update would never have reached a host (station-maintenance fleet 26). Before the
  # plugins, which may need the newer herdr. Both are idempotent, so a full bootstrap running them twice only says ok.
  install_self_distributed_binaries
  install_devvm
  install_nono
  install_gvisor
  install_microsandbox
  install_lean
  install_srt_pinned
  install_activitywatch
  install_herdr_integrations
  # Here, not in toolchains: fpush runs this stage by default, so plugins follow their releases (beast-arch 118/119).
  install_tui_plugins
  install_barva
  install_gpu_clis
  [[ -f ${ZSH:-$HOME/.oh-my-zsh}/oh-my-zsh.sh ]] && install_oh_my_zsh   # every run: a new plugin or pin reaches set-up machines (fzf-tab never did, 2026-12-04)
  install_agent_upgrade
  install_agent_refresh
  install_browser_steering
  update_point_here
  install_herdr_decide
  check_micro_pins
  install_keybind_find
  install_idle_games
  install_voxl
  set_default_pdf_viewer
  set_default_browser_lean
  keep_obsidian_sync_running
}

# Generate and (once the vault is usable) enable the obsidian-sync user unit.
# Called at the end of stage_obsidian. It lived in stage 60 until 2026-09-30, when
# the obsidian stage moved after services and under X -- in services it ran
# before any vault could be bound, and only a later `--redo services` enabled it.
obsidian_sync_unit() {
  local unit_dir="$HOME/.config/systemd/user"
  run mkdir -p "$unit_dir"

  if [[ -z $OBSIDIAN_VAULT ]]; then
    info "OBSIDIAN_VAULT not set -- no sync unit to generate"
    return 0
  fi

  local unit="$unit_dir/obsidian-sync.service"

  # GENERATE, do not restore. A checked-in copy of this unit hardcodes one
  # machine's absolute node path in both ExecStart and Environment=PATH, which
  # breaks on any other machine and after any nvm upgrade that retires that
  # version. Resolve it fresh instead.
  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  local node_root=""
  if [[ -d $NVM_DIR/versions/node ]]; then
    node_root="$(find "$NVM_DIR/versions/node" -maxdepth 1 -type d \
                   -name "v${NODE_MAJOR}.*" | sort -V | tail -1)"
  fi

  if [[ -z $node_root ]]; then
    warn "no nvm node v${NODE_MAJOR}.x found -- skipping unit generation."
    warn "run the toolchains stage first, then: ./bootstrap.sh --redo obsidian"
    return 0
  fi
  info "generating unit against $node_root"

  local cli="$node_root/lib/node_modules/obsidian-headless/cli.js"
  [[ -f $cli ]] || warn "obsidian-headless not at $cli -- the unit will fail until it is"

  # Render to a temp file and compare. Writing unconditionally meant every re-run
  # dropped another .bak-<timestamp> beside the unit and reloaded systemd for a
  # file whose contents had not changed.
  #
  # The render happens under --dry-run too. Rendering is harmless -- it touches
  # only a temp file -- and doing it means the dry run can compare and report
  # truthfully whether the unit would change, instead of always claiming it would.
  local unit_changed=0 staged
  staged="$(mktemp)"
  cat > "$staged" <<EOF
[Unit]
Description=Obsidian Sync (headless, continuous)
Documentation=https://obsidian.md/help/sync/headless
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# Call node EXPLICITLY with cli.js -- do not use the \`ob\` wrapper here. \`ob\` is a
# symlink to cli.js whose shebang is \`#!/usr/bin/env node\`, so an absolute path to \`ob\`
# pins the SCRIPT but not the INTERPRETER: env resolves node from systemd's PATH and
# finds the system node, not nvm's. better-sqlite3 is a native module built for one
# NODE_MODULE_VERSION; a mismatched node aborts with ERR_DLOPEN_FAILED and crash-loops.
#
# GENERATED by bootstrap.sh against the node this machine resolved.
# Re-run \`./bootstrap.sh --redo obsidian\` after any nvm upgrade.
ExecStart=$node_root/bin/node \\
    $cli \\
    sync --path $OBSIDIAN_VAULT --continuous

Environment=PATH=$node_root/bin:/usr/local/bin:/usr/bin

# REQUIRED when XDG_CONFIG_HOME is non-standard. \`ob\` resolves its credential store
# to \$XDG_CONFIG_HOME/obsidian-headless, falling back to ~/.config when unset. The
# systemd user manager does NOT inherit your shell's environment, so without this the
# daemon reads the wrong directory, finds no credentials, and fails.
Environment=XDG_CONFIG_HOME=$XDG_CONFIG_HOME
# always, not on-failure: SIGTERM from earlyoom (beast-arch 2026-10-30 21:56, memory pressure) makes the client exit 0,
# which on-failure counts as a clean stop -- the vault went unsynced for 14 h. \`systemctl stop\` still stops it.
Restart=always
RestartSec=30

[Install]
WantedBy=default.target
EOF
  if [[ -f $unit ]] && cmp -s "$staged" "$unit"; then
    rm -f "$staged"
    ok "$unit already matches what this machine resolves to"
  elif (( DRY_RUN )); then
    printf '%s  would write:%s %s (ExecStart -> %s/bin/node)\n' \
      "$C_DIM" "$C_RESET" "$unit" "$node_root"
    [[ -f $unit ]] && diff -u "$unit" "$staged" | sed 's/^/        /' || true
    rm -f "$staged"
    did "wrote $unit"
    unit_changed=1
  else
    [[ -f $unit ]] && cp -a "$unit" "$unit.bak-$(date +%Y%m%d-%H%M%S)"
    mv "$staged" "$unit"
    chmod 644 "$unit"
    did "wrote $unit"
    unit_changed=1
  fi

  # Only reload when the unit actually changed. daemon-reload is cheap but not
  # free, and an unconditional one hides whether anything happened.
  if (( unit_changed )); then
    run systemctl --user daemon-reload
  else
    ok "no unit change -- systemd reload not needed"
  fi

  # Starting before the vault is USABLE just crash-loops the unit. That needs two
  # preconditions, not one:
  #
  #   auth token  -- `ob login` has run
  #   vault bound -- `ob sync-setup` has run AND took
  #
  # Only the first was checked. On carbon 2026-08-07 that meant this stage
  # enabled a daemon that could not work: `ob sync --continuous` found no sync
  # configuration, exited, and systemd restarted it every RestartSec=30 forever.
  # `systemctl is-active` reported "activating" rather than "failed", because a
  # unit in restart backoff is not failed -- so nothing looked obviously wrong.
  local have_token=0 vault_bound=0
  [[ -f $XDG_CONFIG_HOME/obsidian-headless/auth_token ]] && have_token=1
  local ob_bin="$node_root/bin/ob"
  if [[ -x $ob_bin ]] && "$ob_bin" sync-list-local 2>/dev/null | grep -qF "$OBSIDIAN_VAULT"; then
    vault_bound=1
  fi

  if (( have_token && vault_bound )); then
    if systemctl --user is-enabled --quiet obsidian-sync.service 2>/dev/null \
       && systemctl --user is-active --quiet obsidian-sync.service 2>/dev/null; then
      ok "obsidian-sync already enabled and running"
    else
      run systemctl --user enable --now obsidian-sync.service
      did "obsidian-sync enabled and started"
    fi
    info "the unit is session-scoped: it starts at login and stops with your last"
    info "session. To keep syncing while logged out: sudo loginctl enable-linger \$USER"
    return 0
  fi

  if ! (( have_token )); then
    warn "no obsidian-headless auth token -- NOT starting the daemon"
    todo "log into X and run:  $0 --redo obsidian"
  else
    warn "logged in, but $OBSIDIAN_VAULT is not bound to a remote vault."
    warn "Starting the daemon now would restart it every 30s indefinitely."
    todo "bind it:  $0 --redo obsidian"
  fi

  # If a previous run already enabled it, it is crash-looping right now. Say so
  # and offer to stop it -- leaving a unit to wake up every 30s forever is worse
  # than a stopped one, especially on a laptop.
  if systemctl --user is-enabled --quiet obsidian-sync.service 2>/dev/null; then
    local st; st="$(systemctl --user is-active obsidian-sync.service 2>/dev/null || true)"
    warn "obsidian-sync is already enabled and currently '$st' -- it cannot succeed yet"
    if confirm "stop and disable it until the vault is bound?"; then
      run systemctl --user disable --now obsidian-sync.service
      did "obsidian-sync stopped and disabled (re-enable with --redo obsidian once bound)"
    fi
  fi
}

# Turn sshd off on a no_inbound machine. harden_sshd still writes its config, so
# turning it back on later (drop the marker / AUTHORIZE_PEERS) starts it hardened.
# Disabled AND stopped: enabled-but-stopped comes back at the next boot.
stop_sshd_no_inbound() {
  no_inbound || return 0
  if systemctl is-enabled --quiet sshd.service 2>/dev/null \
     || systemctl is-active --quiet sshd.service 2>/dev/null; then
    run sudo systemctl disable --now sshd.service
    did "sshd disabled and stopped (no inbound ssh on this machine)"
  else
    ok "sshd off (no inbound ssh on this machine)"
  fi
}

# --------------------------------------------------------------------------- 80

stage_verify() {
  stage_banner "80 verify"

  local fails=0
  # No pipefail inside a check: in `producer | grep -q`, grep exits at the first match and the producer dies of SIGPIPE
  # writing the rest, so pipefail failed checks at random ("herdr claude integration": 16 of 200 runs on media-center,
  # fpush 2026-11-09). The last command of a check decides.
  check() {
    if (set +o pipefail; eval "$2") >/dev/null 2>&1; then ok "$1"; else warn "$1 -- FAILED"; fails=$(( fails + 1 )); fi
  }

  check "zsh installed"                 "command -v zsh"
  check "git installed"                 "command -v git"
  check "XDG_CONFIG_HOME resolves"      "[ -d '$XDG_CONFIG_HOME' ]"
  [[ -n $DOTFILES_REMOTE ]] && check "dotfiles repo present" "[ -d '$DOTFILES_DIR' ]"
  [[ -n $SECRETS_REMOTE  ]] && check "secrets repo present"  "[ -d '$SECRETS_DIR' ]"
  for _u in $PROJECT_REPOS; do _n=${_u##*/}; _n=${_n%.git}; check "project $_n cloned" "[ -d '$HOME/projects/$_n/.git' ]"; done
  [[ -d $XMONAD_DIR ]]      && check "xmonad binary built"   "command -v xmonad"
  # Every xmonad key has its sway twin (station-maintenance fleet 8, 2026-11-08). Run by hand only before this, it had
  # been failing on its own parser since dotfiles 247c477 and nobody saw; it then found mod-o missing in sway.
  if profile_on media-center && [[ -f $SCRIPT_DIR/repo-date ]]; then
    local rd; rd=$(tr - / < "$SCRIPT_DIR/repo-date")
    # pacoloco only proxies the archive: with the archive down (2026-11-21) it serves nothing, and that is not its fault.
    if curl -sf -m 15 -o /dev/null "${ARCHIVE_URL:-https://archive.archlinux.org/repos}/"; then
      check "pacoloco serves the archive on :9129" "curl -sf -m 30 -o /dev/null http://localhost:9129/repo/archive/$rd/core/os/x86_64/core.db"
    else
      warn "the archive does not answer: pacoloco checked only for running, not end to end"
      check "pacoloco running (the archive is down)" "systemctl is-active -q pacoloco"
    fi
  fi
  have sway && [[ -x $HOME/.local/bin/wm-sync-check ]] && check "wm-sync-check: xmonad keys all bound in sway" "$HOME/.local/bin/wm-sync-check"
  check "nvm present"                   "[ -s \"\${NVM_DIR:-\$HOME/.nvm}/nvm.sh\" ]"
  check "herdr installed"               "command -v herdr"
  if [[ $(findmnt -nvo SOURCE /) == /dev/mapper/root ]]; then
    check "boot: dracut config"            "[ -f /etc/dracut.conf.d/arch-bootstrap.conf ]"
    check "boot: GRUB 10_arch on, 10_linux off" "[ -x /etc/grub.d/10_arch ] && [ ! -x /etc/grub.d/10_linux ]"
  fi
  # Handy: Parakeet, dictation on super+s (dotfiles handy-settings, run by fleet-apply; Ben 2026-11-09, fleet 9).
  [[ -f $HOME/.local/share/com.pais.handy/settings_store.json ]] && check "handy: Parakeet, dictation on super+s" \
    "jq -e '.settings.selected_model | startswith(\"handy-computer/parakeet\")' ~/.local/share/com.pais.handy/settings_store.json && jq -e '.settings.bindings.transcribe.current_binding == \"super+s\"' ~/.local/share/com.pais.handy/settings_store.json"
  have claude && have herdr && check "herdr claude integration" "herdr integration status | grep -q '^claude: current'"
  check "arch-bootstrap origin is SSH"  "git -C '$SCRIPT_DIR' remote get-url origin | grep -q '^git@'"
  local m mn ml
  for m in $MEDIA_DRIVES; do
    IFS=: read -r mn _ _ ml <<< "$m"
    [[ -n $ml ]] || continue
    check "media drive $mn unlocked (/dev/mapper/media-$mn)" "[ -e /dev/mapper/media-$mn ]"
    check "media drive $mn: LUKS backup in secrets" "[ -s '$SECRETS_DIR/luks/$(uname -n).tar.gz.age' ]"
  done
  if castiron_here; then   # media-center 7: the service, the API on the LAN, and H14 (nothing on 8420 but these)
    local ca; ca=$(castiron_listen) || true
    check "castiron service active"                       "systemctl is-active --quiet castiron"
    check "castiron answers GET /api/v1/health on ${ca%% *}" "curl -fsS -m 5 http://${ca%% *}:8420/api/v1/health"
    check "castiron listens on exactly: ${ca:-?} (H14)" \
      "[ -n '$ca' ] && [ \"\$(ss -Htln 'sport = :8420' | awk '{ sub(/:8420\$/, \"\", \$4); print \$4 }' | sort | xargs)\" = \"\$(printf '%s\n' $ca | sort | xargs)\" ]"
  fi
  check "bfq rule for rotational disks"  "[ -f /etc/udev/rules.d/60-ioscheduler.rules ]"
  if host_pkgs "$SCRIPT_DIR/pkglist-aur.txt" | grep -qx nvidia-580xx-dkms; then   # surfboard (stage 20)
    check "nvidia: 580xx legacy driver, not the repo nvidia-utils" \
      "pacman -Q nvidia-580xx-dkms nvidia-580xx-utils >/dev/null 2>&1 && [[ \$(pacman -Qq nvidia-utils) != nvidia-utils ]]"
  fi
  check "YubiKey OTP udev rule"          "[ -f /etc/udev/rules.d/70-yubikey-uaccess.rules ]"
  check "ZSA keyboard udev rule"         "[ -f /etc/udev/rules.d/70-zsa-uaccess.rules ]"
  if [[ -s $SECRETS_DIR/yubikey/u2f_mappings ]]; then check "sudo: YubiKey touch (pam_u2f)" "grep -q pam_u2f /etc/pam.d/sudo"; fi
  check "tty login: password only (no pam_u2f, so the keyring unlocks)" "! grep -q pam_u2f /etc/pam.d/login"
  check "sudo over ssh: client YubiKey (pam_rssh)" "grep -q pam_rssh /etc/pam.d/sudo"
  check "sudo: names the machine it wants a touch at" "grep -q 'sudo-u2f-skip agent' /etc/pam.d/sudo"
  if [[ -x /usr/bin/xsecurelock ]]; then check "xsecurelock: YubiKey touch (pam_u2f)" "grep -q pam_u2f /etc/pam.d/xsecurelock"; fi
  if [[ -s $SECRETS_DIR/yubikey/u2f_mappings ]]; then check "polkit: YubiKey touch (pam_u2f)" "grep -q pam_u2f /etc/pam.d/polkit-1"; fi
  if awk -v h="$(uname -n)" '$1 == h { f=1 } END { exit !f }' "$SECRETS_DIR/wake/hosts" 2>/dev/null; then
    check "Wi-Fi wake on magic packet (wake/hosts)" \
      "( for c in \$(nmcli -t -f UUID,TYPE c show | awk -F: '\$2 == \"802-11-wireless\" { print \$1 }'); do (( \$(nmcli -g 802-11-wireless.wake-on-wlan c show \$c) & 0x8 )) || exit 1; done )"
  fi
  if zram_only_swap; then
    check "zram swap tuning live (swappiness 180)" "[ \"\$(sysctl -n vm.swappiness)\" = 180 ]"
  fi
  if profile_on lean; then
    local u
    for u in "${LEAN_UNITS_OFF[@]}"; do
      check "lean: $u not enabled" "! systemctl is-enabled --quiet $u"
    done
    check "lean: CPU governor rule present" "[ -f /etc/udev/rules.d/61-cpu-governor-ac.rules ]"
  fi

  # Remote play target (media-system "Play on remote": ssh in, DISPLAY=:0 mpv). mpv comes
  # from the package list; the desktop session cannot be installed -- it exists only while
  # Ben is logged in on tty1 with X running. REPORTED, NOT COUNTED: a fleet push runs this
  # stage over ssh, and nobody being logged in at that moment is not a broken machine.
  # Skipped where sshd is not enabled (micro: no inbound by design, never a target).
  if systemctl is-enabled --quiet sshd 2>/dev/null; then
    command -v mpv >/dev/null && ok "remote play: mpv installed" || warn "remote play: mpv missing (packages stage)"
    if [ -S /tmp/.X11-unix/X0 ]; then
      ok "remote play: desktop session on :0"
    else
      warn "remote play: no X display :0 right now -- Play on remote needs Ben logged in on the desktop (not counted)"
    fi
  fi

  # Clock. install.sh sets the timezone and turns NTP on; the prompt's clock must then
  # FOLLOW the system rather than pin an offset. starship.toml pinned utc_time_offset
  # "-5" until 2026-10-03, which put the prompt an hour behind for all of daylight time
  # while every other clock on the machine was right.
  info "timezone: $(timedatectl show -p Timezone --value 2>/dev/null || echo unknown)"
  check "system clock NTP-synchronised" "[ \"\$(timedatectl show -p NTPSynchronized --value)\" = yes ]"
  check "prompt clock follows system time (no utc_time_offset in starship.toml)" \
    "! grep -qE '^[[:space:]]*utc_time_offset' '$HOME/.config/starship.toml'"

  # Only once the obsidian stage has run: from a TTY it is deferred to X, and
  # failing verify for a stage that deliberately has not happened would stop the run.
  if [[ -n $OBSIDIAN_VAULT ]] && state_done obsidian; then
    check "obsidian auth token"         "[ -f '$XDG_CONFIG_HOME/obsidian-headless/auth_token' ]"
    check "obsidian-sync unit active"   "systemctl --user is-active obsidian-sync.service"
  elif [[ -n $OBSIDIAN_VAULT ]]; then
    info "obsidian stage not done yet (deferred to X) -- its checks are skipped"
  fi

  # Config drift (setup_config_drift): the daily check's report, then a new snapshot of what this apply left, in the
  # background at idle priority. Report-only for now: a line, not a failed check.
  if [[ -x /usr/local/bin/fleet-drift ]] && (( ! DRY_RUN )); then
    # No report before the first daily check: tail fails, and under pipefail that ended verify (fpush 2026-12-22 15:02).
    _d=0; [[ -r /var/lib/fleet-drift/report ]] && _d=$(tail -n +2 /var/lib/fleet-drift/report | wc -l)
    if [[ -n $(find /var/lib/fleet-drift/report -mtime +2 2>/dev/null) ]]; then warn "config drift: no daily check for over 2 days (systemctl status fleet-drift-check.timer)"
    elif grep -q '^FAIL' /var/lib/fleet-drift/report 2>/dev/null; then warn "config drift: the daily check failed ($(head -c 200 /var/lib/fleet-drift/report))"; fi
    if (( _d )); then info "config drift: $_d change(s) no apply made (/var/lib/fleet-drift/report)"; fi
    sudo systemctl start --no-block fleet-drift-snapshot.service || warn "fleet-drift snapshot did not start"
  fi

  if (( fails )); then
    warn "$fails check(s) failed -- see the stage they belong to, then re-run that stage"
    # Under --dry-run these checks interrogate a machine the dry run deliberately
    # did NOT change, so on any incompletely-provisioned box they fail by
    # construction: nothing was installed, so nothing verifies. Failing the stage
    # then aborted the whole run at 80 and swallowed the summary -- which is the
    # one line a dry run exists to produce. Report and carry on.
    (( DRY_RUN )) && {
      info "(dry run -- these describe the machine as it is NOW, before any change)"
      return 0
    }
    return 1
  fi
  ok "all checks passed"
}

# --------------------------------------------------------------------------- 90

stage_manual() {
  stage_banner "90 manual checklist"

  cat <<EOF
  Things this script must not do. Work through them by hand.

  ${C_BOLD}Before this script could run at all${C_RESET}
    [ ] Partitioning, filesystems, bootloader install
    [ ] User account creation
    [ ] SSH key on the box, registered with your git host  (stage 05 gate)

  ${C_BOLD}Credentials${C_RESET}
    [ ] Password vault master password -- from memory only. Nothing automates it.
    [ ] Confirm an out-of-band account recovery route exists that is NOT inside
        the vault. Otherwise total-loss recovery deadlocks: git-host access lives
        in the vault, the vault lives in a repo needing git-host access.
    [ ] Browser profiles and extensions
    [ ] Any application logins not covered by the vault

  ${C_BOLD}Hardware the detection stage would not guess at${C_RESET}
    [ ] NVIDIA: open vs proprietary vs nouveau -- a real decision, made by you
    [ ] Hybrid graphics laptops (Optimus / PRIME)
    [ ] Non-standard audio codecs
    [ ] Anything you declined at the stage-15 prompt

  ${C_BOLD}Session${C_RESET}
    [ ] Log out and back in so the login shell and PATH take effect
    [ ] Verify XDG_CONFIG_HOME is exported before anything reads config
    [ ] Log into X and confirm the WM starts; check its error log
    [ ] Test your keybindings with real keypresses, not by running the command.
        A binding can be dead while the command works fine.

  ${C_BOLD}If pulling dotfiles onto a machine that already has them${C_RESET}
    [ ] Check whether the incoming commits DELETE any tracked file that the
        running session depends on (~/.Xauthority is the classic). Deleting that
        mid-session breaks launching new GUI apps. Save it, pull, restore:
            cp -a ~/.Xauthority /tmp/Xauthority.keep
            git --git-dir=\$DOTFILES_DIR --work-tree=\$HOME pull origin master
            cp -a /tmp/Xauthority.keep ~/.Xauthority && chmod 600 ~/.Xauthority
        Recovery if it does get deleted: log out and back in; startx regenerates it.
EOF
}

# --------------------------------------------------------------------------- driver

# Print the header comment block. Derived from the file rather than a hardcoded
# line range, which silently truncated the help text every time the header grew.
usage() {
  sed -n '3,/^$/p' "${BASH_SOURCE[0]}" | sed -n '/^#/p' | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

list_stages() {
  local s
  for s in "${STAGES[@]}"; do
    if state_done "$s"; then
      printf '%s  [done] %s%s\n' "$C_GRN" "$s" "$C_RESET"
    else
      printf '  [    ] %s\n' "$s"
    fi
  done
}

selected() {
  local s=$1
  [[ -n $ONLY ]] && { [[ ",$ONLY," == *",$s,"* ]]; return; }
  [[ -n $SKIP && ",$SKIP," == *",$s,"* ]] && return 1
  # Stages with no persistent result are always worth re-running.
  [[ $s == manual || $s == verify ]] && return 0
  if (( RESUME )) && state_done "$s"; then return 1; fi
  return 0
}

main() {
  while (( $# )); do
    case $1 in
      --dry-run)     DRY_RUN=1 ;;
      --yes|-y)      ASSUME_YES=1 ;;
      --resume)      RESUME=1 ;;
      --only)        ONLY="${2:?--only needs a stage list}"; shift ;;
      --skip)        SKIP="${2:?--skip needs a stage list}"; shift ;;
      --redo)        REDO="${2:?--redo needs a stage list}"; shift ;;
      --reset-state) rm -f "$STATE_FILE"; ok "cleared $STATE_FILE"; exit 0 ;;
      --list)        list_stages; exit 0 ;;
      --changed)     changed_stages; exit 0 ;;   # done stages whose code changed since they last ran (fleet-apply)
      --print)       stage_print "${2:?--print needs a stage}"; exit 0 ;;
      -h|--help)     usage 0 ;;
      *)             printf 'unknown argument: %s\n\n' "$1" >&2; usage 1 ;;
    esac
    shift
  done

  [[ -n $ONLY && -n $SKIP ]] && die "--only and --skip are mutually exclusive"

  local s
  for s in ${ONLY//,/ } ${SKIP//,/ } ${REDO//,/ }; do
    [[ " ${STAGES[*]} " == *" $s "* ]] || die "unknown stage '$s' (see --list)"
  done

  for s in ${REDO//,/ }; do
    state_clear "$s"
    info "cleared completion mark for '$s'"
    ONLY="${ONLY:+$ONLY,}$s"
  done

  # Stage 05 adopts the secrets copy of bootstrap.conf, but once 05 is marked done
  # (or --only leaves it out) nothing re-read it. On 2026-10-04 micro's copy, adopted
  # at install, lacked DEPLOY_REPOS, and `--only tailnet` silently made no deploy keys
  # (station-maintenance beast-arch task 76). So follow the local secrets checkout on
  # every run; stage 05 still does the first clone.
  if (( CONFIG_FROM_SECRETS )) && [[ -f $SECRETS_DIR/arch-bootstrap/bootstrap.conf ]]; then
    adopt_config_from_secrets
  fi

  # Before the stage loop, so `--only packages` gets them too.
  load_exclusions

  (( DRY_RUN )) && warn "DRY RUN -- nothing will be changed"

  # A stage is called as a plain command, NOT as `if "stage_$s"; then`. Bash turns
  # `set -e` off for the whole body of a function called as an `if` condition, so
  # that form ran every stage with errors ignored and marked it done as long as its
  # LAST command succeeded -- which is always `did "..."`. On 2026-09-30 that marked
  # stage 20 complete with yay never built (makepkg had no fakeroot) and none of the
  # AUR list installed. Now a failing command stops the run inside its stage, and
  # on_exit reports which stage it was. Not a subshell either: stage 05 exports
  # SSH_AUTH_SOCK for the stages after it, and a subshell would drop that.
  trap on_exit EXIT
  # Name what stopped a stage. Under set -e a function whose last command is a failed `a && b` list returns 1, and its
  # caller then ends the stage with only "exit 1" (stage 60 three times, 2026-10-23/24: keybind-find, setup_firewall).
  # -E: functions inherit the trap. ERR fires by the same rules as set -e, so it records the command that stopped it.
  set -E
  trap 'ERR_AT="line $LINENO in ${FUNCNAME[0]:-main}: $(sed -n "${LINENO}s/^ *//p" "${BASH_SOURCE[0]}" 2>/dev/null)"' ERR
  for s in "${STAGES[@]}"; do
    if selected "$s"; then
      CURRENT_STAGE="$s"; STAGE_DEFERRED=0; t0=$SECONDS
      "stage_$s"
      CURRENT_STAGE=""; info "stage $s took $(( SECONDS - t0 ))s"   # the fpush logs show where the time goes
      if (( STAGE_DEFERRED )); then
        DEFERRED+=("$s")
      else
        state_mark "$s"
      fi
    else
      state_done "$s" && info "stage $s already done -- skipping" \
                      || info "skipping stage $s"
    fi
  done

  if (( ${#DEFERRED[@]} )); then
    printf '\n%sDeferred until X:%s %s\n' "$C_BOLD$C_YEL" "$C_RESET" "${DEFERRED[*]}"
    printf '  Log out and back in once first (so PAM creates and unlocks the login\n'
    printf '  keyring), then startx, open a terminal and run:\n\n'
    printf '    %s --resume\n' "$0"
  fi

  printf '\n%sbootstrap complete.%s Work through the stage-90 checklist before trusting the box.\n' \
    "$C_BOLD$C_GRN" "$C_RESET"

  # The idempotency report. On an already-provisioned machine a full run must
  # reach here with nothing counted; anything else names a stage that still acts
  # unconditionally. This is the whole test, and it needs no extra tooling.
  if (( DRY_RUN )); then
    if (( DID_COUNT == 0 )); then
      printf '%sIDEMPOTENT:%s a real run would change nothing on this machine.\n' \
        "$C_BOLD$C_GRN" "$C_RESET"
    else
      printf '%sa real run would make %d change(s).%s\n' \
        "$C_BOLD$C_YEL" "$DID_COUNT" "$C_RESET"
    fi
  elif (( DID_COUNT == 0 )); then
    printf '%sIDEMPOTENT:%s nothing changed -- every stage found the machine already correct.\n' \
      "$C_BOLD$C_GRN" "$C_RESET"
  else
    printf '%s%d change(s) applied.%s Re-run to confirm it now settles at zero.\n' \
      "$C_BOLD$C_YEL" "$DID_COUNT" "$C_RESET"
  fi
}

main "$@"
