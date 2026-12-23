# Fix Brief: PR #<PR_NUMBER> — <REPO>

- **Repository:** `<OWNER>/<REPO>`
- **Pull Request:** `#<PR_NUMBER>`
- **Worktree:** `<WORKTREE_PATH>`
- **Branch:** `<BRANCH_NAME>` (base: `<BASE_BRANCH>`)
- **Review file:** `<BRIEFS_DIR>/reviews/PR-<REPO>-<PR_NUMBER>-REVIEW.md`
- **Result file:** `<BRIEFS_DIR>/results/<ITEM_ID>.md`

## Task
1. Read every blocking item in the review file above.
2. Apply minimal, focused fixes for each blocking finding. Do not refactor unrelated code.
3. Add or update tests covering each fix.
4. Run `bin/claude-precheck.sh --base origin/<BASE_BRANCH>` until `RESULT: PASS`.
5. Push via `bin/lease-push.sh` (or `git push --force-with-lease`) to update the PR head.

## Result Contract
Write the first lines of `<BRIEFS_DIR>/results/<ITEM_ID>.md`:
```text
RESULT: PASS
HEAD: <40-char-commit-sha>
PR: <PR_NUMBER>
NEXT: review
```
