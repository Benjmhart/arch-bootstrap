#!/usr/bin/env bash
# aur-pin-test -- on micro, nightly: build each AUR commit a pin would move to, once per commit, without installing
# (tools/aur-pin test). aur-pin auto then never pins a commit whose build fails: fpush 2026-11-30 stopped on
# localsend-bin e615f0a ("A failure occurred in build()"), fixed in the AUR 2.5 h later (station-maintenance fleet 53;
# Ben 2026-11-30 "yes to ideas 1 and 2"). Idle priority; skipped on battery (micro is a laptop), tried next night.
set -uo pipefail
here="$(dirname "$(readlink -f "$0")")"
for a in /sys/class/power_supply/A{C,DP}*/online; do
  [[ -f $a && $(cat "$a") == 0 ]] && { echo "on battery: no test builds tonight"; exit 0; }
done
out=$("$here/../../tools/aur-pin" test 2>&1); rc=$?
[[ -n $out ]] && echo "$out"
(( rc == 0 )) || { echo "aur-pin test failed (exit $rc)"; exit 1; }
echo "AUR test builds: $(grep -c '^ok ' <<<"$out") ok, $(grep -c '^broken ' <<<"$out") broken (not pinned), $(grep -c '^untested ' <<<"$out") untested"
