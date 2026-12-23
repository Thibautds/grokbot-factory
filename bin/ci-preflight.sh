#!/usr/bin/env bash
# ci-preflight.sh: read-only check before a CI lane is queued. No LLM. FLOW.md sections 2 and 8.
#   ci-preflight.sh <worktree> <branch> <approved-sha> <base-ref> <pr>
# Fetches origin (remote-tracking refs only: no checkout, rebase or push), then checks:
#   the PR is open (gh pr view --json state, a read),
#   origin/<branch> equals the approved SHA,
#   git merge-tree --write-tree --name-only <base-ref> <head> shows no conflict.
# Exit: 0 ok
#       10 conflict; prints FILE lines and GENERATED_ONLY=0|1
#       11 head mismatch (origin/<branch> is not the approved SHA)
#       12 PR merged or closed
#       13 fetch or gh read failed (infra; auto-chain never blocks on this)
# A conflict file is generated when it is a lockfile, or its path contains /generated/ or
# /__generated__/, or its name ends in .generated.ts/.tsx/.js/.mjs/.json.
# GENERATED_ONLY=1 when every conflicted path is generated.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"
factory_require_safe_chain || exit 13
export GIT_TERMINAL_PROMPT=0

WT=${1:?worktree}; BR=${2:?branch}; OLD=${3:?approved-sha}; BASE=${4:?base-ref}; PR=${5:?pr}
say() { printf '%s\n' "$*"; }

[[ -d "$WT" ]] || { say "ci-preflight: worktree $WT missing"; exit 13; }
[[ ${#OLD} -eq 40 && "$OLD" =~ ^[0-9a-f]{40}$ ]] || { say "ci-preflight: approved SHA must be 40 hex characters"; exit 13; }
[[ "$PR" =~ ^[0-9]+$ ]] || { say "ci-preflight: PR must be a number"; exit 13; }
[[ -n "$BR" && "$BR" != *" "* ]] || { say "ci-preflight: branch name missing"; exit 13; }

if ! timeout 60 git -C "$WT" fetch -q origin; then
  say "ci-preflight: fetch failed"
  exit 13
fi
# The clone may use a narrow fetch refspec, so fetch the PR branch explicitly
# (otherwise a new branch reads as "HEAD missing" and is misclassified head-moved).
if ! timeout 60 git -C "$WT" fetch -q origin "+refs/heads/$BR:refs/remotes/origin/$BR"; then
  say "ci-preflight: fetch of branch $BR failed"
  exit 13
fi

github_slug() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null || true)
  if [[ "$url" =~ github.com[:/]([^/]+)/([^/.]+)(\.git)?$ ]]; then
    printf '%s/%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  fi
}

# CI_PREFLIGHT_GH: tests point at a mock. Production uses gh on PATH.
GHCMD=${CI_PREFLIGHT_GH:-gh}
slug=$(github_slug "$WT")
if [[ -n "$slug" ]]; then
  json=$("$GHCMD" pr view "$PR" -R "$slug" --json state 2>/dev/null) || { say "ci-preflight: gh read failed"; exit 13; }
else
  json=$("$GHCMD" pr view "$PR" --json state 2>/dev/null) || { say "ci-preflight: gh read failed"; exit 13; }
fi
state=$(printf '%s' "$json" | python3 -c 'import json,sys
try:
    print((json.load(sys.stdin).get("state") or "").upper())
except Exception:
    sys.exit(1)' 2>/dev/null) || { say "ci-preflight: gh read failed"; exit 13; }
case "$state" in
  OPEN) ;;
  MERGED|CLOSED) say "ci-preflight: PR $PR $state"; exit 12 ;;
  *) say "ci-preflight: gh read failed (state ${state:-empty})"; exit 13 ;;
esac

tip=$(git -C "$WT" rev-parse --verify --quiet "refs/remotes/origin/${BR}^{commit}" || true)
if [[ -z "$tip" || "$tip" != "$OLD" ]]; then
  say "ci-preflight: HEAD ${tip:-missing} != approved $OLD"
  exit 11
fi

git -C "$WT" rev-parse --verify --quiet "${BASE}^{commit}" >/dev/null \
  || { say "ci-preflight: base $BASE missing after fetch"; exit 13; }

is_generated() {
  case "$1" in
    yarn.lock|package-lock.json|pnpm-lock.yaml|npm-shrinkwrap.json) return 0 ;;
    */generated/*|generated/*|*/__generated__/*|__generated__/*) return 0 ;;
    *.generated.ts|*.generated.tsx|*.generated.js|*.generated.mjs|*.generated.json) return 0 ;;
  esac
  return 1
}

mt_rc=0
mt=$(git -C "$WT" merge-tree --write-tree --name-only "$BASE" "$tip" 2>/dev/null) || mt_rc=$?
if (( mt_rc == 0 )); then
  exit 0
fi
if (( mt_rc != 1 )); then
  say "ci-preflight: merge-tree failed (rc=$mt_rc)"
  exit 13
fi

files=()
gen_only=1
seen=0
first=1
while IFS= read -r line || [[ -n "$line" ]]; do
  if (( first )); then first=0; continue; fi
  [[ -z "$line" ]] && break
  [[ "$line" == Auto-merging* || "$line" == CONFLICT* ]] && break
  files+=("$line")
  seen=1
  is_generated "$line" || gen_only=0
done <<<"$mt"
(( seen )) || gen_only=0

say "ci-preflight: conflict"
if (( ${#files[@]} )); then
  printf 'FILE %s\n' "${files[@]}"
fi
say "GENERATED_ONLY=$gen_only"
exit 10
