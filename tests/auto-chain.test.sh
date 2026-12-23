#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for bin/auto-chain.sh review -> fix -> ci state transitions (mocked gh).
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

export FACTORY_SKIP_DOTENV=1
AC="$TMP/briefs"
REPOS="$TMP/repos"
MOCK="$TMP/bin"
mkdir -p "$AC/reviews" "$AC/lane-queue/modes" "$AC/caps" "$AC/ci-results" "$REPOS" "$MOCK"

G="$REPOS/platform"
git init -q -b main "$G"
git -C "$G" config user.name Test && git -C "$G" config user.email test@example.com
git init -q --bare -b main "$G.git"
git -C "$G" remote add origin "$G.git"
printf 'base
' > "$G/app.ts" && git -C "$G" add -A && git -C "$G" commit -q -m "base" && git -C "$G" push -q origin main
git -C "$G" checkout -q -b feat/demo
printf 'feature
' > "$G/feat.ts" && git -C "$G" add -A && git -C "$G" commit -q -m "feat" && git -C "$G" push -q origin feat/demo
SHA=$(git -C "$G" rev-parse HEAD)

cat > "$MOCK/gh" <<'EOF'
#!/bin/sh
if [ "$1" = "api" ]; then
  case "$*" in
    *platform/pulls*) cat "$GH_PLATFORM_JSON" ;;
    *) echo '[]' ;;
  esac
  exit 0
fi
printf '{"state":"OPEN"}
'
EOF
chmod +x "$MOCK/gh"
export PATH="$MOCK:$PATH"

export GH_PLATFORM_JSON="$TMP/pulls.json"
python3 - "$GH_PLATFORM_JSON" "$SHA" <<'PY'
import json, sys
json.dump([{
    "number": 101, "title": "demo feature", "body": "Closes #1\\n", "draft": False,
    "state": "open", "merged_at": None,
    "head": {"sha": sys.argv[2], "ref": "feat/demo"}, "base": {"ref": "main"},
    "created_at": "2026-12-01T00:00:00Z",
    "labels": [{"name": "review:fast"}],
    "html_url": "https://github.com/your-org/platform/pull/101",
}], open(sys.argv[1], "w"))
PY

echo observe > "$AC/lane-queue/modes/auto-chain-review"
out=$(AUTO_CHAIN_BRIEFS="$AC" AUTO_CHAIN_TOOLS="$ROOT/bin" REPOS_DIR="$REPOS" CI_PREFLIGHT_GH="$MOCK/gh"   LANE_PATH_PREFIX="$MOCK" TARGET_ORG="your-org" "$ROOT/bin/auto-chain.sh" --dry-run 2>&1 || true)
echo "$out" | grep -qiE "WOULD|review" && ok "unreviewed PR triggers review transition in auto-chain --dry-run" || bad "unreviewed PR did not trigger review: $out"

printf 'RESULT: DONE
VERDICT: APPROVE
HEAD: %s
NEXT: ci
' "$SHA" > "$AC/reviews/PR-101-REVIEW.md"
echo auto > "$AC/lane-queue/modes/auto-chain-ci"
echo auto > "$AC/lane-queue/modes/ci-preflight"
out=$(AUTO_CHAIN_BRIEFS="$AC" AUTO_CHAIN_TOOLS="$ROOT/bin" REPOS_DIR="$REPOS" CI_PREFLIGHT_GH="$MOCK/gh"   LANE_PATH_PREFIX="$MOCK" TARGET_ORG="your-org" "$ROOT/bin/auto-chain.sh" --dry-run 2>&1 || true)
echo "$out" | grep -q "queue ci your-org/platform#101" && ok "approved PR on clean head queues CI in auto-chain --dry-run" || bad "approved PR did not queue CI: $out"

printf 'RESULT: DONE
VERDICT: FIXES
HEAD: %s
NEXT: fix
' "$SHA" > "$AC/reviews/PR-101-REVIEW.md"
echo observe > "$AC/lane-queue/modes/auto-chain-fix"
out=$(AUTO_CHAIN_BRIEFS="$AC" AUTO_CHAIN_TOOLS="$ROOT/bin" REPOS_DIR="$REPOS" CI_PREFLIGHT_GH="$MOCK/gh"   LANE_PATH_PREFIX="$MOCK" TARGET_ORG="your-org" "$ROOT/bin/auto-chain.sh" --dry-run 2>&1 || true)
echo "$out" | grep -qiE "fix|WOULD" && ok "FIXES review transitions to fix lane in auto-chain --dry-run" || bad "FIXES review did not trigger fix transition: $out"

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
