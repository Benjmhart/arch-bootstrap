#!/usr/bin/env bash
# compute-board -- every minute on the project-board host (beast-arch: HTCondor's central manager and schedd):
# regenerate compute.html beside the project board (tools/compute-board; http://beast-arch:8780/compute.html).
# station-maintenance fleet 66, Ben 2026-12-06.
exec "$(dirname "$(readlink -f "$0")")/../../tools/compute-board"
