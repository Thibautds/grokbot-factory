#!/usr/bin/env bash
# tests/run-all.sh — Offline test runner for the Lunta Coding Factory.
# Runs every tests/*.test.sh in isolated temp directories. Zero network required.
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
total_files=0
passed_files=0
failed_files=0
failed_names=()

for t in "$HERE"/*.test.sh; do
  [[ -f "$t" ]] || continue
  name=$(basename "$t")
  total_files=$((total_files + 1))
  printf '==> %s
' "$name"
  if bash "$t"; then
    passed_files=$((passed_files + 1))
  else
    failed_files=$((failed_files + 1))
    failed_names+=("$name")
  fi
  printf '
'
done

printf '========================================
'
printf 'Test suites: %d passed, %d failed (total %d)
' "$passed_files" "$failed_files" "$total_files"
if (( failed_files > 0 )); then
  printf 'Failed suites: %s
' "${failed_names[*]}"
  exit 1
fi
exit 0
