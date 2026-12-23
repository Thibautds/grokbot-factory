#!/usr/bin/env bash
# bin/reuse-check.sh — Offline reuse check for UI components and modules.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
exec python3 "$ROOT/lib/reuse-check.py" "$@"
