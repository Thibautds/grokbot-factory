#!/usr/bin/env bash
# Lane supervisor (Orchestrator, 16/11/2026). Self-chaining Claude lane runner. No LLM.
#
#   lane-supervisor.sh            run the loop (start it via lane-supervisor-ensure.sh)
#   lane-supervisor.sh --check    dry-run: validate every queued item and print the gates; moves nothing
#   lane-supervisor.sh --once     one tick (takes the lock; for tests)
#   lane-supervisor.sh --liveness dry-run of the liveness watchdog (progress per live lane; kills nothing)
#
# Every TICK seconds: count live lanes (`claude --model` or, while Claude is usage-limited, `codex exec -p factory-lane`; see codex-lane-lib.sh). If < MAX_LANES, available memory
# >= MIN_AVAIL_MB, inode use on / <= MAX_INODE_PCT, no PAUSE file, and the queue has an item,
# validate the first startable item (sorted by file name), start it exactly like the
# existing runners (explicit --model, claude-lane-prelude.sh, git identity, same allow/deny
# lists), verify the PID after 5 s, and move the item to started/. One start per tick.
# Queue format and rules: ${BRIEFS_DIR}/DEV-LEAD-RULES.md, "Lane queue and supervisor".
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

export TZ="${FACTORY_TZ:-UTC}"
export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}"
factory_setup_safe_chain_path

BRIEFS="${LANE_SUP_BRIEFS:-${BRIEFS_DIR}}"   # LANE_SUP_BRIEFS / LANE_SUP_CLAUDE_*: tests only
Q="$BRIEFS/lane-queue"
STARTED="$Q/started"
REJECTED="$Q/rejected"
LOGF="$BRIEFS/lane-supervisor.log"
LOCK="$Q/.supervisor.lock"
PIDF="$Q/.supervisor.pid"
HEART="$Q/.supervisor.heartbeat"
PRELUDE=${FACTORY_LIB}/claude-lane-prelude.sh
REVIEW_CWD="$BRIEFS/reviews"
TICK="${LANE_SUP_TICK:-15}"   # 18/11: 15 s (was 30) to cut start latency
MAX_LANES=5
MIN_AVAIL_MB="${LANE_SUP_MIN_AVAIL_MB:-3000}"   # LANE_SUP_MIN_AVAIL_MB / LANE_SUP_MIN_AVAIL_IDLE_MB: tests only
# Phase 0 (23/11): the box host itself keeps several GB in use, so with 0 lanes running the 3000 MB gate could hold forever
# (the 22-23/11 "memory gate hit with 0 lanes running" stalls). With 0 lanes live, one lane may start at >= MIN_AVAIL_IDLE_MB.
MIN_AVAIL_IDLE_MB="${LANE_SUP_MIN_AVAIL_IDLE_MB:-2000}"
MAX_INODE_PCT=90
# PLAT-1213 (25/11): headless Chrome lanes (item key BROWSER=1). At most MAX_BROWSER_LANES live at once, and one only starts with
# >= MIN_AVAIL_BROWSER_MB available (Chrome + Playwright ~1.5 GB). A held browser item waits; other items still start.
MAX_BROWSER_LANES=1
MIN_AVAIL_BROWSER_MB=4000
HEARTBEAT_EVERY=20   # log a 'full'/'idle' heartbeat line every N ticks even without change
SELF="$(readlink -f "$0")"
CLAUDE_RE="${LANE_SUP_CLAUDE_RE:-^(claude --model |codex exec -p factory-lane )}"; CLAUDE_PREFIX="${LANE_SUP_CLAUDE_PREFIX:-claude --model }"
# Codex fallback (28/11/2026): engine choice, limit windows, codex command pieces. Config: tools/codex-lane.conf.
CX_STATE_DIR="$Q"; CODEX_PREFIX="codex exec -p factory-lane "
# shellcheck source=${FACTORY_LIB}/codex-lane-lib.sh
source ${FACTORY_LIB}/codex-lane-lib.sh
# Wall-clock limit per KIND in minutes (flow fix #2, Orchestrator 18/11/2026); MAX_MIN= in an item overrides it.
declare -A KIND_MAX_MIN=([build]=120 [fix]=60 [review]=30 [ci]=240 [release]=60)
NOTIFY="${LANE_SUP_NOTIFY:-${FACTORY_BIN}/notify-webhook.sh}"   # LANE_SUP_NOTIFY: tests only
# Liveness watchdog (Phase 0, 23/11; FLOW.md section 3): a live lane with no progress for NOPROG_S is stopped, gets RESULT: INFRA
# (no-progress) and is re-queued ONCE with a model fallback. Progress = its claude transcript jsonl or its log grew, a tool
# child process is running (a long foreground Bash call is the wall clock's job), or the session used >= NOPROG_CPU_TICKS of CPU
# (1/100 s) since the last progress (a hung API call sits in ep_poll at ~0.2 s CPU/min; 23/11 fable hangs x3).
NOPROG_S="${LANE_SUP_NOPROG_S:-600}"; NOPROG_CPU_TICKS="${LANE_SUP_NOPROG_CPU_TICKS:-400}"
LIVE_DIR="$Q/.liveness"; CODEX_SESSIONS="${LANE_SUP_CODEX_SESSIONS:-$HOME/.codex/sessions}"; CLAUDE_PROJECTS="${LANE_SUP_CLAUDE_PROJECTS:-$HOME/.claude/projects}"
NX_DAEMON_RE="${LANE_SUP_NX_RE:-nx/src/daemon/server/start\.js|nx/src/daemon/server/.*\.js|nx/src/project-graph/plugins/isolation/plugin-worker}"
NX_DAEMON_MAX_AGE="${LANE_SUP_NX_MAX_AGE:-600}"

mkdir -p "$STARTED" "$REJECTED"
# Phase 2 (23/11): staging credentials never reach a lane through the environment. remote-runner goes only through
# staging-remote-runner.sh (project token read from ${FACTORY_HOME}/.secrets/, mode 600); lanes cannot Read/cat that dir.
unset remote-runner_TOKEN remote-runner_API_TOKEN remote-runner_STAGING_TOKEN
SECRETS_DENY=("Read(//${FACTORY_HOME}/.secrets/**)" "Edit(//${FACTORY_HOME}/.secrets/**)" "Bash(cat ${FACTORY_HOME}/.secrets/*)" "Bash(cat ${FACTORY_HOME}/.secrets:*)")

log() { printf '%s %s\n' "$(date '+%F %T %Z')" "$*" >>"$LOGF"; }
out() { if [[ "${MODE:-loop}" == check ]]; then echo "$*"; else log "$*"; fi; }

# ---------- gates ----------
# FACT-17: ps and pgrep read /proc/<pid>/cmdline of every process, which can block behind a process that is stuck in
# memory reclaim; each of them in the tick runs under timeout PROC_TIMEOUT so no step can hang on it.
PROC_TIMEOUT="${LANE_SUP_PROC_TIMEOUT:-30}"
lane_pids() { # returns 1 when pgrep timed out (lane count unknown)
  local o rc; o=$(timeout "$PROC_TIMEOUT" pgrep -f "$CLAUDE_RE" 2>/dev/null); rc=$?
  (( rc > 1 )) && return 1
  [[ -n "$o" ]] && printf '%s\n' "$o"; return 0
}
lane_count() { local p; p=$(lane_pids) || { echo "$MAX_LANES"; return 0; }; [[ -z "$p" ]] && echo 0 || printf '%s\n' "$p" | wc -l | tr -d ' '; }   # unknown counts as full: never start over the cap
avail_mb() { free -m | awk '/^Mem:/{print $7}'; }
inode_pct() { timeout 10 df -iP / /workspace 2>/dev/null | awk 'NR>1{gsub("%","",$5); if ($5+0>m) m=$5+0} END{print m+0}'; }
busy_cwds() { local p; for p in $(lane_pids); do readlink -f "/proc/$p/cwd" 2>/dev/null; done; }

# ---------- item parsing (no sourcing/eval: KEY=VALUE lines only) ----------
ALLOWED_KEYS=" MODEL KIND CWD BRIEF LOG PIDFILE TOOLS BASE NOTE AFTER EXPECT RESULT_FILE DEPENDS_ON STACK_OK ISSUE MAX_MIN STAGING_DIAG WEB DOWNLOAD NOPROG_RETRY BROWSER ENGINE "
parse_item() { # $1=file; sets I_* vars; returns 1 + ERR on bad syntax
  I_MODEL=""; I_KIND=""; I_CWD=""; I_BRIEF=""; I_LOG=""; I_PIDFILE=""; I_TOOLS=""; I_BASE=""; I_NOTE=""; I_AFTER=""; I_EXPECT=""
  I_RESULT_FILE=""; I_DEPENDS_ON=""; I_STACK_OK=""; I_ISSUE=""; I_MAX_MIN=""; I_STAGING_DIAG=""; I_WEB=""; I_DOWNLOAD=""; I_NOPROG_RETRY=""; I_BROWSER=""; I_ENGINE=""
  local line key val n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n+1))
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ "$line" =~ ^(export[[:space:]]+)?([A-Z_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[2]}"; val="${BASH_REMATCH[3]}"
      [[ "$val" =~ ^\"(.*)\"$ ]] && val="${BASH_REMATCH[1]}"
      [[ "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
      if [[ "$ALLOWED_KEYS" != *" $key "* ]]; then
        [[ "$key" == STARTED_* || "$key" == REJECTED_* ]] && continue
        ERR="line $n: unknown key $key"; return 1
      fi
      if [[ "$key" != NOTE && "$val" =~ [\`\$\;\|\&\<\>] ]]; then ERR="line $n: shell metacharacters in $key"; return 1; fi
      printf -v "I_$key" '%s' "$val"
    else
      ERR="line $n: not KEY=VALUE"; return 1
    fi
  done <"$1"
  return 0
}

validate_item() { # $1=file; sets ERR on failure; fills defaults
  local f="$1" name slug br top remote
  name=$(basename "$f")
  [[ "$name" =~ ^([0-9]{2})-([a-z0-9][a-z0-9._-]*)\.lane$ ]] || { ERR="bad file name (want NN-slug.lane)"; return 1; }
  slug="${BASH_REMATCH[2]}"
  parse_item "$f" || return 1
  case "$I_MODEL" in opus|sonnet|fable) ;; *) ERR="MODEL must be opus, sonnet or fable (got '${I_MODEL}')"; return 1;; esac
  case "$I_KIND" in build|fix|review|ci|release) ;; *) ERR="KIND must be build, fix, review, ci or release (got '${I_KIND}')"; return 1;; esac
  if [[ -z "$I_TOOLS" ]]; then
    case "$I_KIND" in review) I_TOOLS=review ;; ci) I_TOOLS=ci ;; release) I_TOOLS=release ;; fix) I_TOOLS=fix ;; *) I_TOOLS=build ;; esac
  fi
  case "$I_TOOLS" in review|build|ci|release|fix) ;; *) ERR="TOOLS must be review, build, ci, release or fix"; return 1;; esac
  [[ "$I_KIND" == review && "$I_TOOLS" != review ]] && { ERR="KIND=review requires TOOLS=review (diff-only)"; return 1; }
  [[ "$I_KIND" != review && "$I_TOOLS" == review ]] && { ERR="TOOLS=review is only for KIND=review"; return 1; }
  [[ "$I_KIND" == ci && "$I_TOOLS" != ci ]] && { ERR="KIND=ci requires TOOLS=ci"; return 1; }
  [[ "$I_KIND" != ci && "$I_TOOLS" == ci ]] && { ERR="TOOLS=ci is only for KIND=ci"; return 1; }
  [[ "$I_KIND" == release && "$I_TOOLS" != release ]] && { ERR="KIND=release requires TOOLS=release"; return 1; }
  [[ "$I_KIND" != release && "$I_TOOLS" == release ]] && { ERR="TOOLS=release is only for KIND=release"; return 1; }
  [[ "$I_KIND" == fix && "$I_TOOLS" != fix ]] && { ERR="KIND=fix requires TOOLS=fix"; return 1; }
  [[ "$I_KIND" != fix && "$I_TOOLS" == fix ]] && { ERR="TOOLS=fix is only for KIND=fix"; return 1; }
  case "${I_DOWNLOAD:-}" in ""|0) I_DOWNLOAD=0 ;; 1) [[ "$I_KIND" == build && "$I_TOOLS" == build ]] || { ERR="DOWNLOAD=1 is only for KIND=build TOOLS=build"; return 1; } ;; *) ERR="DOWNLOAD must be 1 or empty"; return 1 ;; esac
  case "${I_WEB:-}" in ""|0) I_WEB=0 ;; 1) [[ "$I_KIND" == build && "$I_TOOLS" == build ]] || { ERR="WEB=1 is only for KIND=build TOOLS=build"; return 1; } ;; *) ERR="WEB must be 1 or empty"; return 1 ;; esac
  case "${I_ENGINE:-}" in ""|claude|codex) ;; *) ERR="ENGINE must be claude, codex or empty (empty = automatic: Claude, Codex while Claude is limited)"; return 1 ;; esac
  case "${I_BROWSER:-}" in ""|0) I_BROWSER=0 ;; 1) [[ ( "$I_KIND" == build && "$I_TOOLS" == build ) || ( "$I_KIND" == release && "$I_TOOLS" == release ) ]] || { ERR="BROWSER=1 is only for KIND=build TOOLS=build or KIND=release TOOLS=release"; return 1; } ;; *) ERR="BROWSER must be 1 or empty"; return 1 ;; esac
  case "${I_STAGING_DIAG:-}" in
    ""|0) I_STAGING_DIAG=0 ;;
    1)
      [[ "$I_KIND" == build && "$I_TOOLS" == build ]] || { ERR="STAGING_DIAG=1 is only for KIND=build TOOLS=build"; return 1; }
      ;;
    *) ERR="STAGING_DIAG must be 1 or empty"; return 1 ;;
  esac
  [[ "$I_BRIEF" == /* ]] || { ERR="BRIEF must be an absolute path"; return 1; }
  [[ -f "$I_BRIEF" ]] || { ERR="BRIEF not found: $I_BRIEF"; return 1; }
  [[ "$(readlink -f "$I_BRIEF")" == "$BRIEFS"/* ]] || { ERR="BRIEF must live under $BRIEFS"; return 1; }
  [[ -n "$I_CWD" ]] || { [[ "$I_KIND" == review ]] && I_CWD="$REVIEW_CWD"; }
  [[ "$I_CWD" == /* && -d "$I_CWD" ]] || { ERR="CWD missing or not an existing absolute dir: ${I_CWD}"; return 1; }
  I_CWD=$(readlink -f "$I_CWD")
  if [[ "$I_KIND" == review ]]; then
    [[ "$I_CWD" == "$REVIEW_CWD" ]] || { ERR="review CWD must be $REVIEW_CWD"; return 1; }
  else
    [[ "$I_CWD" == ${REPOS_DIR}/* ]] || { ERR="CWD must be a worktree under ${REPOS_DIR}"; return 1; }
    [[ "$I_CWD" == ${REPOS_DIR}/core-s03a* ]] && { ERR="core-s03a is off limits"; return 1; }
    [[ "$I_CWD" == "$BRIEFS"* ]] && { ERR="CWD cannot be the briefs dir for kind $I_KIND"; return 1; }
    top=$(git -C "$I_CWD" rev-parse --show-toplevel 2>/dev/null) || { ERR="CWD is not a git worktree"; return 1; }
    [[ "$(readlink -f "$top")" == "$I_CWD" ]] || { ERR="CWD must be the worktree root ($top)"; return 1; }
    br=$(git -C "$I_CWD" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    if [[ -z "$br" ]]; then
      [[ "$I_KIND" == release ]] || { ERR="worktree is on a detached HEAD; create the lane branch first"; return 1; }
      I_BRANCH=detached
    else
      case "$br" in main|master|dist/2.52) ERR="worktree is on protected branch $br"; return 1;; esac
      I_BRANCH="$br"
    fi
    if [[ -z "$I_BASE" ]]; then
      remote=$(git -C "$I_CWD" remote get-url origin 2>/dev/null || true)
      [[ "$remote" == *core* ]] && I_BASE=origin/dist/2.52 || I_BASE=origin/main
    fi
    case "$I_BASE" in origin/main|origin/dist/2.52) ;; *) ERR="BASE must be origin/main or origin/dist/2.52"; return 1;; esac
    [[ "$I_KIND" =~ ^(build|fix)$ && "$I_BASE" == origin/main && "$(git -C "$I_CWD" remote get-url origin 2>/dev/null)" == *core* ]] && { ERR="core build/fix lanes need BASE=origin/dist/2.52 (core origin/main is a stub)"; return 1; }
  fi
  if [[ -n "$I_AFTER" ]]; then
    [[ "$I_AFTER" =~ ^[0-9]{2}-[a-z0-9][a-z0-9._-]*$ ]] || { ERR="AFTER must be another item's name without .lane"; return 1; }
    [[ "$I_AFTER" == "${name%.lane}" ]] && { ERR="AFTER points at itself"; return 1; }
  fi
  # Implicit AFTER (17/11/2026): a review named NN-<x>-<l>-review without AFTER waits for its
  # sibling NN-<x>-<l>-fix if one is queued or was started in the last 6 h (fix-then-review race).
  if [[ -z "$I_AFTER" && "$I_KIND" == review && "${name%.lane}" =~ ^([0-9]{2}-[a-z0-9._-]+)-[a-z]-review$ ]]; then
    local stem="${BASH_REMATCH[1]}" cand
    cand=$(ls -1 "$Q/$stem"-[a-z]-fix.lane 2>/dev/null | sort | tail -1)
    [[ -z "$cand" ]] && cand=$(find "$STARTED" -maxdepth 1 -name "$stem-[a-z]-fix.lane.*" -mmin -360 2>/dev/null | sort | tail -1)
    if [[ -n "$cand" ]]; then cand=$(basename "$cand"); I_AFTER="${cand%%.lane*}"; fi
  fi
  if [[ -n "$I_EXPECT" && "$I_EXPECT" != /* ]]; then ERR="EXPECT must be an absolute path"; return 1; fi
  # Result contract (flow fix #1): every item names a result file. RESULT_FILE and EXPECT are the same thing;
  # if neither is set the supervisor uses briefs/results/<item>.md and names it in the prompt.
  [[ -z "$I_RESULT_FILE" ]] && I_RESULT_FILE="${I_EXPECT:-$BRIEFS/results/${name%.lane}.md}"
  [[ -z "$I_EXPECT" ]] && I_EXPECT="$I_RESULT_FILE"
  [[ "$I_RESULT_FILE" == "${BRIEFS_DIR}"/* && "$I_RESULT_FILE" != *..* ]] || { ERR="RESULT_FILE must be an absolute path under BRIEFS_DIR"; return 1; }
  [[ "$I_EXPECT" == "$I_RESULT_FILE" ]] || { ERR="EXPECT and RESULT_FILE differ; set only RESULT_FILE"; return 1; }
  if [[ -n "$I_MAX_MIN" ]]; then [[ "$I_MAX_MIN" =~ ^[0-9]+$ ]] && (( I_MAX_MIN >= 5 && I_MAX_MIN <= 600 )) || { ERR="MAX_MIN must be 5..600"; return 1; }; fi
  if [[ -n "$I_DEPENDS_ON" ]]; then
    local d; for d in ${I_DEPENDS_ON//,/ }; do
      [[ "$d" =~ ^(core|platform|packs|cloud)#[0-9]+(@merged|@deployed)?$ ]] || { ERR="DEPENDS_ON entry '$d' (want repo#N[@merged|@deployed], comma separated)"; return 1; }
    done
  fi
  [[ -z "$I_STACK_OK" || "$I_STACK_OK" == 0 || "$I_STACK_OK" == 1 ]] || { ERR="STACK_OK must be 0 or 1"; return 1; }
  [[ -z "$I_ISSUE" || "$I_ISSUE" =~ ^(core|platform|packs|cloud)#[0-9]+$ ]] || { ERR="ISSUE must be repo#N"; return 1; }
  [[ -z "$I_LOG" ]] && I_LOG="$BRIEFS/claude-q-$slug.log"
  [[ -z "$I_PIDFILE" ]] && I_PIDFILE="$BRIEFS/claude-q-$slug.pid"
  [[ "$I_LOG" == "$BRIEFS"/*.log ]] || { ERR="LOG must be $BRIEFS/*.log"; return 1; }
  [[ "$I_PIDFILE" == "$BRIEFS"/*.pid ]] || { ERR="PIDFILE must be $BRIEFS/*.pid"; return 1; }
  if [[ -f "$I_PIDFILE" ]]; then
    local old; old=$(cat "$I_PIDFILE" 2>/dev/null || true)
    if [[ -n "$old" ]] && kill -0 "$old" 2>/dev/null && [[ "$(cat /proc/$old/cmdline 2>/dev/null | tr '\0' ' ')" =~ ^(claude|codex)\  ]]; then
      ERR="PIDFILE $I_PIDFILE points at live lane $old"; return 1
    fi
  fi
  return 0
}

# AFTER=<item>: wait until that item was started and its lane has exited.
# Echoes: ready | waiting:<why> | dead:<why>
# Claude: its log is only the final answer, and the limit text is always in its last lines (FACT-17: all 52 logs in
# old-limit-logs/ have it in the last 4 KB; the 3 exceptions are lanes that resumed and finished after the limit line).
limit_hit() { tail -c 4096 "$1" 2>/dev/null | grep -qiE "hit your .*limit"; }
lane_limit_hit() { # $1 log $2 engine (claude|codex; empty = claude). Codex logs hold command output: look at the tail only.
  if [[ "${2:-claude}" == codex ]]; then cx_limit_hit "$1"; else limit_hit "$1"; fi
}
key_of() { sed -n "s/^$2=//p" "$1" | tail -1; }
# item_load <file>: KEY=VALUE lines into the global IK (last value wins, like key_of). Builtins only: the per-tick loops
# over started/ use it instead of $(key_of ...), which forks a subshell + sed + tail per key (FACT-17).
declare -gA IK=()
item_load() {
  IK=(); local line
  while IFS= read -r line || [[ -n "$line" ]]; do [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] && IK[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; done <"$1"
  return 0
}
dep_state() {
  local a="$1" f pid log exp
  [[ -z "$a" ]] && { echo ready; return; }
  [[ -e "$Q/$a.lane" ]] && { echo "waiting:$a is still queued"; return; }
  f=$(ls -1t "$STARTED/$a.lane."* 2>/dev/null | head -1)
  if [[ -z "$f" ]]; then
    ls "$REJECTED/$a.lane."* >/dev/null 2>&1 && { echo "dead:$a was rejected"; return; }
    echo "waiting:$a not started yet"; return
  fi
  pid=$(key_of "$f" STARTED_PID); log=$(key_of "$f" STARTED_LOG); exp=$(key_of "$f" EXPECT)
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && [[ "$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" =~ ^(claude|codex)\  ]]; then
    echo "waiting:$a still running (pid $pid)"; return
  fi
  if [[ -n "$log" ]] && lane_limit_hit "$log" "$(key_of "$f" STARTED_ENGINE)"; then echo "waiting:$a died on the usage limit (will be re-queued)"; return; fi
  if [[ -n "$exp" ]]; then
    if [[ "$a" == *-release ]]; then
      # Release chain (flow fix #6): only a FAIL (staging broken) holds the next release. PASS, PASS-GAPS,
      # BLOCKED, INFRA or no result at all do not block it.
      if [[ -f "$exp" && "$exp" -nt "$f" ]] && [[ "$(head -1 "$exp" | tr -d '\r*' | sed -n 's/^RESULT: *\([A-Z-]*\).*/\1/p')" == FAIL ]]; then
        echo "waiting:$a ended RESULT: FAIL (staging broken); the Orchestrator clears it (fix, or drop AFTER= from this item)"; return
      fi
      echo ready; return
    fi
    if [[ -f "$exp" && "$exp" -nt "$f" ]]; then echo ready; return; fi
    echo "dead:$a exited without its expected result $exp"; return
  fi
  [[ -n "$log" && -s "$log" ]] || { echo "dead:$a exited with an empty log"; return; }
  echo ready
}

# Usage-limit handling. PAUSE may hold UNTIL=<epoch>; it is removed automatically after that time.
# Codex fallback (28/11/2026): a Claude limit no longer writes PAUSE while Codex can take lanes; it writes
# lane-queue/CLAUDE_LIMIT (UNTIL=<epoch>) and cx_pick starts queued lanes on Codex until that time passes, then Claude
# is used again by itself. PAUSE is written only when no engine can run (Codex off, not eligible/logged in, or itself limited).
pause_until() { [[ -f "$Q/PAUSE" ]] && sed -n 's/^UNTIL=//p' "$Q/PAUSE" | tail -1; }
claude_reset_until() { # $1 log -> epoch (claude "resets 9pm" text; unparsable: +30 min)
  local rs until now; now=$(date +%s)
  rs=$(grep -oiE 'resets [0-9]{1,2}(:[0-9]{2})? ?(am|pm)?' "$1" | head -1 | sed -E 's/^resets //I')
  until=$(date -d "today $rs" +%s 2>/dev/null || echo 0)
  if (( until == 0 )); then until=$(( now + 1800 )); elif (( until <= now && now - until < 21600 )); then until=$(( now + 300 )); elif (( until <= now )); then until=$(( until + 86400 )); fi
  echo $(( until + 60 ))
}
engines_exhausted() { # echoes the epoch when the first engine works again if NO engine can run lanes now; returns 1 otherwise
  local cu xu now; now=$(date +%s)
  cx_limit_active CLAUDE_LIMIT || return 1
  cu=$(cx_limit_until CLAUDE_LIMIT)
  [[ "$(cx_mode)" == claude ]] && { echo "$cu"; return 0; }
  if ! cx_ready >/dev/null 2>&1; then echo "$cu"; return 0; fi
  if cx_limit_active CODEX_LIMIT; then xu=$(cx_limit_until CODEX_LIMIT); echo $(( cu < xu ? cu : xu )); return 0; fi
  return 1
}
write_pause() { # $1 until $2 reason; leaves a PAUSE that has an OWNER alone
  if [[ -f "$Q/PAUSE" ]] && grep -q '^OWNER=' "$Q/PAUSE"; then
    log "usage-limit: leaving PAUSE in place (OWNER=$(sed -n 's/^OWNER=//p' "$Q/PAUSE" | head -1))"; return 0
  fi
  printf 'UNTIL=%s\nREASON=%s\nSET_AT=%s\n' "$1" "$2" "$(date '+%F %T %Z')" >"$Q/PAUSE"
  log "usage-limit: PAUSE until $(date -d @"$1" '+%F %H:%M %Z') ($2)"
}
set_limit_pause() { # $1=log $2=engine that hit its limit (claude|codex; default claude)
  local eng="${2:-claude}" until reason ex
  if [[ "$eng" == codex ]]; then
    until=$(cx_limit_until_from_log "$1"); reason="codex usage limit ($(tail -n 3 "$1" | head -c 100 | tr '\n' ' '))"
    cx_limit_set CODEX_LIMIT "$until" "$reason"
    log "usage-limit: codex limited until $(date -d @"$until" '+%F %H:%M %Z'); lanes go back to claude when it is free"
  else
    until=$(claude_reset_until "$1"); reason="claude usage limit ($(head -c 100 "$1" | tr '\n' ' '))"
    local cur; cur=$(cx_limit_until CLAUDE_LIMIT); [[ -n "$cur" ]] && (( cur > until )) && cx_limit_active CLAUDE_LIMIT && until=$cur
    cx_limit_set CLAUDE_LIMIT "$until" "$reason"
    log "usage-limit: claude limited until $(date -d @"$until" '+%F %H:%M %Z')"
  fi
  if ex=$(engines_exhausted); then
    write_pause "$ex" "$([[ "$(cx_mode)" == claude ]] && echo "claude usage limit (codex fallback off)" || echo "claude and codex usage limits")"
  else
    log "usage-limit: queue keeps running; new lanes use codex while claude is limited"
  fi
}
# Housekeeping at the start of every tick: expire limit windows (the switch back to Claude), and turn a manual or legacy
# PAUSE "claude usage limit ..." (no OWNER) into CLAUDE_LIMIT when Codex can take over.
reconcile_limits() {
  local f u now; now=$(date +%s)
  for f in CLAUDE_LIMIT CODEX_LIMIT; do
    [[ -f "$Q/$f" ]] || continue
    u=$(cx_limit_until "$f")
    if [[ ! "$u" =~ ^[0-9]+$ ]] || (( u <= now )); then
      rm -f "$Q/$f"
      [[ "$f" == CLAUDE_LIMIT ]] && log "usage-limit: claude window over; new lanes use claude again (running codex lanes finish on codex)"
      [[ "$f" == CODEX_LIMIT ]] && log "usage-limit: codex window over"
    fi
  done
  if [[ -f "$Q/PAUSE" ]] && ! grep -q '^OWNER=' "$Q/PAUSE" && grep -q '^REASON=claude usage limit' "$Q/PAUSE" && ! grep -q 'fallback off' "$Q/PAUSE"; then
    u=$(pause_until)
    if [[ "$u" =~ ^[0-9]+$ ]] && (( u > now )) && [[ "$(cx_mode)" != claude ]] && cx_ready >/dev/null 2>&1 && ! cx_limit_active CODEX_LIMIT; then
      cx_limit_set CLAUDE_LIMIT "$u" "claude usage limit (adopted from PAUSE)"
      rm -f "$Q/PAUSE"; log "usage-limit: PAUSE (claude limit until $(date -d @"$u" '+%H:%M %Z')) replaced by CLAUDE_LIMIT; lanes continue on codex"
    fi
  fi
}
requeue_from_started() { # $1=started file -> restore original item lines into the queue
  local f="$1" base dest
  base=$(basename "$f"); base="${base%.lane.*}.lane"
  [[ -e "$Q/$base" ]] && { grep -q '^REQUEUED_AT=' "$f" || printf 'REQUEUED_AT=%q\n' "$(date '+%F %T %Z') (already queued)" >>"$f"; return 0; }
  grep -vE '^(STARTED_|REQUEUED_)' "$f" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' >"$Q/$base"
  printf 'REQUEUED_AT=%q\n' "$(date '+%F %T %Z')" >>"$f"
  local _lg; _lg=$(key_of "$f" STARTED_LOG)
  if [[ -n "$_lg" && -f "$_lg" ]]; then mkdir -p "$BRIEFS/old-limit-logs"; mv -f "$_lg" "$BRIEFS/old-limit-logs/$(basename "$_lg").$(date +%Y%m%d-%H%M%S)"; fi
  log "requeued $base (lane died on a usage limit or failed to start; original item restored; log archived; the next start picks the engine again)"
}
# FACT-16 (10/12/2026): every scan of started/ goes through recent_started. started/ keeps every lane ever started
# (5445 files on 10/12, about 250 a day); scan_limit_deaths used to walk all of them each tick, forking grep + 2x sed|tail
# per file and grepping 5391 old lane logs: 54 s per tick at load 2, 450-1000 s under load or memory pressure, which made
# ensure restart the supervisor (heartbeat > 420 s) 6 times in 2 h. Lanes never run that long (liveness watchdog), so a
# started file older than RECENT_MIN cannot belong to a lane that still needs handling.
RECENT_MIN="${LANE_SUP_RECENT_MIN:-1440}"
recent_started() { find "$STARTED" -maxdepth 1 -name '*.lane.*' -mmin -"$RECENT_MIN" 2>/dev/null; }
# FACT-17 (10/12/2026): FACT-16 left ~150 recent items per tick, and for every one of them (live or long dead) each scan
# below forked $(key_of) subshells + sed + tail and grep, and scan_limit_deaths grepped the log of every dead lane again on
# every tick (its `log -nt item` pre-check passed for 150 of 150 dead items). About 1500 processes per tick; with the page
# cache evicted under memory pressure each exec costs up to ~0.7 s: slow-step scan_limit_deaths 177 s and 948 s,
# reap_finished 144 s. Now a lane seen dead by scan_limit_deaths is checked once and gets a marker in .scanned/
# (a separate file: appending to the started item would change its mtime, which recent_started and dep_state read).
# Every later scan skips marked items with one stat, and the remaining per-item work uses builtins (item_load, lane_alive).
SCANNED="$Q/.scanned"
mark_scanned() { [[ -d "$SCANNED" ]] || mkdir -p "$SCANNED"; : >"$SCANNED/${1##*/}"; }
is_scanned() { [[ -e "$SCANNED/${1##*/}" ]]; }
prune_scanned() { find "$SCANNED" -maxdepth 1 -type f -mmin +$(( RECENT_MIN * 2 )) -delete 2>/dev/null; return 0; }
scan_limit_deaths() { # started items whose lane died on the usage limit and were not yet re-queued; each dead lane once
  local f pid lg eng rf st
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    is_scanned "$f" && continue
    item_load "$f"
    pid=${IK[STARTED_PID]:-}; lg=${IK[STARTED_LOG]:-}
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && continue   # still running: look again next tick
    mark_scanned "$f"   # the lane is gone: its log is final, so this is the only look it gets
    [[ -n "${IK[REQUEUED_AT]+x}" ]] && continue
    [[ -n "$lg" && "$lg" -nt "$f" ]] || continue
    eng=${IK[STARTED_ENGINE]:-claude}
    lane_limit_hit "$lg" "$eng" || continue
    if [[ "$eng" == codex ]]; then   # a Codex lane that wrote its result before the limit text is simply finished
      rf=${IK[RESULT_FILE]:-}; st=${IK[STARTED_AT]:-}; st=$(date -d "${st//\\/}" +%s 2>/dev/null || echo 0)
      [[ -n "$rf" && -f "$rf" ]] && (( $(stat -c %Y "$rf") >= st )) && has_result_line "$rf" && continue
    fi
    set_limit_pause "$lg" "$eng"
    requeue_from_started "$f"
  done < <(recent_started)
}

# A Codex lane that died within 5 min of its start with an ERROR line and no result (auth lapsed, model not offered to the
# ChatGPT login, host overloaded) is re-queued and Codex is held back for 10 min, so the item is never lost and Claude takes
# it again as soon as its window ends. (A start failure inside the first 5 s is handled in tick.)
scan_codex_failures() {
  local f lg rf st lm pid
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    item_load "$f"   # builtins only up to the engine/pid tests (FACT-17)
    [[ -n "${IK[REQUEUED_AT]+x}" ]] && continue
    [[ "${IK[STARTED_ENGINE]:-}" == codex ]] || continue
    pid=${IK[STARTED_PID]:-}; [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && continue
    lg=${IK[STARTED_LOG]:-}; [[ -n "$lg" && -f "$lg" ]] || continue
    st=${IK[STARTED_AT]:-}; st=$(date -d "${st//\\/}" +%s 2>/dev/null) || continue
    lm=$(stat -c %Y "$lg" 2>/dev/null || echo 0); (( lm >= st && lm - st < 300 )) || continue
    rf=${IK[RESULT_FILE]:-}; [[ -n "$rf" && -f "$rf" ]] && (( $(stat -c %Y "$rf") >= st )) && continue
    tail -n 5 "$lg" | grep -q '^ERROR' || continue
    cx_limit_set CODEX_LIMIT $(( $(date +%s) + 600 )) "codex lane died at start: $(tail -n 2 "$lg" | head -c 160 | tr '\n' ' ')"
    log "codex-start-failed: $(basename "$f") died $(( lm - st ))s after start ($(tail -n 1 "$lg" | head -c 120)); re-queued, codex held back until $(date -d @"$(cx_limit_until CODEX_LIMIT)" '+%H:%M %Z')"
    "$NOTIFY" codex-start-failed box 0 "$(date +%s)" "$(basename "$f" | sed 's/\.lane.*//')" "codex lane died at start ($(tail -n 1 "$lg" | head -c 120)); item re-queued, Codex held back 10 min; Claude takes it when its window ends" </dev/null >/dev/null 2>&1 9>&- &
    requeue_from_started "$f"
  done < <(find "$STARTED" -maxdepth 1 -name '*.lane.*' -mmin -60 2>/dev/null)
}

# Finished-lane reaper (18/11 11:15; flow fix #1 at 18/11 12:00). Some lanes stay alive after their work is done
# (a leftover background loop such as `until ! pgrep -f X` that matches itself), which blocks AFTER= dependents
# and holds a slot. A lane counts as finished ONLY when its result file (RESULT_FILE/EXPECT) exists, was written
# after the start, carries a RESULT: or VERDICT: line, and has been idle for REAP_IDLE s. A quiet log alone never
# counts (the 11:18 false kill of 51-plat829). Items without a result file are never reaped; the wall clock
# (enforce_wallclock) and lane-stuck cover them. The whole session (claude + bash/MCP children, which keep
# claude's session id) is stopped: TERM, then KILL after 3 s.
REAP_IDLE="${LANE_SUP_REAP_IDLE:-180}"
session_pids() { local o; o=$(timeout "$PROC_TIMEOUT" ps -eo pid=,sid=) || return 1; awk -v s="$1" '$2==s{print $1}' <<<"$o"; }
stop_session() { # $1 claude pid
  local pids first; pids=$(session_pids "$1" | tr '\n' ' ')
  [[ -n "${pids// /}" ]] || pids="$1"
  first=$pids
  kill -TERM $pids 2>/dev/null; sleep 3
  pids=$(session_pids "$1" | tr '\n' ' '); [[ -n "${pids// /}" ]] && kill -KILL $pids 2>/dev/null
  kill -0 "$1" 2>/dev/null && kill -KILL "$1" 2>/dev/null
  echo "$first"
}
lane_alive() { # $1 started file -> 0 and LP=<pid> if its claude/codex lane is alive; also leaves the item's keys in IK.
  # FACT-17: no fork for a dead lane (marker or kill -0) and none for the cmdline test; callers use it directly, not in $().
  LP=""; IK=()
  is_scanned "$1" && return 1   # marked by scan_limit_deaths only after its pid was gone
  item_load "$1"
  local pid=${IK[STARTED_PID]:-} a cl; [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  mapfile -d '' -t a <"/proc/$pid/cmdline" 2>/dev/null || return 1; cl="${a[*]} "
  [[ "$cl" == "$CLAUDE_PREFIX"* || "$cl" == "$CODEX_PREFIX"* ]] || return 1
  # PID reuse guard (28/11 07:25: a stale 1318 started file pid was reused by the new 1416 lane, which the reaper then killed)
  local scwd=${IK[STARTED_CWD]:-}
  [[ -z "$scwd" || "$(readlink "/proc/$pid/cwd" 2>/dev/null)" == "$scwd" ]] || return 1
  LP=$pid
}
live_lane_pid() { lane_alive "$1" || return 1; echo "$LP"; }   # $1 started file -> echoes pid if its lane is alive
has_result_line() { head -15 "$1" 2>/dev/null | tr -d '\r*' | grep -qE '^(RESULT|VERDICT): *[A-Z]'; }
reap_finished() {
  local f pid exp st em now
  now=$(date +%s)
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    lane_alive "$f" || continue; pid=$LP
    [[ -n "${IK[REQUEUED_AT]+x}" ]] && continue
    exp=${IK[RESULT_FILE]:-}; [[ -z "$exp" ]] && exp=${IK[EXPECT]:-}
    [[ -n "$exp" && -f "$exp" ]] || continue
    st=${IK[STARTED_AT]:-}; st=$(date -d "${st//\\/}" +%s 2>/dev/null) || continue
    em=$(stat -c %Y "$exp" 2>/dev/null) || continue
    (( em >= st && now - em > REAP_IDLE )) || continue
    has_result_line "$exp" || continue
    log "reap $(basename "$f"): result $exp written $(( now - em ))s ago and claude pid $pid is still alive; stopping session pids: $(stop_session "$pid")"
  done < <(recent_started)
}
# Wall clock (flow fix #2): a lane started under the result contract (STARTED_CONTRACT=2) that runs longer than its
# limit (STARTED_LIMIT_MIN) is stopped; if it left no result, the supervisor writes RESULT: INFRA with the reason,
# then notifies lane-timeout (urgent). Lanes started before the contract are never touched here.
timeout_result() { # $1 kind $2 minutes $3 item
  case "$1" in
    review) printf 'RESULT: INFRA\nVERDICT: UNCLEAR\nHEAD: -\nNEXT: orchestrator\n' ;;
    *) printf 'RESULT: INFRA\nHEAD: -\nNEXT: orchestrator\n' ;;
  esac
  printf '\nWall-clock limit: %s lane %s ran longer than %s min and was stopped by lane-supervisor at %s. No result was written by the lane. Reason: timeout.\n' "$1" "$3" "$2" "$(date '+%F %T %Z')"
}
enforce_wallclock() {
  local f pid exp st lim now kind nm
  now=$(date +%s)
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    grep -q '^STARTED_CONTRACT=2' "$f" || continue
    grep -qE '^(REQUEUED_AT|TIMEOUT_AT)=' "$f" && continue
    pid=$(live_lane_pid "$f") || continue
    lim=$(key_of "$f" STARTED_LIMIT_MIN); [[ "$lim" =~ ^[0-9]+$ ]] || continue
    st=$(date -d "$(key_of "$f" STARTED_AT | tr -d '\\')" +%s 2>/dev/null) || continue
    (( now - st > lim * 60 )) || continue
    kind=$(key_of "$f" KIND); exp=$(key_of "$f" RESULT_FILE); nm=$(basename "$f"); nm=${nm%%.lane*}
    log "timeout $nm: $kind lane pid $pid ran $(( (now - st) / 60 )) min > ${lim} min; stopping session pids: $(stop_session "$pid")"
    if [[ -n "$exp" ]] && ! { [[ -f "$exp" ]] && (( $(stat -c %Y "$exp") >= st )) && has_result_line "$exp"; }; then
      mkdir -p "$(dirname "$exp")"; timeout_result "$kind" "$lim" "$nm" >"$exp.tmp" && mv -f "$exp.tmp" "$exp"
      log "timeout $nm: wrote RESULT: INFRA to $exp"
    fi
    printf 'TIMEOUT_AT=%q\n' "$(date '+%F %T %Z')" >>"$f"
    "$NOTIFY" lane-timeout box 0 - "$nm" "$kind lane stopped after ${lim} min wall clock (pid $pid); RESULT: INFRA written to ${exp:-?} unless the lane wrote one" </dev/null >/dev/null 2>&1 9>&- &
  done < <(recent_started)
}

# ---- liveness watchdog (Phase 0, 23/11) ----
noprog_model() { # $1 model $2 kind -> fallback model (FLOW.md section 3): fable->opus; opus->sonnet only for review/ci/release; sonnet stays
  case "$1" in fable) echo opus ;; opus) case "$2" in review|ci|release) echo sonnet ;; *) echo opus ;; esac ;; *) echo "$1" ;; esac
}
session_cpu() { # $1 pid -> CPU ticks (utime+stime+cutime+cstime) summed over its session; returns 1 when ps timed out
  local p t=0 v sp; sp=$(session_pids "$1") || return 1
  for p in $sp; do v=$(awk '{print $14+$15+$16+$17}' "/proc/$p/stat" 2>/dev/null) && t=$((t+${v:-0})); done; echo "$t"
}
tool_child() { # $1 pid -> 0 if a non-MCP descendant process (a running tool call) exists; ps timed out counts as yes
  local o; o=$(timeout "$PROC_TIMEOUT" ps -eo pid=,ppid=,args= 2>/dev/null) || return 0
  awk -v root="$1" '{pp[$1]=$2; a=$0; sub(/^ *[0-9]+ +[0-9]+ +/,"",a); args[$1]=a}
    END{for(p in pp){q=pp[p]; d=0; while(q>1 && d<30){ if(q==root){ if(args[p] !~ /mcp/) {found=1}; break }; q=pp[q]; d++ } } exit(found?0:1)}' <<<"$o"
}
newest_codex_mtime() { # $1 cwd -> newest Codex rollout (session transcript) mtime whose session_meta cwd is $1; 0 if none
  local f m=0 t
  while IFS= read -r f; do
    head -c 4000 "$f" 2>/dev/null | grep -qF "\"cwd\":\"$1\"" || continue
    t=$(stat -c %Y "$f" 2>/dev/null || echo 0); (( t > m )) && m=$t
  done < <(find "$CODEX_SESSIONS" -name 'rollout-*.jsonl' -mmin -30 2>/dev/null)
  echo "$m"
}
newest_jsonl_mtime() { # $1 cwd [$2 engine] -> newest transcript mtime for that cwd (0 if none)
  [[ "${2:-}" == codex ]] && { newest_codex_mtime "$1"; return; }
  local pd; pd="$CLAUDE_PROJECTS/$(printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g')"
  local f m; f=$(ls -t "$pd"/*.jsonl 2>/dev/null | head -n1 || true)   # pipefail + SIGPIPE used to append a second "0" line
  [[ -n "$f" ]] && m=$(stat -c %Y "$f" 2>/dev/null); echo "${m:-0}"
}
noprog_requeue() { # $1 started file $2 item -> echoes what happened
  local f="$1" nm="$2" base kind model nmodel
  base=$(basename "$f"); base="${base%.lane.*}.lane"
  if [[ "$(key_of "$f" NOPROG_RETRY)" == 1 ]]; then echo "no retry (already the no-progress retry)"; return 1; fi
  [[ -e "$Q/$base" ]] && { echo "no retry ($base is queued again already)"; return 1; }
  kind=$(key_of "$f" KIND); model=$(key_of "$f" MODEL); nmodel=$(noprog_model "$model" "$kind")
  { grep -vE '^(STARTED_|REQUEUED_|TIMEOUT_AT=|NOPROGRESS_AT=|MODEL=|WEB=|NOPROG_RETRY=)' "$f" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
    printf 'MODEL=%s\nNOPROG_RETRY=1\n' "$nmodel"; } >"$Q/.$base.tmp" && mv -f "$Q/.$base.tmp" "$Q/$base" || { echo "requeue write failed"; return 1; }
  printf 'REQUEUED_AT=%q\n' "$(date '+%F %T %Z')" >>"$f"
  echo "re-queued once as $base with MODEL=$nmodel (was $model; WEB dropped)"
}
liveness_watchdog() { # $1 = dry (print only, no state writes, no kills)
  local dry=${1:-} f pid nm now st cwd lg cpu jm lsz sf lp lcpu ljm llsz prog why act exp kind
  now=$(date +%s); mkdir -p "$LIVE_DIR"
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    lane_alive "$f" || continue; pid=$LP   # builtins only for dead lanes (FACT-17); keys in IK
    [[ "${IK[STARTED_CONTRACT]:-}" == 2* ]] || continue
    [[ -n "${IK[REQUEUED_AT]+x}${IK[TIMEOUT_AT]+x}${IK[NOPROGRESS_AT]+x}" ]] && continue
    nm=$(basename "$f"); nm=${nm%%.lane*}
    st=${IK[STARTED_AT]:-}; st=$(date -d "${st//\\/}" +%s 2>/dev/null) || continue
    cwd=${IK[STARTED_CWD]:-}; lg=${IK[STARTED_LOG]:-}
    cpu=$(session_cpu "$pid") || continue   # ps timed out: no sample this round (never a no-progress kill on a missing sample)
    jm=$(newest_jsonl_mtime "$cwd" "${IK[STARTED_ENGINE]:-}"); lsz=$(stat -c %s "$lg" 2>/dev/null || echo 0)
    sf="$LIVE_DIR/$(basename "$f")"
    if [[ -f "$sf" ]]; then read -r lp lcpu ljm llsz <"$sf"; else lp=$now; lcpu=$cpu; ljm=$jm; llsz=$lsz; fi   # first sample: observe from now (never kill on install)
    prog=""; (( jm > ljm )) && prog="transcript"; (( lsz != llsz )) && prog="${prog:+$prog+}log"
    (( cpu - lcpu >= NOPROG_CPU_TICKS )) && prog="${prog:+$prog+}cpu"
    tool_child "$pid" && prog="${prog:+$prog+}tool"
    if [[ -n "$prog" ]]; then lp=$now; lcpu=$cpu; fi
    [[ -n "$dry" ]] && { echo "liveness $nm pid=$pid idle=$(( now - lp ))s/${NOPROG_S}s cpu_since=$(( (cpu - lcpu) ))/${NOPROG_CPU_TICKS}t progress=${prog:-none}"; continue; }
    printf '%s %s %s %s\n' "$lp" "$lcpu" "$jm" "$lsz" >"$sf"
    (( now - lp >= NOPROG_S )) || continue
    kind=$(key_of "$f" KIND); exp=$(key_of "$f" RESULT_FILE)
    why="no progress for $(( (now - lp) / 60 )) min (no transcript/log growth, no tool call, $(( (cpu - lcpu) / 100 )) s CPU)"
    log "no-progress $nm: $kind lane pid $pid: $why; stopping session pids: $(stop_session "$pid")"
    if [[ -n "$exp" ]] && ! { [[ -f "$exp" ]] && (( $(stat -c %Y "$exp") >= st )) && has_result_line "$exp"; }; then
      mkdir -p "$(dirname "$exp")"
      { timeout_result "$kind" 0 "$nm" | sed '/^$/,$d'
        printf '\nLiveness watchdog: %s lane %s was stopped by lane-supervisor at %s after %s min: %s. No result was written by the lane. Reason: no-progress.\n' "$kind" "$nm" "$(date '+%F %T %Z')" "$(( (now - st) / 60 ))" "$why"; } >"$exp.tmp" && mv -f "$exp.tmp" "$exp"
      log "no-progress $nm: wrote RESULT: INFRA (no-progress) to $exp"
    fi
    printf 'NOPROGRESS_AT=%q\n' "$(date '+%F %T %Z')" >>"$f"; rm -f "$sf"
    act=$(noprog_requeue "$f" "$nm"); local rc=$?
    log "no-progress $nm: $act"
    if (( rc == 0 )); then
      "$NOTIFY" lane-requeued box 0 - "$nm" "liveness: $why; $act" </dev/null >/dev/null 2>&1 9>&- &
    else
      "$NOTIFY" lane-noprogress box 0 - "$nm" "liveness: $kind lane stopped: $why; RESULT: INFRA (no-progress) in ${exp:-?}; $act. Orchestrator decides." </dev/null >/dev/null 2>&1 9>&- &
    fi
  done < <(recent_started)
  find "$LIVE_DIR" -type f -mmin +1440 -delete 2>/dev/null
}
# Stray nx daemons / plugin workers (Phase 0): stopped when older than NX_DAEMON_MAX_AGE and not inside a live lane's
# session or worktree (idle CI worktrees keep them for hours; each holds 0.3-1 GB).
nx_daemon_reaper() {
  local lsids=" " lcwds=" " p pid age sid cwd args n=0 out="" lp pl
  lp=$(lane_pids) || return 0   # lane list unknown: never stop a daemon that may belong to a live lane
  pl=$(timeout "$PROC_TIMEOUT" ps -eo pid=,etimes=,sid=,args= 2>/dev/null) || return 0
  for p in $lp; do lsids+="$(timeout "$PROC_TIMEOUT" ps -o sid= -p "$p" | tr -d ' ') "; lcwds+="$(readlink -f "/proc/$p/cwd" 2>/dev/null) "; done
  while read -r pid age sid args; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    (( age > NX_DAEMON_MAX_AGE )) || continue
    [[ "$lsids" == *" $sid "* ]] && continue
    cwd=$(readlink -f "/proc/$pid/cwd" 2>/dev/null); [[ -n "$cwd" ]] || continue
    local hit=0 c; for c in $lcwds; do [[ "$cwd" == "$c" || "$cwd" == "$c"/* ]] && hit=1; done; (( hit )) && continue
    kill -TERM "$pid" 2>/dev/null && { n=$((n+1)); out+="$pid($cwd) "; }
  done < <(printf '%s\n' "$pl" | grep -E "$NX_DAEMON_RE" | grep -v grep)
  (( n )) && log "nx-reaped: stopped $n idle nx daemon/plugin process(es) outside live lanes: ${out:0:300}"
  return 0
}

# Dependencies (flow fix #5): DEPENDS_ON=repo#N[@merged|@deployed],... waits until each ref is met. State per ref is
# cached in briefs/.gh-state/<repo>-<n> for GH_STATE_TTL s, so a tick makes at most a few gh calls.
# A PR ref is merged when the PR is MERGED; deployed when release-results/<repo>-<n>.md says PASS or PASS-GAPS on
# its merge SHA. An issue ref counts as met (both forms) when the issue is CLOSED (the Orchestrator closes it after
# staging verification). STACK_OK=1 (Orchestrator only) skips the wait. ISSUE=repo#N without DEPENDS_ON: the
# "depends on / blocked by #N" lines of the issue body are parsed once (tools/issue-deps.sh) and used instead.
GH_STATE_TTL="${LANE_SUP_GH_TTL:-120}"
ref_state() { # $1 repo $2 n -> "PR MERGED <sha>" | "PR OPEN -" | "ISSUE CLOSED -" | "ISSUE OPEN -" | "" (unknown)
  local c="$BRIEFS/.gh-state/$1-$2" now j; now=$(date +%s); mkdir -p "$BRIEFS/.gh-state"
  if [[ -f "$c" ]] && (( now - $(stat -c %Y "$c") < GH_STATE_TTL )); then cat "$c"; return; fi
  if j=$(timeout 40 ${FACTORY_LIB}/gh-rest.py ref-state "$1" "$2" 2>/dev/null) && [[ -n "$j" ]]; then :  # REST (24/11: GraphQL budget)
  else [[ -f "$c" ]] && cat "$c"; return; fi
  echo "$j" >"$c.tmp" && mv -f "$c.tmp" "$c"; echo "$j"
}
deps_state() { # $1 DEPENDS_ON $2 STACK_OK -> ready | waiting:<why>
  local d repo n want st kind state sha rf
  [[ -z "$1" || "$2" == 1 ]] && { echo ready; return; }
  for d in ${1//,/ }; do
    repo=${d%%#*}; n=${d#*#}; want=merged; [[ "$n" == *@* ]] && { want=${n#*@}; n=${n%@*}; }
    st=$(ref_state "$repo" "$n"); read -r kind state sha <<<"$st"
    [[ -n "$kind" ]] || { echo "waiting:state of $d unknown (gh)"; return; }
    if [[ "$kind" == ISSUE ]]; then [[ "$state" == CLOSED ]] || { echo "waiting:issue $d is $state"; return; }; continue; fi
    [[ "$state" == MERGED ]] || { echo "waiting:$d is $state (not merged)"; return; }
    if [[ "$want" == deployed ]]; then
      rf="$BRIEFS/release-results/$repo-$n.md"
      # 12/12/2026: batched releases write $repo-batch-<id>.md with a "PRS: repo#n ..." line instead of a per-PR file
      if ! [[ -f "$rf" ]] || ! grep -q "^HEAD: *$sha" "$rf"; then
        rf=$(grep -lE "^PRS:.*(^| )$repo#$n( |\$)" "$BRIEFS"/release-results/"$repo"-batch-*.md 2>/dev/null | xargs -r ls -1t 2>/dev/null | head -1)
        [[ -n "$rf" ]] && sha=$(sed -n 's/^HEAD: *\([0-9a-f]*\).*/\1/p' "$rf" | head -1)
      fi
      [[ -f "$rf" ]] && [[ "$(head -1 "$rf" | tr -d '\r*' | sed -n 's/^RESULT: *\([A-Z-]*\).*/\1/p')" =~ ^PASS(-GAPS)?$ ]] && grep -q "^HEAD: *$sha" "$rf" \
        || { echo "waiting:$d merged ${sha:0:8} but no PASS release result on it yet"; return; }
    fi
  done
  echo ready
}
issue_deps() { # $1 item file $2 ISSUE -> echoes DEPENDS_ON parsed from the issue body (cached per item)
  local c="$Q/.deps/$(basename "$1").deps"; mkdir -p "$Q/.deps"
  [[ -f "$c" ]] && { cat "$c"; return 0; }
  local out; out=$(timeout 20 ${FACTORY_BIN}/issue-deps.sh "$2" 2>/dev/null) || return 1
  echo "$out" >"$c"; echo "$out"
}
mark_wait() { mkdir -p "$Q/.waits"; [[ -f "$Q/.waits/$1" ]] || { date +%s >"$Q/.waits/$1"; echo "$2" >>"$Q/.waits/$1"; }; }
clear_wait() { rm -f "$Q/.waits/$1" 2>/dev/null; return 0; }

# ---------- launch ----------
REVIEW_ALLOWED=(Read Grep Glob Write "Bash(gh pr view:*)" "Bash(gh pr diff:*)" "Bash(cat:*)" "Bash(ls:*)")
REVIEW_DISALLOWED=("Bash(gh api:*)" "Bash(gh pr merge:*)" "Bash(gh pr comment:*)" "Bash(gh pr edit:*)" "Bash(gh pr ready:*)" "Bash(gh issue close:*)" "Bash(git push:*)" "Bash(remote-runner:*)" "mcp__*" "${SECRETS_DENY[@]}")
BUILD_ALLOWED=(Read Grep Glob Edit Write "Write(/${REPOS_DIR}/**/.claude/skills/**)" "Edit(/${REPOS_DIR}/**/.claude/skills/**)" "Write(/${HOME}/.claude/skills/**)" "Edit(/${HOME}/.claude/skills/**)" "Bash(git:*)" "Bash(gh pr create:*)" "Bash(gh pr view:*)" "Bash(gh pr list:*)" "Bash(gh pr comment:*)" "Bash(gh pr edit:*)" "Bash(gh issue view:*)"
 "Bash(npx:*)" "Bash(yarn:*)" "Bash(yarn workspace:*)" "Bash(yarn jest:*)" "Bash(npx jest:*)" "Bash(jest:*)" "Bash(npx nx:*)" "Bash(node:*)" "Bash(node_modules/.bin/jest:*)" "Bash(./node_modules/.bin/jest:*)" "Bash(../../node_modules/.bin/jest:*)" "Bash(bash tools/ci/*)" "Bash(tools/ci/*)" "Bash(sh tools/*)"
 "Bash(bash tools/pq/pq:*)" "Bash(tools/pq/pq:*)" "Bash(bash tools/pq/pq.test.sh:*)" "Bash(bash -n:*)" "Bash(bash packages/twenty-e2e-testing/scripts/*)" "Bash(packages/twenty-e2e-testing/scripts/*)" "Bash(bash scripts/*scenario*)" "Bash(bash ../twenty-e2e-testing/scripts/*)" "Bash(bash ${REPOS_DIR}/core-*/packages/twenty-e2e-testing/scripts/*)" "Bash(${REPOS_DIR}/core-*/packages/twenty-e2e-testing/scripts/*)"
 "Bash(node_modules/.bin/oxfmt:*)" "Bash(node_modules/.bin/tsgo:*)" "Bash(../../node_modules/.bin/oxlint:*)" "Bash(../../node_modules/.bin/tsgo:*)" "Bash(../../node_modules/.bin/oxfmt:*)" "Bash(eslint:*)"
 "Bash(ls:*)" "Bash(cat:*)" "Bash(rg:*)" "Bash(grep:*)" "Bash(find:*)" "Bash(cd:*)" "Bash(sed:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(wc:*)" "Bash(diff:*)" "Bash(mkdir:*)" "Bash(cp:*)" "Bash(mv:*)" "Bash(tee:*)" "Bash(rm:*)" "Bash(chmod:*)"
 "Bash(${FACTORY_BIN}/claude-precheck.sh:*)" "Bash(bash ${FACTORY_BIN}/claude-precheck.sh:*)" "Bash(python3 ${FACTORY_BIN}/claude-precheck.py:*)"
 "Bash(${FACTORY_BIN}/lane-deps-install.sh:*)" "Bash(bash ${FACTORY_BIN}/lane-deps-install.sh:*)")
# Worktree-local scripts/tests (factory lanes, 27/11 fact6 blocked). Build and fix lanes ONLY (owner 27/11/2026);
# appended to BUILD_ALLOWED and FIX_ALLOWED after CI_ALLOWED is derived, so CI lanes stay unchanged.
WORKTREE_SCRIPT_ALLOWED=("Bash(./*)" "Bash(bash ./*)" "Bash(python3 ./*)")
BUILD_DISALLOWED=("Bash(gh api:*)" "Bash(gh pr merge:*)" "Bash(gh pr ready:*)" "Bash(gh issue close:*)" "Bash(git push origin main:*)" "Bash(git push origin dist/2.52:*)" "Bash(git push origin HEAD:main:*)" "Bash(git push origin HEAD:dist/2.52:*)"
 "Bash(git push --force:*)" "Bash(git push -f:*)" "Bash(git push --force-with-lease:*)" "Bash(yarn install:*)" "Bash(npm install:*)" "Bash(npm i:*)" "Bash(yarn add:*)" "Bash(remote-runner:*)" "Bash(python3 ${TMPDIR:-/tmp}:*)" "mcp__*" "${SECRETS_DENY[@]}"
 "Bash(npx oxfmt:*)" "Bash(npx --yes oxfmt:*)" "Bash(npx -y oxfmt:*)" "Bash(npm exec oxfmt:*)" "Bash(npm x oxfmt:*)"
 "Bash(./../*)" "Bash(bash ./../*)" "Bash(python3 ./../*)")  # no escapes out of the worktree via the ./ rules
# Fix: same as build, plus lease-push.sh only (owner, 18/11/2026 11:18 CET:
# "Fix-lanes mogen voortaan lease-pushen op de oude SHA uit de brief").
# Raw git push --force / --force-with-lease stay denied (BUILD_DISALLOWED unchanged).
FIX_ALLOWED=("${BUILD_ALLOWED[@]}"
 "Bash(${FACTORY_BIN}/ci-pg.sh:*)" "Bash(bash ${FACTORY_BIN}/ci-pg.sh:*)"
 "Bash(export CONTROL_DATABASE_URL=postgresql://lunta:lunta@127.0.0.1:*)" "Bash(export MONITOR_IT_PG_ADMIN_URL=postgresql://lunta:lunta@127.0.0.1:*)"  # throwaway local PG only (16/12 cloud#141)
 "Bash(${FACTORY_BIN}/lease-push.sh:*)" "Bash(bash ${FACTORY_BIN}/lease-push.sh:*)"
 "Bash(${FACTORY_BIN}/lane-deps-install.sh:*)" "Bash(bash ${FACTORY_BIN}/lane-deps-install.sh:*)")
# 18/11 14:58: a fix/rebase lane whose worktree has no node_modules installs them through lane-deps-install.sh (pinned
# yarn install --immutable via core-ci-install.sh / plat-ci-install.sh) instead of ending BLOCKED. Raw yarn install stays denied.
FIX_DISALLOWED=("${BUILD_DISALLOWED[@]}")
# CI: Local CI on an approved head. May rebase + --force-with-lease against that SHA only (via ci-rebase-push.sh)
# and may yarn install in its own worktree. core runs only via remote-core-ci.sh and platform only via
# remote-plat-ci.sh (remote-runner lunta-ci); no local core or platform CI in lanes (owner 18/11). Packs CI stays local.
# Never merges, never deploys, never pushes to main / dist/2.52.
CI_ALLOWED=("${BUILD_ALLOWED[@]}"
 "Bash(yarn install:*)"
 "Bash(${FACTORY_BIN}/ci-pg.sh:*)" "Bash(bash ${FACTORY_BIN}/ci-pg.sh:*)"  # throwaway local Postgres for cloud integration suites (Orchestrator 14/12/2026, cloud#111)
 "Bash(export CONTROL_DATABASE_URL=postgresql://lunta:lunta@127.0.0.1:*)" "Bash(export MONITOR_IT_PG_ADMIN_URL=postgresql://lunta:lunta@127.0.0.1:*)"  # throwaway local PG only (16/12 cloud#141)
 "Bash(${FACTORY_BIN}/ci-rebase-push.sh:*)" "Bash(bash ${FACTORY_BIN}/ci-rebase-push.sh:*)"
 "Bash(${FACTORY_BIN}/remote-core-ci.sh:*)" "Bash(bash ${FACTORY_BIN}/remote-core-ci.sh:*)"
 "Bash(${FACTORY_BIN}/remote-plat-ci.sh:*)" "Bash(bash ${FACTORY_BIN}/remote-plat-ci.sh:*)"
 "Bash(${FACTORY_BIN}/core-ci-install.sh:*)" "Bash(bash ${FACTORY_BIN}/core-ci-install.sh:*)"
 "Bash(${FACTORY_BIN}/cloud-ci-install.sh:*)" "Bash(bash ${FACTORY_BIN}/cloud-ci-install.sh:*)"
 "Bash(${FACTORY_BIN}/run-packs-ci.sh:*)" "Bash(bash ${FACTORY_BIN}/run-packs-ci.sh:*)"
 "Bash(${TMPDIR:-/tmp}/lci/core/compare.sh:*)" "Bash(bash ${TMPDIR:-/tmp}/lci/core/compare.sh:*)"
 "Bash(node .yarn/releases/yarn-4.18.1.cjs:*)" "Bash(.yarn/releases/yarn-4.18.1.cjs:*)"
 "Bash(./node_modules/.bin/astro:*)" "Bash(node_modules/.bin/astro:*)" "Bash(npx astro:*)"  # lunta-site CI (Orchestrator 17/12/2026, site#14)
 "Bash(free:*)" "Bash(df:*)" "Bash(awk:*)" "Bash(sleep:*)" "Bash(date:*)")
CI_DISALLOWED=("Bash(gh api:*)" "Bash(gh pr merge:*)" "Bash(gh pr ready:*)" "Bash(gh issue close:*)"
 "Bash(git push origin main:*)" "Bash(git push origin dist/2.52:*)" "Bash(git push origin HEAD:main:*)" "Bash(git push origin HEAD:dist/2.52:*)"
 "Bash(git push --force:*)" "Bash(git push -f:*)" "Bash(git push --force-with-lease:*)" "Bash(npm install:*)" "Bash(npm i:*)" "Bash(yarn add:*)"
 "Bash(remote-runner:*)" "Bash(python3 ${TMPDIR:-/tmp}:*)" "mcp__*" "${SECRETS_DENY[@]}"
 "Bash(npx oxfmt:*)" "Bash(npx --yes oxfmt:*)" "Bash(npx -y oxfmt:*)" "Bash(npm exec oxfmt:*)" "Bash(npm x oxfmt:*)"
 "Bash(${TMPDIR:-/tmp}/lci/run-plat-ci.sh:*)" "Bash(bash ${TMPDIR:-/tmp}/lci/run-plat-ci.sh:*)"
 "Bash(${FACTORY_BIN}/plat-ci-install.sh:*)" "Bash(bash ${FACTORY_BIN}/plat-ci-install.sh:*)")
BUILD_ALLOWED+=("${WORKTREE_SCRIPT_ALLOWED[@]}")
FIX_ALLOWED+=("${WORKTREE_SCRIPT_ALLOWED[@]}")
# Build/fix lanes on cloud integration suites may also start/stop the throwaway local Postgres (127.0.0.1, trust, ${TMPDIR:-/tmp})
# (Orchestrator executor 15/12/2026 02:0x, cloud#115 build BLOCKED because ci-pg.sh was CI-only).
CI_PG_ALLOWED=("Bash(${FACTORY_BIN}/ci-pg.sh:*)" "Bash(bash ${FACTORY_BIN}/ci-pg.sh:*)")
BUILD_ALLOWED+=("${CI_PG_ALLOWED[@]}")
FIX_ALLOWED+=("${CI_PG_ALLOWED[@]}")
# Release: staging deploy + smoke after a merge. remote-runner and app tooling only through the wrappers.
# Never merges, never production, never other remote-runner projects.
RELEASE_ALLOWED=(Read Grep Glob Edit Write
 "Bash(git:*)"
 "Bash(gh pr view:*)" "Bash(gh pr list:*)" "Bash(gh pr comment:*)" "Bash(gh issue view:*)" "Bash(gh issue comment:*)" "Bash(gh issue create:*)" "Bash(gh issue list:*)"
 "Bash(${FACTORY_BIN}/staging-remote-runner.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-remote-runner.sh:*)"
 "Bash(${FACTORY_BIN}/staging-app.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-app.sh:*)"
 "Bash(${FACTORY_BIN}/staging-ro-sql.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-ro-sql.sh:*)"
 "Bash(${FACTORY_BIN}/staging-sent-mail.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-sent-mail.sh:*)"
 "Bash(${FACTORY_BIN}/staging-admin-api.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-admin-api.sh:*)"
 "Bash(${FACTORY_BIN}/staging-member-api.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-member-api.sh:*)"
 "Bash(${FACTORY_BIN}/staging-scope-policy.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-scope-policy.sh:*)"
 "Bash(${FACTORY_BIN}/staging-login-check.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-login-check.sh:*)"
 "Bash(${FACTORY_BIN}/staging-reseed.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-reseed.sh:*)"
 "Bash(${FACTORY_BIN}/staging-collector-post.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-collector-post.sh:*)"
 "Bash(python3 ${TMPDIR:-/tmp}/mint_ui_login_urls.py:*)" "Bash(python3 ${TMPDIR:-/tmp}/demo_seed.py:*)" "Bash(python3 ${TMPDIR:-/tmp}/lci/app_snapshot.py:*)"
 "Bash(python3 ${TMPDIR:-/tmp}/staging_live_checks.py:*)" "Bash(python3 ${TMPDIR:-/tmp}/qa633/*)" "Bash(python3 ${TMPDIR:-/tmp}/apply-*)"
 "Bash(curl:*)" "Bash(sleep:*)" "Bash(date:*)" "Bash(awk:*)" "Bash(free:*)" "Bash(df:*)"
 "Bash(ls:*)" "Bash(cat:*)" "Bash(rg:*)" "Bash(grep:*)" "Bash(find:*)" "Bash(cd:*)" "Bash(sed:*)" "Bash(head:*)" "Bash(tail:*)" "Bash(wc:*)" "Bash(diff:*)" "Bash(mkdir:*)" "Bash(cp:*)" "Bash(mv:*)" "Bash(tee:*)" "Bash(rm:*)" "Bash(chmod:*)"
 "Bash(node:*)" "Bash(npx:*)" "Bash(yarn:*)" "Bash(python3:*)")
RELEASE_DISALLOWED=("Bash(gh api:*)" "Bash(gh pr merge:*)" "Bash(gh pr ready:*)" "Bash(gh issue close:*)"
 "Bash(git push:*)" "Bash(git push --force:*)" "Bash(git push -f:*)" "Bash(git push --force-with-lease:*)"
 "Bash(remote-runner:*)" "Bash(yarn add:*)" "Bash(npm install:*)" "Bash(npm i:*)" "mcp__*"
 "Read(/${FACTORY_BIN}/.staging-ro-db.env)" "Edit(/${FACTORY_BIN}/.staging-ro-db.env)" "Bash(cat ${FACTORY_BIN}/.staging-ro-db.env:*)"
 "Read(/${FACTORY_BIN}/.staging-admin.env)" "Edit(/${FACTORY_BIN}/.staging-admin.env)" "Bash(cat ${FACTORY_BIN}/.staging-admin.env:*)"
 "Read(/${FACTORY_BIN}/.staging-member.env)" "Edit(/${FACTORY_BIN}/.staging-member.env)" "Bash(cat ${FACTORY_BIN}/.staging-member.env:*)"
 "Read(/${FACTORY_BIN}/.staging-ops.env)" "Edit(/${FACTORY_BIN}/.staging-ops.env)" "Bash(cat ${FACTORY_BIN}/.staging-ops.env:*)"
 "Read(/${FACTORY_BIN}/.mcp-991-keys/**)" "Bash(cat ${FACTORY_BIN}/.mcp-991-keys:*)" "Read(/${BRIEFS_DIR}/r12-pilot-logins.txt)" "Bash(cat ${BRIEFS_DIR}/r12-pilot-logins.txt:*)"
 "${SECRETS_DENY[@]}")

start_item() { # validated item in I_*, engine in ENG (claude|codex); echoes pid or empty
  local prompt pid allowed_n disallowed_n
  case "$I_TOOLS" in
    review)
      prompt="Read $I_BRIEF FIRST, in full, and do exactly that. Load skill lunta-senior-ui first for any UI work or UI review. Review-only, diff-only; write only the report file named in the brief."
      ;;
    ci)
      prompt="Read $I_BRIEF FIRST, in full, and do exactly that. This is a Local CI lane. Never merge, never run gh pr merge or gh pr ready, never push to main or dist/2.52, never deploy to staging or production. Run CI only through ${FACTORY_BIN}/remote-core-ci.sh or ${FACTORY_BIN}/remote-plat-ci.sh, which contact the remote-runner lunta-ci runners; that is required and is not a deploy. Never call the remote-runner CLI yourself. Force-with-lease only against the approved SHA named in the brief, and only via ${FACTORY_BIN}/ci-rebase-push.sh when a rebase is needed and range-diff is all '='. Never print secrets, keys, passwords or DB URLs. English only. Node 26 first on PATH. Never create, edit, symlink or replace anything in node_modules/.bin and never npx/npm-exec a repo tool such as oxfmt (fork-bomb risk; the precheck fails on such shims); missing binaries mean missing dependencies (install script from the brief, else BLOCKED)."
      ;;
    release)
      prompt="Read $I_BRIEF FIRST, in full, and do exactly that. This is a staging release lane after a merge. Never merge, never run gh pr merge. Deploy only to remote-runner project staging 2e2fa7b3-4be3-4fe1-8d82-9bb93d645222 environment staging 955e7779-6a02-41d0-90aa-34b8713c0901 (synthetic workspace 00000000-0000-0000-0000-000000000000) using ${FACTORY_BIN}/staging-remote-runner.sh and ${FACTORY_BIN}/staging-app.sh. Log in for smoke checks with ${FACTORY_BIN}/staging-login-check.sh (synthetic qa-bot@example.com; api, ui or all) and, when synthetic data is missing or broken, reseed with ${FACTORY_BIN}/staging-reseed.sh run (00000000-0000-0000-0000-000000000000 only, idempotent). If something cannot be verified on staging, say so: RESULT: PASS-GAPS with a 'Not verifiable on staging:' line is a valid outcome. Never touch production 66d506b9 or other remote-runner projects (E invoicer, Lammer). Never print secrets, keys, passwords or DB URLs. Never touch reserved quote a21eb1c2 or Helix cd13af4c. Never delete staging records this lane did not create. English only."
      ;;
    fix)
      prompt="Read $I_BRIEF FIRST, in full, and do exactly that. Load skill lunta-senior-ui first for any UI work or UI review. Work only in $I_CWD (branch $I_BRANCH). Run ${FACTORY_BIN}/claude-precheck.sh --base $I_BASE until RESULT: PASS and paste the full output in the report named in the brief under ## Precheck. Do not run a full-repo or full-package typecheck (tsgo/tsc over all of twenty-server, or nx typecheck) or a full test suite locally; run only targeted checks on the files or packages you changed. The full typecheck and full tests run in core CI on remote-runner or platform CI. Force-push only via ${FACTORY_BIN}/lease-push.sh with the exact old SHA named in the brief, one attempt only: if it refuses (lease mismatch or anything else), do not retry, do not re-fetch a new SHA; write RESULT: BLOCKED and stop. Never any other branch, never main or dist/*. Never merge, deploy, or touch remote-runner. No Co-authored-by or AI trailer, no AI attribution in the PR body. Never print secrets. Node 26 first on PATH. If $I_CWD has no node_modules (or a precheck/spec run fails only because dependencies are missing), run ${FACTORY_BIN}/lane-deps-install.sh $I_CWD once (pinned yarn install --immutable) and continue; do not end BLOCKED for missing dependencies unless that script fails. Never create, edit or symlink anything in node_modules/.bin and never npx an unpinned tool."
      ;;
    *)
      prompt="Read $I_BRIEF FIRST, in full, and do exactly that. Load skill lunta-senior-ui first for any UI work or UI review. Work only in $I_CWD (branch $I_BRANCH). Run ${FACTORY_BIN}/claude-precheck.sh --base $I_BASE until RESULT: PASS and paste the full output in the report named in the brief under ## Precheck. Do not run a full-repo or full-package typecheck (tsgo/tsc over all of twenty-server, or nx typecheck) or a full test suite locally; run only targeted checks on the files or packages you changed. The full typecheck and full tests run in core CI on remote-runner or platform CI. Normal push only; never force-push, merge, deploy, or touch remote-runner. No Co-authored-by or AI trailer, no AI attribution in the PR body. Never print secrets. Node 26 first on PATH. Never create, edit, symlink or replace anything in node_modules/.bin and never npx/npm-exec a repo tool such as oxfmt (fork-bomb risk; the precheck fails on such shims); missing binaries mean missing dependencies (install script from the brief, else BLOCKED)."
      ;;
  esac
  if [[ "$I_STAGING_DIAG" == 1 ]]; then
    prompt="${prompt} Staging diagnosis/data exception: you may use only ${FACTORY_BIN}/staging-ro-sql.sh, ${FACTORY_BIN}/staging-admin-api.sh, ${FACTORY_BIN}/staging-member-api.sh, ${FACTORY_BIN}/staging-login-check.sh, ${FACTORY_BIN}/staging-reseed.sh and ${FACTORY_BIN}/staging-collector-post.sh (synthetic web-tracking events to the staging collector) on synthetic workspace 00000000-0000-0000-0000-000000000000, as the brief and QA-RELEASE-RULES.md describe. Never raw remote-runner, never staging-remote-runner.sh, never staging-app.sh, never staging-scope-policy.sh, never production or other remote-runner projects. Never read or print staging env files. Clean up any synthetic quotes you create."
    [[ "$I_BROWSER" == 1 ]] && prompt="${prompt} BROWSER=1 exception: in addition to that list you may and must use ${FACTORY_BIN}/staging-browser.sh (staging-only headless browser on synthetic workspace 00000000-0000-0000-0000-000000000000; it reads its own credentials) for every browser or UI step in the brief, and save screenshots where the brief says. Also allowed for BROWSER=1 lanes: python3 ${FACTORY_BIN}/staging-console.py (check | shot <path> <out.png> [--width N] | text <path>; staging operator console as the read-only QA staff user; never print its login file) and curl -sS https://lunta-signup-staging.up.remote-runner.app/... (staging signup service, GET and anonymous checks only)."
  fi
  # 12/12/2026 (Orchestrator): release lanes with BROWSER=1 (queue-release.sh default) may run the staging headless browser for UI smoke
  [[ "$I_TOOLS" == release && "$I_BROWSER" == 1 ]] && prompt="${prompt} BROWSER=1: for every browser or UI step in the brief you may and must use ${FACTORY_BIN}/staging-browser.sh (staging-only headless browser on synthetic workspace 00000000-0000-0000-0000-000000000000; it reads its own credentials), one browser session at a time, and save screenshots where the brief says."
  local lim=${I_MAX_MIN:-${KIND_MAX_MIN[$I_KIND]}} contract
  case "$I_KIND" in
    review)  contract="RESULT: DONE (or BLOCKED if you could not review), VERDICT: APPROVE or FIXES or UNCLEAR, HEAD: <full 40-char head SHA you reviewed>, NEXT: ci or fix or orchestrator" ;;
    ci)      contract="RESULT: PASS or FAIL or INFRA or BLOCKED, HEAD: <full 40-char SHA CI ran on>, NEXT: merge or fix or orchestrator; after a rebase also REBASED_FROM: <approved SHA> and RANGE_DIFF: equal" ;;
    release) contract="RESULT: PASS or PASS-GAPS or FAIL or BLOCKED or INFRA, HEAD: <merge SHA>, NEXT: none or triage or orchestrator" ;;
    fix)     contract="RESULT: PASS or BLOCKED or FAIL, HEAD: <full 40-char SHA now on the remote branch, or ->, NEXT: review or orchestrator" ;;
    *)       contract="RESULT: PASS or BLOCKED or FAIL, HEAD: <full 40-char SHA you pushed, or ->, NEXT: review or orchestrator; add PR: <url> when you opened or updated a PR" ;;
  esac
  prompt="$prompt STANDING RULE (owner 27/11/2026, binding): never write migration, conversion, backfill, legacy-format, compatibility or fallback-for-old-record code for old quotes or other old records (nothing is in production); delete such code instead, and flag old staging records that error so the Orchestrator can delete them. Upstream Twenty code stays untouched."
  # Rights check for every feature (owner 30/11/2026; QA-RELEASE-RULES.md rule 10).
  case "$I_TOOLS" in
    review)  prompt="$prompt RIGHTS CHECK (binding, QA-RELEASE-RULES.md rule 10): when the PR adds or changes an object, field, route, MCP tool or screen, check that it names those objects in a '## Rights' section, sets default role permissions for them, applies the existing record scope where the object has an owner, business unit or parent opportunity, reads user data with the caller's token (never a workspace key or app token), hides UI actions the role lacks, and has member-versus-admin tests (read, create, update, delete, one hidden field). A missing item is a blocking finding (VERDICT: FIXES). SECURITY REVIEW (binding, ${FACTORY_ROOT}/templates/review-brief.md, Security PR Review): inspect surrounding code as needed but report only vulnerabilities introduced or exposed by this diff, with >80% exploitability confidence and a concrete attack path (do not flag framework auto-escaping, parameterized ORM queries, theoretical DoS, or pre-existing untouched code). If the diff touches auth, guards, permissions, tenant/workspace scoping, billing, raw SQL/migrations, or webhooks, run a deeper differential pass (caller blast-radius, git blame regression check, and devil's-advocate FP verification). SECURITY SKILLS (binding): do not use the Skill tool for this; read the security files from disk with the Read tool, in full (not only the beginning of each file). Always read ${FACTORY_ROOT}/templates/review-brief.md (Security PR Review rubric) and the security-review skill where installed: ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/security-review/SKILL.md, ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/security-review/SPEC.md, and the files in ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/security-review/references/, ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/security-review/languages/ and ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/security-review/infrastructure/ that match the languages and topics in this diff (list those folders with ls, then read each matching file in full). If the diff touches auth, guards, permissions, tenant/workspace scoping, billing, raw SQL/migrations, or webhooks, also read in full the differential-review skill: ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/differential-review/SKILL.md, ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/differential-review/methodology.md, ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/differential-review/patterns.md, ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/differential-review/adversarial.md and ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/differential-review/reporting.md; and the fp-check skill: ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/fp-check/SKILL.md plus every file in ${FACTORY_REVIEW_SKILLS_DIR:-$HOME/.claude/skills}/fp-check/references/. Follow what these files say, within the diff-scoped rules above. In the report, add one line 'Security skills:' naming the review template and each skill file you actually read, by path; if a named file is not installed or could not be read, say so on that line and apply the rubric in the brief." ;;
    release) prompt="$prompt RIGHTS CHECK (binding, QA-RELEASE-RULES.md rule 10, checklist C3): for every new or changed object, route or screen in the batch, verify on staging as qa-lane-member versus qa-lane-admin: object rights (read, create, update, delete), one hidden field (API, UI and PDF/export) and record scope where the object is scoped, and write one 'Rights:' line per object in the result file. A rights leak is FAIL." ;;
    ci) ;;
    *)       prompt="$prompt RIGHTS CHECK (binding, QA-RELEASE-RULES.md rule 10): if you add or change an object, field, route, MCP tool or screen, list the objects in a '## Rights' section of your report and PR body, set default role permissions for them, apply the existing record scope (the opportunity scope mechanism, no new framework) where the object has an owner, business unit or parent opportunity, read user data with the caller's token (never a workspace key or app token), hide UI actions the role lacks, and add member-versus-admin tests (read, create, update, delete, one hidden field). Otherwise write 'Rights: no object, route or screen change'." ;;
  esac
  prompt="$prompt DONE CONTRACT: your result file is $I_RESULT_FILE (if the brief names another report, write that too). Its first lines must be exactly: $contract (one KEY: value per line, nothing before them; details below). Write the result file last, then exit. No background waits, no pgrep -f loops, no polling loops; run long scripts in the foreground in a single Bash call with a long timeout. There is no time limit: finish every step of the brief."
  mkdir -p "$(dirname "$I_RESULT_FILE")" 2>/dev/null
  : >"$I_LOG"
  if [[ "${ENG:-claude}" == codex ]]; then
    prompt="$prompt$(cx_prompt_note "$I_KIND")"
    pid=$(
      source "$PRELUDE" --model "$I_MODEL" || exit 2
      cd "$I_CWD" || exit 2
      export LANE_GUARD_KIND="$I_KIND" PATH="$CX_GUARD_BIN:$PATH"
      profile=$(cx_profile_for "$I_KIND" "$I_STAGING_DIAG" "$I_BROWSER")
      native=$(cx_native) || exit 2
      # argv0 "codex" (native binary, not the node launcher) so the lane shows up as `codex exec -p factory-lane ...`.
      # allow_login_shell=false: a login shell resets PATH (guard dir and Node 26 would be lost; 28/11 dry run saw Node 24).
      setsid nohup bash -c 'exec -a codex "$0" "$@"' "$native" exec -p factory-lane -c "default_permissions=$profile" \
        -m "$(cx_model "$I_MODEL")" -c "model_reasoning_effort=$(cx_effort "$I_MODEL")" -c allow_login_shell=false --color never --skip-git-repo-check "$prompt" \
        >>"$I_LOG" 2>&1 </dev/null 9>&- &
      echo $!
    )
    echo "$pid"; return
  fi
  pid=$(
    # shellcheck source=${FACTORY_LIB}/claude-lane-prelude.sh
    source "$PRELUDE" --model "$I_MODEL" || exit 2
    export CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0
    # long CI/release scripts run in the foreground (no background waits): allow one Bash call up to the wall clock
    export BASH_DEFAULT_TIMEOUT_MS=600000 BASH_MAX_TIMEOUT_MS=21600000
    cd "$I_CWD" || exit 2
    lunta_sync_claude_skills "$I_CWD" || true
    # DOWNLOAD=1: read-only curl GET downloads (music, fonts, public assets); upload/POST flags denied (Orchestrator 14/12/2026, lunta-site#1 launch video)
    [[ "$I_DOWNLOAD" == 1 ]] && BUILD_ALLOWED+=("Bash(curl -fsSL:*)" "Bash(curl -sSL:*)" "Bash(curl -sS:*)" "Bash(curl -L:*)" "Bash(curl -I:*)" "Bash(curl -fsSI:*)") && BUILD_DISALLOWED+=("Bash(curl:*--data*)" "Bash(curl:* -d *)" "Bash(curl:* -F *)" "Bash(curl:*--form*)" "Bash(curl:* -T *)" "Bash(curl:*--upload*)" "Bash(curl:* -X *)" "Bash(curl:*--request*)" "Bash(curl:*--json*)")
    [[ "$I_WEB" == 1 ]] && BUILD_ALLOWED+=(WebFetch WebSearch)  # WEB=1: public web research (owner 23/11)
    # BROWSER=1: the staging-only headless browser helper (PLAT-1213) plus its screenshot folder; it reads its own credentials
    [[ "$I_BROWSER" == 1 ]] && BUILD_ALLOWED+=("Bash(${FACTORY_BIN}/staging-browser.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-browser.sh:*)" "Read(/${BRIEFS_DIR}/results/screenshots/**)" "Bash(python3 ${FACTORY_BIN}/staging-console.py:*)" "Bash(curl -sS https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -i https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -X POST https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -i -X POST https://lunta-signup-staging.up.remote-runner.app:*)")
    [[ "$I_BROWSER" == 1 && "$I_TOOLS" == release ]] && RELEASE_ALLOWED+=("Bash(${FACTORY_BIN}/staging-browser.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-browser.sh:*)" "Bash(python3 ${FACTORY_BIN}/staging-console.py:*)" "Bash(curl -sS https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -i https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -X POST https://lunta-signup-staging.up.remote-runner.app:*)" "Bash(curl -sS -i -X POST https://lunta-signup-staging.up.remote-runner.app:*)")
    case "$I_TOOLS" in
      review)
        setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" \
          --allowedTools "${REVIEW_ALLOWED[@]}" --disallowedTools "${REVIEW_DISALLOWED[@]}" \
          >>"$I_LOG" 2>&1 </dev/null 9>&- &
        ;;
      ci)
        setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" --add-dir ${FACTORY_BIN} --add-dir ${TMPDIR:-/tmp} \
          --allowedTools "${CI_ALLOWED[@]}" --disallowedTools "${CI_DISALLOWED[@]}" \
          >>"$I_LOG" 2>&1 </dev/null 9>&- &
        ;;
      release)
        setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" --add-dir ${FACTORY_BIN} --add-dir ${TMPDIR:-/tmp} \
          --allowedTools "${RELEASE_ALLOWED[@]}" --disallowedTools "${RELEASE_DISALLOWED[@]}" \
          >>"$I_LOG" 2>&1 </dev/null 9>&- &
        ;;
      fix)
        setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" --add-dir ${FACTORY_BIN} \
          --allowedTools "${FIX_ALLOWED[@]}" --disallowedTools "${FIX_DISALLOWED[@]}" \
          >>"$I_LOG" 2>&1 </dev/null 9>&- &
        ;;
      *)
        if [[ "$I_STAGING_DIAG" == 1 ]]; then
          setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" --add-dir ${FACTORY_BIN} --add-dir ${TMPDIR:-/tmp} \
            --allowedTools "${BUILD_ALLOWED[@]}" \
              "Bash(${FACTORY_BIN}/staging-ro-sql.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-ro-sql.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-sent-mail.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-sent-mail.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-admin-api.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-admin-api.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-member-api.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-member-api.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-login-check.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-login-check.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-reseed.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-reseed.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-collector-post.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-collector-post.sh:*)" \
              "Bash(sleep:*)" "Bash(date:*)" \
            --disallowedTools "${BUILD_DISALLOWED[@]}" \
              "Read(/${FACTORY_BIN}/.staging-ro-db.env)" "Edit(/${FACTORY_BIN}/.staging-ro-db.env)" "Bash(cat ${FACTORY_BIN}/.staging-ro-db.env:*)" \
              "Read(/${FACTORY_BIN}/.staging-admin.env)" "Edit(/${FACTORY_BIN}/.staging-admin.env)" "Bash(cat ${FACTORY_BIN}/.staging-admin.env:*)" \
              "Read(/${FACTORY_BIN}/.staging-member.env)" "Edit(/${FACTORY_BIN}/.staging-member.env)" "Bash(cat ${FACTORY_BIN}/.staging-member.env:*)" \
              "Read(/${FACTORY_BIN}/.staging-ops.env)" "Edit(/${FACTORY_BIN}/.staging-ops.env)" "Bash(cat ${FACTORY_BIN}/.staging-ops.env:*)" \
              "Bash(${FACTORY_BIN}/staging-remote-runner.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-remote-runner.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-app.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-app.sh:*)" \
              "Bash(${FACTORY_BIN}/staging-scope-policy.sh:*)" "Bash(bash ${FACTORY_BIN}/staging-scope-policy.sh:*)" \
            >>"$I_LOG" 2>&1 </dev/null 9>&- &
        else
          setsid nohup claude --model "$MODEL" -p "$prompt" --permission-mode acceptEdits --add-dir "$BRIEFS" \
            --allowedTools "${BUILD_ALLOWED[@]}" --disallowedTools "${BUILD_DISALLOWED[@]}" \
            >>"$I_LOG" 2>&1 </dev/null 9>&- &
        fi
        ;;
    esac
    echo $!
  )
  echo "$pid"
}

move_item() { # $1=file $2=dir; appends trailing lines from stdin
  local dest="$2/$(basename "$1").$(date +%Y%m%d-%H%M%S)"
  { cat "$1"; echo; cat; } >"$dest" && rm -f "$1"
  echo "$dest"
}

# gate state for stall alerts (lane-events: a hold over 15 min notifies)
gate_state() { # $1 state key; writes "<key> <since>" to $Q/.gate on change
  local cur; cur=$(cut -d' ' -f1 "$Q/.gate" 2>/dev/null)
  [[ "$cur" == "$1" ]] || echo "$1 $(date +%s)" >"$Q/.gate"
}

# ---------- one tick ----------
LAST_STATE=""; TICKN=0
# ---- one PR, one lane (18/11 14:58, core#188 CI ran on the old head in the rebase lane's worktree)
# pr_slug: the PR key in an item name (20-core188-ci, 18-core188-rb-after-195, 20-pr848-r2-review -> core188 / pr848).
pr_slug() { [[ "$1" =~ -(core|packs|cloud|pr|plat)([0-9]+)(-|\.|$) ]] || return 1; local r=${BASH_REMATCH[1]}; [[ $r == plat ]] && r=pr; echo "$r${BASH_REMATCH[2]}"; }
# live_browser_lanes: live started lanes with BROWSER=1 (started items keep their KEY=VALUE lines; see move_item)
live_browser_lanes() { local f n=0; while IFS= read -r f; do lane_alive "$f" && [[ "${IK[BROWSER]:-}" == 1 ]] && n=$((n+1)); done < <(recent_started); echo "$n"; }
live_slugs() { local f; while IFS= read -r f; do lane_alive "$f" && pr_slug "${f##*/}"; done < <(recent_started); return 0; }
# drop_superseded: a queued ci/review item (no AFTER=) for PR X is moved to rejected/ ("superseded: ...") when a fix or
# build lane for X was queued or started after it: that lane will push a new head, so the ci/review would test the old one.
drop_superseded() {
  local f g k kind st t gt reason
  shopt -s nullglob
  for f in "$Q"/*.lane; do
    kind=$(sed -n 's/^KIND=//p' "$f" | tail -1); [[ "$kind" == ci || "$kind" == review ]] || continue
    grep -q '^AFTER=.' "$f" && continue
    k=$(pr_slug "$(basename "$f")") || continue
    t=$(stat -c %Y "$f"); reason=""
    for g in "$Q"/*.lane; do
      [[ "$g" == "$f" ]] && continue
      [[ "$(pr_slug "$(basename "$g")")" == "$k" ]] || continue
      [[ "$(sed -n 's/^KIND=//p' "$g" | tail -1)" =~ ^(fix|build)$ ]] || continue
      (( $(stat -c %Y "$g") >= t )) && { reason="queued $(basename "$g")"; break; }
    done
    if [[ -z "$reason" ]]; then
      while IFS= read -r g; do   # only recent items can have a live lane (FACT-16: never walk all of started/)
        lane_alive "$g" || continue   # builtins first (FACT-17); keys in IK
        [[ "${IK[KIND]:-}" =~ ^(fix|build)$ ]] || continue
        [[ "$(pr_slug "${g##*/}")" == "$k" ]] || continue
        gt=${IK[STARTED_AT]:-}; gt=$(date -d "${gt//\\/}" +%s 2>/dev/null) || continue
        (( gt >= t )) && { reason="live $(basename "$g")"; break; }
      done < <(recent_started)
    fi
    [[ -n "$reason" ]] || continue
    st=$(printf 'REJECTED_AT=%s\nREJECTED_REASON=%q\n' "$(date '+%F %T %Z')" "superseded: a fix/rebase lane for the same PR came later ($reason); this $kind item was for the old head" | move_item "$f" "$REJECTED")
    log "superseded $(basename "$f"): $reason -> $st"
  done
  shopt -u nullglob
}

# ---- oxfmt reaper + memory guard (always auto; 18/11/2026 after three oxfmt-shim OOMs at 12:13, 12:30, 14:58)
# A package-runner oxfmt (npx oxfmt / npm exec oxfmt / npx-cli.js ... oxfmt) process older than OXFMT_MAX_AGE s, or ALL of
# them when more than OXFMT_MAX_N run at once, is stopped with its descendants (never its lane: only the matched pids
# and their children). Event oxfmt-reaped. Memory below MEM_LOW_MB -> event mem-low with the top 5 process groups by
# RSS, at most every MEM_LOW_EVERY s while it stays low.
OXFMT_MAX_AGE="${LANE_SUP_OXFMT_MAX_AGE:-600}"; OXFMT_MAX_N="${LANE_SUP_OXFMT_MAX_N:-20}"
OXFMT_RE="${LANE_SUP_OXFMT_RE:-(^|[[:space:]/])(npx|npx-cli\.js|npm(-cli\.js)? (exec|x))( [^ ]*)* (-y |--yes )?oxfmt(@[^ ]*)?( |$)}"
MEM_LOW_MB="${LANE_SUP_MEM_LOW_MB:-2000}"; MEM_LOW_EVERY=300; LAST_MEMLOW=0
descendants() { timeout "$PROC_TIMEOUT" ps -eo pid=,ppid= | awk -v r="$1" '{c[$2]=c[$2]" "$1} END{q=r; while(q!=""){split(q,a," "); q=""; for(i in a){print a[i]; q=q" "c[a[i]]}}}' | sort -u; }
oxfmt_reaper() {
  local lines n old pids p all why cnt=0
  lines=$(timeout "$PROC_TIMEOUT" ps -eo pid=,etimes=,args= 2>/dev/null | awk '{pid=$1; et=$2; $1=""; $2=""; sub(/^  /,""); print pid"\t"et"\t"$0}' \
    | grep -vE $'\t(claude|codex|grep|pgrep|ps) ' | grep -E "$OXFMT_RE")
  [[ -n "$lines" ]] || return 0
  n=$(printf '%s\n' "$lines" | wc -l)
  if (( n > OXFMT_MAX_N )); then pids=$(printf '%s\n' "$lines" | cut -f1); why="$n concurrent package-runner oxfmt processes (> $OXFMT_MAX_N)"
  else pids=$(printf '%s\n' "$lines" | awk -F'\t' -v m="$OXFMT_MAX_AGE" '$2>m{print $1}'); why="package-runner oxfmt older than $((OXFMT_MAX_AGE/60)) min"; fi
  [[ -n "$pids" ]] || return 0
  all=$(for p in $pids; do descendants "$p"; done | sort -u | tr '\n' ' ')
  for p in $all; do kill -TERM "$p" 2>/dev/null && cnt=$((cnt+1)); done
  sleep 2; for p in $all; do kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null; done
  log "oxfmt-reaped: $why; stopped $cnt pid(s): ${all:0:300}; sample: $(printf '%s\n' "$lines" | head -2 | cut -f3 | cut -c1-160 | tr '\n' ';')"
  "$NOTIFY" oxfmt-reaped box 0 "$(date +%s)" oxfmt "$why: stopped $cnt process(es) and their children (lanes untouched). Sample: $(printf '%s\n' "$lines" | head -1 | cut -f3 | cut -c1-200). Check node_modules/.bin shims: tools/shim-guard.sh --scan" </dev/null >/dev/null 2>&1 9>&- &
}
mem_guard() {
  local mem now top
  mem=$(avail_mb); [[ "$mem" =~ ^[0-9]+$ ]] || return 0
  (( mem < MEM_LOW_MB )) || return 0
  now=$(date +%s); (( now - LAST_MEMLOW >= MEM_LOW_EVERY )) || return 0
  LAST_MEMLOW=$now
  top=$(timeout "$PROC_TIMEOUT" ps -eo pgid=,rss=,args= 2>/dev/null | awk '{g=$1; r[g]+=$2; n[g]++; if(!(g in c)){$1="";$2=""; c[g]=substr($0,3,70)}} END{for(g in r) printf "%d\tpgid %s: %d MB in %d procs (%s)\n", r[g], g, r[g]/1024, n[g], c[g]}' | sort -rn | head -5 | cut -f2 | tr '\n' ';')
  log "mem-low avail=${mem}MB<${MEM_LOW_MB}: $top"
  "$NOTIFY" mem-low box 0 "$now" mem-low "available memory ${mem} MB < ${MEM_LOW_MB} MB (lanes=$(lane_count)). Top 5 process groups by RSS: $top" </dev/null >/dev/null 2>&1 9>&- &
}

# Step timing (FACT-16): step_at <name> closes the running step and opens the next. The running step and its start
# (epoch, tick number) are in lane-queue/.supervisor.step, so a stale supervisor shows where it is; a step that took
# longer than STEP_SLOW_S is logged as "slow-step <name> took <n>s" when it ends. Builtins only (no fork).
# FACT-17: every step boundary also writes the heartbeat, so a tick that is slow but still moving from step to step never
# looks stale to lane-supervisor-ensure.sh (STALE 420 s); only one step that hangs for 420 s does.
STEP_SLOW_S="${LANE_SUP_STEP_SLOW_S:-30}"; STEPF="$Q/.supervisor.step"; STEP_NAME=""; STEP_T0=0
step_at() {
  local d=$(( SECONDS - STEP_T0 )) now
  if [[ -n "$STEP_NAME" && "$STEP_NAME" != sleep ]] && (( d > STEP_SLOW_S )); then log "slow-step $STEP_NAME took ${d}s (> ${STEP_SLOW_S}s; tick $TICKN)"; fi
  STEP_NAME="$1"; STEP_T0=$SECONDS
  printf -v now '%(%s)T' -1; printf '%s %s %s\n' "$now" "$TICKN" "$1" >"$STEPF" 2>/dev/null
  echo "$now" >"$HEART" 2>/dev/null
  return 0
}

tick() {
  TICKN=$((TICKN+1))
  local hb; printf -v hb '%(%s)T' -1; echo "$hb" >"$HEART" 2>/dev/null   # heartbeat first, before any step (and at every step_at)
  step_at reconcile_limits; reconcile_limits
  local pu; pu=$(pause_until)
  if [[ -n "$pu" ]] && (( $(date +%s) >= pu )); then
    if grep -q '^OWNER=' "$Q/PAUSE" 2>/dev/null; then
      log "usage-limit pause expired but OWNER=$(sed -n 's/^OWNER=//p' "$Q/PAUSE" | head -1) is set; leaving PAUSE"
    else
      rm -f "$Q/PAUSE"; log "usage-limit pause expired; resumed"
    fi
  fi
  step_at scan_limit_deaths; scan_limit_deaths
  step_at scan_codex_failures; scan_codex_failures
  step_at reap_finished; reap_finished
  # enforce_wallclock disabled 23/11 22:30 (owner: no wall-clock limits on lanes; liveness watchdog stays)
  (( TICKN % 4 == 1 )) && { step_at liveness_watchdog; liveness_watchdog; }
  (( TICKN % 20 == 1 )) && { step_at nx_daemon_reaper; nx_daemon_reaper; }
  (( TICKN % 240 == 1 )) && { step_at prune_scanned; prune_scanned; }   # .scanned markers of items past 2x RECENT_MIN
  step_at oxfmt_reaper; oxfmt_reaper
  step_at mem_guard; mem_guard
  step_at drop_superseded; drop_superseded
  step_at gates
  local n mem ino state items f busy cwd pid dest reason dep deps held_cwds=" "
  n=$(lane_count); mem=$(avail_mb); ino=$(inode_pct)
  shopt -s nullglob; items=("$Q"/*.lane); shopt -u nullglob
  if [[ -e "$Q/PAUSE" ]]; then state="paused$( [[ -n "$(pause_until)" ]] && date -d @"$(pause_until)" '+ until %H:%M %Z') lanes=$n/$MAX_LANES queue=${#items[@]}"
  elif (( n >= MAX_LANES )); then state="full lanes=$n/$MAX_LANES pids=$(lane_pids | tr '\n' ' ')queue=${#items[@]}"
  elif (( ${#items[@]} == 0 )); then state="idle-queue-empty lanes=$n/$MAX_LANES avail=${mem}MB inodes=${ino}%"
  elif (( mem < ( n == 0 ? MIN_AVAIL_IDLE_MB : MIN_AVAIL_MB ) )); then state="hold-low-memory avail=${mem}MB<$(( n == 0 ? MIN_AVAIL_IDLE_MB : MIN_AVAIL_MB )) lanes=$n queue=${#items[@]}"
  elif (( ino > MAX_INODE_PCT )); then state="hold-inodes ${ino}%>$MAX_INODE_PCT% lanes=$n queue=${#items[@]}"
  else state="start"; fi
  gate_state "${state%% *}"
  if [[ "$state" != start ]]; then
    local key="${state%% *}"
    if [[ "$key" != "${LAST_STATE%% *}" ]] || (( TICKN % HEARTBEAT_EVERY == 0 )); then log "$state"; fi
    LAST_STATE="$state"; return 0
  fi
  step_at live-lanes
  busy=$(busy_cwds); local lslugs islug; lslugs=" $(live_slugs | tr '\n' ' ') "
  for f in "${items[@]}"; do
    [[ -f "$f" ]] || continue
    step_at "item ${f##*/}"   # validate, AFTER/DEPENDS_ON (gh via ref_state/issue_deps, each under timeout), start
    ERR=""
    if ! validate_item "$f"; then
      dest=$(printf 'REJECTED_AT=%s\nREJECTED_REASON=%q\n' "$(date '+%F %T %Z')" "$ERR" | move_item "$f" "$REJECTED")
      log "rejected $(basename "$f"): $ERR -> $dest"; continue
    fi
    local nm; nm=$(basename "$f" .lane)
    # one worktree, one order: an item waits behind an earlier queued item on the same CWD (flow fix #4)
    if [[ "$I_KIND" != review && "$held_cwds" == *" $I_CWD "* ]]; then
      [[ "$LAST_STATE" != "wait-wt $nm" ]] && log "wait $nm: an earlier queued item holds worktree $I_CWD"
      LAST_STATE="wait-wt $nm"; mark_wait "$nm" "worktree $I_CWD held by an earlier item"; continue
    fi
    [[ "$I_KIND" != review ]] && held_cwds+="$I_CWD "
    dep=$(dep_state "$I_AFTER")
    if [[ "$dep" == dead:* ]]; then
      clear_wait "$nm"
      dest=$(printf 'REJECTED_AT=%s\nREJECTED_REASON=%q\n' "$(date '+%F %T %Z')" "dependency: ${dep#dead:}" | move_item "$f" "$REJECTED")
      log "rejected $(basename "$f"): dependency ${dep#dead:} -> $dest"; continue
    fi
    if [[ "$dep" == ready ]]; then
      deps="$I_DEPENDS_ON"
      if [[ -z "$deps" && -n "$I_ISSUE" && "$I_STACK_OK" != 1 ]]; then
        deps=$(issue_deps "$f" "$I_ISSUE") || { dep="waiting:dependencies of issue $I_ISSUE not read yet (gh)"; deps=""; }
      fi
      [[ "$dep" == ready ]] && dep=$(deps_state "$deps" "$I_STACK_OK")
      [[ "$I_STACK_OK" == 1 && -n "$deps" && "$LAST_STATE" != "stack $nm" ]] && { log "stack $nm: STACK_OK=1, not waiting for $deps"; LAST_STATE="stack $nm"; }
    fi
    if [[ "$dep" == waiting:* ]]; then
      [[ "$LAST_STATE" != "wait $(basename "$f") $dep" ]] && log "wait $(basename "$f"): ${dep#waiting:}"
      LAST_STATE="wait $(basename "$f") $dep"; mark_wait "$nm" "${dep#waiting:}"; continue
    fi
    islug=$(pr_slug "$nm") || islug=""
    if [[ -n "$islug" && "$lslugs" == *" $islug "* ]]; then
      [[ "$LAST_STATE" != "skip-pr $nm" ]] && log "skip $nm: a lane for the same PR ($islug) is running"
      LAST_STATE="skip-pr $nm"; mark_wait "$nm" "a lane for the same PR ($islug) is running"; continue
    fi
    if [[ "$I_KIND" != review ]] && printf '%s\n' "$busy" | grep -qxF "$(readlink -f "$I_CWD" 2>/dev/null || echo "$I_CWD")"; then
      [[ "$LAST_STATE" != "skip-busy $(basename "$f")" ]] && log "skip $(basename "$f"): CWD $I_CWD has a live lane"
      LAST_STATE="skip-busy $(basename "$f")"; continue
    fi
    if [[ "$I_BROWSER" == 1 ]]; then   # PLAT-1213: one browser lane at a time (memory); this item waits, others still start
      local bl; bl=$(live_browser_lanes)
      if (( bl >= MAX_BROWSER_LANES )); then
        [[ "$LAST_STATE" != "wait-browser $nm" ]] && log "wait $nm: browser lane limit ($bl/$MAX_BROWSER_LANES live)"
        LAST_STATE="wait-browser $nm"; mark_wait "$nm" "browser lane limit ($bl/$MAX_BROWSER_LANES live)"; continue
      fi
      if (( mem < MIN_AVAIL_BROWSER_MB )); then
        [[ "$LAST_STATE" != "wait-browser-mem $nm" ]] && log "wait $nm: browser lane needs ${MIN_AVAIL_BROWSER_MB} MB available (have ${mem})"
        LAST_STATE="wait-browser-mem $nm"; mark_wait "$nm" "browser lane needs ${MIN_AVAIL_BROWSER_MB} MB available (have ${mem})"; continue
      fi
    fi
    timeout "$PROC_TIMEOUT" pgrep -f "^(claude --model |codex exec -p factory-lane ).*Read $I_BRIEF FIRST" >/dev/null 2>&1; local prc=$?
    if (( prc == 0 || prc == 124 || prc == 137 )); then   # 0: a lane runs it; 124/137 timed out: unknown, so no second start this tick
      log "skip $(basename "$f"): $( (( prc == 0 )) && echo "a live lane already runs brief $I_BRIEF" || echo "pgrep for brief $I_BRIEF failed (rc $prc)")"; continue
    fi
    # re-check the lane count right before the start (manual launches may have raced us)
    (( $(lane_count) < MAX_LANES )) || { log "full (raced) before starting $(basename "$f")"; return 0; }
    cx_pick "$I_ENGINE" "$I_KIND" "$I_STAGING_DIAG" "$I_BROWSER"; ENG="$CX_ENG"
    if [[ "$ENG" == none ]]; then
      [[ "$LAST_STATE" != "wait-engine $nm" ]] && log "wait $nm: no engine available (${CX_WHY:-claude limited}); item stays queued"
      LAST_STATE="wait-engine $nm"; mark_wait "$nm" "no engine available (${CX_WHY:-claude limited})"; continue
    fi
    [[ "$ENG" == codex ]] && log "engine $nm: codex (${CX_WHY:-fallback}) model=$(cx_model "$I_MODEL") effort=$(cx_effort "$I_MODEL") profile=$(cx_profile_for "$I_KIND" "$I_STAGING_DIAG" "$I_BROWSER")"
    pid=$(start_item)
    clear_wait "$nm"
    if [[ -z "$pid" || ! "$pid" =~ ^[0-9]+$ ]]; then
      dest=$(printf 'REJECTED_AT=%s\nREJECTED_REASON=%q\n' "$(date '+%F %T %Z')" "launch failed (prelude or cd)" | move_item "$f" "$REJECTED")
      log "rejected $(basename "$f"): launch failed -> $dest"; return 0
    fi
    echo "$pid" >"$I_PIDFILE"
    sleep 5
    local want_cmd="claude --model $I_MODEL "; [[ "$ENG" == codex ]] && want_cmd="$CODEX_PREFIX"
    if kill -0 "$pid" 2>/dev/null && [[ "$(cat /proc/$pid/cmdline 2>/dev/null | tr '\0' ' ')" == "$want_cmd"* ]]; then
      cwd=$(readlink -f "/proc/$pid/cwd" 2>/dev/null)
      dest=$(printf 'STARTED_PID=%s\nSTARTED_AT=%q\nSTARTED_CWD=%s\nSTARTED_LOG=%s\nRESULT_FILE=%s\nEXPECT=%s\nSTARTED_CONTRACT=2\nSTARTED_LIMIT_MIN=%s\nSTARTED_ENGINE=%s\n' "$pid" "$(date '+%F %T %Z')" "$cwd" "$I_LOG" "$I_RESULT_FILE" "$I_EXPECT" "${I_MAX_MIN:-${KIND_MAX_MIN[$I_KIND]}}" "$ENG" | move_item "$f" "$STARTED")
      log "started $(basename "$f"): pid=$pid alive after 5s engine=$ENG model=$I_MODEL${CX_WHY:+ ($CX_WHY)} kind=$I_KIND cwd=$cwd log=$I_LOG avail=${mem}MB inodes=${ino}% lanes=$(lane_count)/$MAX_LANES -> $dest"
    elif lane_limit_hit "$I_LOG" "$ENG"; then
      rm -f "$I_PIDFILE"
      log "usage-limit: $(basename "$f") ($ENG) pid $pid exited at once; item stays queued"
      set_limit_pause "$I_LOG" "$ENG"; LAST_STATE="paused"; return 0
    elif [[ "$ENG" == codex ]]; then   # Codex failed to start (auth, model not available, sandbox): keep the item, hold Codex back 10 min
      rm -f "$I_PIDFILE"; cx_limit_set CODEX_LIMIT $(( $(date +%s) + 600 )) "codex lane exited at once: $(tail -n 2 "$I_LOG" | head -c 160 | tr '\n' ' ')"
      log "codex-start-failed: $(basename "$f") pid $pid exited within 5s; item stays queued, codex held back until $(date -d @"$(cx_limit_until CODEX_LIMIT)" '+%H:%M %Z'); see $I_LOG"
      "$NOTIFY" codex-start-failed box 0 "$(date +%s)" "$nm" "codex lane $nm exited within 5s (see $I_LOG); item stays queued, Codex held back 10 min; Claude is used again when its window ends" </dev/null >/dev/null 2>&1 9>&- &
      LAST_STATE="codex-failed"; return 0
    else
      dest=$(printf 'REJECTED_AT=%s\nREJECTED_REASON=%q\n' "$(date '+%F %T %Z')" "pid $pid not alive 5s after start; see $I_LOG" | move_item "$f" "$REJECTED")
      log "rejected $(basename "$f"): pid $pid died within 5s (see $I_LOG) -> $dest"
    fi
    LAST_STATE="started"
    return 0   # one start per tick
  done
  return 0
}

check_all() {
  local n mem ino f busy
  n=$(lane_count); mem=$(avail_mb); ino=$(inode_pct); busy=$(busy_cwds)
  echo "gates: lanes=$n/$MAX_LANES ($(lane_pids | tr '\n' ' ')) avail=${mem}MB (min $MIN_AVAIL_MB; $MIN_AVAIL_IDLE_MB with 0 lanes) inodes=${ino}% (max $MAX_INODE_PCT) browser_lanes=$(live_browser_lanes)/$MAX_BROWSER_LANES (min $MIN_AVAIL_BROWSER_MB MB) pause=$([[ -e $Q/PAUSE ]] && { pu=$(pause_until); [[ -n "$pu" ]] && date -d @"$pu" '+until %H:%M %Z' || echo yes; } || echo no)"
  local cl="no" cx="no" rd; cx_limit_active CLAUDE_LIMIT && cl="until $(date -d @"$(cx_limit_until CLAUDE_LIMIT)" '+%H:%M %Z')"; cx_limit_active CODEX_LIMIT && cx="until $(date -d @"$(cx_limit_until CODEX_LIMIT)" '+%H:%M %Z')"
  rd=$(cx_ready 2>&1) && rd=yes
  echo "engine: mode=$(cx_mode) claude_limit=$cl codex_limit=$cx codex_ready=${rd:-no} next_build_lane=$(cx_pick "" build 0 0; echo "$CX_ENG") codex_kinds=\"$(cx_conf CODEX_KINDS)\""
  if flock -n "$LOCK" true 2>/dev/null; then echo "supervisor: NOT running (lock free)"; else echo "supervisor: running pid=$(cat "$PIDF" 2>/dev/null) heartbeat=$(( $(date +%s) - $(cat "$HEART" 2>/dev/null || echo 0) ))s ago"; fi
  shopt -s nullglob
  local items=("$Q"/*.lane); shopt -u nullglob
  echo "queue: ${#items[@]} item(s)"
  for f in "${items[@]}"; do
    ERR=""; I_BRANCH=""
    if validate_item "$f"; then
      local extra="" dd
      dd="$I_DEPENDS_ON"; [[ -z "$dd" && -n "$I_ISSUE" && -f "$Q/.deps/$(basename "$f").deps" ]] && dd=$(cat "$Q/.deps/$(basename "$f").deps")
      [[ -n "$dd" ]] && extra=" depends=$dd${I_STACK_OK:+ stack_ok=$I_STACK_OK} [$(deps_state "$dd" "$I_STACK_OK")]"
      [[ -n "$I_ISSUE" && -z "$dd" && ! -f "$Q/.deps/$(basename "$f").deps" ]] && extra=" issue=$I_ISSUE (deps parsed at start)"
      extra="$extra result=$I_RESULT_FILE limit=${I_MAX_MIN:-${KIND_MAX_MIN[$I_KIND]}}m"
      [[ "$I_KIND" != review ]] && printf '%s\n' "$busy" | grep -qxF "$I_CWD" && extra="$extra (CWD busy now: would be skipped)"
      [[ -n "$I_AFTER" ]] && extra="$extra after=$I_AFTER [$(dep_state "$I_AFTER")]"
      [[ -n "$I_ENGINE" ]] && extra="$extra engine=$I_ENGINE"
      [[ "$I_STAGING_DIAG" == 1 ]] && extra="$extra staging_diag=1"
      [[ "$I_BROWSER" == 1 ]] && extra="$extra browser=1 [live browser lanes $(live_browser_lanes)/$MAX_BROWSER_LANES]"
      echo "OK     $(basename "$f"): model=$I_MODEL kind=$I_KIND tools=$I_TOOLS cwd=$I_CWD${I_BRANCH:+ branch=$I_BRANCH}${I_BASE:+ base=$I_BASE} brief=$I_BRIEF log=$I_LOG pidfile=$I_PIDFILE$extra"
    else
      echo "REJECT $(basename "$f"): $ERR"
    fi
  done
}

[[ "${LANE_SUP_LIB:-}" == 1 ]] && return 0 2>/dev/null   # tests: source the functions only
case "${1:-}" in
  --check) MODE=check; check_all; liveness_watchdog dry; exit 0 ;;
  --liveness) MODE=check; liveness_watchdog dry; exit 0 ;;
  --once|--reexec-loop|"") ;;
  *) echo "usage: $0 [--check|--liveness|--once]" >&2; exit 2 ;;
esac

exec 9>>"$LOCK"
if ! flock -n 9; then echo "lane-supervisor already running (pid $(cat "$PIDF" 2>/dev/null))"; exit 0; fi
if [[ "${1:-}" == --once ]]; then MODE=once; log "tick --once by pid $$"; tick; step_at done; exit 0; fi

echo $$ >"$PIDF"
SELF_MTIME=$(stat -c %Y "$SELF")
log "supervisor up pid=$$ tick=${TICK}s max=$MAX_LANES min_avail=${MIN_AVAIL_MB}MB max_inodes=${MAX_INODE_PCT}%"
trap 'log "supervisor pid=$$ stopping (signal)"; exit 0' TERM INT
trap '' HUP
# Event pump (18/11 "remove all wait time"): lane-events.sh runs auto-chain.sh (review/fix/CI queueing),
# auto-merge.sh (merge + release queueing) and the Orchestrator webhook scan. It runs in the background (own
# flock, never blocks a tick), right after any lane exits, and at least every EVENTS_EVERY ticks.
EVENTS_EVERY="${LANE_SUP_EVENTS_TICKS:-4}"; _ev=0; _prev_lanes=$(lane_count); _prev_pids="$(lane_pids | tr '\n' ' ')"
run_events() { setsid nohup ${FACTORY_BIN}/lane-events.sh </dev/null >/dev/null 2>&1 9>&- & }
while :; do
  tick; rc=$?; step_at after-tick; if (( rc != 0 )); then log "tick error rc=$rc"; ${FACTORY_BIN}/notify-webhook.sh supervisor-error box 0 "$(( $(date +%s) / 600 ))" lane-supervisor "tick error rc=$rc" </dev/null >/dev/null 2>&1 9>&- & fi
  _pids="$(lane_pids | tr '\n' ' ')"; _exited=0
  for _p in $_prev_pids; do [[ " $_pids " == *" $_p "* ]] || _exited=1; done
  _prev_pids="$_pids"
  if (( _exited )) || (( ++_ev >= EVENTS_EVERY )); then _ev=0; run_events; fi
  step_at sleep
  sleep "$TICK" 9>&- & wait $!   # 9>&-: an orphaned sleep must not hold the supervisor lock
  # pick up edits to this script without dropping the lock (fd 9 survives exec)
  if [[ "$(stat -c %Y "$SELF" 2>/dev/null)" != "$SELF_MTIME" ]] && bash -n "$SELF" 2>/dev/null; then
    log "script changed; re-exec pid=$$"; exec "$SELF" --reexec-loop
  fi
done
