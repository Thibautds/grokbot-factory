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
