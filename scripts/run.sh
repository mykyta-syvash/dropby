#!/usr/bin/env bash
# Rebuilds Dropby and relaunches it.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build.sh

# Quit only this build, by its path: a copy in /Applications keeps running.
BIN="$PWD/build/Dropby.app/Contents/MacOS/Dropby"
pkill -f "^$BIN" 2>/dev/null || true
# Wait for it to be gone, or the new one opens next to it (or not at all).
for _ in $(seq 50); do
  pgrep -f "^$BIN" >/dev/null || break
  sleep 0.1
done
if pgrep -f "^$BIN" >/dev/null; then pkill -9 -f "^$BIN" || true; fi

open build/Dropby.app
