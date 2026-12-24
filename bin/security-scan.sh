#!/usr/bin/env bash
# bin/security-scan.sh — deterministic security checks on branch changes (merge-base..HEAD):
# osv-scanner on changed lockfiles (known CVEs) and opengrep on changed source files (SAST).
#   security-scan.sh [repo_root] [base_ref]
# Defaults: repo_root = current git toplevel, base_ref = origin/$DEFAULT_BASE_BRANCH.
# Exit: 0 clean or skipped, 1 findings/scan error, 2 a scanner is missing (unless OSV_SCAN_DISABLE=1 / OPENGREP_DISABLE=1).
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
REPO=${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}
BASE=${2:-origin/${DEFAULT_BASE_BRANCH:-main}}
worst=0
for check in factory_check_deps_osv factory_check_sast_opengrep; do
  rc=0; "$check" "$REPO" "$BASE" || rc=$?
  (( rc > worst )) && worst=$rc
done
exit "$worst"
