#!/usr/bin/env bash
# bin/lane-supervisor-ensure.sh — Idempotently ensure one healthy lane-supervisor is running.
# Safe to call from cron, systemd timer, or supervisor-watchdog.sh.
# Never kills active coding lanes.
set -uo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"

Q="${QUEUE_DIR}"
SUP="$FACTORY_BIN/lane-supervisor.sh"
WD="$FACTORY_BIN/supervisor-watchdog.sh"
LOCK="$Q/.supervisor.lock"
PIDF="$Q/.supervisor.pid"
HEART="$Q/.supervisor.heartbeat"
WDLOCK="$BRIEFS_DIR/.watchdog.lock"
LOGF="$LOG_DIR/lane-supervisor.log"
STALE="${HEARTBEAT_STALE_SEC:-420}"

factory_ensure_dirs
touch "$LOCK" "$WDLOCK"

ensure_watchdog() {
  if flock -n "$WDLOCK" true 2>/dev/null; then
    setsid nohup "$WD" </dev/null >/dev/null 2>&1 &
    echo "$(factory_ts) ensure: started watchdog" >> "$LOGF"
  fi
}

is_sup() {
  [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'lane-supervisor.sh'
}

if [[ "${NO_WATCHDOG:-0}" != "1" ]]; then
  ensure_watchdog
fi

if ! flock -n "$LOCK" true 2>/dev/null; then
  pid=$(cat "$PIDF" 2>/dev/null || true)
  age=$(( $(date +%s) - $(cat "$HEART" 2>/dev/null || echo 0) ))
  if (( age < STALE )) && is_sup "$pid"; then
    echo "running pid=$pid heartbeat=${age}s ago"
    exit 0
  fi
  step=$(cut -d' ' -f3- "$Q/.supervisor.step" 2>/dev/null || true)
  if is_sup "$pid" && [[ "$step" == sleep ]] && pgrep -P "$pid" -x sleep >/dev/null 2>&1; then
    echo "$(factory_ts) ensure: supervisor pid=$pid in tick sleep (VM resume suspected); not restarting" | tee -a "$LOGF"
    exit 0
  fi
  if is_sup "$pid"; then
    echo "$(factory_ts) ensure: supervisor pid=$pid stale (heartbeat ${age}s); restarting" | tee -a "$LOGF"
    kill "$pid" 2>/dev/null || true
    sleep 2
    is_sup "$pid" && kill -9 "$pid" 2>/dev/null || true
    sleep 1
  else
    sleep 2
    flock -n "$LOCK" true 2>/dev/null || { echo "lock held by non-supervisor process" >&2; exit 1; }
  fi
fi

setsid nohup "$SUP" >> "$LOGF.stdout" 2>&1 </dev/null &
sleep 2
pid=$(cat "$PIDF" 2>/dev/null || true)
if is_sup "$pid"; then
  echo "started pid=$pid"
  echo "$(factory_ts) ensure: started supervisor pid=$pid" >> "$LOGF"
  exit 0
fi
echo "failed to start supervisor; see $LOGF and $LOGF.stdout" >&2
exit 1
