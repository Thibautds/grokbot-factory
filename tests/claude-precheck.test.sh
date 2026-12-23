#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Self-contained offline tests for bin/claude-precheck.sh & lib/claude-precheck.py.
# Builds its own temporary git fixture repos; never touches external checkouts.
set -uo pipefail
export TZ=UTC

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
PRE="$ROOT/bin/claude-precheck.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

mk_git_repo() {
  local dir="$1" bare="$1.git"
  git init -q -b main "$dir"
  git -C "$dir" config user.name "Factory Test"
  git -C "$dir" config user.email "test@example.com"
  git init -q --bare -b main "$bare"
  git -C "$dir" remote add origin "$bare"
  mkdir -p "$dir/src"
  cat > "$dir/package.json" <<'JSON'
{
  "name": "fixture-app",
  "private": true
}
JSON
  printf 'export const add = (a: number, b: number) => a + b;
' > "$dir/src/math.ts"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m "initial"
  git -C "$dir" push -q origin main
}

# --- Test 1: clean feature branch passes precheck ---
R1="$TMP/repo-clean"
mk_git_repo "$R1"
git -C "$R1" checkout -q -b dev/app-10-clean
printf 'export const sub = (a: number, b: number) => a - b;
' > "$R1/src/sub.ts"
git -C "$R1" add -A && git -C "$R1" commit -q -m "add sub"

out=$("$PRE" --base origin/main --skip-lint "$R1" 2>&1); rc=$?
if [[ $rc -eq 0 ]] && echo "$out" | grep -q "RESULT: PASS"; then
  ok "clean feature branch passes precheck (exit 0)"
else
  bad "clean feature branch failed (rc=$rc)"
  echo "$out" | sed 's/^/  /'
fi

# --- Test 2: glued paths in project.json are caught ---
R2="$TMP/repo-glued"
mk_git_repo "$R2"
git -C "$R2" remote set-url origin "https://github.com/your-org/factory-platform.git"
git -C "$R2" checkout -q -b dev/plat-152-glued
mkdir -p "$R2/apps/billing/src"
printf 'export const x = 1;
' > "$R2/apps/billing/src/a.test.ts"
printf 'export const y = 2;
' > "$R2/apps/billing/src/b.test.ts"
cat > "$R2/apps/billing/project.json" <<'JSON'
{
  "name": "billing",
  "targets": {
    "test": {
      "options": {
        "command": "node --test src/a.test.ts src/b.test.ts"
      }
    }
  }
}
JSON
git -C "$R2" add -A && git -C "$R2" commit -q -m "valid project.json"
out=$("$PRE" --base origin/main --skip-lint "$R2" 2>&1); rc=$?
if [[ $rc -eq 0 ]] && echo "$out" | grep -q "RESULT: PASS"; then
  ok "valid project.json test paths pass"
else
  bad "valid project.json unexpectedly failed (rc=$rc)"
  echo "$out" | sed 's/^/  /'
fi

# Now introduce a glued path typo (missing space between two test files)
cat > "$R2/apps/billing/project.json" <<'JSON'
{
  "name": "billing",
  "targets": {
    "test": {
      "options": {
        "command": "node --test src/a.test.tssrc/b.test.ts"
      }
    }
  }
}
JSON
git -C "$R2" add -A && git -C "$R2" commit -q -m "glued path typo"
out=$("$PRE" --base origin/main --skip-lint "$R2" 2>&1); rc=$?
if [[ $rc -ne 0 ]] && echo "$out" | grep -qiE "FAIL|glued|missing|not found"; then
  ok "glued test path in project.json is caught (rc=$rc)"
else
  bad "glued test path was not caught (rc=$rc)"
  echo "$out" | sed 's/^/  /'
fi

# --- Test 3: whitespace errors (trailing spaces) are caught ---
R3="$TMP/repo-ws"
mk_git_repo "$R3"
git -C "$R3" checkout -q -b dev/app-20-ws
printf 'export const trailing = 1;   
' > "$R3/src/ws.ts"
git -C "$R3" add -A && git -C "$R3" commit -q -m "trailing whitespace"
out=$("$PRE" --base origin/main --skip-lint "$R3" 2>&1); rc=$?
if [[ $rc -ne 0 ]] && echo "$out" | grep -qi "whitespace"; then
  ok "trailing whitespace in diff is caught (rc=$rc)"
else
  bad "trailing whitespace was not caught (rc=$rc)"
  echo "$out" | sed 's/^/  /'
fi

# --- Test 4: merge conflict markers are caught ---
R4="$TMP/repo-conflict"
mk_git_repo "$R4"
git -C "$R4" checkout -q -b dev/app-21-conflict
printf '<<<<<<< HEAD
const a = 1;
=======
const a = 2;
>>>>>>> main
' > "$R4/src/conflict.ts"
git -C "$R4" add -A && git -C "$R4" commit -q -m "conflict markers"
out=$("$PRE" --base origin/main --skip-lint "$R4" 2>&1); rc=$?
if [[ $rc -ne 0 ]]; then
  ok "unresolved merge conflict markers are caught (rc=$rc)"
else
  bad "unresolved merge conflict markers were not caught"
  echo "$out" | sed 's/^/  /'
fi

# --- Test 5: screenshot presence check on versioned Designed feature ---
R5="$TMP/repo-shots"
mk_git_repo "$R5"
git -C "$R5" checkout -q -b dev/plat-50-shots
printf 'export const ui = true;
' > "$R5/src/ui.ts"
git -C "$R5" add -A && git -C "$R5" commit -q -m "ui change"

VDIR="$TMP/versions"
SDIR="$TMP/screenshots"
mkdir -p "$VDIR/v1/features" "$SDIR/v1/billing-panel"
cat > "$VDIR/v1/scope.md" <<'MD'
---
status: planned
---
| Feature | Issue |
| --- | --- |
| [billing-panel](features/billing-panel.md) | your-org/factory-platform#50 |
MD
cat > "$VDIR/v1/features/billing-panel.md" <<'MD'
# Billing panel
- **Designed:** true
- **Screens:**
  - billing-overview.png
MD

out=$(FACTORY_VERSIONS_DIR="$VDIR" FACTORY_SCREENSHOTS_DIR="$SDIR" "$PRE" --base origin/main --issue your-org/factory-platform#50 --skip-lint "$R5" 2>&1); rc=$?
if echo "$out" | grep -qiE "screenshot|billing-overview"; then
  ok "screenshot check runs for versioned designed feature"
else
  bad "screenshot check did not report on designed feature"
  echo "$out" | sed 's/^/  /'
fi

printf '\x89PNG\r\n\x1a\n' > "$SDIR/v1/billing-panel/billing-overview.png"
out=$(FACTORY_VERSIONS_DIR="$VDIR" FACTORY_SCREENSHOTS_DIR="$SDIR" "$PRE" --base origin/main --issue your-org/factory-platform#50 --skip-lint "$R5" 2>&1); rc=$?
if [[ $rc -eq 0 ]] && echo "$out" | grep -q "RESULT: PASS"; then
  ok "present screenshot passes precheck (exit 0)"
else
  bad "present screenshot failed precheck (rc=$rc)"
  echo "$out" | sed 's/^/  /'
fi

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
