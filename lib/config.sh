#!/usr/bin/env bash
# lib/config.sh — Central configuration loader for the Lunta Coding Factory.
# Sourced by scripts in bin/ and lib/.
# Precedence: existing environment variables > .env file > built-in defaults.

if [[ -n "${_FACTORY_CONFIG_LOADED:-}" && -z "${FACTORY_RELOAD_CONFIG:-}" ]]; then
  return 0 2>/dev/null || exit 0
fi
_FACTORY_CONFIG_LOADED=1

_factory_detect_root() {
  local src="${BASH_SOURCE[0]}"
  local dir
  dir=$(CDPATH= cd -- "$(dirname "$src")/.." && pwd)
  printf '%s' "$dir"
}

FACTORY_ROOT="${FACTORY_ROOT:-$(_factory_detect_root)}"

_factory_load_env_file() {
  local env_file="$1"
  [[ -f "$env_file" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Strip leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == "#"* ]] && continue
    [[ "$line" == "export "* ]] && line="${line#export }"
    [[ "$line" != *=* ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # Strip matching surrounding quotes
    if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
      val="${val:1:${#val}-2}"
    elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
      val="${val:1:${#val}-2}"
    fi
    # Only set if not already present in the environment
    if [[ -z "${!key+x}" ]]; then
      export "$key=$val"
    fi
  done < "$env_file"
}

if [[ "${FACTORY_SKIP_DOTENV:-0}" != "1" ]]; then
  if [[ -n "${FACTORY_ENV_FILE:-}" ]]; then
    _factory_load_env_file "$FACTORY_ENV_FILE"
  elif [[ -f "$FACTORY_ROOT/.env" ]]; then
    _factory_load_env_file "$FACTORY_ROOT/.env"
  elif [[ -f "$FACTORY_ROOT/config/factory.env" ]]; then
    _factory_load_env_file "$FACTORY_ROOT/config/factory.env"
  fi
fi

# ---- Paths ----
export FACTORY_HOME="${FACTORY_HOME:-$FACTORY_ROOT}"
export FACTORY_BIN="${FACTORY_BIN:-$FACTORY_ROOT/bin}"
export FACTORY_LIB="${FACTORY_LIB:-$FACTORY_ROOT/lib}"
export REPOS_DIR="${REPOS_DIR:-$FACTORY_HOME/repos}"
export BRIEFS_DIR="${BRIEFS_DIR:-$FACTORY_HOME/briefs}"
export QUEUE_DIR="${QUEUE_DIR:-$BRIEFS_DIR/lane-queue}"
export RESULTS_DIR="${RESULTS_DIR:-$BRIEFS_DIR/results}"
export REVIEWS_DIR="${REVIEWS_DIR:-$BRIEFS_DIR/reviews}"
export CI_RESULTS_DIR="${CI_RESULTS_DIR:-$BRIEFS_DIR/ci-results}"
export STATE_DIR="${STATE_DIR:-$BRIEFS_DIR/state}"
export LOG_DIR="${LOG_DIR:-$BRIEFS_DIR/logs}"
export WORKTREES_DIR="${WORKTREES_DIR:-$REPOS_DIR/.worktrees}"

# ---- Repositories & Git ----
export TARGET_ORG="${TARGET_ORG:-your-org}"
export TARGET_REPOS="${TARGET_REPOS:-app}"
export DEFAULT_BASE_BRANCH="${DEFAULT_BASE_BRANCH:-main}"
export REPO_BASE_BRANCHES="${REPO_BASE_BRANCHES:-}"
export CI_COMMENT_MARKER="${CI_COMMENT_MARKER:-<!-- factory-local-ci -->}"

# ---- Capacity & Timing ----
export FACTORY_TZ="${FACTORY_TZ:-UTC}"
export MAX_LANES="${MAX_LANES:-4}"
export MIN_FREE_MEM_MB="${MIN_FREE_MEM_MB:-3000}"
export LANE_TIMEOUT_MIN="${LANE_TIMEOUT_MIN:-45}"
export SUPERVISOR_TICK_SEC="${SUPERVISOR_TICK_SEC:-15}"
export HEARTBEAT_STALE_SEC="${HEARTBEAT_STALE_SEC:-420}"
export LOOP_GATE_MAX_SKIP_MIN="${LOOP_GATE_MAX_SKIP_MIN:-30}"
export FACTORY_DEFAULT_MODE="${FACTORY_DEFAULT_MODE:-observe}"

# ---- Agent Engines & Binaries ----
export LANE_ENGINE="${LANE_ENGINE:-claude}"
export CLAUDE_BIN="${CLAUDE_BIN:-claude}"
export CODEX_BIN="${CODEX_BIN:-codex}"
export GH_BIN="${GH_BIN:-gh}"
export DEFAULT_MODEL="${DEFAULT_MODEL:-claude-sonnet-4-6}"

# ---- Optional Webhook Notifications ----
export FACTORY_WEBHOOK_URL="${FACTORY_WEBHOOK_URL:-}"
export FACTORY_WEBHOOK_SECRET="${FACTORY_WEBHOOK_SECRET:-}"

# ---- Supply-Chain Protection (Aikido Safe Chain) ----
# When Safe Chain is installed in CI/shim mode (install-safe-chain.sh --ci),
# executable shims live in $SAFE_CHAIN_DIR/shims (or $SAFE_CHAIN_DIR/factory-shims
# for package-manager-only shims omitting python/python3) and binaries in $SAFE_CHAIN_BIN_DIR.
# Set SAFE_CHAIN_AUTO_PATH=1 (default) to prepend them automatically in non-interactive shells.
# Set SAFE_CHAIN_DISABLE=1 as an escape hatch to bypass PATH injection and REQUIRE_SAFE_CHAIN.
# Set REQUIRE_SAFE_CHAIN=1 to fail fast in preflight/lane launchers when Safe Chain is missing.
export SAFE_CHAIN_DIR="${SAFE_CHAIN_DIR:-$HOME/.safe-chain}"
if [[ -z "${SAFE_CHAIN_SHIMS_DIR:-}" ]]; then
  if [[ -d "$SAFE_CHAIN_DIR/factory-shims" ]]; then
    SAFE_CHAIN_SHIMS_DIR="$SAFE_CHAIN_DIR/factory-shims"
  else
    SAFE_CHAIN_SHIMS_DIR="$SAFE_CHAIN_DIR/shims"
  fi
fi
export SAFE_CHAIN_SHIMS_DIR
export SAFE_CHAIN_BIN_DIR="${SAFE_CHAIN_BIN_DIR:-$SAFE_CHAIN_DIR/bin}"
export SAFE_CHAIN_AUTO_PATH="${SAFE_CHAIN_AUTO_PATH:-1}"
export SAFE_CHAIN_DISABLE="${SAFE_CHAIN_DISABLE:-0}"
export REQUIRE_SAFE_CHAIN="${REQUIRE_SAFE_CHAIN:-0}"

# ---- Helpers ----
factory_ts() {
  TZ="$FACTORY_TZ" date '+%F %T %Z'
}

factory_repo_list() {
  local raw="${TARGET_REPOS//,/ }"
  local r
  for r in $raw; do
    [[ -n "$r" ]] && printf '%s
' "$r"
  done
}

factory_repo_short() {
  local r="$1"
  printf '%s' "${r##*/}"
}

factory_repo_slug() {
  local r="$1"
  if [[ "$r" == */* ]]; then
    printf '%s' "$r"
  else
    printf '%s/%s' "$TARGET_ORG" "$r"
  fi
}

factory_repo_dir() {
  local short
  short=$(factory_repo_short "$1")
  printf '%s/%s' "$REPOS_DIR" "$short"
}

factory_repo_base() {
  local short entry k v
  short=$(factory_repo_short "$1")
  local raw="${REPO_BASE_BRANCHES//,/ }"
  for entry in $raw; do
    [[ "$entry" == *=* ]] || continue
    k="${entry%%=*}"
    v="${entry#*=}"
    if [[ "$k" == "$short" ]]; then
      printf '%s' "$v"
      return 0
    fi
  done
  printf '%s' "$DEFAULT_BASE_BRANCH"
}

factory_ensure_dirs() {
  mkdir -p \
    "$QUEUE_DIR/started" \
    "$QUEUE_DIR/rejected" \
    "$QUEUE_DIR/modes" \
    "$RESULTS_DIR" \
    "$REVIEWS_DIR" \
    "$CI_RESULTS_DIR" \
    "$STATE_DIR" \
    "$LOG_DIR" \
    "$BRIEFS_DIR/caps" \
    "$BRIEFS_DIR/claims"
}

# Prepend Aikido Safe Chain shims and bin directories to PATH when installed.
# Order matches official Safe Chain CI docs: shims first, then bin, then existing PATH.
factory_setup_safe_chain_path() {
  [[ "${SAFE_CHAIN_DISABLE:-0}" == "1" ]] && return 0
  [[ "${SAFE_CHAIN_AUTO_PATH:-1}" == "1" ]] || return 0
  if [[ -d "${SAFE_CHAIN_BIN_DIR:-}" ]]; then
    case ":${PATH:-}:" in
      *:"$SAFE_CHAIN_BIN_DIR":*) ;;
      *) PATH="$SAFE_CHAIN_BIN_DIR${PATH:+:$PATH}" ;;
    esac
  fi
  if [[ -d "${SAFE_CHAIN_SHIMS_DIR:-}" ]]; then
    case ":${PATH:-}:" in
      *:"$SAFE_CHAIN_SHIMS_DIR":*) ;;
      *) PATH="$SAFE_CHAIN_SHIMS_DIR${PATH:+:$PATH}" ;;
    esac
  fi
  export PATH
  return 0
}

# Enforce Aikido Safe Chain availability when REQUIRE_SAFE_CHAIN=1.
# Fails open (returns 0) by default when REQUIRE_SAFE_CHAIN=0.
factory_require_safe_chain() {
  [[ "${SAFE_CHAIN_DISABLE:-0}" == "1" ]] && return 0
  factory_setup_safe_chain_path
  [[ "${REQUIRE_SAFE_CHAIN:-0}" == "1" ]] || return 0
  if ! command -v safe-chain >/dev/null 2>&1; then
    printf 'error: REQUIRE_SAFE_CHAIN=1 but safe-chain binary not found on PATH (checked %s). Install with: sh install-safe-chain.sh --ci\n' "${SAFE_CHAIN_BIN_DIR:-$HOME/.safe-chain/bin}" >&2
    return 1
  fi
  if [[ ! -d "${SAFE_CHAIN_SHIMS_DIR:-}" ]]; then
    printf 'error: REQUIRE_SAFE_CHAIN=1 but Safe Chain shims directory not found (%s). Re-run installer with --ci to create non-interactive shims.\n' "${SAFE_CHAIN_SHIMS_DIR:-$HOME/.safe-chain/shims}" >&2
    return 1
  fi
  return 0
}

factory_setup_safe_chain_path

# ---------------------------------------------------------------------------
# Secret-leak scanning (betterleaks). A missing binary fails the scan (fail-closed, 24/12/2026);
# opt out explicitly with BETTERLEAKS_DISABLE=1 or claude-precheck.sh --skip-secrets.
# ---------------------------------------------------------------------------
if [[ -z "${BETTERLEAKS_BIN:-}" ]]; then
  BETTERLEAKS_BIN=$(command -v betterleaks 2>/dev/null || true)
  [[ -z "$BETTERLEAKS_BIN" && -x "$HOME/.local/bin/betterleaks" ]] && BETTERLEAKS_BIN="$HOME/.local/bin/betterleaks"
fi
BETTERLEAKS_CONFIDENCE="${BETTERLEAKS_CONFIDENCE:-medium}"
BETTERLEAKS_DISABLE="${BETTERLEAKS_DISABLE:-0}"
REQUIRE_BETTERLEAKS="${REQUIRE_BETTERLEAKS:-0}"
export BETTERLEAKS_BIN BETTERLEAKS_CONFIDENCE BETTERLEAKS_DISABLE REQUIRE_BETTERLEAKS

# factory_check_secrets_betterleaks <repo_root> <base_ref>
# Scans only the branch commits (merge-base..HEAD). Prints redacted summary lines only.
# Returns 0 clean/skipped, 1 findings or scan error, 2 missing binary (unless BETTERLEAKS_DISABLE=1).
factory_check_secrets_betterleaks() {
  local root=${1:?repo_root} base=${2:?base_ref} mb head tmp rc
  if [[ "${BETTERLEAKS_DISABLE:-0}" == "1" ]]; then
    echo "secrets (betterleaks): skipped (BETTERLEAKS_DISABLE=1)"; return 0
  fi
  if [[ -z "${BETTERLEAKS_BIN:-}" || ! -x "${BETTERLEAKS_BIN}" ]]; then
    echo "secrets (betterleaks): FAIL (betterleaks not installed: secrets scan cannot run, so the precheck fails; install betterleaks, see README Security section, or opt out explicitly with BETTERLEAKS_DISABLE=1 or claude-precheck.sh --skip-secrets)" >&2; return 2
  fi
  mb=$(git -C "$root" merge-base "$base" HEAD 2>/dev/null) || mb=""
  if [[ -z "$mb" ]]; then
    echo "secrets (betterleaks): skipped (cannot resolve merge-base with $base)"; return 0
  fi
  head=$(git -C "$root" rev-parse HEAD)
  if [[ "$mb" == "$head" ]]; then
    echo "secrets (betterleaks): PASS (no new commits vs $base)"; return 0
  fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/betterleaks-XXXXXX.json")
  rc=0
  "$BETTERLEAKS_BIN" git --redact --no-banner --silent --confidence "$BETTERLEAKS_CONFIDENCE" \
    --exit-code 0 --revision "${mb}..HEAD" -o "$tmp" "$root" >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then
    rm -f "$tmp"; echo "secrets (betterleaks): FAIL (betterleaks exited $rc)"; return 1
  fi
  python3 - "$tmp" "${mb:0:8}" "${head:0:8}" <<'PY'
import json, sys
path, mb, head = sys.argv[1:4]
try:
    txt = open(path, encoding="utf-8").read().strip()
except OSError:
    txt = ""
items = []
if txt:
    try:
        raw = json.loads(txt)
        items = (raw.get("findings") or []) if isinstance(raw, dict) else raw
    except ValueError:
        items = [json.loads(l) for l in txt.splitlines() if l.strip()]
if not items:
    print(f"secrets (betterleaks): PASS (0 leaks in {mb}..{head})"); sys.exit(0)
print(f"secrets (betterleaks): FAIL ({len(items)} potential secret(s) in {mb}..{head}; redacted)")
for it in items[:25]:
    loc = it.get("location") or {}
    sha = ((it.get("attributes") or {}).get("git.sha") or "")[:10]
    print(f"  [{it.get('confidence') or '?'}] {it.get('rule_id') or 'unknown'}  {loc.get('path') or '?'}:{loc.get('start_line') or 0}  (commit {sha or '-'})")
if len(items) > 25:
    print(f"  ... and {len(items) - 25} more finding(s)")
sys.exit(1)
PY
  rc=$?
  rm -f "$tmp"
  return $rc
}

# ---------------------------------------------------------------------------
# Dependency CVE scanning (osv-scanner) and diff-scoped SAST (opengrep).
# A missing binary fails the scan (fail-closed, 24/12/2026); opt out explicitly with
# OSV_SCAN_DISABLE=1 / OPENGREP_DISABLE=1 or claude-precheck.sh --skip-osv / --skip-sast / --skip-security-scan.
# ---------------------------------------------------------------------------
if [[ -z "${OSV_SCANNER_BIN:-}" ]]; then
  OSV_SCANNER_BIN=$(command -v osv-scanner 2>/dev/null || true)
  [[ -z "$OSV_SCANNER_BIN" && -x "$HOME/.local/bin/osv-scanner" ]] && OSV_SCANNER_BIN="$HOME/.local/bin/osv-scanner"
fi
OSV_SCAN_DISABLE="${OSV_SCAN_DISABLE:-0}"
REQUIRE_OSV_SCAN="${REQUIRE_OSV_SCAN:-0}"
if [[ -z "${OPENGREP_BIN:-}" ]]; then
  OPENGREP_BIN=$(command -v opengrep 2>/dev/null || true)
  [[ -z "$OPENGREP_BIN" && -x "$HOME/.local/bin/opengrep" ]] && OPENGREP_BIN="$HOME/.local/bin/opengrep"
fi
OPENGREP_CONFIG="${OPENGREP_CONFIG:-auto}"
OPENGREP_DISABLE="${OPENGREP_DISABLE:-0}"
REQUIRE_OPENGREP="${REQUIRE_OPENGREP:-0}"
export OSV_SCANNER_BIN OSV_SCAN_DISABLE REQUIRE_OSV_SCAN OPENGREP_BIN OPENGREP_CONFIG OPENGREP_DISABLE REQUIRE_OPENGREP

# factory_changed_files <repo_root> <base_ref>
# Prints added/copied/modified/renamed paths in merge-base..HEAD (one per line). Returns 1 if no merge-base.
factory_changed_files() {
  local root=${1:?repo_root} base=${2:?base_ref} mb
  mb=$(git -C "$root" merge-base "$base" HEAD 2>/dev/null) || return 1
  [[ -n "$mb" ]] || return 1
  git -C "$root" diff --name-only --diff-filter=ACMR "$mb" HEAD
}

# factory_check_deps_osv <repo_root> <base_ref>
# Runs osv-scanner only on lockfiles changed in merge-base..HEAD.
# Returns 0 clean/skipped, 1 vulnerabilities or scan error, 2 missing binary (unless OSV_SCAN_DISABLE=1).
factory_check_deps_osv() {
  local root=${1:?repo_root} base=${2:?base_ref} changed f rc=0 args=() n=0
  if [[ "${OSV_SCAN_DISABLE:-0}" == "1" ]]; then
    echo "deps (osv-scanner): skipped (OSV_SCAN_DISABLE=1)"; return 0
  fi
  if [[ -z "${OSV_SCANNER_BIN:-}" || ! -x "${OSV_SCANNER_BIN}" ]]; then
    echo "deps (osv-scanner): FAIL (osv-scanner not installed: lockfile CVE scan cannot run, so the precheck fails; install osv-scanner, see README Security section, or opt out explicitly with OSV_SCAN_DISABLE=1 or claude-precheck.sh --skip-osv / --skip-security-scan)" >&2; return 2
  fi
  if ! changed=$(factory_changed_files "$root" "$base"); then
    echo "deps (osv-scanner): skipped (cannot resolve merge-base with $base)"; return 0
  fi
  while IFS= read -r f; do
    [[ -n "$f" && -f "$root/$f" ]] || continue
    case "${f##*/}" in
      package-lock.json|npm-shrinkwrap.json|yarn.lock|pnpm-lock.yaml|bun.lock|Cargo.lock|go.mod|go.sum|poetry.lock|uv.lock|Pipfile.lock|pdm.lock|requirements*.txt|Gemfile.lock|composer.lock|pubspec.lock|mix.lock|gradle.lockfile|packages.lock.json)
        args+=(-L "$root/$f"); n=$((n + 1)) ;;
    esac
  done <<<"$changed"
  if [[ $n -eq 0 ]]; then
    echo "deps (osv-scanner): skipped (no lockfile changes vs $base)"; return 0
  fi
  "$OSV_SCANNER_BIN" scan source "${args[@]}" >&2 || rc=$?
  case $rc in
    0) echo "deps (osv-scanner): PASS (no known vulnerabilities in $n changed lockfile(s))"; return 0 ;;
    1) echo "deps (osv-scanner): FAIL (known vulnerabilities in changed lockfile(s); see output above)"; return 1 ;;
    *) echo "deps (osv-scanner): FAIL (osv-scanner exited $rc)"; return 1 ;;
  esac
}

# factory_check_sast_opengrep <repo_root> <base_ref>
# Runs opengrep only on source files changed in merge-base..HEAD (config: OPENGREP_CONFIG).
# Returns 0 clean/skipped, 1 findings or scan error, 2 missing binary (unless OPENGREP_DISABLE=1).
factory_check_sast_opengrep() {
  local root=${1:?repo_root} base=${2:?base_ref} changed f rc=0 files=()
  if [[ "${OPENGREP_DISABLE:-0}" == "1" ]]; then
    echo "sast (opengrep): skipped (OPENGREP_DISABLE=1)"; return 0
  fi
  if [[ -z "${OPENGREP_BIN:-}" || ! -x "${OPENGREP_BIN}" ]]; then
    echo "sast (opengrep): FAIL (opengrep not installed: SAST scan cannot run, so the precheck fails; install opengrep, see README Security section, or opt out explicitly with OPENGREP_DISABLE=1 or claude-precheck.sh --skip-sast / --skip-security-scan)" >&2; return 2
  fi
  if ! changed=$(factory_changed_files "$root" "$base"); then
    echo "sast (opengrep): skipped (cannot resolve merge-base with $base)"; return 0
  fi
  while IFS= read -r f; do
    [[ -n "$f" && -f "$root/$f" ]] || continue
    case "$f" in
      *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.py|*.go|*.rb|*.php|*.java|*.kt|*.rs|*.cs|*.sql|*.sh|*.yml|*.yaml|*.tf|Dockerfile|*/Dockerfile)
        files+=("$root/$f") ;;
    esac
  done <<<"$changed"
  if [[ ${#files[@]} -eq 0 ]]; then
    echo "sast (opengrep): skipped (no changed source files vs $base)"; return 0
  fi
  "$OPENGREP_BIN" scan --config "$OPENGREP_CONFIG" --error --quiet "${files[@]}" >&2 || rc=$?
  case $rc in
    0) echo "sast (opengrep): PASS (0 findings in ${#files[@]} changed file(s))"; return 0 ;;
    1) echo "sast (opengrep): FAIL (findings in changed files; see output above)"; return 1 ;;
    *) echo "sast (opengrep): FAIL (opengrep exited $rc)"; return 1 ;;
  esac
}
