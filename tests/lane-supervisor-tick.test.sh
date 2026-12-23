#!/usr/bin/env bash
# Offline selftest for lane-supervisor.sh tick bounds (FACT-16): the per-tick scans of lane-queue/started only look at
# recent items, a recent usage-limit death is still re-queued, and step_at records the running step and logs slow steps.
# FACT-17: a dead lane's log is checked once and the item is marked (.scanned/), so later ticks run no external process per
# finished item; a live lane is never marked; step_at refreshes the heartbeat; a pgrep that times out counts as full.
# Temp briefs dir only; never touches the live queue, lanes or supervisor.
set -uo pipefail
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TMP=$(mktemp -d)
LIVEPID=""
trap '[[ -n "$LIVEPID" ]] && kill "$LIVEPID" 2>/dev/null; rm -rf "$TMP"' EXIT
pass=0
fail=0
ok() { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# a fake live lane: `sleep 600` in $TMP/live (LANE_SUP_CLAUDE_PREFIX matches its cmdline, STARTED_CWD its cwd)
mkdir -p "$TMP/live"; LIVECWD=$(cd "$TMP/live" && pwd -P)
(cd "$LIVECWD" && exec sleep 600) &
LIVEPID=$!
export LANE_SUP_CLAUDE_PREFIX="sleep 600"
export LANE_SUP_BRIEFS="$TMP" LANE_SUP_LIB=1 LANE_SUP_NOTIFY=/bin/true
# shellcheck disable=SC1091
source "$ROOT/bin/lane-supervisor.sh"
set_limit_pause() { echo "limit $1" >>"$TMP/stub.log"; }   # no CLAUDE_LIMIT/PAUSE side effects
DEAD=2147483000   # never a live pid

mk_item() { # $1 name $2 log text $3 age (touch -d)
  local f="$STARTED/$1.lane.20261201-000000" lg="$TMP/claude-q-$1.log"
  printf 'MODEL=sonnet\nKIND=build\nSTARTED_PID=%s\nSTARTED_LOG=%s\nSTARTED_ENGINE=claude\n' "$DEAD" "$lg" >"$f"
  printf '%s\n' "$2" >"$lg"
  touch -d "$3" "$f"; touch -d "$3 + 1 minute" "$lg"
}
for i in $(seq -w 1 1500); do mk_item "10-old$i" "You've hit your usage limit" "3 days ago"; done
mk_item "20-recent" "You've hit your usage limit · resets 9pm" "10 minutes ago"
mk_item "21-recent-ok" "RESULT: PASS" "10 minutes ago"

s=$SECONDS
scan_limit_deaths
d=$(( SECONDS - s ))
(( d <= 10 )) && ok "scan_limit_deaths over 1500 old items took ${d}s (<= 10s)" || bad "scan_limit_deaths took ${d}s with 1500 old items"
[[ -f "$Q/20-recent.lane" ]] && ok "recent usage-limit death re-queued" || bad "recent usage-limit death not re-queued"
grep -q '^REQUEUED_AT=' "$STARTED/20-recent.lane.20261201-000000" && ok "recent started item marked REQUEUED_AT" || bad "REQUEUED_AT missing"
[[ ! -e "$Q/21-recent-ok.lane" ]] && ok "recent lane without limit text not re-queued" || bad "21-recent-ok re-queued"
n=$(ls "$Q"/10-old*.lane 2>/dev/null | wc -l)
(( n == 0 )) && ok "items older than RECENT_MIN ignored" || bad "$n old items re-queued"
[[ "$(grep -c '^limit ' "$TMP/stub.log" 2>/dev/null)" == 1 ]] && ok "one limit pause for the one recent death" || bad "limit pause count: $(cat "$TMP/stub.log" 2>/dev/null)"

n=$(recent_started | wc -l)
(( n == 2 )) && ok "recent_started lists only the 2 recent items" || bad "recent_started listed $n items"

# step_at: the running step is in .supervisor.step; a step over STEP_SLOW_S is logged when the next one starts
TICKN=7
step_at scan_limit_deaths
read -r _ tn name <"$STEPF"
[[ "$tn $name" == "7 scan_limit_deaths" ]] && ok "step file names tick and step" || bad "step file: $(cat "$STEPF")"
STEP_T0=$(( SECONDS - STEP_SLOW_S - 5 ))
step_at gates
grep -q "slow-step scan_limit_deaths took [0-9]*s (> ${STEP_SLOW_S}s; tick 7)" "$LOGF" && ok "slow step logged" || bad "slow step not logged: $(tail -2 "$LOGF" 2>/dev/null)"
step_at oxfmt_reaper
[[ "$(grep -c slow-step "$LOGF")" == 1 ]] && ok "fast step not logged" || bad "fast step logged"
STEP_NAME=sleep; STEP_T0=$(( SECONDS - 600 )); step_at reconcile_limits
[[ "$(grep -c slow-step "$LOGF")" == 1 ]] && ok "the sleep between ticks is never a slow step" || bad "sleep logged as slow"

# ---- FACT-17: each dead lane is checked once; later ticks cost no external process per finished item ----
# Count every external command the scans exec: wrappers first on PATH log their name, then run the real binary.
mkdir -p "$TMP/bin"; CNT="$TMP/exec.count"
for t in sed grep tail tr date stat readlink cat head find ps pgrep awk wc; do
  real=$(command -v "$t") || continue
  printf '#!/bin/sh\necho %s >>"%s"\nexec %s "$@"\n' "$t" "$CNT" "$real" >"$TMP/bin/$t"; chmod +x "$TMP/bin/$t"
done
execs() { : >"$CNT"; PATH="$TMP/bin:$PATH" "$@" >/dev/null 2>&1; wc -l <"$CNT" | tr -d ' '; }
calls() { wc -l <"$TMP/limit.calls" | tr -d ' '; }
eval "orig_$(declare -f lane_limit_hit)"
lane_limit_hit() { echo "$1" >>"$TMP/limit.calls"; orig_lane_limit_hit "$@"; }

for i in $(seq -w 1 150); do mk_item "30-done$i" "RESULT: PASS" "2 hours ago"; done
mk_item "31-live" "" "5 minutes ago"
printf 'STARTED_PID=%s\nSTARTED_CWD=%s\nSTARTED_CONTRACT=2\n' "$LIVEPID" "$LIVECWD" >>"$STARTED/31-live.lane.20261201-000000"
touch -d "5 minutes ago" "$STARTED/31-live.lane.20261201-000000"
: >"$TMP/limit.calls"
scan_limit_deaths
c1=$(calls)
(( c1 == 150 )) && ok "first scan checks the 150 new dead lanes once each" || bad "first scan checked $c1 logs (want 150)"
n=$(ls "$Q/.scanned" 2>/dev/null | grep -c '30-done'); (( n == 150 )) && ok "150 dead lanes marked scanned" || bad "$n dead lanes marked (want 150)"
[[ ! -e "$Q/.scanned/31-live.lane.20261201-000000" ]] && ok "a live lane is not marked" || bad "live lane marked scanned"

# the limit text shows up in a finished lane's log later: a marked item is never grepped again
printf "You've hit your usage limit\n" >>"$TMP/claude-q-30-done001.log"
: >"$TMP/limit.calls"
e=$(execs scan_limit_deaths)
c2=$(calls)
(( c2 == 0 )) && ok "second scan greps no finished lane again" || bad "second scan grepped $c2 logs again"
[[ ! -e "$Q/30-done001.lane" ]] && ok "a marked finished item is not re-queued later" || bad "marked item re-queued"
(( e <= 2 )) && ok "second scan_limit_deaths over 152 recent items runs $e external process(es) (<= 2)" || bad "second scan_limit_deaths ran $e external processes"
e=$(execs reap_finished); (( e <= 8 )) && ok "reap_finished runs $e external process(es) for 152 recent items, 1 live (<= 8)" || bad "reap_finished ran $e external processes"
e=$(execs live_slugs); (( e <= 4 )) && ok "live_slugs runs $e external process(es) (<= 4)" || bad "live_slugs ran $e external processes"
e=$(execs live_browser_lanes); (( e <= 4 )) && ok "live_browser_lanes runs $e external process(es) (<= 4)" || bad "live_browser_lanes ran $e external processes"
s=$SECONDS; scan_limit_deaths; reap_finished; d=$(( SECONDS - s ))
(( d <= 5 )) && ok "steady-state scan_limit_deaths + reap_finished took ${d}s (<= 5s)" || bad "steady-state scans took ${d}s"

# the live lane is still seen as live, and once it dies it is checked exactly once
p=$(live_lane_pid "$STARTED/31-live.lane.20261201-000000"); [[ "$p" == "$LIVEPID" ]] && ok "live lane still detected (pid $p)" || bad "live lane not detected (got '$p')"
kill "$LIVEPID" 2>/dev/null; wait "$LIVEPID" 2>/dev/null; LIVEPID=""
: >"$TMP/limit.calls"; scan_limit_deaths; scan_limit_deaths
c3=$(calls); (( c3 == 1 )) && ok "a lane that just died is checked once over two scans" || bad "dead-now lane checked $c3 times (want 1)"
[[ -e "$Q/.scanned/31-live.lane.20261201-000000" ]] && ok "the dead-now lane is marked" || bad "dead-now lane not marked"

# heartbeat: every step boundary refreshes it, not only the tick start
echo 1000 >"$HEART"; step_at reap_finished
read -r hb <"$HEART"; now=$(date +%s)
(( now - hb <= 2 )) && ok "step_at refreshes the heartbeat" || bad "heartbeat not refreshed by step_at ($hb)"

# bound on external children: a pgrep that hangs is cut off and the lane count is treated as full (no start over the cap)
printf '#!/bin/sh\nexec sleep 30\n' >"$TMP/bin/pgrep"
s=$SECONDS; n=$(PATH="$TMP/bin:$PATH" PROC_TIMEOUT=1 lane_count); d=$(( SECONDS - s ))
(( d <= 5 )) && ok "hung pgrep is cut off after ${d}s" || bad "lane_count waited ${d}s on a hung pgrep"
[[ "$n" == "$MAX_LANES" ]] && ok "lane count unknown counts as full ($n)" || bad "lane count with hung pgrep: '$n' (want $MAX_LANES)"

echo "RESULT: $([[ $fail == 0 ]] && echo PASS || echo FAIL) ($pass ok, $fail failed)"
(( fail == 0 ))
