#!/usr/bin/env bash
# bin/secret-scan.sh — scan branch commits (merge-base..HEAD) for secrets with betterleaks.
#   secret-scan.sh [repo_root] [base_ref]
# Defaults: repo_root = current git toplevel, base_ref = origin/$DEFAULT_BASE_BRANCH.
# Exit: 0 clean or skipped, 1 findings/scan error, 2 betterleaks missing (unless BETTERLEAKS_DISABLE=1).
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
REPO=${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}
BASE=${2:-origin/${DEFAULT_BASE_BRANCH:-main}}
factory_check_secrets_betterleaks "$REPO" "$BASE"
