#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline unit tests for Aikido Safe Chain PATH integration and REQUIRE_SAFE_CHAIN guard.
set -uo pipefail

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
eq()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

FAKE_HOME="$TMP/home"
FAKE_SYS="$TMP/sysbin"
mkdir -p "$FAKE_HOME" "$FAKE_SYS"

# 1. Default config values (fail-open, auto-path enabled)
out=$(env -i PATH="$PATH" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s|%s|%s" "$SAFE_CHAIN_AUTO_PATH" "$REQUIRE_SAFE_CHAIN" "$SAFE_CHAIN_SHIMS_DIR" "$SAFE_CHAIN_BIN_DIR"
')
eq "default Safe Chain config values" "$out" "1|0|$FAKE_HOME/.safe-chain/shims|$FAKE_HOME/.safe-chain/bin"

# 2. Fail-open when not installed and REQUIRE_SAFE_CHAIN=0
if env -i PATH="/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain
'; then
  ok "fail-open when Safe Chain is absent and REQUIRE_SAFE_CHAIN=0"
else
  bad "expected fail-open when REQUIRE_SAFE_CHAIN=0"
fi

# 3. Fail-fast when not installed and REQUIRE_SAFE_CHAIN=1
err=$(env -i PATH="/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 REQUIRE_SAFE_CHAIN=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain
' 2>&1)
rc=$?
if (( rc != 0 )) && [[ "$err" == *"REQUIRE_SAFE_CHAIN=1"* && "$err" == *"safe-chain"* ]]; then
  ok "strict mode fails fast when safe-chain binary is missing (rc=$rc)"
else
  bad "expected non-zero and diagnostic when safe-chain missing (rc=$rc, err='$err')"
fi

# 4. Auto-prepend shims + bin to PATH in exact order (shims before bin before system) & idempotent
mkdir -p "$FAKE_HOME/.safe-chain/shims" "$FAKE_HOME/.safe-chain/bin"
cat > "$FAKE_HOME/.safe-chain/bin/safe-chain" <<'SH'
#!/usr/bin/env bash
echo "Current safe-chain version: 1.5.32"
SH
cat > "$FAKE_HOME/.safe-chain/shims/npm" <<'SH'
#!/usr/bin/env bash
echo "OK: Safe-chain works!"
SH
cat > "$FAKE_SYS/npm" <<'SH'
#!/usr/bin/env bash
echo "unprotected-system-npm"
SH
chmod +x "$FAKE_HOME/.safe-chain/bin/safe-chain" "$FAKE_HOME/.safe-chain/shims/npm" "$FAKE_SYS/npm"

out=$(env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_setup_safe_chain_path
  factory_setup_safe_chain_path
  printf "%s|%s|%s" "$PATH" "$(command -v npm)" "$(npm safe-chain-verify)"
')
want_path="$FAKE_HOME/.safe-chain/shims:$FAKE_HOME/.safe-chain/bin:$FAKE_SYS:/usr/bin:/bin"
eq "shims and bin auto-prepended idempotently ahead of system PATH" "$out" "$want_path|$FAKE_HOME/.safe-chain/shims/npm|OK: Safe-chain works!"

# 5. SAFE_CHAIN_AUTO_PATH=0 leaves PATH untouched
out=$(env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 SAFE_CHAIN_AUTO_PATH=0 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s" "$PATH" "$(command -v npm)"
')
eq "SAFE_CHAIN_AUTO_PATH=0 does not modify PATH" "$out" "$FAKE_SYS:/usr/bin:/bin|$FAKE_SYS/npm"

# 6. Strict mode passes when both safe-chain binary and shims dir exist
if env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 REQUIRE_SAFE_CHAIN=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain
'; then
  ok "strict mode passes when safe-chain binary and shims directory exist"
else
  bad "expected strict mode to pass when safe-chain and shims exist"
fi

# 7. Strict mode fails when binary exists but shims directory is missing
err=$(env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 REQUIRE_SAFE_CHAIN=1 SAFE_CHAIN_SHIMS_DIR="$TMP/missing-shims" bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain
' 2>&1)
rc=$?
if (( rc != 0 )) && [[ "$err" == *"shims directory not found"* ]]; then
  ok "strict mode fails when shims directory is missing (rc=$rc)"
else
  bad "expected failure when shims dir missing (rc=$rc, err='$err')"
fi

# 8. bin/ci-preflight.sh fails fast with exit 13 when REQUIRE_SAFE_CHAIN=1 and safe-chain is missing
rc=0
err=$(env -i PATH="/usr/bin:/bin" HOME="$TMP/empty-home" FACTORY_SKIP_DOTENV=1 REQUIRE_SAFE_CHAIN=1   "$ROOT/bin/ci-preflight.sh" "$TMP" "feat/test" "0123456789abcdef0123456789abcdef01234567" "origin/main" "1" 2>&1) || rc=$?
if (( rc == 13 )) && [[ "$err" == *"REQUIRE_SAFE_CHAIN=1"* ]]; then
  ok "ci-preflight.sh exits 13 when REQUIRE_SAFE_CHAIN=1 and safe-chain is missing"
else
  bad "expected ci-preflight.sh exit 13 (got rc=$rc, err='$err')"
fi

# 9. bin/run-claude-lane.sh fails fast with exit 2 when REQUIRE_SAFE_CHAIN=1 and safe-chain is missing
rc=0
err=$(env -i PATH="/usr/bin:/bin" HOME="$TMP/empty-home" FACTORY_SKIP_DOTENV=1 REQUIRE_SAFE_CHAIN=1   "$ROOT/bin/run-claude-lane.sh" --dry-run --model sonnet --worktree "$TMP" --prompt "test" 2>&1) || rc=$?
if (( rc == 2 )) && [[ "$err" == *"REQUIRE_SAFE_CHAIN=1"* ]]; then
  ok "run-claude-lane.sh exits 2 when REQUIRE_SAFE_CHAIN=1 and safe-chain is missing"
else
  bad "expected run-claude-lane.sh exit 2 (got rc=$rc, err='$err')"
fi

# 10. Prefer ~/.safe-chain/factory-shims over ~/.safe-chain/shims when present
mkdir -p "$FAKE_HOME/.safe-chain/factory-shims"
cat > "$FAKE_HOME/.safe-chain/factory-shims/npm" <<'SH'
#!/usr/bin/env bash
echo "OK: factory-shims"
SH
chmod +x "$FAKE_HOME/.safe-chain/factory-shims/npm"

out=$(env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  printf "%s|%s|%s" "$SAFE_CHAIN_SHIMS_DIR" "$(command -v npm)" "$(npm safe-chain-verify)"
')
eq "prefers factory-shims over shims when present" "$out" "$FAKE_HOME/.safe-chain/factory-shims|$FAKE_HOME/.safe-chain/factory-shims/npm|OK: factory-shims"

# 11. SAFE_CHAIN_DISABLE=1 bypasses PATH injection and REQUIRE_SAFE_CHAIN=1
out=$(env -i PATH="$FAKE_SYS:/usr/bin:/bin" HOME="$FAKE_HOME" FACTORY_SKIP_DOTENV=1 SAFE_CHAIN_DISABLE=1 REQUIRE_SAFE_CHAIN=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain || exit 99
  printf "%s|%s" "$PATH" "$(command -v npm)"
')
eq "SAFE_CHAIN_DISABLE=1 skips PATH injection and bypasses REQUIRE_SAFE_CHAIN=1" "$out" "$FAKE_SYS:/usr/bin:/bin|$FAKE_SYS/npm"

# 12. SAFE_CHAIN_DISABLE=1 lets ci-preflight / run-claude-lane bypass REQUIRE_SAFE_CHAIN=1 even when safe-chain is missing
if env -i PATH="/usr/bin:/bin" HOME="$TMP/empty-home" FACTORY_SKIP_DOTENV=1 SAFE_CHAIN_DISABLE=1 REQUIRE_SAFE_CHAIN=1 bash -c '
  source "'"$ROOT"'/lib/config.sh"
  factory_require_safe_chain
'; then
  ok "SAFE_CHAIN_DISABLE=1 succeeds with REQUIRE_SAFE_CHAIN=1 even when safe-chain is absent"
else
  bad "expected SAFE_CHAIN_DISABLE=1 to bypass missing safe-chain"
fi

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
