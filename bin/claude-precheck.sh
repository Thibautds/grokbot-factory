#!/usr/bin/env bash
# bin/claude-precheck.sh — Local pre-PR self-check for coding factory lanes.
# Runs diff hygiene, test/project integrity checks, formatting, lint, and optional
# policy/reuse/screenshot checks before opening or updating a PR.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"
exec python3 "$ROOT/lib/claude-precheck.py" "$@"
