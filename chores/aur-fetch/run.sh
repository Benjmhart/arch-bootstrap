#!/usr/bin/env bash
# aur-fetch -- hourly on micro: fetch every pinned AUR repo (tools/aur-pin fetch), so fpush's aur-pin auto finds them
# fresh (AUR_PIN_FRESH_SECONDS, 90 min) and skips the network: 35-44 s before the review (fleet 39, Ben 2026-12-18
# "can these be prefetched?"). One at a time: the AUR resets parallel fetches. Also starts the 3-day cooldown sooner.
set -uo pipefail
here="$(dirname "$(readlink -f "$0")")"
"$here/../../tools/aur-pin" fetch
