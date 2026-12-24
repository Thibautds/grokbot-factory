# Review Brief: PR #<PR_NUMBER> — <REPO>

- **Repository:** `<OWNER>/<REPO>`
- **Pull Request:** `#<PR_NUMBER>`
- **Expected HEAD:** `<EXPECTED_HEAD_SHA>`
- **Base branch:** `<BASE_BRANCH>`
- **Review output file:** `<BRIEFS_DIR>/reviews/PR-<REPO>-<PR_NUMBER>-REVIEW.md`

## Checklist
1. Verify `git rev-parse HEAD` matches `<EXPECTED_HEAD_SHA>`.
2. Inspect the full diff against `origin/<BASE_BRANCH>`.
3. Check correctness, edge cases, test coverage, security boundaries (see **Security PR Review** below), and reuse of existing helpers.
4. Do not modify code or push commits from a review lane.
5. Classify every finding as **Blocking** or **Non-blocking**.

## Security PR Review
Inspect surrounding code as needed, but **report only vulnerabilities introduced or exposed by this PR's diff.** Deterministic tools (betterleaks, osv-scanner, opengrep) already cover secrets, known CVEs, and pattern-level bugs; focus on what they miss:

- **Broken authentication / authorization:** missing or weakened guards, middleware, role or permission checks; privilege escalation paths.
- **Multi-tenant / IDOR scoping:** queries, mutations, or file/object access that trust a client-supplied ID without scoping to the caller's tenant, workspace, or owner.
- **Injection:** SQL (string-built queries, raw SQL interpolation), OS command, template, path traversal, and SSRF (user-controlled URLs fetched server-side).
- **Insecure defaults, secrets, and crypto:** fail-open config, debug/admin endpoints enabled by default, permissive CORS, unsigned or unverified webhooks/tokens, weak or homemade crypto.
- **Race conditions and business-logic bypasses:** check-then-act on balances, quotas, or state transitions; skipped validation steps; replayable or reorderable operations.

### False-Positive Suppression (Do Not Flag)
- Report a security finding only with **>80% confidence it is exploitable**, and state the concrete attack path (who the attacker is, what input they control, what they gain).
- Do not flag theoretical or resource-exhaustion DoS, or missing rate limits unless the endpoint is auth-critical (login, password reset, OTP, token issuance).
- Do not flag output auto-escaped by the framework (for example React JSX) or parameterized/ORM queries, unless the diff bypasses escaping or parameterization (`dangerouslySetInnerHTML`, raw query builders with interpolation).
- Do not flag pre-existing issues outside the diff, style or hardening nits, outdated dependencies (osv-scanner covers them), or secrets in test fixtures and examples.
- Security findings that meet the bar are **Blocking**; mention lower-confidence concerns at most once as Non-blocking.

### Escalation
When the PR touches authentication, permissions, tenant scoping, billing, SQL or migrations, or webhooks, note `SECURITY-ESCALATE: <reason>` in the review and recommend a deeper differential security review (for example Trail of Bits `differential-review` followed by `fp-check`) before merge.

### Security skills (read from disk)
Do not use the Skill tool for this; read the security files from disk with the Read tool, in full (not only the beginning of each file). Always read this template's **Security PR Review** section and the `security-review` skill where it is installed: `SKILL.md`, `SPEC.md`, and the files in its `references/`, `languages/` and `infrastructure/` folders that match the languages and topics in this diff (skills are usually installed under `~/.claude/skills/<skill>/`; list those folders with `ls`, then read each matching file in full). If the PR touches authentication, permissions, tenant scoping, billing, SQL or migrations, or webhooks, also read in full the `differential-review` skill (`SKILL.md`, `methodology.md`, `patterns.md`, `adversarial.md`, `reporting.md`) and the `fp-check` skill (`SKILL.md` plus every file in its `references/`). Follow what these files say, within the diff-scoped rules above. In the review, add one line `Security skills:` naming this template and each skill file you actually read, by path; if a named file is not installed or could not be read, say so on that line and apply the rubric above.

## Result Contract
Write the first lines of `<BRIEFS_DIR>/reviews/PR-<REPO>-<PR_NUMBER>-REVIEW.md`:
```text
RESULT: PASS
HEAD: <40-char-commit-sha>
VERDICT: APPROVE
NEXT: ci
```
If blocking issues remain, set `VERDICT: FIXES` and `NEXT: fix`.
