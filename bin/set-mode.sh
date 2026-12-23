#!/usr/bin/env bash
# bin/set-mode.sh — Switch automation gate modes between 'observe' and 'auto'.
# Usage:
#   bin/set-mode.sh [--list]                 show all current modes
#   bin/set-mode.sh --init                   initialize default gates (without overwriting existing)
#   bin/set-mode.sh <gate> <mode> [reason]   set gate to observe|auto
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

B="${SET_MODE_BRIEFS:-$BRIEFS_DIR}"
M="$B/lane-queue/modes"
LOGF="$B/modes.log"
mkdir -p "$M"
DEFAULT_GATES=(auto-chain-review auto-chain-fix auto-chain-ci auto-merge auto-rebase ci-preflight)

list_modes() {
  local g cur
  for g in "${DEFAULT_GATES[@]}"; do
    cur=$(tr -d ' \n' < "$M/$g" 2>/dev/null || printf '%s' "${FACTORY_DEFAULT_MODE:-observe}")
    printf '%-20s %s\n' "$g" "$cur"
  done
  for f in "$M"/*; do
    [[ -f "$f" ]] || continue
    g=$(basename "$f")
    case " ${DEFAULT_GATES[*]} " in *" $g "*) continue ;; esac
    cur=$(tr -d ' \n' < "$f")
    printf '%-20s %s\n' "$g" "$cur"
  done
}

if [[ $# -eq 0 || "${1:-}" == "--list" ]]; then
  list_modes
  exit 0
fi

if [[ "${1:-}" == "--init" ]]; then
  for g in "${DEFAULT_GATES[@]}"; do
    [[ -f "$M/$g" ]] || printf '%s\n' "${FACTORY_DEFAULT_MODE:-observe}" > "$M/$g"
  done
  list_modes
  exit 0
fi

gate="${1:-}"
mode="${2:-}"
reason="${3:-manual}"
if [[ ! "$gate" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
  echo "set-mode: invalid gate name '$gate'" >&2
  exit 2
fi
if [[ "$mode" != "observe" && "$mode" != "auto" ]]; then
  echo "set-mode: mode must be 'observe' or 'auto' (got '$mode')" >&2
  exit 2
fi

prev=$(tr -d ' \n' < "$M/$gate" 2>/dev/null || printf '%s' "${FACTORY_DEFAULT_MODE:-observe}")
printf '%s\n' "$mode" > "$M/$gate"
echo "$(factory_ts) set-mode $gate: $prev -> $mode ($reason)" >> "$LOGF"
echo "$gate: $prev -> $mode"
