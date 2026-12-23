#!/usr/bin/env bash
# bin/supervisor-watchdog.sh — Cron-free watchdog loop that keeps lane-supervisor alive.
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

factory_ensure_dirs
exec 8>"$BRIEFS_DIR/.watchdog.lock"
flock -n 8 || exit 0

INTERVAL="${WATCHDOG_INTERVAL_SEC:-120}"
while true; do
  out="$BRIEFS_DIR/.watchdog-ensure.out"
  {
    echo "$(factory_ts) wd-ensure"
    timeout -k 5 120 "$FACTORY_BIN/lane-supervisor-ensure.sh" </dev/null 2>&1
    echo "rc=$?"
  } > "$out" 2>&1 8>&-
  tail -c 2000 "$out" >> "$LOG_DIR/watchdog-ensure.log" 2>/dev/null || true
  sleep "$INTERVAL" 8>&-
done
