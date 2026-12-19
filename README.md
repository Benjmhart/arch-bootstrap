# arch-bootstrap

Rebuilds a workstation's **user-space environment** on top of an Arch install that
already boots and has working hardware.

It is deliberately *not* a "reinstall my machine" script. It installs applications,
toolchains, dotfiles and user services. It **detects** hardware and tells you what it
would install, rather than replaying one machine's driver set onto another.

## Before it: `install.sh` (the base install)

`bootstrap.sh` starts from an Arch install that boots. `install.sh` makes one, from
the Arch ISO, without archinstall's menus:

```
curl -fsSLO https://raw.githubusercontent.com/Benjmhart/arch-bootstrap/main/install.sh
bash install.sh <hostname> <username>
```

It asks for the target drive, the disk-encryption password and the user password
(Enter = same as the disk password), shows what it will erase, and wants `WIPE`
typed before touching anything. It then runs archinstall unattended: archinstall's
own default layout (1 GiB `/boot`, ext4 `/` and ext4 `/home`, **both LUKS-encrypted**
behind one passphrase at boot; `--home-only-encryption` leaves `/` in the clear),
GRUB, NetworkManager, pipewire, zram, one sudo
user with root locked, plus `base-devel git zsh openssh github-cli` so that
`bootstrap.sh` can start. It checks the installed system afterwards rather than
trusting archinstall's exit status, which can be 0 on failure.

The configuration was validated against archinstall 4.4 and 4.5's own parser and
partitioner on disk images, and reproduces beast-arch's partition table sector for
sector. It has **not yet run end to end on real hardware** — try it in a VM first.

## Why the split matters

The obvious way to write this is `pacman -Qqe > pkglist.txt` on the old box and
`pacman -S - < pkglist.txt` on the new one. That fails in two directions at once:

- On **different** hardware it installs the wrong drivers — an AMD box's
  `xf86-video-amdgpu` and `vulkan-radeon` on an Intel laptop, `intel-ucode` on an
  AMD chip.
- On the **same** hardware it duplicates what the Arch installer already did.

So the package list is split in two:

| File | Role |
|---|---|
| `pkglist-userspace.txt` | installed verbatim by stage 10 — safe to replay anywhere |
| `pkglist-aur.txt` | AUR packages, installed by stage 20 |
| `pkglist-hardware.txt` | **reference only** — what the box these lists came from needed, so the detection stage has something to check itself against |

Stage 15 inspects the actual machine (CPU vendor, `lspci`, `/sys/firmware/efi`,
`/proc/asound/cards`, RAM size), reports what it found and what it *would* install,
and asks before acting. NVIDIA and hybrid graphics are never guessed at — they go to
the manual checklist, because "open vs proprietary vs nouveau" is a real decision.

Substitute your own package lists; the detection logic is independent of them.

## Usage

```sh
git clone https://github.com/you/arch-bootstrap.git
cd arch-bootstrap
./bootstrap.sh --dry-run     # see everything it would do, change nothing
./bootstrap.sh               # for real
```

On first run it asks one question: a private git repo holding
`arch-bootstrap/bootstrap.conf` (your secrets repo is the natural home). Answer it,
and stage 05 logs you in to GitHub, clones that repo and adopts the file — the
rest of the configuration is never typed. Leave it blank to answer the individual
questions instead. Either way the result is `bootstrap.conf` (gitignored, mode
600). Nothing personal lives in the script itself.

GitHub SSH setup needs no copy-pasting: stage 05 runs `gh auth login` with a
one-time code (enter it at https://github.com/login/device from a phone — no
browser is needed on the machine) and registers the machine's keys through the
API.

```
--list           show stages and which are already done
--dry-run        print what would happen, change nothing
--resume         skip stages already recorded complete
--only a,b       run just these stages
--skip a,b       run everything except these
--redo a         clear a stage's completion mark and re-run it
--yes            assume yes for optional prompts
--reset-state    forget all completion marks
```

## Stopping and restarting

Every stage is idempotent, and completion is recorded per-stage in
`${XDG_STATE_HOME:-~/.local/state}/arch-bootstrap/completed-stages`.

This matters more than it sounds. Bootstrapping a machine involves dropping to
another TTY to check something, or discovering you need to fix a remote before the
clone will work. Ctrl-C out, do what you need, and run `./bootstrap.sh --resume` —
finished stages will not repeat. If a stage fails it is *not* marked done, so a
resume picks up exactly where it broke. "Fails" means any command in it fails:
stages run under `set -e`. (Until 2026-09-30 they did not — each was called as an
`if` condition, which disables `set -e` in bash — so a stage whose last line
succeeded was marked done however much of it had failed.)

A `sudo` step with no terminal to prompt on is refused rather than attempted:
each password-less attempt counts toward `pam_faillock`, and three lock the
account for ten minutes.

`--redo obsidian` is the intended way to regenerate a unit after an upgrade changes
the paths underneath it.

## When a machine won't let you in

A half-done upgrade can remove a library PAM needs (surfboard 2026-12-16: btrfs metadata full, pacman removed krb5,
then failed). Then sudo, login and new ssh all fail; an ssh connection that was already open may still work, so keep it.

1. `fleet verify` from micro says `REFUSES NEW SSH` or `LIBRARIES MISSING`. **Do not reboot** while an open connection
   still answers: read what broke through it first (`/var/log/pacman.log`, `btrfs filesystem usage /`).
2. Console: the GRUB entry **"Arch Linux: emergency shell (root password)"** (hosts with a root password: surfboard,
   media-center; KeePassXC "root: surfboard, media-center"). Unlock, then the root password. Only / is mounted.
3. No such entry: at GRUB press `e`, add ` init=/bin/bash` to the `linux` line, Ctrl-x, unlock. (`systemd.debug_shell`
   did not give a shell on surfboard.) For /home: `cryptsetup open /dev/disk/by-uuid/<home-luks> home --key-file
   /etc/cryptsetup-keys.d/home.key; mount -a`. Leave with `sync; reboot -f`.
4. Missing files: copy them back from the snapper pre-snapshot (`/.snapshots/N/snapshot`, the package's
   `var/lib/pacman/local/<pkg>/files` lists them) with its db entry, then `ldconfig`.
5. btrfs full (ENOSPC even for balance): lend it space, then take it back **before rebooting**:
   `truncate -s 4G /home/t.img; L=$(losetup -f --show /home/t.img); btrfs device add -f $L /`, balance/repair,
   `btrfs device remove $L /`, check `btrfs filesystem show /` lists one device, `losetup -D; rm /home/t.img`.

The guards that should stop this happening: `ensure_root_space` balances below 2G unallocated; the fpush pre-flight
holds a host under 1G; `fleet verify` checks every host with a fresh ssh after each apply.

## Interactive steps

Some things cannot be automated, and the script stops and walks you through them
rather than printing a checklist at the end and hoping:

- **Registering an SSH public key** with your git host (stage 05). If you have no key
  it offers to generate one, prints the public half, and waits — then re-checks, up
  to three times.
- **Unlocking your password vault** (stage 35).
- **`ob login` and `ob sync-setup`** for Obsidian sync (stage 55), including listing
  the available remote vaults so you can pick one, and a `sync-status` check
  afterwards.

Each pause accepts Enter to continue or `s` to skip that step.

## Stages

```
00-preflight   Arch? network? sudo? config file? Writes bootstrap.conf on first run.
05-ssh         HARD GATE. Everything below needs SSH auth to your git host.
10-packages    pacman -S --needed from pkglist-userspace.txt
15-hardware    DETECT and report: microcode, GPU, boot mode, audio, bluetooth, RAM
20-aur         build yay from source first (needs base-devel, from stage 10),
               then the rest of the AUR list, checked with pacman afterwards;
               (Rambox retired 2026-12-16: its old pacman hooks are removed)
25-toolchains  rustup (stable+nightly), stack (ghcup), go, nvm+node (pinned), mise + its
               declared tools, luarocks, gem, global npm packages, herdr, claude;
               reports binaries it cannot install
30-dotfiles    bare clone, collision-safe checkout into $HOME, fix repo config
35-secrets     clone the secrets repo; prompt to unlock the vault; clone wallpapers
40-session     login shell, NetworkManager, font cache, .xinitrc check
50-xmonad      stack build + xmonad --recompile, ~/.local/bin/xmonad (slow: GHC from scratch)
60-services    enable system daemons (bluetooth/docker/earlyoom/tailscaled),
               sshd, /tmp, login-keyring PAM
70-obsidian    NEEDS X -- deferred from a TTY, resume from a terminal in X:
               ob login, sync-setup, sync-status, then GENERATE and enable the
               obsidian-sync user unit against resolved paths
80-verify      self-check every stage's observable result
90-manual      printed checklist of what a script must not automate
```

Stages that do not apply are skipped, not failed: no `OBSIDIAN_VAULT` set means the
Obsidian stages no-op, no `$XMONAD_DIR` means stage 50 no-ops.

## Two things worth stealing even if you don't use this

**Generate units, don't restore them.** A systemd user unit that hardcodes
`/home/you/.nvm/versions/node/v24.15.0/bin/node` works exactly until your next nvm
upgrade. Stage 60 globs for the current version and writes the unit against what it
finds, backing up any existing copy. Re-running that one stage is the repair.

**`XDG_CONFIG_HOME` must be exported before anything reads config.** If you use a
non-standard config root, this is the single easiest thing to get wrong — apps
silently scatter into `~/.config` and your dotfiles appear not to work. Note the
exception the script handles for you: systemd user units live in
`~/.config/systemd/user` *regardless*, because systemd does not honour
`XDG_CONFIG_HOME` for unit lookup.

## What it deliberately does not do

Partitioning, bootloader, user creation, and entering any secret. It checks for
these and fails loudly rather than pretending.

The terminal dependency of the whole chain is your vault's master password, which
comes from your memory. Worth confirming you have an out-of-band account recovery
route that is *not* inside the vault — otherwise total-loss recovery deadlocks:
git-host access lives in the vault, and the vault lives in a repo that needs
git-host access.

## Status

The hardware detection, preflight, toolchain, session and service stages have been
exercised on a live machine via `--dry-run`. The stages that can only run on a
genuinely fresh install — packages, AUR, dotfiles checkout, secrets, xmonad build —
have not yet been run end to end. Treat the first real run as a test.

## License

MIT. See [LICENSE](LICENSE).
