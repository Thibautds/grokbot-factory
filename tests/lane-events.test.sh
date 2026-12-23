#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for bin/merge-hold.sh, bin/claim-pr.sh, bin/notify-webhook.sh, and bin/lane-events.sh.
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

export FACTORY_SKIP_DOTENV=1
export BRIEFS_DIR="$TMP/briefs"
export NOTIFY_BRIEFS="$BRIEFS_DIR"
export LANE_EVENTS_BRIEFS="$BRIEFS_DIR"
export LANE_EVENTS_TOOLS="$ROOT/bin"
export CLAIM_DIR="$BRIEFS_DIR/claims"
export CLAIM_LOG="$BRIEFS_DIR/claims/claims.log"
export FACTORY_WEBHOOK_URL=""
mkdir -p "$BRIEFS_DIR/lane-queue/modes" "$BRIEFS_DIR/lane-queue/rejected" "$BRIEFS_DIR/lane-queue/started" "$BRIEFS_DIR/ci-results"

"$ROOT/bin/merge-hold.sh" check app 42 >/dev/null 2>&1 && ok "merge-hold clear by default" || bad "merge-hold not clear"
"$ROOT/bin/merge-hold.sh" set app 42 "waiting on schema review" >/dev/null
"$ROOT/bin/merge-hold.sh" check app 42 >/dev/null 2>&1; rc=$?
[[ $rc -eq 3 ]] && ok "merge-hold check returns exit 3 when held" || bad "merge-hold check returned $rc (want 3)"
"$ROOT/bin/merge-hold.sh" list | grep -q "app-42" && ok "merge-hold list shows active hold" || bad "merge-hold list missing hold"
"$ROOT/bin/merge-hold.sh" clear app 42 >/dev/null
"$ROOT/bin/merge-hold.sh" check app 42 >/dev/null 2>&1 && ok "merge-hold clear removes hold" || bad "merge-hold still held"

"$ROOT/bin/claim-pr.sh" claim platform 99 routine "auto-ci" 30 >/dev/null && ok "claim-pr routine acquires claim" || bad "claim-pr acquire failed"
"$ROOT/bin/claim-pr.sh" claim platform 99 script "lower-prio" 10 >/dev/null 2>&1; rc=$?
[[ $rc -eq 3 ]] && ok "claim-pr blocks lower-priority actor (exit 3)" || bad "claim-pr lower-prio returned $rc"
"$ROOT/bin/claim-pr.sh" claim platform 99 chat "human-takeover" 15 >/dev/null && ok "claim-pr allows higher-priority takeover" || bad "claim-pr takeover failed"
"$ROOT/bin/claim-pr.sh" release platform 99 chat >/dev/null && ok "claim-pr releases claim" || bad "claim-pr release failed"

[[ $("$ROOT/bin/notify-webhook.sh" --classify lane-blocked) == "wake" ]] && ok "notify-webhook classifies lane-blocked as wake" || bad "bad classify lane-blocked"
[[ $("$ROOT/bin/notify-webhook.sh" --classify lane-started) == "info" ]] && ok "notify-webhook classifies lane-started as info" || bad "bad classify lane-started"
"$ROOT/bin/notify-webhook.sh" lane-blocked app 99 deadbeef item1 "gate rejected"
grep -q '"event":"lane-blocked"' "$BRIEFS_DIR/notify-outbox/events.jsonl" && ok "notify-webhook writes events.jsonl" || bad "missing events.jsonl entry"
"$ROOT/bin/notify-webhook.sh" --status | grep -q "pending=1" && ok "notify-webhook status counts pending wake" || bad "status pending count wrong"
"$ROOT/bin/notify-webhook.sh" --flush
"$ROOT/bin/notify-webhook.sh" --status | grep -q "pending=0" && ok "notify-webhook offline flush clears pending" || bad "offline flush did not clear"

echo 0 > "$BRIEFS_DIR/lane-queue/modes/.since"
cat > "$BRIEFS_DIR/lane-queue/rejected/01-app-99.lane.20261223-090000" <<'LANE'
KIND=build
REJECTED_REASON=worktree dirty
LANE
MOCK="$TMP/bin"; mkdir -p "$MOCK"
printf '#!/bin/sh
echo "[]"
' > "$MOCK/gh"; chmod +x "$MOCK/gh"
PATH="$MOCK:$PATH" "$ROOT/bin/lane-events.sh" --scan >/dev/null 2>&1 || true
if grep -q '"event":"lane-blocked"' "$BRIEFS_DIR/notify-outbox/events.jsonl" && grep -q 'worktree dirty' "$BRIEFS_DIR/notify-outbox/events.jsonl"; then
  ok "lane-events --scan emits lane-blocked for rejected item"
else
  bad "lane-events --scan did not emit rejected item event"
fi

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
