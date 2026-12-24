#!/usr/bin/env bash
# auto-chain.sh: mechanical next steps between Orchestrator decisions. No LLM. FLOW.md is the source of truth.
# Called by lane-events.sh (every minute and right after a lane exits). For each open, non-parked PR:
#  - claimed by a Orchestrator actor (tools/claim-pr.sh: chat or routine)          -> skip
#  - no review:* label or no "Closes/Part of #N" first line                     -> alert once per head (stall)
#  - stacked (base is not main / dist/2.52): parent PR open -> wait (no review, no CI) ;
#    parent merged -> gh pr edit --base <main|dist/2.52> + one rebase fix lane (lease-push) per head
#  - no review of the exact head (and not a pure rebase of an approved SHA)     -> queue a Sonnet review lane
#    (cap: 2 reviews per head)
#  - VERDICT: APPROVE, no CI result on that head                                 -> queue-ci.sh (cap: 2 CI runs per head;
#    a CI RESULT: INFRA gets one automatic retry through the same cap)
#  - VERDICT: FIXES -> auto-fix lane, at most AUTO_FIX_MAX rounds per PR, once per head; beyond -> review-escalate
#  - VERDICT: UNCLEAR (or no VERDICT line)                                        -> review-unclear
#  - every automatic queue counts toward 6 requeues per PR per 24 h; then cap-reached (Orchestrator decides)
#  - a head with no review queued 15 min after it appeared                       -> stall alert
# Never merges, never deploys. --dry-run prints only (no queue items, no gh writes).
# Observe mode (FLOW.md, 18/11 14:43): each action checks its flag in briefs/lane-queue/modes/ (lane-lib ll_auto):
#   auto-chain-review (queue_review), auto-chain-fix (queue_fix), auto-chain-ci (queue_ci), auto-rebase (stack
#   retarget + rebase lane), ci-preflight (inside queue_ci, before the requeue cap). In observe (the default) it
#   only emits one WOULD line (ll_would; ci-preflight emits WOULD-BLOCK) and does nothing.
#   Caps and alerts still run in both modes; caps count only what was really queued.
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

export TZ="${FACTORY_TZ:-UTC}"
export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}"
[[ -n "${LANE_PATH_PREFIX:-}" ]] && export PATH="${LANE_PATH_PREFIX}:$PATH"   # tests: a mock gh ahead of /usr/bin/gh
DRY=0; [[ "${1:-}" == --dry-run ]] && DRY=1
B=${AUTO_CHAIN_BRIEFS:-${BRIEFS_DIR}}; Q=$B/lane-queue; R=$B/reviews; T=${AUTO_CHAIN_TOOLS:-${FACTORY_BIN}}
LOGF=$B/auto-chain.log; HEADSEEN=$B/.auto-chain-heads
# shellcheck source=${FACTORY_LIB}/lane-lib.sh
export LL_B="$B" LL_R="$R" LL_CAPS="$B/caps" NOTIFY_BRIEFS="$B"   # tests point these at a temp dir
source "${LANE_LIB_OVERRIDE:-${FACTORY_LIB}/lane-lib.sh}"   # LANE_LIB_OVERRIDE: tests only
AUTO_FIX_MAX="${AUTO_FIX_MAX:-2}"
QCI_BACKOFF_S=600; NOREVIEW_ALERT_S=900
log(){ if (( DRY )); then echo "$*"; else echo "$(date '+%F %T %Z') $*" >>"$LOGF"; fi; return 0; }
notify(){ (( DRY )) && { echo "  (dry-run) would notify: $*"; return 0; }; "$T/notify-webhook.sh" "$@" >/dev/null 2>&1 || true; }
once(){ grep -qF "$1" "$LOGF" 2>/dev/null; }   # was this exact line already logged?
alert_once(){ # key event short n head item detail -> log the key once and notify
  local k=$1; shift
  once "$k" && return 0
  log "$k"; notify "$@"
}
PARKED_platform=" 712 714 717 719 720 385 393 401 "
PARKED_core=" 57 56 40 "
PARKED_packs=""
exec 6>>"$B/.auto-chain.lock"; flock -n 6 || exit 0

busy(){ # $1 key ($short-$n) $2 head branch -> 0 if a lane for this PR is queued or running
  local k=$1 br=$2 f pid cwd
  compgen -G "$Q/*-${k}-*.lane" >/dev/null && return 0
  for f in "$B"/lane-queue/started/*.lane.*; do
    pid=$(sed -n 's/^STARTED_PID=//p' "$f" | tail -1); [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || continue
    [[ "$f" == *"-${k}-"* ]] && return 0
    cwd=$(sed -n 's/^CWD=//p' "$f"); [[ -d "$cwd/.git" || -f "$cwd/.git" ]] || continue
    [[ "$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)" == "$br" ]] && return 0
  done
  return 1
}
wt_in_use(){ # $1 worktree path -> 0 if any process has its cwd inside it
  local wt; wt=$(readlink -f "$1"); local p c
  for p in /proc/[0-9]*; do tr "\0" " " <"$p/cmdline" 2>/dev/null | grep -q "nx/dist/src/daemon/server" && continue; c=$(readlink -f "$p/cwd" 2>/dev/null) || continue; [[ "$c" == "$wt" || "$c" == "$wt"/* ]] && return 0; done
  return 1
}
# fix_worktree: sets WT (worktree path) or returns 1 with FIXWHY. Called WITHOUT $( ) so FIXWHY survives (flow fix #4).
fix_worktree(){ # $1 short $2 branch $3 head $4 pr
  local short=$1 br=$2 head=$3 n=$4 git=${REPOS_DIR}/$1 holder free r
  WT=""; FIXWHY=""
  holder=$(git -C "$git" worktree list --porcelain 2>/dev/null | awk -v want="refs/heads/$br" '/^worktree /{p=substr($0,10)} $0=="branch " want{print p; exit}')
  if [[ -n "$holder" ]]; then
    [[ "$holder" == ${REPOS_DIR}/core-s03a* ]] && { FIXWHY="branch held by off-limits $holder"; return 1; }
    r=$(ll_reserved_by "$holder") && { FIXWHY="worktree $holder is reserved ($r)"; return 1; }
    wt_in_use "$holder" && { FIXWHY="worktree $holder is in use"; return 1; }
    [[ -z "$(git -C "$holder" status --porcelain --untracked-files=no 2>/dev/null)" ]] || { FIXWHY="worktree $holder has uncommitted changes"; return 1; }
    git -C "$holder" fetch -q origin "$br" 2>/dev/null
    [[ "$(git -C "$holder" rev-parse HEAD 2>/dev/null)" == "$head" ]] || { (( DRY )) || git -C "$holder" merge -q --ff-only "$head" 2>/dev/null; }
    [[ "$(git -C "$holder" rev-parse HEAD 2>/dev/null)" == "$head" || $DRY == 1 ]] || { FIXWHY="worktree $holder is not at head ${head:0:8} and cannot fast-forward"; return 1; }
    WT=$holder; return 0
  fi
  free=$(df -iP / | awk 'NR==2{print $4}')
  [[ $short == core ]] && (( free < 150000 )) && { FIXWHY="only $free free inodes (<150k) for a new core worktree"; return 1; }
  local wt=${REPOS_DIR}/$short-fix-$n
  [[ -e "$wt" ]] && { FIXWHY="$wt exists but does not hold $br"; return 1; }
  if (( ! DRY )); then
    git -C "$git" fetch -q origin "$br" 2>/dev/null || { FIXWHY="fetch of $br failed"; return 1; }
    git -C "$git" worktree add -q -B "$br" "$wt" "$head" 2>/dev/null || { FIXWHY="git worktree add failed"; return 1; }
    git -C "$wt" branch -q --set-upstream-to="origin/$br" 2>/dev/null
    [[ $short == platform && ! -e "$wt/node_modules" && -d ${REPOS_DIR}/platform-docs/node_modules ]] && ln -s ${REPOS_DIR}/platform-docs/node_modules "$wt/node_modules"
  fi
  WT=$wt; return 0
}
requeue_ok(){ # short n head what -> 0 if the per-PR daily requeue cap allows one more automatic queue
  local c; c=$(ll_cap_count "$1" "$2" "*" "*" 86400)
  (( c < LL_CAP_REQUEUES_PER_DAY )) && return 0
  alert_once "cap requeues $repo#$2 ${3:0:8}" cap-reached "$1" "$2" "$3" "$4" "$c automatic queues for this PR in 24 h (cap $LL_CAP_REQUEUES_PER_DAY); not queuing $4. Orchestrator decides."
  return 1
}
icopy_of(){ local short=$1 issue=$2 c="$R/issue-${2##*#}.md"
  [[ $short == core && "$issue" != */* ]] && c="$R/issue-core-${issue##*#}.md"; [[ $short == packs ]] && c="$R/issue-packs-${issue##*#}.md"; echo "$c"; }
issue_text(){ # $1 issue ref (owner/repo#N or #N) $2 PR repo (owner/repo) $3 short -> markdown: title, body (acceptance criteria), comments
  # Fetched here by auto-chain with gh and pasted into the lane brief: review/fix lanes cannot run `gh issue view` in their
  # sandbox (VERDICT: UNCLEAR on PR 1153/1154, 23/11). Falls back to the issue copy file, else says the issue is unreadable.
  local ref=$1 prrepo=$2 irepo num js c
  num=${ref##*#}; irepo=${ref%#*}; [[ "$irepo" == */* ]] || irepo=$prrepo
  if [[ "$num" =~ ^[0-9]+$ ]] && js=$(timeout 90 "$T/issue-json.sh" "$irepo" "$num" 2>/dev/null) \
     && printf '%s' "$js" | REF="$irepo#$num" python3 "$T/issue-text.py" 2>/dev/null; then return 0; fi
  c=$(icopy_of "${3:-platform}" "$ref"); [[ -f "$c" ]] && { cat "$c"; return 0; }
  echo "(auto-chain could not fetch $ref with gh and no issue copy exists: write VERDICT: UNCLEAR, NEXT: orchestrator, reason issue-unreadable)"
}
contract_block(){ # $1 kind
  case "$1" in
    fix) cat <<'EOC'
## Result file (machine lines first, then details)
```
RESULT: PASS | BLOCKED | FAIL
HEAD: <full 40-char SHA now on the remote PR branch, or ->
NEXT: review | orchestrator
```
PASS = pushed; BLOCKED = lease-push refused or a required fix needs a decision (say why); FAIL = could not make precheck pass.
Write the result file last, then exit. No background waits, no `pgrep -f` loops.
EOC
    ;;
  esac
}

queue_fix(){ # short n head br lvl issue review_file repo base k
  local short=$1 n=$2 head=$3 br=$4 lvl=$5 issue=$6 rf=$7 repo=$8 base=$9 k=${10}
  local rounds brief item rep icopy
  if once "queue fix $repo#$n ${head:0:8}" || once "fix-to-orchestrator $repo#$n ${head:0:8}"; then return 0; fi
  rounds=$(ls "$R"/PR-"$short"-"$n"-F*-AUTO-FIX-BRIEF.md 2>/dev/null | wc -l)
  if (( rounds >= AUTO_FIX_MAX )); then
    log "fix-to-orchestrator $repo#$n ${head:0:8}: $rounds auto-fix rounds used ($(basename "$rf"))"
    notify review-escalate "$short" "$n" "$head" "$(basename "$rf")" "VERDICT: FIXES; auto-fix limit ($AUTO_FIX_MAX) reached, Orchestrator writes the fix brief"
    return 0
  fi
  requeue_ok "$short" "$n" "$head" "auto-fix" || return 0
  if ! ll_auto auto-chain-fix && (( ! DRY )); then
    ll_would auto-chain-fix "$short" "$n" "$head" "fix-F$((rounds+1))" "queue auto-fix lane 18-$k-f$((rounds+1))-fix (Sonnet, KIND=fix) for VERDICT: FIXES in $(basename "$rf"), worktree for branch $br"
    return 0
  fi
  if ! fix_worktree "$short" "$br" "$head" "$n"; then
    log "fix-to-orchestrator $repo#$n ${head:0:8}: no usable worktree ($FIXWHY)"
    notify review-escalate "$short" "$n" "$head" "$(basename "$rf")" "VERDICT: FIXES; no auto-fix: $FIXWHY"
    return 0
  fi
  local r=$((rounds+1)) wt=$WT
  brief="$R/PR-$short-$n-F$r-AUTO-FIX-BRIEF.md"; item="$Q/18-$k-f$r-fix.lane"; rep="$B/PR-$short-$n-F$r-FIX-REPORT.md"
  icopy=$(icopy_of "$short" "$issue")
  log "queue fix $repo#$n ${head:0:8} F$r wt=$wt review=$(basename "$rf")"
  notify review-changes "$short" "$n" "$head" "$(basename "$item")" "VERDICT: FIXES in $(basename "$rf"); auto-fix F$r queued"
  (( DRY )) && return 0
  ll_cap_add "$short" "$n" fix "$head"
  { cat <<EOB
# Auto-fix round $r: lunta-$short PR #$n (issue $issue, $lvl)

Read this brief first, in full, and do exactly that. Model: sonnet. Written $(date '+%d/%m/%Y %H:%M') (Europe/Brussels) by auto-chain for the Orchestrator. Work only in $wt on branch $br (base ${base#origin/}), PR head ${head}. Commit as ${TARGET_ORG} with the same trailers as the existing commits on this branch (for example Patch-Id / Clean-Room-Attest when present); no AI or Co-authored-by trailers. Keep the PR body first line (\`Closes ...\` / \`Part of ...\`) and the label $lvl unchanged.

## Push rights (one place: FLOW.md)
- Only new commits on top of ${head:0:12}: normal \`git push\`.
- You had to rebase: \`${FACTORY_BIN}/lease-push.sh $br $head\` exactly once. If it refuses (lease mismatch: someone else pushed), do not retry and do not fetch a new SHA: write RESULT: BLOCKED with its output and stop.
- Never force-push any other way, never any other branch, never main or dist/*.

## Input
- The review with the required fixes: $rf (do the "Required fixes"; optional notes stay optional).
- The issue (title, body with acceptance criteria, comments) is pasted under "## The issue" at the end of this brief, fetched by auto-chain. Do not call \`gh issue view\`.
- Earlier reviews of this PR in $R (PR-$n-REVIEW*.md / PR-$short-$n-REVIEW*.md) for context only.

## Rules
- Smallest change that resolves each required fix. No refactors, no new features, no non-chat AI UI (D-38).
- If a required fix is not a code defect (for example the review could not read the diff, or it asks for a decision), make no code change for it: write \`NO-CODE-FIX: <reason>\` in the result file and use RESULT: BLOCKED, NEXT: orchestrator.
- Scenario tests: if the PR touches Revenue Hub (quotes, quote /q/ page, Send, templates, sales-order handoff) and ${BRIEFS_DIR}/E2E-HARNESS-READY exists, re-run the relevant scenarios of ${BRIEFS_DIR}/E2E-SCENARIOS-REVENUE-HUB.md after your fix (command in that file), at 1440 and 390; report them in the result file details as SCENARIOS: PASS <ids>. Red or cannot run = RESULT: BLOCKED with the reason, never PASS. Without that file: SCENARIOS: NOT RUN (harness not available yet).
- Only targeted checks on what you changed (the touched specs / files). No full-repo typecheck or full test suite: full CI runs on remote-runner after the next review.

## Fix quality (from affaan-m/ecc, MIT; do not install the plugin, hooks or skills)
- Smallest typed fix: prefer a correct type, null check or import over \`as any\`, an unguarded non-null assertion, or a leftover \`as\` cast that only silences tsc.
- Do not swallow errors to make the review go green: no empty \`catch\`, no \`.catch(() => [])\`, no default that hides the failure, no legacy or back-compat fallback.
- Do not introduce \`eval\`, unsanitised HTML, string-concat queries, hardcoded secrets, or floating promises.
- If the required fix is a type error, change the type or the value, not the program's behaviour, unless the review explicitly requires a behaviour change.

## Dependencies
If $wt has no node_modules (or a check fails only because dependencies are missing), run \`${FACTORY_BIN}/lane-deps-install.sh $wt\` once (pinned \`yarn install --immutable\`) and continue. Never create, edit or symlink anything in node_modules/.bin, never npx an unpinned tool. Only if that script fails (exit 75 = low memory, or an install error): RESULT: BLOCKED with its output.

## Finish
Run \`${FACTORY_BIN}/claude-precheck.sh --base $base\` until RESULT: PASS. Then push (see Push rights). Write $rep: the machine lines below first, then what changed per required fix, the tests run with real counts, any NO-CODE-FIX lines, and the full precheck output under "## Precheck". Never merge, deploy, or print secrets.

EOB
    contract_block fix; printf '\n## The issue\n'; issue_text "$issue" "$repo" "$short"; } >"$brief"
  cat >"$item" <<EOI
# Queued $(date '+%d/%m/%Y %H:%M') (Europe/Brussels) by auto-chain (auto-fix F$r after $(basename "$rf")).
MODEL=sonnet
KIND=fix
CWD=$wt
BRIEF=$brief
LOG=$B/claude-$k-f$r-fix.log
PIDFILE=$B/claude-$k-f$r-fix.pid
TOOLS=fix
BASE=$base
RESULT_FILE=$rep
NOTE=Auto-fix F$r of $short PR $n head ${head:0:8} (auto-chain)
EOI
}

queue_rebase(){ # short n head br lvl issue repo base k parent_pr parent_head
  local short=$1 n=$2 head=$3 br=$4 lvl=$5 issue=$6 repo=$7 base=$8 k=$9 pp=${10} ph=${11}
  local brief item rep
  once "queue rebase $repo#$n ${head:0:8}" && return 0
  requeue_ok "$short" "$n" "$head" "stack rebase" || return 0
  if ! ll_auto auto-rebase && (( ! DRY )); then
    ll_would auto-rebase "$short" "$n" "$head" "stack-rebase" "queue stack rebase lane 18-$k-rb-fix (Sonnet) onto $base after parent #$pp merged (lease-push.sh $br ${head:0:12})"
    return 0
  fi
  if ! fix_worktree "$short" "$br" "$head" "$n"; then
    alert_once "rebase-to-orchestrator $repo#$n ${head:0:8}" review-escalate "$short" "$n" "$head" "-" "parent #$pp merged and PR retargeted to ${base#origin/}; no rebase lane: $FIXWHY"
    return 0
  fi
  local wt=$WT
  brief="$R/PR-$short-$n-REBASE-AUTO-BRIEF-${head:0:8}.md"; item="$Q/18-$k-rb-fix.lane"; rep="$B/PR-$short-$n-REBASE-${head:0:8}-REPORT.md"
  log "queue rebase $repo#$n ${head:0:8} onto $base (parent #$pp merged) wt=$wt"
  notify stacked "$short" "$n" "$head" "$(basename "$item")" "parent #$pp merged; retargeted to ${base#origin/}; rebase lane queued"
  (( DRY )) && return 0
  ll_cap_add "$short" "$n" rebase "$head"
  { cat <<EOB
# Stack rebase: lunta-$short PR #$n after parent #$pp merged

Read this brief first, in full, and do exactly that. Model: sonnet. Written $(date '+%d/%m/%Y %H:%M') (Europe/Brussels) by auto-chain for the Orchestrator. Work only in $wt on branch $br. The parent PR #$pp (last head ${ph:0:12}) was rebase-merged into ${base#origin/}; this PR was retargeted to ${base#origin/}. Its current remote head is ${head}.

## Steps
1. \`git fetch origin\`; confirm \`git rev-parse HEAD\` is ${head} (else write RESULT: BLOCKED, NEXT: orchestrator and stop).
2. \`git rebase $base\`. Git drops the parent's commits that are already upstream. If commits of the parent remain (amended during its review), use \`git rebase --onto $base ${ph}\` instead.
3. Conflicts: resolve only mechanical conflicts (both sides kept, same intent as the original commits). If a conflict needs a product or design decision, \`git rebase --abort\` and write RESULT: BLOCKED with the files and why.
4. If $wt has no node_modules, run \`${FACTORY_BIN}/lane-deps-install.sh $wt\` once (pinned \`yarn install --immutable\`; never write into node_modules/.bin, never npx an unpinned tool); only if it fails: RESULT: BLOCKED with its output. Then run \`${FACTORY_BIN}/claude-precheck.sh --base $base\` until RESULT: PASS; targeted checks only on files touched by conflict resolution.
5. Push exactly once: \`${FACTORY_BIN}/lease-push.sh $br $head\`. On refusal: no retry, no new SHA, RESULT: BLOCKED.
6. Keep the PR body first line and label $lvl unchanged. No AI or Co-authored-by trailers. Never merge, deploy, or print secrets.

Write $rep: machine lines first, then the conflicts (if any) and how they were resolved, and the precheck output under "## Precheck".

EOB
    contract_block fix; printf '\n## The issue\n'; issue_text "$issue" "$repo" "$short"; } >"$brief"
  cat >"$item" <<EOI
# Queued $(date '+%d/%m/%Y %H:%M') (Europe/Brussels) by auto-chain (stack rebase after parent #$pp merged).
MODEL=sonnet
KIND=fix
CWD=$wt
BRIEF=$brief
LOG=$B/claude-$k-rb-fix.log
PIDFILE=$B/claude-$k-rb-fix.pid
TOOLS=fix
BASE=$base
RESULT_FILE=$rep
NOTE=Stack rebase of $short PR $n head ${head:0:8} after parent #$pp merged (auto-chain)
EOI
}

queue_review(){ # short n head lvl issue repo base k
  local short=$1 n=$2 head=$3 lvl=$4 issue=$5 repo=$6 base=$7 k=$8
  local files round out brief item icopy model=sonnet c
  c=$(ll_cap_count "$short" "$n" review "$head")
  if (( c >= LL_CAP_REVIEWS_PER_HEAD )); then
    alert_once "cap review $repo#$n ${head:0:8}" cap-reached "$short" "$n" "$head" "-" "$c review lanes on this head without a usable VERDICT (cap $LL_CAP_REVIEWS_PER_HEAD); Orchestrator decides"
    return 0
  fi
  requeue_ok "$short" "$n" "$head" "review" || return 0
  files=$(ll_review_files "$short" "$n")
  round=$(( $(echo "$files" | grep -c . ) + 1 ))
  if ! ll_auto auto-chain-review && (( ! DRY )); then
    ll_would auto-chain-review "$short" "$n" "$head" "review-R$round" "queue review lane 20-$k-r$round-review ($model, $lvl, issue $issue) on head ${head:0:12}"
    return 0
  fi
  out="$R/PR-$n-REVIEW$([[ $round -gt 1 ]] && echo "-R$round").md"
  [[ $short == core ]] && out="$R/PR-core-$n-REVIEW-R$round.md"
  [[ $short == packs ]] && out="$R/PR-packs-$n-REVIEW-R$round.md"
  brief="$R/PR-$short-$n-R$round-AUTO-REVIEW-BRIEF.md"; item="$Q/20-$k-r$round-review.lane"
  log "queue review $repo#$n R$round head=${head:0:8} model=$model issue=$issue"
  (( DRY )) && return 0
  ll_cap_add "$short" "$n" review "$head"
  icopy=$(icopy_of "$short" "$issue")
  # Quoted heredoc: backticks and $ stay literal; placeholders are filled in below (24/12/2026).
  cat >"$brief" <<'EOB'
# Review round @@ROUND@@: lunta-@@SHORT@@ #@@N@@ (issue @@ISSUE@@)

Read this brief first, in full, and do exactly that. Load skill lunta-senior-ui first for any UI work or UI review. Model: @@MODEL@@. Review-only, diff-only session. Written @@DATE@@ (Europe/Brussels) by auto-chain for the Orchestrator. Label: @@LVL@@. Head to review: @@HEAD@@. The PR may be a draft; review it anyway.

## D-38 (binding)
Fail the review (VERDICT: FIXES) if the diff adds any non-chat AI UI.

## Scope of reading
Read only: the issue text pasted under "## The issue" at the end of this brief (fetched by auto-chain; do not call `gh issue view`); earlier reviews of this PR in @@BRIEFS@@/reviews/ (PR-@@N@@-REVIEW*.md, not briefs) and any PO decision comment they or the PR body link; the live PR via `gh pr view @@N@@ --repo @@REPO@@ --json headRefOid,title,body,labels,commits` and `gh pr diff @@N@@ --repo @@REPO@@`. Do not explore a worktree, edit code, touch the PR, merge, deploy, or print secrets.

## What to check
1. The diff meets the issue's acceptance criteria (as amended by linked PO decisions), smallest change, MVP scope only. Earlier required fixes are resolved.
2. Caller-rights and record-scope checks intact; new objects, fields, routes, MCP tools and screens are named (MCP-first where the feature requires it); no secrets; no unrelated changes; one place per function (no duplicate screens or routes); upstream Twenty files untouched; no legacy or back-compat code.
3. Failing-first tests exist; changeset present where needed.
4. Body first line `Closes ...` (or `Part of ...`), label @@LVL@@, base @@BASE@@, no AI or Co-authored-by trailers.
5. For a feature of a version (versions/<v>/features/<slug>.md), compare its screenshot set (briefs/results/screenshots/<v>/<slug>/) with the wireframe by eye. The precheck only checks that the screenshots exist: Visual match is NOT checked here; it is judged in review (no blocking visual diff).
6. Scenario tests (only for a PR touching Revenue Hub quotes, the quote /q/ page, Send, templates or sales-order handoff, and only when @@BRIEFS@@/E2E-HARNESS-READY exists): the PR body has a "## Scenario tests" section naming the relevant scenario ids from @@BRIEFS@@/E2E-SCENARIOS-REVENUE-HUB.md with a green run and screenshots at 1440 and 390. Missing or red = VERDICT: FIXES. If that file does not exist, only check that the relevant ids are listed (missing list is an optional note, not FIXES).
## Diff checklist (from affaan-m/ecc, MIT; do not install the plugin, hooks or skills)
Review the diff only. Do not run a full-repo typecheck, lint or test suite. Report a finding only when you are confident it is real in this diff; skip style and unchanged code; consolidate similar issues. Zero findings is fine. Optional notes for MEDIUM items. Required fixes only for security, data-integrity, acceptance-criteria, or the HIGH/CRITICAL items below that can cause bugs or data loss.

### TypeScript / NestJS (always)
- No `eval` / `new Function`, unsanitised HTML, string-concat queries, unsanitised user paths in `fs`/`path`, hardcoded secrets, untrusted object merges (prototype pollution), or `child_process` with unvalidated input.
- No new unjustified `any`, unguarded non-null assertions, or `as` casts that only silence the typechecker — fix the type.
- No floating promises, `array.forEach(async ...)`, empty `catch`, `JSON.parse` without a catch, or `throw` of a non-Error.
- Request/MCP handlers: no sync `fs` in the request path; validate input at the boundary; HTTP/DB calls have an error path (and a timeout when a new outbound call is added).
- Do not hide failures with `.catch(() => [])`, silent defaults, or fallbacks for old/legacy records. Do not log tokens, passwords or PII. Do not leak internal errors to clients.

### React / twenty-front (only if the diff has .tsx/.jsx)
- No unsanitised `dangerouslySetInnerHTML`; no user-controlled `href`/`src` with `javascript:` or `data:` schemes; no secrets in client env (`VITE_*` or similar).
- Hooks: no conditional hook calls, no direct state mutation, no `eslint-disable` on exhaustive-deps without a reason, no effect used only to copy props into state, no missing cleanup for subscriptions/timers/fetch, no stale closures in async handlers.
- Lists: no `key={index}` when items can reorder. Interactive elements are buttons or links, not `<div onClick>`; inputs have a label; `<img>` has `alt`; `target="_blank"` has `rel="noopener noreferrer"`.
- New user-visible copy uses Lingui, not a raw string in JSX.

### Tests (when the diff adds or changes behaviour)
- New behaviour has a failing-first test for the success path and one meaningful failure or rights path (member vs admin when rights apply). Do not treat missing tests for unchanged code as a required fix.

## Security PR Review (diff-scoped; rubric and invariants in @@FACTORY_ROOT@@/templates/review-brief.md)
Inspect surrounding code as needed, but **report only vulnerabilities introduced or exposed by this PR's diff.** Deterministic tools (betterleaks, osv-scanner, opengrep) already cover secrets, known CVEs, and pattern-level bugs; focus on what they miss:
- **Broken authentication / authorization:** missing or weakened guards, middleware, role or permission checks; privilege escalation paths.
- **Multi-tenant / IDOR scoping:** queries, mutations, or file/object access that trust a client-supplied ID without scoping to the caller's tenant, workspace, or owner.
- **Injection:** SQL (string-built queries, raw SQL interpolation), OS command, template, path traversal, and SSRF (user-controlled URLs fetched server-side).
- **Insecure defaults, secrets, and crypto:** fail-open config, debug/admin endpoints enabled by default, permissive CORS, unsigned or unverified webhooks/tokens, weak or homemade crypto.
- **Race conditions and business-logic bypasses:** check-then-act on balances, quotas, or state transitions; skipped validation steps; replayable or reorderable operations.
- **False-positive suppression:** report a security finding as a required fix only with >80% exploitability confidence and a concrete attack path (who the attacker is, what input they control, what they gain). Do not flag theoretical DoS, framework auto-escaping, parameterized/ORM queries, pre-existing issues outside the diff, or style nits.
- **Escalation:** when the PR touches authentication, permissions, tenant scoping, billing, SQL or migrations, or webhooks, note `SECURITY-ESCALATE: <reason>` in the review and do the deeper differential pass described below.
- **Binding security skills:** Do not use the Skill tool for this; read the security files from disk with the Read tool, in full (not only the beginning of each file). Always read the review template with the Security PR Review rubric, `@@FACTORY_ROOT@@/templates/review-brief.md`, and the security-review skill where installed: `@@SKILLS_DIR@@/security-review/SKILL.md`, `@@SKILLS_DIR@@/security-review/SPEC.md`, and the files in `@@SKILLS_DIR@@/security-review/references/`, `@@SKILLS_DIR@@/security-review/languages/` and `@@SKILLS_DIR@@/security-review/infrastructure/` that match the languages and topics in this diff (list those folders with `ls`, then read each matching file in full). If the diff touches auth, guards, permissions, tenant/workspace scoping, billing, raw SQL/migrations, or webhooks, also read in full the differential-review skill: `@@SKILLS_DIR@@/differential-review/SKILL.md`, `@@SKILLS_DIR@@/differential-review/methodology.md`, `@@SKILLS_DIR@@/differential-review/patterns.md`, `@@SKILLS_DIR@@/differential-review/adversarial.md` and `@@SKILLS_DIR@@/differential-review/reporting.md`; and the fp-check skill: `@@SKILLS_DIR@@/fp-check/SKILL.md` plus every file in `@@SKILLS_DIR@@/fp-check/references/`. Follow what these files say, within the diff-scoped rules above. In the report, add one line 'Security skills:' naming the review template and each skill file you actually read, by path; if a named file is not installed or could not be read, say so on that line and apply the rubric in this brief.

Fail only for security, data-integrity or acceptance-criteria problems, or the HIGH/CRITICAL checklist items above that can cause bugs or data loss. A reviewer may raise the review level, never lower it.

## Output: @@OUT@@
The file must start with exactly these four lines (scripts read only these):
```
RESULT: DONE
VERDICT: APPROVE | FIXES | UNCLEAR
HEAD: <full 40-char head SHA you reviewed, from gh pr view>
NEXT: ci | fix | orchestrator
```
APPROVE -> NEXT: ci. FIXES (at least one required fix) -> NEXT: fix. UNCLEAR (you could not read the diff, or a decision is needed) -> NEXT: orchestrator; if you could not review at all use RESULT: BLOCKED. Then: Summary; Required fixes; Optional notes; Scope. Write the file last, then exit.

## The issue
@@ISSUE_TEXT@@
EOB
  review_issue_text=$(issue_text "$issue" "$repo" "$short")
  REVIEW_BRIEF_FILE="$brief" REVIEW_ROUND="$round" REVIEW_SHORT="$short" REVIEW_N="$n" REVIEW_ISSUE="$issue" \
  REVIEW_MODEL="$model" REVIEW_LVL="$lvl" REVIEW_HEAD="$head" REVIEW_REPO="$repo" REVIEW_BASE="$base" REVIEW_OUT="$out" \
  REVIEW_BRIEFS="$BRIEFS_DIR" REVIEW_FACTORY_ROOT="$ROOT" REVIEW_SKILLS_DIR="${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}" \
  REVIEW_DATE="$(date '+%d/%m/%Y %H:%M')" REVIEW_ISSUE_TEXT="$review_issue_text" python3 - <<'PYFILL'
import os
from pathlib import Path
p = Path(os.environ["REVIEW_BRIEF_FILE"])
text = p.read_text(encoding="utf-8")
for key in ("ROUND", "SHORT", "N", "ISSUE", "MODEL", "LVL", "HEAD", "REPO", "BASE", "OUT", "DATE", "BRIEFS", "FACTORY_ROOT", "SKILLS_DIR"):
    text = text.replace("@@" + key + "@@", os.environ["REVIEW_" + key])
# Issue text last, so placeholders inside the issue text itself are never substituted.
text = text.replace("@@ISSUE_TEXT@@", os.environ.get("REVIEW_ISSUE_TEXT", ""))
p.write_text(text, encoding="utf-8")
PYFILL
  cat >"$item" <<EOI
# Queued $(date '+%d/%m/%Y %H:%M') (Europe/Brussels) by auto-chain.
MODEL=$model
KIND=review
CWD=$R
BRIEF=$brief
LOG=$B/claude-$k-r$round-review.log
PIDFILE=$B/claude-$k-r$round-review.pid
TOOLS=review
RESULT_FILE=$out
NOTE=R$round review of $short PR $n head ${head:0:8} (auto-chain)
EOI
}

queue_ci(){ # short n head k repo why branch
  local short=$1 n=$2 head=$3 k=$4 repo=$5 why=$6 br=${7:-} c lastfail
  c=$(ll_cap_count "$short" "$n" ci "$head")
  if (( c >= LL_CAP_CI_PER_HEAD )); then
    alert_once "cap ci $repo#$n ${head:0:8}" cap-reached "$short" "$n" "$head" "20-$k-ci" "$c CI runs on this head (cap $LL_CAP_CI_PER_HEAD); last result: $(head -1 "$B/ci-results/PR-$short-$n.md" 2>/dev/null). Orchestrator decides."
    return 0
  fi
  lastfail=$(grep "queue-ci failed $repo#$n ${head:0:8}" "$LOGF" 2>/dev/null | tail -1 | cut -c1-19)
  if [[ -n "$lastfail" ]] && (( $(date +%s) - $(date -d "$lastfail" +%s 2>/dev/null || echo 0) < QCI_BACKOFF_S )); then return 0; fi
  # ci-preflight before the requeue cap, so a block does not consume a requeue. Read-only.
  # Observe: WOULD-BLOCK + info event ci-preflight, then queue exactly as before.
  # Auto: do not queue; wake ci-blocked once per head. Exit 13 (fetch/gh) never blocks.
  local pf_rc=0 pf_out="" git=${REPOS_DIR}/$short cls files gen detail
  if [[ -n "$br" && -x "$T/ci-preflight.sh" && -d "$git" ]]; then
    pf_out=$("$T/ci-preflight.sh" "$git" "$br" "$head" "origin/$(ll_base_of "$short")" "$n" 2>&1) || pf_rc=$?
    if (( pf_rc != 0 && pf_rc != 13 )); then
      case $pf_rc in
        10) cls=rebase-conflict ;;
        11) cls=head-moved ;;
        12) cls=pr-closed ;;
        *) cls=head-moved ;;
      esac
      files=$(printf '%s\n' "$pf_out" | sed -n 's/^FILE //p' | paste -sd, -)
      gen=$(printf '%s\n' "$pf_out" | sed -n 's/^GENERATED_ONLY=//p' | head -1)
      detail="CLASS=$cls FILES=${files:--}${gen:+ GENERATED_ONLY=$gen}"
      if ll_auto ci-preflight; then
        alert_once "ci-blocked $repo#$n $head" ci-blocked "$short" "$n" "$head" "ci" "$detail"
        log "ci-blocked $repo#$n ${head:0:8} $detail (not queuing CI)"
        return 0
      fi
      log "WOULD-BLOCK ci-preflight $repo#$n ${head:0:8} $detail"
      (( DRY )) || once "ci-preflight-info $repo#$n $head" || { log "ci-preflight-info $repo#$n $head"; notify ci-preflight "$short" "$n" "$head" "ci" "WOULD-BLOCK $detail"; }
    elif (( pf_rc == 13 )); then
      log "ci-preflight infra $repo#$n ${head:0:8} (fetch or gh read failed; not blocking)"
    fi
  fi
  requeue_ok "$short" "$n" "$head" "ci" || return 0
  if ! ll_auto auto-chain-ci && (( ! DRY )); then
    ll_would auto-chain-ci "$short" "$n" "$head" "ci" "tools/queue-ci.sh $short $n $head ($why)"
    return 0
  fi
  log "queue ci $repo#$n head=${head:0:8} ($why)"
  (( DRY )) && return 0
  if CLAIM_OWNER=script "$T/queue-ci.sh" "$short" "$n" "$head" >>"$LOGF" 2>&1 || [[ -f "$Q/20-$k-ci.lane" ]]; then
    ll_cap_add "$short" "$n" ci "$head"
  else
    log "queue-ci failed $repo#$n ${head:0:8}"
    once "notified-qci $repo#$n ${head:0:8}" || { log "notified-qci $repo#$n ${head:0:8}"; notify lane-blocked "$short" "$n" "$head" "20-$k-ci" "queue-ci.sh failed for an approved head (see briefs/auto-chain.log)"; }
  fi
}

head_age(){ # repo n head -> seconds since auto-chain first saw this head
  local key="$1#$2 $3" t; t=$(awk -v k="$key" '$1" "$2==k{print $3; exit}' "$HEADSEEN" 2>/dev/null)
  [[ -z "$t" ]] && { t=$(date +%s); (( DRY )) || echo "$key $t" >>"$HEADSEEN"; }
  echo $(( $(date +%s) - t ))
}

for short in platform core packs; do
  repo=${TARGET_ORG}/$short; parked_var=PARKED_$short; parked=${!parked_var}
  base=$(ll_base_of "$short")
  json=$(timeout 90 "${FACTORY_LIB}/gh-rest.py" pr-list "$repo" open 50 2>/dev/null) || { log "gh list failed $repo"; continue; }
  while IFS='|' read -r n head br prbase lvl issue; do
    [[ -z "$n" || "$parked" == *" $n "* ]] && continue
    case $short in platform) k="pr$n" ;; core) k="core$n" ;; packs) k="packs$n" ;; esac
    if ll_claimed "$short" "$n"; then once "claimed $repo#$n ${head:0:8}" || log "claimed $repo#$n ${head:0:8}: skipped ($LL_CLAIM)"; continue; fi
    if [[ -z "$lvl" || "$issue" == "?" ]]; then
      alert_once "unlinked $repo#$n ${head:0:8}" stall "$short" "$n" "$head" "-" "PR skipped by automation: $([[ -z "$lvl" ]] && echo "no review:* label ")$([[ "$issue" == "?" ]] && echo "no 'Closes/Part of #N' first line")"
      continue
    fi
    # ---- stacked PR (flow fix #5): no review / CI until the parent merges; then retarget + one rebase lane
    if [[ "$prbase" != "$base" ]]; then
      parent=$(jq -r --arg b "$prbase" '.[] | select(.headRefName==$b) | .number' <<<"$json" | head -1)
      if [[ -n "$parent" ]]; then
        once "stacked $repo#$n ${head:0:8}" || { log "stacked $repo#$n ${head:0:8}: on #$parent ($prbase); waits for the parent merge (no review/CI)"; notify stacked "$short" "$n" "$head" "-" "stacked on open #$parent; no review or CI until #$parent merges"; }
        continue
      fi
      pj=$(timeout 60 "${FACTORY_LIB}/gh-rest.py" pr-list "$repo" merged 1 "$prbase" 2>/dev/null)
      pp=$(jq -r '.[0].number // empty' <<<"$pj" 2>/dev/null); ph=$(jq -r '.[0].headRefOid // empty' <<<"$pj" 2>/dev/null)
      if [[ -z "$pp" ]]; then
        alert_once "stack-orphan $repo#$n ${head:0:8}" stall "$short" "$n" "$head" "-" "base $prbase has no open or merged PR; Orchestrator retargets"
        continue
      fi
      busy "$k" "$br" && continue
      if ! ll_auto auto-rebase && (( ! DRY )); then
        ll_would auto-rebase "$short" "$n" "$head" "retarget" "gh pr edit $n -R $repo --base $base (parent #$pp merged; base was $prbase), then queue one stack rebase lane 18-$k-rb-fix"
        continue
      fi
      log "retarget $repo#$n ${head:0:8}: parent #$pp merged; base $prbase -> $base"
      if (( ! DRY )); then
        timeout 30 gh pr edit "$n" -R "$repo" --base "$base" >>"$LOGF" 2>&1 || { log "retarget failed $repo#$n"; alert_once "retarget-failed $repo#$n ${head:0:8}" review-escalate "$short" "$n" "$head" "-" "gh pr edit --base $base failed"; continue; }
      fi
      queue_rebase "$short" "$n" "$head" "$br" "$lvl" "$issue" "$repo" "origin/$base" "$k" "$pp" "$ph"
      continue
    fi
    cr="$B/ci-results/PR-$short-$n.md"
    onhead=$(ll_review_on "$short" "$n" "$head")
    if busy "$k" "$br"; then
      continue
    fi
    # a stack-rebase lane ran on this head but the head did not move -> Orchestrator
    if once "queue rebase $repo#$n ${head:0:8}"; then
      alert_once "rebase-nomove $repo#$n ${head:0:8}" review-escalate "$short" "$n" "$head" "-" "stack rebase lane finished but the head did not move; see PR-$short-$n-REBASE-${head:0:8}-REPORT.md"
      continue
    fi
    # CI on an attested / pure rebase of an approved head: auto-merge takes it from here
    if [[ -z "$onhead" ]] && ll_approved "$short" "$n" "$head" "$cr"; then
      if [[ "$(ll_field "$cr" HEAD)" == "$head" ]]; then
        if [[ "$(ll_result "$cr")" == INFRA ]]; then queue_ci "$short" "$n" "$head" "$k" "$repo" "INFRA retry; $LL_APPROVED_VIA" "$br"; fi
        continue
      fi
      queue_ci "$short" "$n" "$head" "$k" "$repo" "$LL_APPROVED_VIA" "$br"; continue
    fi
    if [[ -z "$onhead" ]]; then
      age=$(head_age "$repo" "$n" "$head")
      queue_review "$short" "$n" "$head" "$lvl" "$issue" "$repo" "origin/$base" "$k"
      if (( age > NOREVIEW_ALERT_S )) && ! compgen -G "$Q/*-${k}-r*-review.lane" >/dev/null; then
        alert_once "noreview $repo#$n ${head:0:8}" stall "$short" "$n" "$head" "-" "head has had no review for $(( age / 60 )) min (caps, claims or queue trouble)"
      fi
      continue
    fi
    v=$(ll_verdict "$onhead")
    if [[ $v == approve ]]; then
      if [[ "$(ll_field "$cr" HEAD)" == "$head" ]]; then
        [[ "$(ll_result "$cr")" == INFRA ]] && queue_ci "$short" "$n" "$head" "$k" "$repo" "INFRA retry (approved in $(basename "$onhead"))" "$br"
        continue
      fi
      queue_ci "$short" "$n" "$head" "$k" "$repo" "approved in $(basename "$onhead")" "$br"
    elif [[ $v == fixes ]]; then
      once "needs-fix $repo#$n ${head:0:8}" || log "needs-fix $repo#$n ${head:0:8} ($(basename "$onhead"))"
      queue_fix "$short" "$n" "$head" "$br" "$lvl" "$issue" "$onhead" "$repo" "origin/$base" "$k"
    else
      alert_once "unclear $repo#$n ${head:0:8}" review-unclear "$short" "$n" "$head" "$(basename "$onhead")" "review has no VERDICT: APPROVE/FIXES line, or says UNCLEAR/BLOCKED (not a code fix)"
    fi
  done < <(echo "$json" | jq -r '.[] | [.number, .headRefOid, .headRefName, .baseRefName,
      ([.labels[].name | select(startswith("review:"))] | if index("review:full") then "review:full" elif length>0 then .[0] else "" end),
      ((.body // "") | (capture("(?i)(closes|part of) (?<i>[A-Za-z/-]*#[0-9]+)").i // "?"))] | join("|")')
done
if [[ -f "$HEADSEEN" ]] && (( $(wc -l <"$HEADSEEN") > 3000 )); then tail -n 1500 "$HEADSEEN" >"$HEADSEEN.tmp" && mv -f "$HEADSEEN.tmp" "$HEADSEEN"; fi
exit 0
