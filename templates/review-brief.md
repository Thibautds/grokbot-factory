# Review Brief: PR #<PR_NUMBER> — <REPO>

- **Repository:** `<OWNER>/<REPO>`
- **Pull Request:** `#<PR_NUMBER>`
- **Expected HEAD:** `<EXPECTED_HEAD_SHA>`
- **Base branch:** `<BASE_BRANCH>`
- **Review output file:** `<BRIEFS_DIR>/reviews/PR-<REPO>-<PR_NUMBER>-REVIEW.md`

## Checklist
1. Verify `git rev-parse HEAD` matches `<EXPECTED_HEAD_SHA>`.
2. Inspect the full diff against `origin/<BASE_BRANCH>`.
3. Check correctness, edge cases, test coverage, security boundaries, and reuse of existing helpers.
4. Do not modify code or push commits from a review lane.
5. Classify every finding as **Blocking** or **Non-blocking**.

## Result Contract
Write the first lines of `<BRIEFS_DIR>/reviews/PR-<REPO>-<PR_NUMBER>-REVIEW.md`:
```text
RESULT: PASS
HEAD: <40-char-commit-sha>
VERDICT: APPROVE
NEXT: ci
```
If blocking issues remain, set `VERDICT: FIXES` and `NEXT: fix`.
