#!/usr/bin/env bash
#
# install.sh -- unattended archinstall, from the Arch ISO, in about five answers.
#
# Run as root on the live ISO:
#
#   curl -fsSLO https://raw.githubusercontent.com/Benjmhart/arch-bootstrap/main/install.sh
#   bash install.sh [hostname] [username]
#
# It asks for: the target drive, the disk-encryption password, and the user
# password (Enter = same as the disk password). Hostname and username come from
# the arguments, or are asked with a default. Then it WIPES the drive and runs
# archinstall with a generated configuration -- no archinstall menus at all.
#
# What it installs (mirrors how beast-arch was built by hand):
#   GPT on UEFI / msdos on BIOS, archinstall's own default layout, reproduced here:
#     1 GiB fat32 /boot   (unencrypted -- GRUB and the kernel have to be readable)
#     btrfs /     32 GiB (disk < 320 GiB), disk/10 (320-500 GiB), 50 GiB (> 500 GiB),
#                 subvolumes @ (/), @log, @pkg, @.snapshots, compress=zstd
#     ext4 /home  the rest
#   BOTH / and /home LUKS-encrypted, one passphrase at boot: archinstall adds the
#   `encrypt` hook and cryptdevice= for /, and unlocks /home with a keyfile kept
#   on the encrypted root (/etc/cryptsetup-keys.d/home.key). Encrypting only
#   /home -- how beast-arch was built before 2026-09-30 -- left /etc, /usr and
#   /var readable and writable offline; after the phishing incident that
#   prompted this script, root is encrypted by default.
#   GRUB, linux kernel, NetworkManager, pipewire, zram swap, en_US.UTF-8, us keymap,
#   America/Toronto with NTP, one sudo user, root locked (sudo only),
#   plus base-devel git zsh openssh github-cli -- what bootstrap.sh needs to start.
#   Xorg and everything else come later, from bootstrap.sh.
#
# Root snapshots (station-maintenance beast-arch 76, 2026-10-09): snapper keeps / only
# (not /home), with no timeline; snap-pac takes a pre and a post snapshot around every
# pacman run, and a pacman hook copies /boot into /.bootbackup just before, so each
# snapshot carries the kernel it booted with. tools/root-rollback N puts / back to
# snapshot N (from the running system, or from the rescue stick when it no longer boots).
# Package VERSIONS are pinned and rolled back fleet-wide by arch-bootstrap's repo-date;
# this is the local undo for an upgrade that broke one machine.
#
# Why the layout is computed HERE: archinstall's JSON cannot ask it for its
# default layout. "config_type": "default_layout" is only a label; the parser
# builds partitions solely from explicit start/size values (archinstall 4.5,
# lib/models/device.py DiskLayoutConfiguration.parse_arg). The arithmetic below
# is archinstall's own (lib/disk/default_layouts.py suggest_single_disk_layout),
# checked against it at 12 disk sizes on both firmware types.
#
# Validated against archinstall 4.4 (on the 2026.08/09 ISOs) and 4.5 with their
# own config parser and partitioner on disk images. NOT yet run end to end on
# real hardware -- first use should be a VM or a disk you can lose.
#
# Options:
#   --home-only-encryption  encrypt /home but NOT / (the pre-2026-09-30 layout)
#   --render-only DIR       write the two JSON files to DIR and stop (testing)
#   --disk PATH             skip the drive prompt
#
# Testing overrides (with --render-only): DISK_SIZE_BYTES, FIRMWARE=uefi|bios,
# LUKS_PASSWORD, USER_PASSWORD.

set -euo pipefail

TIMEZONE="America/Toronto"
LOCALE="en_US.UTF-8"
KEYMAP="us"
# gnome-keyring is here, not left to bootstrap.sh, so PAM can create and unlock the
# `login` keyring at the very FIRST login (see the PAM block after archinstall).
EXTRA_PACKAGES=(base-devel git zsh openssh github-cli gnome-keyring snapper rsync)
TESTED_ARCHINSTALL="4.4 4.5"

die()  { printf 'FAIL  %s\n' "$*" >&2; exit 1; }
info() { printf '  --  %s\n' "$*"; }
ask()  { local __v=$1 prompt=$2 def=${3:-} ans; read -r -p "$prompt${def:+ [$def]}: " ans </dev/tty; printf -v "$__v" '%s' "${ans:-$def}"; }

encrypt_root=1 render_dir="" disk_arg=""
pos=()
while (( $# )); do
  case $1 in
    --home-only-encryption) encrypt_root=0 ;;
    --render-only)  render_dir="${2:?--render-only needs a directory}"; shift ;;
    --disk)         disk_arg="${2:?--disk needs a path}"; shift ;;
    -h|--help)      sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*)             die "unknown option $1" ;;
    *)              pos+=("$1") ;;
  esac
  shift
done

if [[ -z $render_dir ]]; then
  (( EUID == 0 )) || die "run as root on the Arch ISO"
  # `archinstall --version` prints "archinstall 4.5": keep the last word, or the
  # check below never matches and warns on every tested version.
  have_ai="$(archinstall --version 2>/dev/null || true)"; have_ai="${have_ai##* }"
  [[ -n $have_ai ]] || die "archinstall not found -- is this the Arch ISO?"
  [[ " $TESTED_ARCHINSTALL " == *" ${have_ai%%-*} "* ]] \
    || printf 'warn  archinstall %s is untested with this script (tested: %s)\n' \
         "$have_ai" "$TESTED_ARCHINSTALL" >&2
fi

# ---- target drive ----------------------------------------------------------
#
# The path must be the one parted reports: archinstall looks the device up by
# exact path, and an unknown path is DROPPED SILENTLY -- with encryption off that
# parses as "zero disks" and installs nothing. So resolve symlinks, and insist
# on a whole disk.
if [[ -n $disk_arg ]]; then
  disk="$disk_arg"
elif [[ -n $render_dir ]]; then
  die "--render-only needs --disk"
else
  mapfile -t disks < <(lsblk -dpno NAME,TYPE,RM | awk '$2=="disk" && $3=="0" {print $1}')
  (( ${#disks[@]} )) || die "no non-removable disks found"
  printf '\nDisks:\n'
  i=0
  for d in "${disks[@]}"; do
    i=$((i+1))
    printf '  %d) %s  %s  %s\n' "$i" "$d" \
      "$(lsblk -dno SIZE "$d" | tr -d ' ')" "$(lsblk -dno MODEL "$d" 2>/dev/null | sed 's/ *$//')"
  done
  def=""; (( ${#disks[@]} == 1 )) && def=1
  ask n "Install to which disk (number)" "$def"
  [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#disks[@]} )) || die "no such disk: $n"
  disk="${disks[n-1]}"
fi
[[ -e $disk ]] && disk="$(readlink -f -- "$disk")"
if [[ -z $render_dir ]]; then
  [[ -b $disk ]] || die "$disk is not a block device"
  [[ $(lsblk -dno TYPE "$disk") == disk ]] || die "$disk is not a whole disk"
fi

# ---- names -----------------------------------------------------------------
host="${pos[0]:-}" user="${pos[1]:-}"
[[ -n $host || -n $render_dir ]] || ask host "Hostname" "archlinux"
[[ -n $user || -n $render_dir ]] || ask user "Username" "user"
[[ $host =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "bad hostname: '$host'"
[[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]           || die "bad username: '$user'"

# ---- passwords -------------------------------------------------------------
#
# An EMPTY encryption password makes archinstall install UNENCRYPTED without a
# word (lib/models/device.py, 4.5). Refuse it here.
read_pw() {  # read_pw VAR "prompt" allow_empty
  local __v=$1 a b
  while :; do
    read -r -s -p "$2: " a </dev/tty; echo
    if [[ -z $a ]]; then
      [[ $3 == 1 ]] && { printf -v "$__v" ''; return; }
      echo "  cannot be empty"; continue
    fi
    read -r -s -p "  again: " b </dev/tty; echo
    [[ $a == "$b" ]] && { printf -v "$__v" '%s' "$a"; return; }
    echo "  did not match -- try again"
  done
}
if [[ -z ${LUKS_PASSWORD:-} ]]; then
  [[ -z $render_dir ]] || die "--render-only needs LUKS_PASSWORD in the environment"
  echo
  read_pw LUKS_PASSWORD "Disk encryption password" 0
fi
if [[ -z ${USER_PASSWORD:-} && -z $render_dir ]]; then
  read_pw USER_PASSWORD "Password for $user (Enter = same as the disk password)" 1
fi
USER_PASSWORD="${USER_PASSWORD:-$LUKS_PASSWORD}"

# ---- layout ----------------------------------------------------------------
MiB=$((1024*1024)); GiB=$((1024*MiB))
total="${DISK_SIZE_BYTES:-$(blockdev --getsize64 "$disk")}"
if [[ -n ${FIRMWARE:-} ]]; then fw=$FIRMWARE
elif [[ -d /sys/firmware/efi ]]; then fw=uefi
else fw=bios; fi

# archinstall only offers a separate /home at >= 64 GiB.
(( total >= 64*GiB )) || die "disk is under 64 GiB -- this layout needs a separate /home"
total_gib=$(( total / GiB ))
if   (( total_gib > 500 )); then root_gib=50
elif (( total_gib < 320 )); then root_gib=32
else root_gib=$(( total_gib / 10 )); fi
root_mib=$(( root_gib * 1024 ))
if [[ $fw == uefi ]]; then avail_mib=$(( (total - MiB) / MiB ))   # backup GPT header
else avail_mib=$(( total / MiB )); fi
home_start_mib=$(( 1025 + root_mib ))
home_mib=$(( avail_mib - home_start_mib ))
(( home_mib > 0 )) || die "no room for /home"

# ---- confirm ---------------------------------------------------------------
if [[ -z $render_dir ]]; then
  printf '\n'
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$disk"
  printf '\nAbout to ERASE %s and install Arch:\n' "$disk"
  printf '  host %s, user %s, %s boot, / %s GiB (%s), /home %s GiB (encrypted)\n' \
    "$host" "$user" "$fw" "$root_gib" "$( ((encrypt_root)) && echo encrypted || echo NOT encrypted)" \
    "$(( home_mib / 1024 ))"
  ask confirm "Type WIPE to continue"
  [[ $confirm == WIPE ]] || die "not confirmed -- nothing was changed"
fi

# ---- render ----------------------------------------------------------------
out="${render_dir:-$(mktemp -d /tmp/archinstall.XXXXXX)}"
mkdir -p "$out"; chmod 700 "$out"
cleanup() { [[ -n $render_dir ]] || rm -f "$out/user_credentials.json"; }
trap cleanup EXIT

# The user password goes in as a yescrypt hash made by archinstall's own helper,
# so the plaintext never reaches a file. The LUKS password has to be plaintext --
# it is what archinstall formats the volume with -- so the credentials file is
# mode 600 in a 700 directory on the ISO's tmpfs, and deleted on exit.
# NEVER add --debug to the archinstall call below: it writes the credentials
# into install.log, and that log is copied into the installed system.
export IS_DISK="$disk" IS_HOST="$host" IS_USER="$user" IS_FW="$fw" \
       IS_ROOT_MIB="$root_mib" IS_HOME_START="$home_start_mib" IS_HOME_MIB="$home_mib" \
       IS_ENCRYPT_ROOT="$encrypt_root" IS_TZ="$TIMEZONE" IS_LOCALE="$LOCALE" \
       IS_KEYMAP="$KEYMAP" IS_PKGS="${EXTRA_PACKAGES[*]}" IS_OUT="$out" \
       IS_LUKS="$LUKS_PASSWORD" IS_UPW="$USER_PASSWORD"
# The 077 umask is for the credentials file ONLY, and is restored straight after.
# Left in force, archinstall inherited it: set_vconsole mkdir()s /mnt/etc before
# pacstrap, so /etc was created 0700 and pacstrap never corrects an existing
# directory. Every non-root daemon then failed on it. dbus-broker died with
# "launcher_run_child: Permission denied", so there was no system bus, and
# archinstall's own keymap container hung on that. Found in the 2026-10-01 VM
# rehearsal.
saved_umask=$(umask)
umask 077
"${PYTHON:-python3}" - <<'PY'
import json, os, sys
e = os.environ
def size(v, unit="MiB"):
    return {"value": int(v), "unit": unit, "sector_size": {"value": 512, "unit": "B"}}
uefi = e["IS_FW"] == "uefi"
ROOT, HOME, BOOT = ("9dbda828-aaaa-4024-8fff-098ef9dca776",
                    "751585c1-9f9f-4f12-8119-dc0d7656a5f1",
                    "8c5ffa14-b178-46b3-97de-384db16ee566")
def part(obj_id, start, sz, fs, mnt, flags, opts=(), subvols=()):
    return {"obj_id": obj_id, "status": "create", "type": "primary",
            "start": size(start), "size": sz, "fs_type": fs, "mountpoint": mnt,
            "mount_options": list(opts), "flags": flags,
            "btrfs": [{"name": n, "mountpoint": m} for n, m in subvols], "dev_path": None}
# Root: btrfs subvolumes, the partition itself unmounted (archinstall mounts the subvolumes).
# @.snapshots at the top level, not nested in @, so a rollback replaces @ and keeps them.
ROOT_SUBVOLS = (("@", "/"), ("@log", "/var/log"), ("@pkg", "/var/cache/pacman/pkg"),
                ("@.snapshots", "/.snapshots"))
cfg = {
  "archinstall-language": "English",
  "script": "guided",
  "disk_config": {
    "config_type": "default_layout",
    "device_modifications": [{
      "device": e["IS_DISK"], "wipe": True,
      "partitions": [
        part(BOOT, 1, size(1, "GiB"), "fat32", "/boot", ["boot", "esp"] if uefi else ["boot"]),
        part(ROOT, 1025, size(e["IS_ROOT_MIB"]), "btrfs", None, [], ["compress=zstd"], ROOT_SUBVOLS),
        part(HOME, e["IS_HOME_START"], size(e["IS_HOME_MIB"]), "ext4", "/home",
             ["linux-home"] if uefi else []),
      ]}],
    "disk_encryption": {"encryption_type": "luks",
                        "partitions": [ROOT, HOME] if e["IS_ENCRYPT_ROOT"] == "1" else [HOME],
                        "lvm_volumes": []},
  },
  "bootloader_config": {"bootloader": "Grub", "uki": False, "removable": True},
  "kernels": ["linux"],
  "hostname": e["IS_HOST"],
  # kb_layout is EMPTY on purpose; the keymap is written after archinstall. Any
  # non-empty value makes archinstall 4.5 boot the new system in a systemd-nspawn
  # container just to run `localectl set-keymap` (Installer.set_keyboard_language).
  # In the 2026-10-01 VM rehearsal that call failed ("Failed to connect to system
  # scope bus via machine transport"). The cause was the 0700 /etc described at
  # `saved_umask` below: there was no system bus. Boot.__exit__ then tried to stop
  # the container the same way, failed, and waited on it with no timeout: a silent
  # hang. Kept even with the cause fixed: one fewer container boot means one fewer
  # place archinstall can wait forever. Empty skips the container ("Keyboard
  # language was not changed").
  "locale_config": {"kb_layout": "", "sys_lang": e["IS_LOCALE"], "sys_enc": "UTF-8"},
  "timezone": e["IS_TZ"],
  "ntp": True,
  "network_config": {"type": "nm"},
  "app_config": {"audio_config": {"audio": "pipewire"}},
  "profile_config": {"profile": {"main": "Minimal"}, "gfx_driver": None, "greeter": None},
  "swap": {"enabled": True, "algorithm": "zstd"},
  "packages": e["IS_PKGS"].split(),
  "pacman_config": {"parallel_downloads": 5, "color": True},
  "services": [],
  "custom_commands": [],
}
try:
    from archinstall.lib.crypt import crypt_yescrypt
except Exception as ex:
    sys.exit(f"cannot import archinstall's crypt helper ({ex}) -- is this the Arch ISO?")
h = crypt_yescrypt(e["IS_UPW"])
if not h.startswith("$y$"):
    sys.exit("password hashing failed")
if not e["IS_LUKS"]:
    sys.exit("empty encryption password -- archinstall would install UNENCRYPTED")
creds = {"encryption_password": e["IS_LUKS"],
         "users": [{"username": e["IS_USER"], "enc_password": h, "sudo": True, "groups": []}]}
out = e["IS_OUT"]
with open(os.path.join(out, "user_configuration.json"), "w") as f: json.dump(cfg, f, indent=2)
with open(os.path.join(out, "user_credentials.json"), "w") as f: json.dump(creds, f, indent=2)
PY
unset IS_LUKS IS_UPW
umask "$saved_umask"

if [[ -n $render_dir ]]; then
  info "rendered to $out (fw=$fw root=${root_mib}MiB home_start=${home_start_mib}MiB home=${home_mib}MiB)"
  exit 0
fi

# ---- install ---------------------------------------------------------------
# Clear the old signatures first (partitions, then the disk), then let udev finish.
# archinstall's partition commit fails with "unable to inform the kernel of the
# change ... in use" when something holds a partition. The 2026-10-01 BIOS rehearsal
# hit it once on a blank disk (a udev race; a rerun passed). A used disk is worse:
# the live ISO can activate an old LVM or LUKS volume on it. If a partition is
# really in use, wipefs stops here with "busy", a clear error before archinstall has
# written anything.
mapfile -t old_parts < <(lsblk -lnpo NAME "$disk" | tail -n +2)
for p in "${old_parts[@]}"; do
  wipefs -aq "$p" || die "$p is in use (mounted, swap, LVM or open LUKS?) -- release it and rerun"
done
wipefs -aq "$disk" || die "$disk is in use -- release it and rerun"
udevadm settle

# --silent skips archinstall's menu AND its final confirmation (the WIPE prompt
# above replaced it). --skip-wifi-check: otherwise, with no network, the Wi-Fi TUI
# opens even under --silent.
archinstall --config "$out/user_configuration.json" --creds "$out/user_credentials.json" \
  --silent --skip-wifi-check
rm -f "$out/user_credentials.json"

# The console keymap, which archinstall was told not to set (see kb_layout above).
# set_vconsole already wrote vconsole.conf with an empty KEYMAP=. The initramfs was
# built from that, and its sd-vconsole hook is what lays out the LUKS passphrase
# prompt, so a non-us keymap needs a rebuild, not just the file.
# ponytail: console only. A non-us KEYMAP also wants X11's 00-keyboard.conf, which
# localectl used to write; add that when KEYMAP stops being us.
sed -i "s/^KEYMAP=.*/KEYMAP=$KEYMAP/" /mnt/etc/vconsole.conf
[[ $KEYMAP == us ]] || arch-chroot /mnt mkinitcpio -P

# pam_gnome_keyring at install time, the same three lines bootstrap.sh's services stage
# adds. Without them the first login creates no `login` keyring; the first app that
# then asks for one (a browser under X) makes `Default_Keyring` the default, which PAM
# never unlocks. That happened on beast-arch, carbon and micro, each fixed by hand
# (tools/keyring-to-login now does it). Wired here, the first login creates `login`.
# Same refusal rule as bootstrap.sh: all three lines or the file is left alone, since a
# PAM file written from a partial match can lock you out of the console.
pamfile=/mnt/etc/pam.d/login
if [[ -f $pamfile ]] && ! grep -q pam_gnome_keyring "$pamfile"; then
  awk '
    { print }
    /^auth[[:space:]]+include[[:space:]]+system-local-login/ && !a {
      print "auth       optional     pam_gnome_keyring.so"; a=1 }
    /^session[[:space:]]+include[[:space:]]+system-local-login/ && !s {
      print "session    optional     pam_gnome_keyring.so auto_start"; s=1 }
    /^password[[:space:]]+include[[:space:]]+system-local-login/ && !p {
      print "password   optional     pam_gnome_keyring.so"; p=1 }
  ' "$pamfile" > "$pamfile.new"
  if [[ $(grep -c pam_gnome_keyring "$pamfile.new") -eq 3 ]]; then
    install -m 644 "$pamfile.new" "$pamfile"
  fi
  rm -f "$pamfile.new"
fi

# Root snapshots (see the header). snapper's create-config insists on making /.snapshots itself,
# as a subvolume nested inside @, which a rollback of @ would take with it. So: let it, delete
# that one, and mount the top-level @.snapshots there instead (the usual Arch-wiki dance).
# snap-pac only now, from the new system's mirrors: installed earlier, its hooks would have
# fired in archinstall's own pacman runs with no snapper config yet.
rootsrc=$(findmnt -no SOURCE /mnt | sed 's/\[.*//')
umount /mnt/.snapshots && rmdir /mnt/.snapshots
arch-chroot /mnt snapper --no-dbus -c root create-config / || die "snapper create-config failed"
btrfs subvolume delete /mnt/.snapshots >/dev/null
install -d -m 750 /mnt/.snapshots
mount -o subvol=@.snapshots,compress=zstd "$rootsrc" /mnt/.snapshots
sed -i -e 's/^TIMELINE_CREATE=.*/TIMELINE_CREATE="no"/' -e 's/^NUMBER_LIMIT=.*/NUMBER_LIMIT="10"/' \
       -e 's/^NUMBER_LIMIT_IMPORTANT=.*/NUMBER_LIMIT_IMPORTANT="5"/' /mnt/etc/snapper/configs/root
arch-chroot /mnt systemctl enable snapper-cleanup.timer
install -d /mnt/etc/pacman.d/hooks
# 00-: before snap-pac's 05-snap-pac-pre, so the pre snapshot holds the matching /boot.
cat > /mnt/etc/pacman.d/hooks/00-boot-backup.hook <<'HOOK'
# install.sh (arch-bootstrap): /boot is a separate FAT partition, outside every snapshot. A copy
# in / goes into snap-pac's pre snapshot, so tools/root-rollback can restore the kernel to match.
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Package
Target = *

[Action]
Description = Copying /boot into /.bootbackup for the snapshot...
When = PreTransaction
Exec = /usr/bin/rsync -a --delete /boot/ /.bootbackup/
HOOK
arch-chroot /mnt pacman -S --needed --noconfirm snap-pac || die "installing snap-pac failed"

# The arch-bootstrap clone the rescue ISO carries (chores/rescue-usb/make-rescue-iso):
# unpacked into the new user's ~/projects, so after the reboot it is
# `cd ~/projects/arch-bootstrap && ./bootstrap.sh`, with no clone over the network.
# Absent on the official ISO; then clone it from GitHub as before.
bundle=/usr/local/share/arch-bootstrap.tar
if [[ -f $bundle ]]; then
  install -d "/mnt/home/$user/projects"
  tar -C "/mnt/home/$user/projects" -xf "$bundle"
  # Which commit to start from (station-maintenance beast-arch 86): a stick built on micro
  # (`fleet stick`) carries the log of approved fleet snapshots. snapshot-pick shows them with
  # their times -- newest is the default, an older one is a rollback -- plus any newer commits on
  # GitHub, marked as not reviewed. Its answer pins the dotfiles and secrets too (bootstrap.sh).
  # It runs INSIDE the new system: the live ISO has no git (found by tests/rehearse-install,
  # 2026-10-08), the installed one does (EXTRA_PACKAGES), and arch-chroot gives it the
  # network and this terminal. Staged in /var/tmp: arch-chroot mounts a fresh tmpfs over
  # /tmp, which hid a copy put in /mnt/tmp (the second rehearsal, same day).
  # As the new user, after the chown: run as root, git refuses a checkout another user owns
  # ("dubious ownership" -- the third rehearsal), and what it writes should be the user's anyway.
  arch-chroot /mnt chown -R "$user:$user" "/home/$user/projects"
  if pick=$(command -v snapshot-pick); then
    install -m 755 "$pick" /mnt/var/tmp/snapshot-pick
    for f in fleet-snapshots fleet-snapshots.sig; do   # .sig: micro's signatures, which snapshot-pick checks
      if [[ -f /usr/local/share/$f ]]; then install -m 644 "/usr/local/share/$f" "/mnt/var/tmp/$f"; fi; done
    arch-chroot /mnt runuser -u "$user" -- /var/tmp/snapshot-pick "/home/$user/projects/arch-bootstrap" \
      /var/tmp/fleet-snapshots "/home/$user/.config/fleet/install-snapshot" || die "no starting commit chosen"
    rm -f /mnt/var/tmp/snapshot-pick /mnt/var/tmp/fleet-snapshots /mnt/var/tmp/fleet-snapshots.sig
  fi
fi

# ---- verify ----------------------------------------------------------------
# archinstall can exit 0 on failure (a bootloader-validation failure, "No disk
# configuration"), so check the result instead of trusting the status. The
# target is still mounted at /mnt: Installer.__exit__ syncs but never unmounts
# (lib/installer.py @ 4.5), which is what its post-install chroot option relies on.
fails=0
chk() { if eval "$2"; then info "ok: $1"; else printf 'FAIL  %s\n' "$1" >&2; fails=$((fails+1)); fi; }
chk "archinstall reported success" \
  "grep -q 'Installation completed without any errors' /var/log/archinstall/install.log"
chk "fstab written"          "[ -s /mnt/etc/fstab ]"
chk "grub.cfg generated"     "[ -s /mnt/boot/grub/grub.cfg ]"
chk "user $user exists"      "grep -q '^$user:' /mnt/etc/passwd"
chk "/ is btrfs subvolume @" "[ \"\$(findmnt -no FSTYPE /mnt)\" = btrfs ] && findmnt -no OPTIONS /mnt | tr , '\\n' | grep -qx subvol=/@"
chk "snapper: root config, no timeline" "grep -qx 'TIMELINE_CREATE=\"no\"' /mnt/etc/snapper/configs/root"
chk "/.snapshots is the top-level @.snapshots" "findmnt -no OPTIONS /mnt/.snapshots | grep -q 'subvol=/@.snapshots'"
chk "snap-pac and the /boot copy hook" "ls /mnt/usr/share/libalpm/hooks/*snap-pac-pre* >/dev/null && [ -f /mnt/etc/pacman.d/hooks/00-boot-backup.hook ]"
chk "/home is LUKS"          "grep -q luks /mnt/etc/crypttab || grep -q cryptdevice /mnt/etc/default/grub"
chk "/etc is 755"            "[ \"\$(stat -c %a /mnt/etc)\" = 755 ]"
chk "console keymap $KEYMAP"  "grep -qx 'KEYMAP=$KEYMAP' /mnt/etc/vconsole.conf"
[[ -f $bundle ]] && chk "arch-bootstrap in ~$user/projects" \
  "arch-chroot /mnt runuser -u '$user' -- git -C '/home/$user/projects/arch-bootstrap' status --short >/dev/null"
chk "pam_gnome_keyring wired (login keyring at first login)" \
  "[ \"\$(grep -c pam_gnome_keyring /mnt/etc/pam.d/login)\" = 3 ]"
chk "hostname set"           "[ \"\$(cat /mnt/etc/hostname 2>/dev/null)\" = '$host' ]"
if (( fails )); then
  printf '\n%d check(s) failed. The log is /var/log/archinstall/install.log (and\n' "$fails" >&2
  printf 'under /mnt/var/log/archinstall/ if it got that far). Do not reboot yet.\n' >&2
  exit 1
fi

cat <<EOF

Installed. Reboot, log in as $user on the TTY (Wi-Fi: nmtui), then:

$( [[ -f $bundle ]] || echo "  git clone https://github.com/Benjmhart/arch-bootstrap ~/projects/arch-bootstrap")
  cd ~/projects/arch-bootstrap && ./bootstrap.sh

EOF
