#!/usr/bin/env bash
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
factory_require_safe_chain || exit 2
# Sourced by lane run scripts. Requires an explicit Claude model and sets
# the git author/committer used for human commits in these repos.
# Usage of the caller:  run-claude-cNN.sh --model opus|sonnet|fable
# See ${BRIEFS_DIR}/DEV-LEAD-RULES.md
#
# This file is not a lane launcher; do not exec it.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  echo "error: source this file from a lane run script, do not execute it" >&2
  exit 2
fi

_dl_model=""
_dl_rest=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)
      _dl_model="${2:-}"
      shift 2
      ;;
    --model=*)
      _dl_model="${1#--model=}"
      shift
      ;;
    opus|sonnet|fable)
      _dl_model="$1"
      shift
      ;;
    *)
      _dl_rest+=("$1")
      shift
      ;;
  esac
done
if [[ ${#_dl_rest[@]} -gt 0 ]]; then
  set -- "${_dl_rest[@]}"
else
  set --
fi
unset _dl_rest

_dl_model="${_dl_model,,}"
case "${_dl_model}" in
  opus|sonnet|fable)
    ;;
  *)
    echo "error: --model is required and must be opus, sonnet or fable" >&2
    echo "usage: $0 --model opus|sonnet|fable" >&2
    echo "  opus   — hard builds and every review:full review" >&2
    echo "  sonnet — everything else and review:fast reviews" >&2
    exit 2
    ;;
esac
MODEL="${_dl_model}"
unset _dl_model

# Identity from recent human commits (do not use Cursor Agent or any AI author).
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-${TARGET_ORG}}"
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-121491265+${TARGET_ORG}@users.noreply.github.com}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-${TARGET_ORG}}"
export GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-121491265+${TARGET_ORG}@users.noreply.github.com}"

# Yarn: hardlinks into the shared global store (inode budget). See DEV-LEAD-RULES.md "Inodes".
# shellcheck source=${FACTORY_BIN}/yarn-env.sh
source ${FACTORY_BIN}/yarn-env.sh

# Local checks (owner, 18/11/2026): build/fix lanes must not run a full-repo
# or full-package typecheck (tsgo/tsc over all of twenty-server, or nx typecheck)
# or a full test suite on this box. Targeted tsgo/tsc/jest on changed files or
# packages only. Full checks belong to core CI on remote-runner or platform CI.
LANE_LOCAL_CHECKS=targeted
export LANE_LOCAL_CHECKS

# Idempotent: copy repo project skills into ~/.claude/skills so every lane
# (including review lanes, CWD briefs/reviews) can load them after a box refresh.
lunta_sync_claude_skills() {
  local dest="${HOME}/.claude/skills" src d
  mkdir -p "$dest" || return 0
  # Archived skills first, so a live skill with the same name overwrites the archived copy.
  for src in ${FACTORY_BIN}/archive/oss-workdocs/core/.claude/skills ${FACTORY_BIN}/archive/oss-workdocs/platform/.claude/skills "${1:-}/.claude/skills" ${REPOS_DIR}/core/.claude/skills ${REPOS_DIR}/platform/.claude/skills; do
    [[ -d "$src" ]] || continue
    for d in "$src"/*/; do
      [[ -d "$d" && -f "${d}SKILL.md" ]] || continue
      cp -a "$d" "$dest/" 2>/dev/null || true
    done
  done
  return 0
}
lunta_sync_claude_skills "${I_CWD:-$PWD}"

