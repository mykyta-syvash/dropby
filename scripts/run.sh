#!/usr/bin/env bash
# Rebuilds Dropby and relaunches it.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build.sh
APP="$PWD/build/Dropby.app"
# quit the running copy built here (not one installed elsewhere) and wait until it's gone
pkill -f "$APP/Contents/MacOS/Dropby" 2>/dev/null || true
while pgrep -f "$APP/Contents/MacOS/Dropby" >/dev/null; do sleep 0.1; done
open "$APP"
