#!/usr/bin/env bash
# Rebase a CI worktree onto the current base and force-with-lease only against the approved SHA.
#   ci-rebase-push.sh <worktree> <branch> <approved-sha> <base-ref>
# Exits 0 if no rebase was needed, or if rebase + all-'=' range-diff + lease push succeeded.
# Exits 2 on a non-equal range-diff or any other refusal. Never force-pushes to main / dist/2.52.
set -euo pipefail
export TZ="${FACTORY_TZ:-UTC}"

WT=${1:?worktree}; BR=${2:?branch}; OLD=${3:?approved-sha}; BASE=${4:?base-ref}
refuse() { echo "ci-rebase-push: $*" >&2; exit 2; }

[[ "$WT" == "${REPOS_DIR:-.}"/* && -d "$WT" ]] || refuse "worktree must exist under REPOS_DIR (${REPOS_DIR:-.})"
[[ "$BASE" == origin/main || "$BASE" == origin/dist/2.52 ]] || refuse "base must be origin/main or origin/dist/2.52"
[[ ${#OLD} -eq 40 ]] || refuse "approved SHA must be 40 characters"
case "$BR" in main|master|dist/2.52) refuse "refusing to push protected branch $BR" ;; esac

git -C "$WT" fetch -q origin
brnow=$(git -C "$WT" symbolic-ref --quiet --short HEAD) || refuse "worktree is detached"
[[ "$brnow" == "$BR" ]] || refuse "worktree is on $brnow, expected $BR"

# The worktree must sit on the approved SHA; a local unpushed rebase (e.g. from a fix lane) is not "no rebase needed".
[[ "$(git -C "$WT" rev-parse HEAD)" == "$OLD" ]] || refuse "HEAD $(git -C "$WT" rev-parse HEAD) is not the approved SHA $OLD (unpushed local commit?); Dev Lead must push or reset first"
if git -C "$WT" merge-base --is-ancestor "$(git -C "$WT" rev-parse "$BASE")" HEAD; then
  echo "ci-rebase-push: no rebase needed ($BASE is already an ancestor of $(git -C "$WT" rev-parse --short HEAD))"
  exit 0
fi

[[ "$(git -C "$WT" rev-parse HEAD)" == "$OLD" ]] || refuse "HEAD $(git -C "$WT" rev-parse HEAD) is not the approved SHA $OLD; will not rebase a dirty/unknown head"

# Count commits in the PR before rebase (from merge-base with current HEAD, which is OLD).
N=$(git -C "$WT" rev-list --count "$(git -C "$WT" merge-base HEAD "$BASE")..HEAD")
git -C "$WT" rebase -q "$BASE" || { git -C "$WT" rebase --abort 2>/dev/null || true; refuse "rebase conflict; aborted"; }
NEW=$(git -C "$WT" rev-parse HEAD)
if git -C "$WT" rev-parse -q --verify "${OLD}~${N}" >/dev/null 2>&1; then
  RD=$(git -C "$WT" range-diff "${OLD}~${N}..${OLD}" "${BASE}..${NEW}")
else
  RD=$(git -C "$WT" range-diff "$OLD~$N..$OLD" "$BASE..$NEW")
fi
echo "$RD"
if echo "$RD" | grep -qvE '^ *[0-9]+: +[0-9a-f]+ = '; then
  refuse "RANGE_DIFF_NOT_EQUAL; not pushing"
fi
git -C "$WT" push --force-with-lease="${BR}:${OLD}" origin "HEAD:${BR}" || refuse "push --force-with-lease failed"
echo "ci-rebase-push: OLD=$OLD NEW=$NEW BASE=$(git -C "$WT" rev-parse "$BASE")"
# machine lines for the CI result file (FLOW.md result contract; auto-merge reads them)
echo "REBASED_FROM: $OLD"
echo "RANGE_DIFF: equal"
