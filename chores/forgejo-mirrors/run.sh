#!/usr/bin/env bash
# forgejo-mirrors -- daily on micro: a Forgejo pull mirror for each new GitHub repo of Ben's (fleet 92, Ben 2026-12-17
# "Mirror GitHub repos"). Existing mirrors pull every 8h on Forgejo's own; this only adds the missing ones.
exec "$(dirname "$(realpath "$0")")/../../tools/forgejo-mirrors"
