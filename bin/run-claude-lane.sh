#!/usr/bin/env bash
# Helper for new Claude Code lanes. Prefer this over copying an old run-claude-cNN.sh.
# It requires --model, applies the lane allow/deny list, and sets git identity.
#
#   run-claude-lane.sh --model opus|sonnet --worktree DIR --brief FILE [options]
#
# Options:
#   --lane A|B|C          pid/log suffix (default A -> claude.pid / claude-cNN.log if --id given)
#   --id C512             used in default log/pid names
#   --prompt TEXT         otherwise: read the brief and do exactly that
#   --base-dir ...        extra --add-dir (repeatable)
#   --dry-run             print the command, do not start Claude
#   -- <claude args>      passed through to claude after the standard flags
#
# Does not start a lane if available memory is under 3000 MB.
# See ${BRIEFS_DIR}/DEV-LEAD-RULES.md
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

export TZ="${FACTORY_TZ:-UTC}"
export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}"
factory_require_safe_chain || exit 2

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
# parse our flags first, then source prelude so --model is required
LANE="A"
RUN_ID=""
WORKTREE=""
BRIEF=""
PROMPT=""
DRY=0
ADD_DIRS=("${BRIEFS_DIR}")
PASSTHRU=()

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \?//'
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage ;;
    --lane) LANE="${2:-}"; shift 2 ;;
    --id) RUN_ID="${2:-}"; shift 2 ;;
    --worktree) WORKTREE="${2:-}"; shift 2 ;;
    --brief) BRIEF="${2:-}"; shift 2 ;;
    --prompt) PROMPT="${2:-}"; shift 2 ;;
    --add-dir) ADD_DIRS+=("${2:-}"); shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --model|--model=*|opus|sonnet)
      # leave for the prelude
      if [[ "$1" == --model && $# -ge 2 ]]; then
        PASSTHRU+=("$1" "$2"); shift 2
      else
        PASSTHRU+=("$1"); shift
      fi
      ;;
    --) shift; PASSTHRU+=("$@"); break ;;
    *) PASSTHRU+=("$1"); shift ;;
  esac
done
set -- "${PASSTHRU[@]}"
# shellcheck source=${FACTORY_LIB}/claude-lane-prelude.sh
source "$HERE/claude-lane-prelude.sh"

if [[ -z "$WORKTREE" || ! -d "$WORKTREE" ]]; then
  echo "error: --worktree DIR is required and must exist" >&2
  exit 2
fi
if [[ -z "$PROMPT" ]]; then
  if [[ -z "$BRIEF" || ! -f "$BRIEF" ]]; then
    echo "error: --brief FILE or --prompt TEXT is required" >&2
    exit 2
  fi
  PROMPT="Read ${BRIEF} FIRST, in full, and do exactly that. Run ${FACTORY_BIN}/claude-precheck.sh from the worktree until RESULT: PASS and paste the full output in the run report under ## Precheck before opening the PR. Do not run a full-repo or full-package typecheck (tsgo/tsc over all of twenty-server, or nx typecheck) or a full test suite locally; run only targeted checks on the files or packages you changed. The full typecheck and full tests run in core CI on remote-runner or platform CI. Draft PR only; never force-push, merge, deploy, or touch remote-runner. No Co-authored-by or AI trailer, no AI attribution in the PR body. Clean room; English-first; Node 26 first on PATH. Do not start from or edit the archived roadmap unless the issue links a section."
fi

avail=$(free -m | awk '/^Mem:/{print $7}')
if [[ "${avail:-0}" -lt 3000 ]]; then
  echo "error: available memory is ${avail:-unknown} MB (need >= 3000). Do not start a new lane." >&2
  exit 3
fi

# Lane allowlist: commit, push the lane branch, open/comment/edit a PR. No merge, no gh api, no push to main / dist/2.52.
ALLOWED=(
  Read Grep Glob Edit Write
  "Bash(git:*)"
  "Bash(gh pr create:*)" "Bash(gh pr view:*)" "Bash(gh pr list:*)"
  "Bash(gh pr comment:*)" "Bash(gh pr edit:*)"
  "Bash(npx:*)" "Bash(yarn:*)" "Bash(yarn workspace:*)" "Bash(yarn jest:*)" "Bash(npx jest:*)" "Bash(jest:*)" "Bash(npx nx:*)" "Bash(node:*)" "Bash(node_modules/.bin/jest:*)" "Bash(./node_modules/.bin/jest:*)" "Bash(../../node_modules/.bin/jest:*)" "Bash(packages/*/node_modules/.bin/jest:*)"
  "Bash(bash tools/ci/*)" "Bash(tools/ci/*)" "Bash(sh tools/*)"
  "Bash(bash tools/pq/pq:*)" "Bash(tools/pq/pq:*)" "Bash(bash tools/pq/pq.test.sh:*)"
  "Bash(bash -n:*)"
  "Bash(bash packages/twenty-e2e-testing/scripts/*)" "Bash(packages/twenty-e2e-testing/scripts/*)" "Bash(bash scripts/*scenario*)" "Bash(bash ../twenty-e2e-testing/scripts/*)" "Bash(bash ${REPOS_DIR}/core-*/packages/twenty-e2e-testing/scripts/*)" "Bash(${REPOS_DIR}/core-*/packages/twenty-e2e-testing/scripts/*)"
  "Bash(node_modules/.bin/oxfmt:*)" "Bash(node_modules/.bin/tsgo:*)"
  "Bash(../../node_modules/.bin/oxlint:*)" "Bash(../../node_modules/.bin/tsgo:*)"
  "Bash(../../node_modules/.bin/oxfmt:*)"
  "Bash(eslint:*)"
  "Bash(ls:*)" "Bash(cat:*)" "Bash(rg:*)" "Bash(grep:*)" "Bash(find:*)"
  "Bash(cd:*)" "Bash(sed:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(wc:*)"
  "Bash(diff:*)" "Bash(mkdir:*)" "Bash(cp:*)" "Bash(mv:*)" "Bash(tee:*)"
  "Bash(rm:*)" "Bash(chmod:*)"
  "Bash(${FACTORY_BIN}/claude-precheck.sh:*)"
  "Bash(bash ${FACTORY_BIN}/claude-precheck.sh:*)"
  "Bash(python3 ${FACTORY_BIN}/claude-precheck.py:*)"
)
DISALLOWED=(
  "Bash(gh api:*)"
  "Bash(gh pr merge:*)"
  "Bash(git push origin main:*)"
  "Bash(git push origin dist/2.52:*)"
  "Bash(git push origin HEAD:main:*)"
  "Bash(git push origin HEAD:dist/2.52:*)"
  "Bash(git push --force:*)"
  "Bash(git push -f:*)"
  "Bash(git push --force-with-lease:*)"
  "Bash(yarn install:*)" "Bash(npm install:*)" "Bash(npm i:*)" "Bash(yarn add:*)"
  "Bash(remote-runner:*)"
  "Bash(python3 ${TMPDIR:-/tmp}:*)"
  "mcp__*"
)

lane_lc="${LANE,,}"
case "$lane_lc" in
  a|"") PIDFILE=${BRIEFS_DIR}/claude.pid; LOG_DEFAULT=claude${RUN_ID:+-$RUN_ID}.log ;;
  b)    PIDFILE=${BRIEFS_DIR}/claude-b.pid; LOG_DEFAULT=claude${RUN_ID:+-$RUN_ID}-b.log ;;
  c)    PIDFILE=${BRIEFS_DIR}/claude-c.pid; LOG_DEFAULT=claude${RUN_ID:+-$RUN_ID}-c.log ;;
  *) echo "error: --lane must be A, B or C" >&2; exit 2 ;;
esac
LOG="${BRIEFS_DIR}/${LOG_DEFAULT}"

if [[ -f "$PIDFILE" ]]; then
  old=$(cat "$PIDFILE" || true)
  if [[ -n "${old:-}" ]] && kill -0 "$old" 2>/dev/null; then
    echo "already running $old"
    exit 0
  fi
fi

cmd=(
  claude --model "$MODEL" -p "$PROMPT"
  --permission-mode acceptEdits
  --add-dir "${ADD_DIRS[@]}"
  --allowedTools "${ALLOWED[@]}"
  --disallowedTools "${DISALLOWED[@]}"
)

if [[ "$DRY" -eq 1 ]]; then
  printf 'cd %q && ' "$WORKTREE"
  printf '%q ' "${cmd[@]}"
  echo
  exit 0
fi

: > "$LOG"
cd "$WORKTREE"
setsid nohup "${cmd[@]}" >>"$LOG" 2>&1 < /dev/null &
echo $! > "$PIDFILE"
echo "started pid=$(cat "$PIDFILE") model=$MODEL lane=$LANE at $(date '+%F %T %Z')"
