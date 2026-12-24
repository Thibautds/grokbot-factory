#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline unit tests for osv-scanner and opengrep hooks (stub binaries, temp git repo).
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
git -C "$REPO" init -q -b main && echo a > "$REPO/README.txt" && git -C "$REPO" add . && git -C "$REPO" commit -qm base
git -C "$REPO" checkout -q -b feature

mkdir -p "$TMP/bin"
for tool in osv-scanner opengrep; do
  cat > "$TMP/bin/$tool" <<'EOF'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
exit "${STUB_RC:-0}"
EOF
  chmod +x "$TMP/bin/$tool"
done
export STUB_LOG="$TMP/stub.log"

# Binaries are auto-detected from PATH; the stub dir is only on PATH when passed explicitly.
run() { env -i PATH="${XPATH:-/usr/bin:/bin}" HOME="$TMP/home" TMPDIR="$TMP" FACTORY_SKIP_DOTENV=1 STUB_LOG="$STUB_LOG" \
  GIT_CONFIG_GLOBAL=/dev/null "$@" bash "$ROOT/bin/security-scan.sh" "$REPO" main 2>&1; }
WITH="$TMP/bin:/usr/bin:/bin"

# 1. Missing binaries fail closed (24/12/2026)
out=$(run); rc=$?
[[ $rc -eq 2 && "$out" == *"deps (osv-scanner): FAIL (osv-scanner not installed"* && "$out" == *"sast (opengrep): FAIL (opengrep not installed"* ]] \
  && ok "missing binaries fail closed" || bad "fail-closed ($rc: $out)"
# 2. Only one scanner missing still fails
out=$(XPATH="$TMP/bin:/usr/bin:/bin" run OPENGREP_BIN="$TMP/none"); rc=$?
[[ $rc -eq 2 && "$out" == *"sast (opengrep): FAIL (opengrep not installed"* ]] && ok "missing opengrep alone fails" || bad "opengrep missing ($rc: $out)"
out=$(XPATH="$TMP/bin:/usr/bin:/bin" run OSV_SCANNER_BIN="$TMP/none"); rc=$?
[[ $rc -eq 2 && "$out" == *"deps (osv-scanner): FAIL (osv-scanner not installed"* ]] && ok "missing osv-scanner alone fails" || bad "osv missing ($rc: $out)"

# 3. Disable escape hatches win over REQUIRE_*
out=$(run REQUIRE_OSV_SCAN=1 OSV_SCAN_DISABLE=1 REQUIRE_OPENGREP=1 OPENGREP_DISABLE=1); rc=$?
[[ $rc -eq 0 && "$out" == *"OSV_SCAN_DISABLE=1"* && "$out" == *"OPENGREP_DISABLE=1"* ]] && ok "*_DISABLE=1 skips" || bad "disable ($rc: $out)"

# 4. Docs-only change: neither tool runs
echo doc >> "$REPO/README.txt"; git -C "$REPO" commit -qam docs
: > "$STUB_LOG"
out=$(XPATH="$WITH" run); rc=$?
[[ $rc -eq 0 && "$out" == *"no lockfile changes"* && "$out" == *"no changed source files"* && ! -s "$STUB_LOG" ]] \
  && ok "no lockfile/source changes -> both skipped, stubs not called" || bad "docs-only ($rc: $out)"

# 5. Source change only: opengrep runs on that file, osv-scanner still skipped
mkdir -p "$REPO/src"; echo 'export const x = 1;' > "$REPO/src/app.ts"; git -C "$REPO" add . && git -C "$REPO" commit -qm src
: > "$STUB_LOG"
out=$(XPATH="$WITH" run); rc=$?
log=$(cat "$STUB_LOG")
[[ $rc -eq 0 && "$out" == *"sast (opengrep): PASS (0 findings in 1 changed file(s))"* && "$out" == *"no lockfile changes"* ]] \
  && ok "clean opengrep scan passes" || bad "opengrep clean ($rc: $out)"
[[ "$log" == *"opengrep scan --config auto --error --quiet $REPO/src/app.ts"* && "$log" != *"README.txt"* && "$log" != *osv-scanner* ]] \
  && ok "opengrep scoped to changed source files" || bad "opengrep args ($log)"
out=$(XPATH="$WITH" run OPENGREP_CONFIG="$TMP/rules.yml"); [[ "$(tail -1 "$STUB_LOG")" == *"--config $TMP/rules.yml"* ]] \
  && ok "OPENGREP_CONFIG honoured" || bad "config ($(tail -1 "$STUB_LOG"))"
out=$(XPATH="$WITH" run STUB_RC=1); rc=$?
[[ $rc -eq 1 && "$out" == *"sast (opengrep): FAIL"* ]] && ok "opengrep findings fail" || bad "opengrep findings ($rc: $out)"

# 6. Lockfile change: osv-scanner runs on it
echo '{}' > "$REPO/package-lock.json"; echo 'requests==2.0' > "$REPO/requirements-dev.txt"; git -C "$REPO" add . && git -C "$REPO" commit -qm deps
: > "$STUB_LOG"
out=$(XPATH="$WITH" run OPENGREP_DISABLE=1); rc=$?
log=$(cat "$STUB_LOG")
[[ $rc -eq 0 && "$out" == *"deps (osv-scanner): PASS (no known vulnerabilities in 2 changed lockfile(s))"* ]] \
  && ok "clean osv scan passes" || bad "osv clean ($rc: $out)"
[[ "$log" == *"osv-scanner scan source"* && "$log" == *"-L $REPO/package-lock.json"* && "$log" == *"-L $REPO/requirements-dev.txt"* ]] \
  && ok "osv-scanner scoped to changed lockfiles" || bad "osv args ($log)"
out=$(XPATH="$WITH" run OPENGREP_DISABLE=1 STUB_RC=1); rc=$?
[[ $rc -eq 1 && "$out" == *"deps (osv-scanner): FAIL (known vulnerabilities"* ]] && ok "osv findings fail" || bad "osv findings ($rc: $out)"
out=$(XPATH="$WITH" run OPENGREP_DISABLE=1 STUB_RC=127); rc=$?
[[ $rc -eq 1 && "$out" == *"osv-scanner exited 127"* ]] && ok "osv scan error fails" || bad "osv error ($rc: $out)"

# 7. claude-precheck.sh wires the scan in and honours --skip-security-scan
grep -q 'bin/security-scan.sh' "$ROOT/bin/claude-precheck.sh" && grep -q -- '--skip-security-scan' "$ROOT/bin/claude-precheck.sh" \
  && ok "claude-precheck wires security-scan" || bad "precheck wiring"

# 8. Default config values
out=$(env -i PATH="/usr/bin:/bin" HOME="$TMP/home" FACTORY_SKIP_DOTENV=1 bash -c 'source "'"$ROOT"'/lib/config.sh"; printf "%s|%s|%s|%s|%s" "$OSV_SCAN_DISABLE" "$REQUIRE_OSV_SCAN" "$OPENGREP_CONFIG" "$OPENGREP_DISABLE" "$REQUIRE_OPENGREP"')
[[ "$out" == "0|0|auto|0|0" ]] && ok "default security-scan config" || bad "defaults ($out)"

echo "security-checks: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
