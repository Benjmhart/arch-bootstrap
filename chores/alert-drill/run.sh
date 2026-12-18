#!/usr/bin/env bash
# alert-drill -- on beast-arch, the first Monday of each month: every Uptime Kuma notification sends its test message, so
# the alert path (Kuma -> ntfy.sh -> Ben's phone) is proven, not assumed (station-maintenance fleet 81: it was silently
# broken 12-11..12-13). Ben sees "Uptime Kuma test" on his phone: no action. A FAIL here means alerts are not going out.
set -euo pipefail
exec "$(dirname "$(readlink -f "$0")")/../../tools/kuma-maint" test
