#!/usr/bin/env bash
# project-board -- every 15 min on beast-arch (where the BMAD projects live): regenerate the project board page
# (tools/project-board: plan progress, CI, deploys; ~/.local/share/project-board/index.html). station-maintenance fleet 39.
exec "$(dirname "$(readlink -f "$0")")/../../tools/project-board"
