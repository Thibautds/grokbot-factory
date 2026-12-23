#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for lib/lane-lib.sh contract helpers and bin/auto-merge.sh gates (mocked gh).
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
export REPOS_DIR="$TMP/repos"
export TARGET_ORG="your-org"
export TARGET_REPOS="app"
mkdir -p "$BRIEFS_DIR/reviews" "$BRIEFS_DIR/ci-results" "$BRIEFS_DIR/lane-queue/modes" "$REPOS_DIR"

# shellcheck source=lib/lane-lib.sh
source "$ROOT/lib/lane-lib.sh"

SHA1="1111111111111111111111111111111111111111"
cat > "$BRIEFS_DIR/reviews/PR-app-12-REVIEW.md" <<EOF
RESULT: PASS
HEAD: $SHA1
VERDICT: APPROVE
NEXT: ci
EOF
[[ "$(ll_result "$BRIEFS_DIR/reviews/PR-app-12-REVIEW.md")" == "PASS" ]] && ok "ll_result parses PASS" || bad "ll_result failed"
[[ "$(ll_verdict "$BRIEFS_DIR/reviews/PR-app-12-REVIEW.md")" == "approve" ]] && ok "ll_verdict parses APPROVE" || bad "ll_verdict failed"
[[ "$(ll_review_sha "$BRIEFS_DIR/reviews/PR-app-12-REVIEW.md")" == "$SHA1" ]] && ok "ll_review_sha parses 40-char SHA" || bad "ll_review_sha failed"

cat > "$BRIEFS_DIR/reviews/PR-app-13-REVIEW.md" <<EOF
RESULT: PASS
HEAD: $SHA1
VERDICT: FIXES
NEXT: fix
EOF
[[ "$(ll_verdict "$BRIEFS_DIR/reviews/PR-app-13-REVIEW.md")" == "fixes" ]] && ok "ll_verdict parses FIXES" || bad "ll_verdict fixes failed"

G="$REPOS_DIR/app"
git init -q -b main "$G"
git -C "$G" config user.name Test && git -C "$G" config user.email test@example.com
printf 'base
' > "$G/a.txt" && git -C "$G" add a.txt && git -C "$G" commit -q -m "base"
git -C "$G" checkout -q -b feat
printf 'feat
' > "$G/feat.txt" && git -C "$G" add feat.txt && git -C "$G" commit -q -m "feat"
OLD_SHA=$(git -C "$G" rev-parse HEAD)
git -C "$G" checkout -q main
printf 'main2
' > "$G/main2.txt" && git -C "$G" add main2.txt && git -C "$G" commit -q -m "main2"
git -C "$G" checkout -q feat
git -C "$G" rebase -q main
NEW_SHA=$(git -C "$G" rev-parse HEAD)
git -C "$G" update-ref refs/remotes/origin/main main

if ll_pure_rebase app "$OLD_SHA" "$NEW_SHA"; then
  ok "ll_pure_rebase returns 0 for pure rebase with identical patch-id"
else
  bad "ll_pure_rebase failed to recognize pure rebase"
fi

printf 'extra
' >> "$G/feat.txt" && git -C "$G" add feat.txt && git -C "$G" commit -q -m "extra"
DIFF_SHA=$(git -C "$G" rev-parse HEAD)
if ll_pure_rebase app "$OLD_SHA" "$DIFF_SHA"; then
  bad "ll_pure_rebase falsely matched different diff"
else
  ok "ll_pure_rebase rejects branch with extra commit"
fi

touch "$BRIEFS_DIR/lane-queue/AUTO_MERGE_OFF"
out=$("$ROOT/bin/auto-merge.sh" --dry-run 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "auto-merge.sh respects AUTO_MERGE_OFF kill switch (exit 0)" || bad "auto-merge.sh with AUTO_MERGE_OFF exited $rc: $out"
rm -f "$BRIEFS_DIR/lane-queue/AUTO_MERGE_OFF"

out=$("$ROOT/bin/auto-merge.sh" --dry-run 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "auto-merge.sh --dry-run with no PASS results exits 0" || bad "auto-merge.sh empty dry-run exited $rc"

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
