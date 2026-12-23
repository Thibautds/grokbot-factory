#!/usr/bin/env bash
# bin/harness-lint.sh — Lint the '## Harness' section of versioned issues.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
exec python3 "$ROOT/lib/harness-lint.py" "$@"
