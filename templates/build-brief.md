# Build Brief: <ISSUE_ID> — <TITLE>

<!-- Copy and fill <...> placeholders. Keep the machine-readable result contract intact. -->

- **Repository:** `<OWNER>/<REPO>`
- **Issue:** `#<ISSUE_NUMBER>`
- **Worktree:** `<WORKTREE_PATH>`
- **Branch:** `<BRANCH_NAME>` (base: `<BASE_BRANCH>`)
- **Review label:** `review:full`
- **Result file:** `<BRIEFS_DIR>/results/<ITEM_ID>.md`

## Context & Requirements
1. Read the issue specification:
   ```bash
   gh issue view <ISSUE_NUMBER> -R <OWNER>/<REPO> --json title,body,comments
   ```
2. Follow the repository's existing architecture, conventions, and design tokens. Reuse existing components and helpers before creating new ones.
3. Never merge PRs directly — the factory's `auto-merge.sh` handles merges once review and CI pass.

## Definition of Done
1. Write a failing test first, then implement the change.
2. Run targeted unit/integration tests for affected files.
3. Run local precheck until green:
   ```bash
   bin/claude-precheck.sh --base origin/<BASE_BRANCH>
   ```
4. Push the branch and open one draft PR targeting `<BASE_BRANCH>`:
   - First line of PR body: `Closes <OWNER>/<REPO>#<ISSUE_NUMBER>`
   - Include a `## Precheck` section with the precheck output.
   - Apply label `review:full`.
5. Write the result file using the strict contract below.

## Result Contract
Write the first lines of `<BRIEFS_DIR>/results/<ITEM_ID>.md` in this exact format:
```text
RESULT: PASS
HEAD: <40-char-commit-sha>
PR: <pr-number>
NEXT: review
```
Use `RESULT: BLOCKED` or `RESULT: FAIL` with a short explanation if you cannot complete the task.
