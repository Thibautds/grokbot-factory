#!/usr/bin/env bash
# lease-push.sh <branch> <expected-old-sha>
# Force-with-lease a lane/dev PR branch only, against the exact old SHA named in the brief.
# Never main, master, or dist/*. Never a dirty worktree. Never a short or non-hex SHA. One attempt per lease
# (branch + old SHA); any refusal means RESULT: BLOCKED for the calling lane (FLOW.md "Push rights").
# Fix lanes may lease-push against the expected old SHA from their brief.
set -euo pipefail
export TZ="${FACTORY_TZ:-UTC}"

BR=${1:?usage: lease-push.sh <branch> <expected-old-sha>}
OLD=${2:?usage: lease-push.sh <branch> <expected-old-sha>}
LOGF=${LEASE_PUSH_LOG:-${BRIEFS_DIR:-./briefs}/lease-push.log}

refuse() { echo "lease-push: $*" >&2; echo "lease-push: RESULT: BLOCKED. Do not retry and do not fetch a new SHA; write RESULT: BLOCKED in your result file and stop." >&2; exit 2; }
ATTEMPTS=${LEASE_PUSH_ATTEMPTS:-${BRIEFS_DIR:-./briefs}/.lease-push-attempts}

[[ "$OLD" =~ ^[0-9a-fA-F]{40}$ ]] || refuse "expected-old-sha must be a full 40-hex SHA (got '$OLD')"
OLD=${OLD,,}

case "$BR" in
  main|master|dist|dist/*) refuse "refusing protected branch $BR" ;;
  dev/*|lane/*|fix/*|ui/*|feat/*|design/*|cursor/*) ;;
  *) refuse "refusing $BR: not a lane/dev PR branch (want dev/*, lane/*, fix/*, ui/*, feat/*, design/* or cursor/*)" ;;
esac

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || refuse "not a git worktree"
[[ "$(git rev-parse --is-bare-repository)" == "false" ]] || refuse "refusing a bare repository"

brnow=$(git symbolic-ref --quiet --short HEAD) || refuse "worktree is detached"
[[ "$brnow" == "$BR" ]] || refuse "worktree is on $brnow, expected $BR"

[[ -z "$(git status --porcelain --untracked-files=no)" ]] || refuse "dirty worktree; commit or stash first"

# one attempt per (branch, old SHA) (flow fix #7): a second call with the same lease is refused
grep -qxF "$BR $OLD" "$ATTEMPTS" 2>/dev/null && refuse "already attempted once for $BR at $OLD"
echo "$BR $OLD" >>"$ATTEMPTS"
git push --force-with-lease="${BR}:${OLD}" origin "HEAD:${BR}" || refuse "push --force-with-lease failed (lease mismatch: the remote branch is no longer at $OLD, or push error)"

NEW=$(git ls-remote origin "refs/heads/${BR}" | awk '{print $1}')
[[ "$NEW" =~ ^[0-9a-fA-F]{40}$ ]] || refuse "ls-remote did not return a head for $BR"
echo "lease-push: branch=$BR old=$OLD new=$NEW"

umask 077
mkdir -p "$(dirname "$LOGF")"
printf '%s cwd=%s branch=%s %s->%s\n' "$(date '+%F %T %Z')" "$(pwd -P)" "$BR" "$OLD" "$NEW" >>"$LOGF"
