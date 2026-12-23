#!/usr/bin/env bash
# bin/merge-hold.sh — Manage merge holds for specific PRs or globally.
# Usage:
#   bin/merge-hold.sh set <repo> <pr> <reason>
#   bin/merge-hold.sh clear <repo> <pr>
#   bin/merge-hold.sh check <repo> <pr>
#   bin/merge-hold.sh list
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

D="${BRIEFS_DIR}/merge-holds"
mkdir -p "$D"
cmd="${1:-list}"; shift || true

case "$cmd" in
  list)
    found=0
    for f in "$D"/*.hold; do
      [[ -f "$f" ]] || continue
      found=1
      printf '%s: %s\n' "$(basename "$f" .hold)" "$(cat "$f")"
    done
    if (( found == 0 )); then echo "(no active merge holds)"; fi
    ;;
  set)
    repo="${1:?repo required}"; pr="${2:?pr required}"; shift 2
    reason="${*:-manual hold}"
    short=$(factory_repo_short "$repo")
    printf '%s (%s)\n' "$reason" "$(factory_ts)" > "$D/${short}-${pr}.hold"
    echo "hold set: ${short}#${pr} ($reason)"
    ;;
  clear)
    repo="${1:?repo required}"; pr="${2:?pr required}"
    short=$(factory_repo_short "$repo")
    rm -f "$D/${short}-${pr}.hold"
    echo "hold cleared: ${short}#${pr}"
    ;;
  check)
    repo="${1:?repo required}"; pr="${2:?pr required}"
    short=$(factory_repo_short "$repo")
    if [[ -f "$D/${short}-${pr}.hold" ]]; then
      echo "HELD: $(cat "$D/${short}-${pr}.hold")"
      exit 3
    fi
    echo "clear"
    exit 0
    ;;
  *)
    echo "usage: merge-hold.sh {list|set|clear|check} [repo] [pr] [reason]" >&2
    exit 2
    ;;
esac
