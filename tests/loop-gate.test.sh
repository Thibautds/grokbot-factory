#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for bin/loop-gate.sh (offline, deterministic).
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
GATE="$ROOT/bin/loop-gate.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

export FACTORY_SKIP_DOTENV=1
export BRIEFS_DIR="$TMP/briefs"
export QUEUE_DIR="$BRIEFS_DIR/lane-queue"
export STATE_DIR="$BRIEFS_DIR/state"
export LOOP_GATE_OFFLINE=1
export LOOP_GATE_ACTIVE_LANES_CMD="true"
export HB_RECHECK_S=0
export MAX_LANES=4
export MIN_FREE_MEM_MB=3000
mkdir -p "$QUEUE_DIR" "$STATE_DIR"

out=$("$GATE")
[[ "$out" == "GATE RUN supervisor heartbeat stale" ]] && ok "missing heartbeat triggers GATE RUN" || bad "missing heartbeat gave: $out"

touch "$QUEUE_DIR/.supervisor.heartbeat"

out=$("$GATE")
[[ "$out" == "GATE RUN last full run >="* ]] && ok "unmarked state triggers GATE RUN (max skip elapsed)" || bad "unmarked state gave: $out"

out=$("$GATE" --mark)
[[ "$out" == "GATE MARKED" ]] && ok "--mark prints GATE MARKED" || bad "--mark gave: $out"

out=$(LOOP_GATE_LANE_COUNT=4 LOOP_GATE_AVAIL_MEM_MB=8000 "$GATE")
[[ "$out" == "GATE SKIP unchanged"* ]] && ok "unchanged state with full lanes triggers GATE SKIP" || bad "unchanged full lanes gave: $out"

out=$(LOOP_GATE_LANE_COUNT=1 LOOP_GATE_AVAIL_MEM_MB=8000 "$GATE")
[[ "$out" == "GATE RUN idle slot"* ]] && ok "idle slot with empty queue triggers GATE RUN" || bad "idle slot gave: $out"

out=$("$GATE" --idle-ok)
[[ "$out" == "GATE IDLE-OK MARKED" ]] && ok "--idle-ok prints GATE IDLE-OK MARKED" || bad "--idle-ok gave: $out"

out=$(LOOP_GATE_LANE_COUNT=1 LOOP_GATE_AVAIL_MEM_MB=8000 "$GATE")
[[ "$out" == "GATE SKIP unchanged"* ]] && ok "--idle-ok suppresses idle-slot wake while state unchanged" || bad "after --idle-ok gave: $out"

touch "$QUEUE_DIR/01-task.lane"
out=$(LOOP_GATE_LANE_COUNT=4 LOOP_GATE_AVAIL_MEM_MB=8000 "$GATE")
[[ "$out" == "GATE RUN state changed" ]] && ok "new queued lane changes fingerprint and triggers GATE RUN" || bad "state change gave: $out"

"$GATE" --mark >/dev/null
echo 1000 > "$STATE_DIR/loop-gate/last.run"
out=$(LOOP_GATE_LANE_COUNT=4 LOOP_GATE_AVAIL_MEM_MB=8000 "$GATE")
[[ "$out" == "GATE RUN last full run >="* ]] && ok "expired max-skip window triggers GATE RUN" || bad "expired max-skip gave: $out"

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
