#!/usr/bin/env bash
# tailnet-drift -- daily on micro (fleet 90): does the tailnet Tailscale runs still match infra/tailnet + the policy file
# in ~/secrets? A console edit (or a stolen OAuth client) would otherwise go unseen: key-audit reads only the file.
# `terraform plan -detailed-exitcode`: 0 same, 2 differs (notify, exit 75), anything else broken. A difference can also
# mean ~/secrets on micro is behind a policy edit applied elsewhere: then the next fpush clears it.
set -uo pipefail
out=$("$(dirname "$(readlink -f "$0")")/../../tools/tailnet-tf" plan -input=false -lock=false -no-color -detailed-exitcode 2>&1)
case $? in
  0) echo "ok: live tailnet matches infra/tailnet and the policy file" ;;
  2) grep -E '^\s*[-+~] |will be|must be' <<<"$out" | head -40
     echo "DRIFT: live tailnet differs from the file (console edit?): micro, tailnet-tf plan"; exit 75 ;;
  *) tail -20 <<<"$out"; echo "tailnet-tf plan failed"; exit 1 ;;
esac
