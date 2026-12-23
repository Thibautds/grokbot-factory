# CI Fix Brief: PR #<PR_NUMBER> — <REPO>

- **Repository:** `<OWNER>/<REPO>`
- **Pull Request:** `#<PR_NUMBER>`
- **Worktree:** `<WORKTREE_PATH>`
- **Branch:** `<BRANCH_NAME>` (base: `<BASE_BRANCH>`)
- **Failing SHA:** `<FAILING_HEAD_SHA>`
- **CI log / result:** `<CI_LOG_PATH>`
- **Result file:** `<BRIEFS_DIR>/ci-results/PR-<REPO>-<PR_NUMBER>.md`

## Checklist
- Work strictly from the failing CI log named above.
- Run only the failing target(s) plus `bin/claude-precheck.sh --base origin/<BASE_BRANCH>` until `RESULT: PASS`.
- Apply the smallest correct fix for each compiler, lint, or test error.
- Do not refactor unrelated code, add dependencies unnecessarily, silence types with `as any`, or swallow errors.
- If the branch is behind `origin/<BASE_BRANCH>`, rebase cleanly with `bin/ci-rebase-push.sh`.

## Result Contract
Write the first lines of `<BRIEFS_DIR>/ci-results/PR-<REPO>-<PR_NUMBER>.md`:
```text
RESULT: PASS
HEAD: <40-char-commit-sha>
PR: <PR_NUMBER>
NEXT: merge
```
