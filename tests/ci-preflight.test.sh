#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tests for ci-preflight.sh. Not part of product CI.
# Temporary git repos, a mock gh, and the brief-dir overrides (NOTIFY_BRIEFS,
# LANE_EVENTS_BRIEFS, SET_MODE_BRIEFS) plus auto-chain.sh --dry-run.
set -euo pipefail
export TZ="UTC"

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
PF="$ROOT/bin/ci-preflight.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
log() { printf '%s\n' "$*"; }

expect_rc() {
  local name=$1 want=$2; shift 2
  local rc=0
  "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?
  if [[ $rc -eq $want ]]; then
    log "OK:   $name (exit $rc)"
    pass=$((pass + 1))
  else
    log "FAIL: $name (expected $want, got $rc)"
    sed 's/^/  /' "$TMP/out" "$TMP/err" | tail -40
    fail=$((fail + 1))
  fi
}

expect_out() {
  local name=$1 needle=$2
  if grep -q -- "$needle" "$TMP/out" "$TMP/err"; then
    log "OK:   $name (output contains $(printf %q "$needle"))"
    pass=$((pass + 1))
  else
    log "FAIL: $name (missing $(printf %q "$needle"))"
    sed 's/^/  /' "$TMP/out" "$TMP/err" | tail -40
    fail=$((fail + 1))
  fi
}

git_id() {
  git -C "$1" config user.name Test
  git -C "$1" config user.email test@example.com
}

# bare origin + clone. Prints nothing; repo is $1.
mkrepo() {
  local dir=$1 bare=$1.git
  git init -q -b main "$dir"
  git_id "$dir"
  git init -q --bare -b main "$bare"
  git -C "$dir" remote add origin "$bare"
}

# $1 repo $2 relpath $3 content
commit_file() {
  local dir=$1 rel=$2
  mkdir -p "$dir/$(dirname "$rel")"
  printf '%s\n' "$3" >"$dir/$rel"
  git -C "$dir" add "$rel"
  git -C "$dir" commit -q -m "edit $rel"
}

push() { git -C "$1" push -q origin HEAD; }

MOCK=$TMP/bin
mkdir -p "$MOCK"
cat >"$MOCK/gh" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == api ]]; then
  path="${@: -1}"
  case "$path" in
    *platform/pulls*) [[ -n "${GH_PLATFORM_JSON:-}" && -f "$GH_PLATFORM_JSON" ]] && cat "$GH_PLATFORM_JSON" || echo '[]' ;;
    *) echo '[]' ;;
  esac
  exit 0
fi
printf '{"state":"%s"}\n' "${GH_MOCK_STATE:-OPEN}"
exit 0
EOF
chmod 755 "$MOCK/gh"
export CI_PREFLIGHT_GH=$MOCK/gh
export GH_MOCK_STATE=OPEN

# --- clean: feature is a fast-forward of main ---
log "--- clean / conflict / generated / head / closed ---"
CLEAN=$TMP/clean
mkrepo "$CLEAN"
commit_file "$CLEAN" src/app.ts base
push "$CLEAN"
git -C "$CLEAN" checkout -q -b feature
commit_file "$CLEAN" src/extra.ts feature-only
push "$CLEAN"
SHA=$(git -C "$CLEAN" rev-parse HEAD)
expect_rc "clean merge" 0 "$PF" "$CLEAN" feature "$SHA" origin/main 7
if grep -q GENERATED_ONLY "$TMP/out" "$TMP/err"; then
  log "FAIL: clean should not print GENERATED_ONLY"
  fail=$((fail + 1))
else
  log "OK:   clean has no GENERATED_ONLY line"
  pass=$((pass + 1))
fi

# --- conflict in a source file ---
CON=$TMP/con
mkrepo "$CON"
commit_file "$CON" src/app.ts base
commit_file "$CON" packages/foo/generated/schema.ts basegen
push "$CON"
git -C "$CON" checkout -q -b feature
commit_file "$CON" src/app.ts feature
push "$CON"
SHA=$(git -C "$CON" rev-parse HEAD)
git -C "$CON" checkout -q main
commit_file "$CON" src/app.ts mainline
push "$CON"
git -C "$CON" checkout -q feature
expect_rc "source conflict" 10 "$PF" "$CON" feature "$SHA" origin/main 8
expect_out "conflict names src/app.ts" "FILE src/app.ts"
expect_out "source conflict is not generated-only" "GENERATED_ONLY=0"

# --- generated-only conflict ---
GEN=$TMP/gen
mkrepo "$GEN"
commit_file "$GEN" src/app.ts base
commit_file "$GEN" packages/foo/generated/schema.ts basegen
push "$GEN"
git -C "$GEN" checkout -q -b feature
commit_file "$GEN" packages/foo/generated/schema.ts featuregen
push "$GEN"
SHA=$(git -C "$GEN" rev-parse HEAD)
git -C "$GEN" checkout -q main
commit_file "$GEN" packages/foo/generated/schema.ts maingen
push "$GEN"
git -C "$GEN" checkout -q feature
expect_rc "generated-only conflict" 10 "$PF" "$GEN" feature "$SHA" origin/main 9
expect_out "generated-only names the generated file" "FILE packages/foo/generated/schema.ts"
expect_out "generated-only flag" "GENERATED_ONLY=1"
if grep -q 'FILE src/app.ts' "$TMP/out"; then
  log "FAIL: generated-only also listed src/app.ts"
  fail=$((fail + 1))
else
  log "OK:   generated-only does not list src/app.ts"
  pass=$((pass + 1))
fi

# --- head moved: origin/feature is no longer the approved SHA ---
OLD=$SHA
commit_file "$GEN" src/extra.ts later
push "$GEN"
expect_rc "head moved" 11 "$PF" "$GEN" feature "$OLD" origin/main 9
expect_out "head moved names both SHAs" "!= approved $OLD"

# --- closed PR (mock gh). MERGED is the same exit. ---
export GH_MOCK_STATE=CLOSED
expect_rc "closed PR" 12 "$PF" "$CLEAN" feature "$(git -C "$CLEAN" rev-parse HEAD)" origin/main 7
expect_out "closed PR says CLOSED" "PR 7 CLOSED"
export GH_MOCK_STATE=MERGED
expect_rc "merged PR" 12 "$PF" "$CLEAN" feature "$(git -C "$CLEAN" rev-parse HEAD)" origin/main 7
expect_out "merged PR says MERGED" "PR 7 MERGED"
export GH_MOCK_STATE=OPEN

# --- fetch failed: infra, exit 13 ---
git -C "$CLEAN" remote set-url origin "$TMP/no-such-remote.git"
expect_rc "fetch failed" 13 "$PF" "$CLEAN" feature "$(git -C "$CLEAN" rev-parse HEAD)" origin/main 7
expect_out "fetch failed message" "fetch failed"

# --- set-mode, notify classify, lane-events CLASS= ---
log "--- set-mode / notify / lane-events ---"
BRIEFS=$TMP/briefs
mkdir -p "$BRIEFS"
export SET_MODE_BRIEFS=$BRIEFS NOTIFY_BRIEFS=$BRIEFS LANE_EVENTS_BRIEFS=$BRIEFS
export LANE_EVENTS_TOOLS=$ROOT/bin
# /workspace is this repo on the factory box and in this checkout. Keep claim files in the temp dir.
export CLAIM_DIR=$BRIEFS/claims CLAIM_LOG=$BRIEFS/claims/claims.log
SET=$ROOT/bin/set-mode.sh
NT=$ROOT/bin/notify-webhook.sh

"$SET" --list >"$TMP/out" 2>"$TMP/err"
expect_out "set-mode --list includes ci-preflight" "ci-preflight"
"$SET" ci-preflight observe "test" >"$TMP/out"
expect_out "set-mode default write is observe" "ci-preflight: observe -> observe"
"$SET" ci-preflight auto "promote" >"$TMP/out"
expect_out "set-mode promote to auto" "ci-preflight: observe -> auto"
"$SET" --init >"$TMP/out"
if grep -q '^ci-preflight  *auto$' "$TMP/out"; then
  log "OK:   set-mode --init does not reset an existing auto flag"
  pass=$((pass + 1))
else
  log "FAIL: set-mode --init changed ci-preflight"
  sed 's/^/  /' "$TMP/out"
  fail=$((fail + 1))
fi

cls=$("$NT" --classify ci-blocked)
[[ "$cls" == wake ]] && { log "OK:   ci-blocked classifies as wake"; pass=$((pass + 1)); } \
  || { log "FAIL: ci-blocked class=$cls"; fail=$((fail + 1)); }
cls=$("$NT" --classify ci-preflight)
[[ "$cls" == info ]] && { log "OK:   ci-preflight classifies as info"; pass=$((pass + 1)); } \
  || { log "FAIL: ci-preflight class=$cls"; fail=$((fail + 1)); }

SHA40=0123456789abcdef0123456789abcdef01234567
"$NT" ci-blocked platform 7 "$SHA40" ci "CLASS=rebase-conflict FILES=src/app.ts GENERATED_ONLY=0" >"$TMP/out" 2>"$TMP/err"
if grep -q '"event":"ci-blocked"' "$BRIEFS/notify-outbox/events.jsonl" && grep -q '"class":"wake"' "$BRIEFS/notify-outbox/events.jsonl"; then
  log "OK:   ci-blocked event is recorded as wake"
  pass=$((pass + 1))
else
  log "FAIL: ci-blocked event was not recorded as wake"
  sed 's/^/  /' "$BRIEFS/notify-outbox/events.jsonl" 2>/dev/null | tail -5
  fail=$((fail + 1))
fi

mkdir -p "$BRIEFS/ci-results" "$BRIEFS/lane-queue/modes" "$BRIEFS/lane-queue/started"
echo 0 >"$BRIEFS/lane-queue/modes/.since"
printf 'RESULT: FAIL\nHEAD: %s\nNEXT: fix\nCLASS: lint\nFAILED_STEP: front-lint\noxlint failed\n' "$SHA40" \
  >"$BRIEFS/ci-results/PR-platform-7.md"
# gh-rest during --scan must not hit the network
export PATH="$MOCK:$PATH"
"$ROOT/bin/lane-events.sh" --scan >"$TMP/out" 2>"$TMP/err" || true
if grep -q 'CLASS=lint' "$BRIEFS/notify-outbox/events.jsonl" && grep -q 'FAILED_STEP=front-lint' "$BRIEFS/notify-outbox/events.jsonl"; then
  log "OK:   lane-events ci-fail detail carries CLASS= and FAILED_STEP="
  pass=$((pass + 1))
else
  log "FAIL: lane-events did not pass CLASS= and FAILED_STEP="
  sed 's/^/  /' "$BRIEFS/notify-outbox/events.jsonl" 2>/dev/null | tail -8
  sed 's/^/  /' "$TMP/out" "$TMP/err" | tail -20
  fail=$((fail + 1))
fi

# --- auto-chain --dry-run: observe still queues; auto does not ---
log "--- auto-chain --dry-run ---"
AC=$TMP/ac
mkdir -p "$AC/reviews" "$AC/lane-queue/modes" "$AC/caps" "$AC/ci-results"
REPOS=$TMP/repos
mkdir -p "$REPOS"
# conflict clone is what queue_ci passes as the platform repo
rm -rf "$REPOS/platform"
git clone -q "$CON.git" "$REPOS/platform"
git_id "$REPOS/platform"
git -C "$REPOS/platform" checkout -q feature
TIP=$(git -C "$REPOS/platform" rev-parse origin/feature)
printf 'RESULT: DONE\nVERDICT: APPROVE\nHEAD: %s\nNEXT: ci\n' "$TIP" >"$AC/reviews/PR-4242-REVIEW.md"
GH_PLATFORM_JSON=$TMP/platform.json
export GH_PLATFORM_JSON
python3 - "$GH_PLATFORM_JSON" "$TIP" <<'PY'
import json, sys
path, sha = sys.argv[1], sys.argv[2]
json.dump([{
    "number": 4242, "title": "preflight", "body": "Closes #9\n", "draft": False,
    "state": "open", "merged_at": None,
    "head": {"sha": sha, "ref": "feature"}, "base": {"ref": "main"},
    "created_at": "2026-12-01T00:00:00Z",
    "labels": [{"name": "review:fast"}],
    "html_url": "https://github.com/your-org/platform/pull/4242",
}], open(path, "w"))
PY
echo auto >"$AC/lane-queue/modes/auto-chain-ci"
echo observe >"$AC/lane-queue/modes/ci-preflight"
export GH_MOCK_STATE=OPEN
run_chain() {
  AUTO_CHAIN_BRIEFS=$AC AUTO_CHAIN_TOOLS=$ROOT/bin REPOS_DIR=$REPOS CI_PREFLIGHT_GH=$MOCK/gh \
    GH_MOCK_STATE=OPEN GH_PLATFORM_JSON=$GH_PLATFORM_JSON LANE_PATH_PREFIX=$MOCK \
    "$ROOT/bin/auto-chain.sh" --dry-run
}
run_chain >"$TMP/out" 2>"$TMP/err" || true
expect_out "observe WOULD-BLOCK" "WOULD-BLOCK"
expect_out "observe CLASS=rebase-conflict" "CLASS=rebase-conflict"
expect_out "observe still queues CI" "queue ci your-org/platform#4242"
echo auto >"$AC/lane-queue/modes/ci-preflight"
run_chain >"$TMP/out" 2>"$TMP/err" || true
expect_out "auto alerts ci-blocked" "ci-blocked"
expect_out "auto CLASS=rebase-conflict" "CLASS=rebase-conflict"
if grep -q 'queue ci your-org/platform#4242' "$TMP/out"; then
  log "FAIL: auto mode still queued CI"
  fail=$((fail + 1))
else
  log "OK:   auto mode did not queue CI"
  pass=$((pass + 1))
fi

log ""
log "Passed: $pass   Failed: $fail"
if [[ $fail -ne 0 ]]; then
  exit 1
fi
exit 0
