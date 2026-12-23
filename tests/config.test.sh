#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for lib/config.sh.
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
eq()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

out=$(env -i PATH="$PATH" HOME="$HOME" FACTORY_SKIP_DOTENV=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s|%s|%s|%s" "$TARGET_ORG" "$TARGET_REPOS" "$MAX_LANES" "$DEFAULT_BASE_BRANCH" "$FACTORY_DEFAULT_MODE"
')
eq "default config values" "$out" "your-org|app|4|main|observe"

cat > "$TMP/test.env" <<'ENV'
# comment line
TARGET_ORG=acme
TARGET_REPOS="api, web, worker"
export MAX_LANES=6
REPO_BASE_BRANCHES="api=release/2.0,web=main"
FACTORY_TZ='Europe/Paris'
ENV

out=$(env -i PATH="$PATH" HOME="$HOME" FACTORY_ENV_FILE="$TMP/test.env" bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s|%s|%s|%s" "$TARGET_ORG" "$MAX_LANES" "$FACTORY_TZ" "$(factory_repo_base api)" "$(factory_repo_base worker)"
')
eq "env file values and repo base lookup" "$out" "acme|6|Europe/Paris|release/2.0|main"

out=$(env -i PATH="$PATH" HOME="$HOME" FACTORY_ENV_FILE="$TMP/test.env" MAX_LANES=2 TARGET_ORG=override-org bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s" "$TARGET_ORG" "$MAX_LANES"
')
eq "process env overrides .env file" "$out" "override-org|2"

out=$(env -i PATH="$PATH" HOME="$HOME" FACTORY_ENV_FILE="$TMP/test.env" REPOS_DIR="/srv/r" bash -c '
  source "'"$ROOT"'/lib/config.sh"
  repos=$(factory_repo_list | paste -sd, -)
  printf "%s|%s|%s|%s|%s" "$repos" "$(factory_repo_slug api)" "$(factory_repo_slug other/svc)" "$(factory_repo_short other/svc)" "$(factory_repo_dir other/svc)"
')
eq "repo list/slug/short/dir helpers" "$out" "api,web,worker|acme/api|other/svc|svc|/srv/r/svc"

env -i PATH="$PATH" HOME="$HOME" FACTORY_SKIP_DOTENV=1 BRIEFS_DIR="$TMP/briefs" bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_ensure_dirs
'
if [[ -d "$TMP/briefs/lane-queue/started" && -d "$TMP/briefs/lane-queue/modes" && -d "$TMP/briefs/results" && -d "$TMP/briefs/reviews" && -d "$TMP/briefs/ci-results" && -d "$TMP/briefs/state" ]]; then
  ok "factory_ensure_dirs creates full briefs directory tree"
else
  bad "factory_ensure_dirs missed directories"
fi

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
