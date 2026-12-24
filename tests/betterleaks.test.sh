#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline unit tests for betterleaks secret-leak scanning (stub binary, temp git repo).
set -uo pipefail
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
REPO="$TMP/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q -b main && echo a > "$REPO/a.txt" && git -C "$REPO" add . && git -C "$REPO" commit -qm base
git -C "$REPO" checkout -q -b feature

FAKE_SECRET="FAKESECRETVALUE1234567890"
STUB="$TMP/bin/betterleaks"; mkdir -p "$TMP/bin"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
out=""; while [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && { out=$2; shift; }; shift; done
if [[ -n "${STUB_FINDINGS:-}" ]]; then cp "$STUB_FINDINGS" "$out"; else echo '{"findings":[]}' > "$out"; fi
EOF
chmod +x "$STUB"
export STUB_LOG="$TMP/stub.log"

run() { env -i PATH="/usr/bin:/bin" HOME="$TMP/home" TMPDIR="$TMP" FACTORY_SKIP_DOTENV=1 STUB_LOG="$STUB_LOG" \
  GIT_CONFIG_GLOBAL=/dev/null "$@" bash "$ROOT/bin/secret-scan.sh" "$REPO" main 2>&1; }

# 1. No new commits vs base -> PASS
out=$(run BETTERLEAKS_BIN="$STUB"); rc=$?
[[ $rc -eq 0 && "$out" == *"no new commits"* ]] && ok "no new commits passes" || bad "no new commits ($rc: $out)"

echo b > "$REPO/b.txt"; git -C "$REPO" add . && git -C "$REPO" commit -qm feature

# 2. Missing binary fails closed (24/12/2026)
out=$(run BETTERLEAKS_BIN="$TMP/none"); rc=$?
[[ $rc -eq 2 && "$out" == *"FAIL (betterleaks not installed"* ]] && ok "missing binary fails closed" || bad "fail-closed ($rc: $out)"
# 3. Legacy REQUIRE_BETTERLEAKS=0 does not restore fail-open
out=$(run BETTERLEAKS_BIN="$TMP/none" REQUIRE_BETTERLEAKS=0); rc=$?
[[ $rc -eq 2 ]] && ok "REQUIRE_BETTERLEAKS=0 still fails closed" || bad "legacy require ($rc: $out)"

# 4. Disable escape hatch
out=$(run BETTERLEAKS_BIN="$TMP/none" REQUIRE_BETTERLEAKS=1 BETTERLEAKS_DISABLE=1); rc=$?
[[ $rc -eq 0 && "$out" == *"BETTERLEAKS_DISABLE=1"* ]] && ok "BETTERLEAKS_DISABLE=1 skips" || bad "disable ($rc: $out)"
# 5. Clean branch
out=$(run BETTERLEAKS_BIN="$STUB"); rc=$?
[[ $rc -eq 0 && "$out" == *"PASS (0 leaks"* ]] && ok "clean branch passes" || bad "clean ($rc: $out)"
mb=$(git -C "$REPO" merge-base main HEAD)
# 6. Finding -> FAIL, redacted
cat > "$TMP/f.json" <<EOF
{"findings":[{"rule_id":"generic-api-key","confidence":"high","secret":"$FAKE_SECRET","match":"key=$FAKE_SECRET","location":{"path":"b.txt","start_line":3},"attributes":{"git.sha":"abcdef1234567890"}}]}
EOF
out=$(run BETTERLEAKS_BIN="$STUB" STUB_FINDINGS="$TMP/f.json"); rc=$?
[[ $rc -eq 1 ]] && ok "finding fails the scan" || bad "finding rc ($rc)"
[[ "$out" == *"[high] generic-api-key  b.txt:3  (commit abcdef1234)"* ]] && ok "redacted rule/path/line/sha line" || bad "summary line ($out)"
[[ "$out" != *"$FAKE_SECRET"* ]] && ok "raw secret never printed" || bad "secret leaked to output"

# 7. Stub received expected flags
log=$(cat "$STUB_LOG"); missing=0
for f in git --redact --no-banner --silent "--confidence medium" "--exit-code 0" "--revision ${mb}..HEAD"; do
  [[ "$log" == *"$f"* ]] || { bad "flag missing: $f"; missing=1; }
done
[[ $missing -eq 0 ]] && ok "betterleaks invoked with branch-diff flags"

# 8. Default config values
out=$(env -i PATH="/usr/bin:/bin" HOME="$TMP/home" FACTORY_SKIP_DOTENV=1 bash -c 'source "'"$ROOT"'/lib/config.sh"; printf "%s|%s|%s" "$BETTERLEAKS_CONFIDENCE" "$BETTERLEAKS_DISABLE" "$REQUIRE_BETTERLEAKS"')
[[ "$out" == "medium|0|0" ]] && ok "default betterleaks config" || bad "defaults ($out)"

echo "betterleaks: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
