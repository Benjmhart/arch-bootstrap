#!/usr/bin/env bash
# fleet-vm-image -- monthly (Ben 2026-12-23, station-maintenance fleet 97): rebuild the fleet-run --vm guest
# (tools/fleet-vm/image: Arch + the current godot), run tests/fleet-vm on it, and only if all pass copy it into
# /var/lib/fleet-vm on this host and every FLEET_VM_HOSTS host (default surfboard). /var/lib/fleet-vm belongs to this
# user (condor/setup.sh); rsync --delay-updates renames the files at the end, so a running job keeps its old image.
# A failed build or test leaves the hosts on the image they had. Keeps the two newest builds in ~/.cache/fleet-vm.
# Runs on FLEET_VM_IMAGE_HOST (default beast-arch: the one with the verified live ISO).
set -uo pipefail
[[ $(uname -n) == "${FLEET_VM_IMAGE_HOST:-beast-arch}" ]] || { echo "fleet-vm-image runs on ${FLEET_VM_IMAGE_HOST:-beast-arch} only"; exit 0; }
ab=$(cd "$(dirname "$0")/../.." && pwd)
out=$HOME/.cache/fleet-vm/image-$(date +%Y%m%d)
"$ab/tools/fleet-vm/image" "$out" || { echo "fleet-vm-image: build failed ($out/build.log); hosts keep their image"; exit 1; }
"$ab/tests/fleet-vm" "$out" > "$out/test.log" 2>&1 || { tail -n 8 "$out/test.log"; echo "fleet-vm-image: tests failed ($out/test.log); hosts keep their image"; exit 1; }
godot=$(grep '^godot ' "$out/packages.txt" | cut -d' ' -f2)
bad=()
for h in "$(uname -n)" ${FLEET_VM_HOSTS:-surfboard}; do
  if [[ $h == "$(uname -n)" ]]; then dst=/var/lib/fleet-vm/; else dst=$h:/var/lib/fleet-vm/; fi
  timeout 30m rsync -aS --delay-updates --delete "$out/" "$dst" || bad+=("$h")
done
ls -1d "$HOME"/.cache/fleet-vm/image-* 2>/dev/null | sort | head -n -2 | xargs -r rm -rf
(( ${#bad[@]} )) && { echo "fleet-vm-image: godot $godot built and tested; copy FAILED to ${bad[*]}"; exit 1; }
echo "fleet-vm-image: godot $godot, tests passed, on $(uname -n) ${FLEET_VM_HOSTS:-surfboard}"
