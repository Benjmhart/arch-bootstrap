#!/bin/bash
# The fleet 97 guest image, built by ./image inside sandbox-vm --net: this runs as root in the Arch live ISO
# (script= on the kernel command line). Disks: vda scratch (the package cache), vdb the image, vdc where the kernel,
# initramfs and package list go back as a tar. Everything it fetches comes from the same loopback server as itself.
exec >/dev/ttyS0 2>&1
set -euxo pipefail
trap 'echo FLEETVM-BUILD-FAILED; systemctl poweroff' ERR
base=$(tr ' ' '\n' </proc/cmdline | sed -n 's|^script=\(.*\)/guest-build.sh$|\1|p')
systemctl is-system-running --wait || true   # pacman-init (the keyring) has finished
mkfs.ext4 -q -L fleetvm /dev/vdb
mount /dev/vdb /mnt
mkfs.ext4 -q /dev/vda
mkdir -p /mnt/var/cache/pacman/pkg && mount /dev/vda /mnt/var/cache/pacman/pkg
pacstrap -K /mnt base linux mkinitcpio godot xorg-server-xvfb xdotool imagemagick mesa vulkan-swrast ttf-dejavu
umount /mnt/var/cache/pacman/pkg
mkdir -p /mnt/etc/mkinitcpio.conf.d
printf '%s\n' 'MODULES=(virtio_pci virtio_blk ext4)' 'HOOKS=(base udev modconf block filesystems)' \
  > /mnt/etc/mkinitcpio.conf.d/fleetvm.conf
arch-chroot /mnt mkinitcpio -p linux
arch-chroot /mnt useradd -m -u 1000 runner
echo fleetvm > /mnt/etc/hostname; echo LANG=C.UTF-8 > /mnt/etc/locale.conf
curl -fsS "$base/godot-pins" | grep -v '^#' | while read -r v _; do   # ./image checked their sha512
  mkdir -p "/mnt/opt/godot/$v"; curl -fsS "$base/godot-$v.zip" | bsdtar -xf - -C "/mnt/opt/godot/$v"
  mv "/mnt/opt/godot/$v"/Godot_v*_linux.x86_64 "/mnt/opt/godot/$v/godot"; chmod 755 "/mnt/opt/godot/$v/godot"
  echo "godot-official $v" >> /tmp/official
done
for f in runner godot-smoke; do curl -fsS "$base/$f" -o "/mnt/usr/local/bin/fleet-vm-$f"; done
mv /mnt/usr/local/bin/fleet-vm-godot-smoke /mnt/usr/local/bin/godot-smoke
chmod 755 /mnt/usr/local/bin/fleet-vm-runner /mnt/usr/local/bin/godot-smoke
cat > /mnt/etc/systemd/system/fleet-vm-runner.service <<'U'
[Unit]
Description=fleet 97 job: run /dev/vdb's command, results to /dev/vdc, power off
After=local-fs.target systemd-tmpfiles-setup.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/fleet-vm-runner
[Install]
WantedBy=multi-user.target
U
systemctl --root=/mnt enable fleet-vm-runner.service
systemctl --root=/mnt mask getty.target systemd-firstboot.service
systemctl --root=/mnt set-default multi-user.target
mkdir -p /tmp/res
{ pacman --root /mnt -Q; cat /tmp/official 2>/dev/null; } > /tmp/res/packages.txt
cp /mnt/boot/vmlinuz-linux /tmp/res/vmlinuz; cp /mnt/boot/initramfs-linux.img /tmp/res/initramfs.img
rm -f /mnt/boot/initramfs-linux-fallback.img
tar -cf /dev/vdc -C /tmp/res .
fstrim /mnt || true
umount /mnt
echo FLEETVM-BUILD-OK
systemctl poweroff
