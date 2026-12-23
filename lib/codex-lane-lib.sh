#!/usr/bin/env bash
# Codex fallback engine for the lane supervisor (28/11/2026). Sourced by lane-supervisor.sh; no side effects on load.
# Config: tools/codex-lane.conf. Sandbox profile: tools/codex/factory-lane.config.toml (installed into ~/.codex).
# State files in lane-queue/: ENGINE (auto|claude|codex), CLAUDE_LIMIT and CODEX_LIMIT (UNTIL=<epoch>, REASON, SET_AT).
# Lane process: `codex exec -p factory-lane ...` (argv0 "codex" via the native binary, so pgrep patterns can match it).
CX_TOOLS="${CX_TOOLS:-${FACTORY_BIN}}"
CX_CONF="${CX_CONF:-$CX_TOOLS/codex-lane.conf}"
CX_PROFILE_SRC="$CX_TOOLS/codex/factory-lane.config.toml"
CX_PROFILE_DST="${CODEX_HOME:-$HOME/.codex}/factory-lane.config.toml"
CX_GUARD_BIN="$CX_TOOLS/codex-guard/bin"
CX_PREFIX="codex exec -p factory-lane "      # cmdline prefix of a live Codex lane
CX_STATE_DIR="${CX_STATE_DIR:-${Q:-${BRIEFS_DIR}/lane-queue}}"

cx_conf() { # $1 KEY [$2 default]
  local v; v=$(sed -n "s/^$1=//p" "$CX_CONF" 2>/dev/null | tail -1 | sed -e 's/[[:space:]]*#.*$//' -e 's/^"\(.*\)"$/\1/')
  echo "${v:-${2:-}}"
}
cx_bin() { cx_conf CODEX_BIN ${HOME}/.local/bin/codex; }
cx_native() { # the native codex binary behind the node launcher (so argv0 can be "codex"); empty if missing
  local b d n; b=$(readlink -f "$(cx_bin)" 2>/dev/null) || return 1
  d=$(dirname "$b")
  for n in "$d/../node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex" "$d/../vendor/x86_64-unknown-linux-musl/bin/codex"; do
    [[ -x "$n" ]] && { readlink -f "$n"; return 0; }
  done
  return 1
}
cx_mode() { # auto|claude|codex
  local m=""; [[ -f "$CX_STATE_DIR/ENGINE" ]] && m=$(tr -d ' \t\r\n' <"$CX_STATE_DIR/ENGINE" 2>/dev/null)
  [[ -z "$m" ]] && m=$(cx_conf ENGINE_DEFAULT auto)
  case "$m" in auto|claude|codex) echo "$m" ;; *) echo auto ;; esac
}
cx_install_profile() { # idempotent: ~/.codex/factory-lane.config.toml == tools/codex/factory-lane.config.toml
  [[ -f "$CX_PROFILE_SRC" ]] || return 1
  cmp -s "$CX_PROFILE_SRC" "$CX_PROFILE_DST" 2>/dev/null || { mkdir -p "$(dirname "$CX_PROFILE_DST")" && cp -f "$CX_PROFILE_SRC" "$CX_PROFILE_DST"; }
}
cx_ready() { # 0 when Codex can start a lane now; else echoes the reason. Login check cached 5 min.
  local mode; mode=$(cx_mode)
  [[ "$mode" == claude ]] && { echo "engine mode is claude (Codex disabled)"; return 1; }
  cx_native >/dev/null || { echo "codex native binary not found ($(cx_bin))"; return 1; }
  cx_install_profile || { echo "cannot install $CX_PROFILE_SRC"; return 1; }
  [[ -x "$CX_GUARD_BIN/git" ]] || { echo "codex-guard missing"; return 1; }
  [[ -s "${CODEX_HOME:-$HOME/.codex}/auth.json" ]] || { echo "codex not logged in (no auth.json)"; return 1; }
  # `codex login status` takes 15-60 s on this loaded box and must never block a supervisor tick (a stale heartbeat makes
  # the watchdog restart the supervisor): the check runs in the background and only refreshes a cache file. Without a
  # cache the answer is optimistic (auth.json exists); a real auth failure shows up as a lane that dies at start, after
  # which the supervisor holds Codex back for 10 min and keeps the item queued (scan_codex_failures).
  local c="$CX_STATE_DIR/.codex-ready" ttl=300 val=ok
  if [[ -f "$c" ]]; then
    val=$(cat "$c" 2>/dev/null); [[ "$val" == ok ]] || ttl=60
    (( $(date +%s) - $(stat -c %Y "$c" 2>/dev/null || echo 0) >= ttl )) && cx_refresh_login_bg
  else cx_refresh_login_bg; fi
  [[ "$val" == ok ]] && return 0
  echo "codex login status failed (cached)"; return 1
}
cx_refresh_login_bg() {
  local c="$CX_STATE_DIR/.codex-ready" bin; bin=$(cx_bin)
  (
    flock -n 8 || exit 0
    timeout 60 "$bin" login status >/dev/null 2>&1; rc=$?
    if (( rc == 0 || rc == 124 )); then echo ok >"$c.tmp"; else echo not-logged-in >"$c.tmp"; fi
    mv -f "$c.tmp" "$c"
  ) 8>>"$c.lock" 9>&- >/dev/null 2>&1 </dev/null &
}
cx_kind_ok() { # $1 KIND $2 STAGING_DIAG(0|1) $3 BROWSER(0|1) -> 0 when this lane kind may run on Codex
  local k="$1" kinds; kinds=" $(cx_conf CODEX_KINDS 'build fix review') "
  if [[ "$2" == 1 || "$3" == 1 ]]; then [[ "$kinds" == *" diag "* ]]; return; fi
  [[ "$kinds" == *" $k "* ]]
}
cx_profile_for() { # $1 KIND $2 STAGING_DIAG $3 BROWSER -> permission profile name
  if [[ "$2" == 1 || "$3" == 1 || "$1" == ci || "$1" == release ]]; then echo lane-trusted
  elif [[ "$1" == review ]]; then echo lane-review
  else echo lane-build; fi
}
cx_model() { local a="${1^^}"; case "$a" in FABLE) cx_conf CODEX_MODEL_FABLE gpt-6-astra ;; OPUS) cx_conf CODEX_MODEL_OPUS gpt-6.1-sol ;; *) cx_conf CODEX_MODEL_SONNET gpt-6.1-sol ;; esac; }
cx_effort() { local a="${1^^}"; case "$a" in FABLE) cx_conf CODEX_EFFORT_FABLE high ;; OPUS) cx_conf CODEX_EFFORT_OPUS high ;; *) cx_conf CODEX_EFFORT_SONNET medium ;; esac; }

# ---- limit state files ----
cx_limit_until() { sed -n 's/^UNTIL=//p' "$CX_STATE_DIR/$1" 2>/dev/null | tail -1; }   # $1 CLAUDE_LIMIT|CODEX_LIMIT
cx_limit_active() { local u; u=$(cx_limit_until "$1"); [[ "$u" =~ ^[0-9]+$ ]] && (( u > $(date +%s) )); }
cx_limit_set() { # $1 file $2 until-epoch $3 reason
  printf 'UNTIL=%s\nREASON=%s\nSET_AT=%s\n' "$2" "$3" "$(date '+%F %T %Z')" >"$CX_STATE_DIR/$1.tmp" && mv -f "$CX_STATE_DIR/$1.tmp" "$CX_STATE_DIR/$1"
}
# Codex usage-limit text (tail of the lane log only: a lane may legitimately print the phrase while reading docs).
cx_limit_hit() { tail -n 15 "$1" 2>/dev/null | grep -qiE "hit your usage limit|usage limit.*(try again|upgrade)|rate limit.*try again"; }
cx_limit_until_from_log() { # $1 log -> epoch when Codex says it works again (fallback: now + CODEX_LIMIT_RETRY_S)
  local t e now; now=$(date +%s)
  t=$(tail -n 15 "$1" 2>/dev/null | grep -oiE 'try again (at|in) [^.]*' | tail -1 | sed -E 's/^try again (at|in) //I; s/([0-9])(st|nd|rd|th)/\1/g')
  e=$(date -d "$t" +%s 2>/dev/null || echo 0)
  if (( e <= now )); then e=$(( now + $(cx_conf CODEX_LIMIT_RETRY_S 1800) )); fi
  echo $(( e + 60 ))
}

# ---- engine choice ----
# cx_pick <item ENGINE|""> <KIND> <STAGING_DIAG> <BROWSER> -> sets CX_ENG = claude | codex | none and CX_WHY (no output, so the
# caller keeps the variables; do not call it inside $( )). none = nothing may run this lane right now (it stays queued).
cx_pick() {
  local want="$1" kind="$2" diag="${3:-0}" br="${4:-0}" mode cl=0 cx_ok=0 why=""
  mode=$(cx_mode); cx_limit_active CLAUDE_LIMIT && cl=1
  CX_WHY=""; CX_ENG=none
  if (( cl )) || [[ "$want" == codex || "$mode" == codex ]]; then   # Codex is only looked at when it could be used (cheap when Claude is free)
    if cx_kind_ok "$kind" "$diag" "$br"; then
      if why=$(cx_ready); then
        cx_limit_active CODEX_LIMIT && why="codex limited until $(date -d @"$(cx_limit_until CODEX_LIMIT)" '+%H:%M %Z')" || cx_ok=1
      fi
    else why="lane kind $kind is not in CODEX_KINDS"; fi
  fi
  local cl_why=""; (( cl )) && cl_why="claude limited until $(date -d @"$(cx_limit_until CLAUDE_LIMIT)" '+%H:%M %Z')"
  if [[ "$want" == claude || "$mode" == claude ]]; then
    if (( cl )); then CX_WHY="$cl_why"; else CX_ENG=claude; fi
    return 0
  fi
  if [[ "$want" == codex || "$mode" == codex ]]; then
    if (( cx_ok )); then CX_ENG=codex; CX_WHY="forced"
    elif [[ "$want" == codex ]]; then CX_WHY="codex unavailable: $why"
    elif (( cl )); then CX_WHY="$cl_why; codex unavailable: $why"
    else CX_ENG=claude; CX_WHY="codex unavailable: $why"; fi
    return 0
  fi
  # auto: Claude, Codex only while Claude is limited
  if (( ! cl )); then CX_ENG=claude; return 0; fi
  if (( cx_ok )); then CX_ENG=codex; CX_WHY="$cl_why"; else CX_WHY="$cl_why; codex unavailable: $why"; fi
  return 0
}
cx_prompt_note() { # optional $1 KIND; appended to the lane prompt when the lane runs on Codex
  local kind="${1:-}"
  if [[ "$kind" == ci || "$kind" == release || "$kind" == diag ]]; then
    printf ' ENGINE NOTE: you run on Codex CLI (not Claude Code) because Claude is paused by its usage limit; everything above and the brief apply unchanged. There is no Skill tool: where the brief says to load a skill (for example lunta-senior-ui), read ${HOME}/.claude/skills/<name>/SKILL.md or <worktree>/.claude/skills/<name>/SKILL.md directly and follow it. This lane uses the lane-trusted profile: official wrapper scripts may read their CI or staging secret files; never print secrets, keys, passwords, tokens or DB URLs. You MUST use those wrappers when the brief requires them: ${FACTORY_BIN}/remote-core-ci.sh and ${FACTORY_BIN}/remote-plat-ci.sh contact the remote-runner lunta-ci runners; ${FACTORY_BIN}/staging-remote-runner.sh, staging-app.sh, staging-login-check.sh and staging-reseed.sh contact luntax/staging only. Do not call the remote-runner CLI or gh api yourself; the wrappers may. Still never merge, never gh pr merge or gh pr ready, never push to main or dist/2.52, never touch production. For long commands (yarn, jest, CI scripts) set a long command timeout and run them in the foreground. Write the result file last.'
  else
    printf ' ENGINE NOTE: you run on Codex CLI (not Claude Code) because Claude is paused by its usage limit; everything above and the brief apply unchanged. There is no Skill tool: where the brief says to load a skill (for example lunta-senior-ui), read ${HOME}/.claude/skills/<name>/SKILL.md or <worktree>/.claude/skills/<name>/SKILL.md directly and follow it. The sandbox allows writes only inside ${REPOS_DIR} and ${TMPDIR:-/tmp}, denies the secret files, and the gh/git/remote-runner wrappers on PATH refuse merge, gh api, force-push, pushes to main/dist/2.52 and remote-runner: if one of those is needed write RESULT: BLOCKED. For long commands (yarn, jest, CI scripts) set a long command timeout and run them in the foreground. Write the result file last.'
  fi
}
