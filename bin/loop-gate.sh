#!/usr/bin/env bash
# bin/loop-gate.sh — Cheap state-fingerprint pre-check for periodic orchestrator loops.
# Prints exactly one line: "GATE SKIP <reason>" or "GATE RUN <reason>".
# SKIP only when ALL hold:
#   - factory state fingerprint is unchanged since the last full run,
#   - supervisor heartbeat is fresh,
#   - no idle lane slot while memory allows a lane and the queue is empty (unless --idle-ok was marked),
#   - last full run was less than LOOP_GATE_MAX_SKIP_MIN minutes ago.
# After a full run, call: bin/loop-gate.sh --mark
# If a full run found nothing startable for free slots, call: bin/loop-gate.sh --idle-ok
set -u

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

Q="${QUEUE_DIR}"
S="${STATE_DIR}/loop-gate"
mkdir -p "$S" "$Q"
MAX_SKIP_MIN="${LOOP_GATE_MAX_SKIP_MIN:-30}"
STALE_SEC="${HEARTBEAT_STALE_SEC:-420}"
HB_RECHECK_S="${HB_RECHECK_S:-25}"
MIN_MEM="${MIN_FREE_MEM_MB:-3000}"

_active_lanes_list() {
  if [[ -n "${LOOP_GATE_ACTIVE_LANES_CMD:-}" ]]; then
    eval "$LOOP_GATE_ACTIVE_LANES_CMD"
  else
    ps -eo args 2>/dev/null | grep -E '^(claude|codex) ' | grep -oE 'briefs/[^ ]+\.md' | sort || true
  fi
}

_active_lane_count() {
  if [[ -n "${LOOP_GATE_LANE_COUNT:-}" ]]; then
    printf '%s' "$LOOP_GATE_LANE_COUNT"
  else
    ps -eo args 2>/dev/null | grep -cE '^(claude|codex) ' || true
  fi
}

_avail_mem_mb() {
  if [[ -n "${LOOP_GATE_AVAIL_MEM_MB:-}" ]]; then
    printf '%s' "$LOOP_GATE_AVAIL_MEM_MB"
  else
    free -m 2>/dev/null | awk '/Mem/{print $7}' || echo 0
  fi
}

fp() {
  {
    _active_lanes_list
    ls "$Q"/*.lane 2>/dev/null | sort
    for d in results release-results reviews; do
      ls -t "$BRIEFS_DIR/$d" 2>/dev/null | head -3
    done
    ls -t "$BRIEFS_DIR" 2>/dev/null | grep -E 'REPORT|RESULT' | head -3
    if [[ "${LOOP_GATE_OFFLINE:-0}" != "1" ]]; then
      local r slug
      while IFS= read -r r; do
        [[ -n "$r" ]] || continue
        slug=$(factory_repo_slug "$r")
        "$GH_BIN" pr list -R "$slug" --state open --limit 50 --json number,headRefOid,updatedAt \
          --jq '.[] | "\(.number) \(.headRefOid[:8]) \(.updatedAt)"' 2>/dev/null
        "$GH_BIN" issue list -R "$slug" --label urgent --state open --limit 20 --json number --jq '.[].number' 2>/dev/null
      done < <(factory_repo_list)
    fi
  } | sha256sum | cut -c1-16
}

if [[ "${1:-}" == "--mark" ]]; then
  fp > "$S/last.fp"
  date +%s > "$S/last.run"
  echo "GATE MARKED"
  exit 0
fi

if [[ "${1:-}" == "--idle-ok" ]]; then
  fp > "$S/idle-ok.fp"
  echo "GATE IDLE-OK MARKED"
  exit 0
fi

now=$(date +%s)
hb=$(stat -c %Y "$Q/.supervisor.heartbeat" 2>/dev/null || echo 0)
if (( now - hb > STALE_SEC )); then
  if (( HB_RECHECK_S > 0 )); then
    sleep "$HB_RECHECK_S"
  fi
  now=$(date +%s)
  hb=$(stat -c %Y "$Q/.supervisor.heartbeat" 2>/dev/null || echo 0)
  if (( now - hb > STALE_SEC )); then
    echo "GATE RUN supervisor heartbeat stale"
    exit 0
  fi
fi

last=$(cat "$S/last.run" 2>/dev/null || echo 0)
if (( now - last >= MAX_SKIP_MIN * 60 )); then
  echo "GATE RUN last full run >= ${MAX_SKIP_MIN} min ago"
  exit 0
fi

lanes=$(_active_lane_count)
lanes=${lanes:-0}
queued=$(ls "$Q"/*.lane 2>/dev/null | wc -l | tr -d ' ')
avail=$(_avail_mem_mb)
avail=${avail:-0}
cur=$(fp)
prev=$(cat "$S/last.fp" 2>/dev/null || echo none)
idle_fp=$(cat "$S/idle-ok.fp" 2>/dev/null || echo "")

if (( lanes < MAX_LANES )) && (( queued == 0 )) && (( avail >= MIN_MEM )) && [[ "$cur" != "$idle_fp" ]]; then
  echo "GATE RUN idle slot (lanes=$lanes, queue empty, avail=${avail}MB)"
  exit 0
fi

if [[ "$cur" != "$prev" ]]; then
  echo "GATE RUN state changed"
  exit 0
fi

echo "GATE SKIP unchanged (lanes=$lanes queued=$queued avail=${avail}MB, last full run $(( (now - last) / 60 )) min ago)"
