#!/usr/bin/env bash
# bin/claude-precheck.sh — Local pre-PR self-check for coding factory lanes.
# Runs a betterleaks secret scan on branch commits (skip with --skip-secrets), then diff
# hygiene, test/project integrity checks, formatting, lint, and optional
# policy/reuse/screenshot checks before opening or updating a PR.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"
skip_secrets=0; base=""; args=(); prev=""
for a in "$@"; do
  case "$a" in
    --skip-secrets) skip_secrets=1; continue ;;
    --base=*) base=${a#--base=} ;;
  esac
  [[ "$prev" == "--base" ]] && base=$a
  prev=$a; args+=("$a")
done
if [[ $skip_secrets -eq 0 ]]; then
  "$ROOT/bin/secret-scan.sh" "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" "${base:-origin/${DEFAULT_BASE_BRANCH:-main}}" || exit 1
fi
exec python3 "$ROOT/lib/claude-precheck.py" ${args[@]+"${args[@]}"}
