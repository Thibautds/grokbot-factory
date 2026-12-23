#!/usr/bin/env bash
# lane-events.sh: event pump run by lane-supervisor.sh in the background (never blocks a tick). No LLM.
# owner 18/11 "remove all wait time". Each run (single instance via flock):
#   1. auto-chain.sh   (review -> fix -> CI queueing)
#   2. auto-merge.sh   (merge on exact-head PASS + queue-release.sh), then wave-promote.sh (Revenue Hub waves Backlog -> Ready)
#   3. scan and report events to notify-webhook.sh (seen-keys in .lane-events-state). Since 23/11 (Phase 0, FLOW.md
#      section 8) the notifier wakes the Orchestrator only for exception events, coalesced, behind a circuit breaker. Events:
#      lane-started, lane-finished (RESULT/VERDICT/HEAD/NEXT), lane-reaped, lane-superseded, pr-head (new head pushed / new PR),
#      review-verdict, ci-pass / ci-fail / ci-infra, merged (PR + merge SHA), release-pass / release-gaps /
#      release-fail / release-blocked, claim-released (hold auto-released: its DEPENDS_ON merged), claim-expired,
#      queue-empty / queue-low, plus the older ones below. Only things newer than briefs/lane-queue/modes/.since
#      fire for the new event types (no history flood). Older classes kept:
#      ci-fail (ci-results RESULT: FAIL, urgent) / ci-infra (INFRA or BLOCKED, digest; auto-chain retries INFRA once),
#      release-fail (release-results RESULT: FAIL = staging broken, urgent) / release-gaps (PASS-GAPS, digest) /
#      release-blocked (BLOCKED, INFRA, PARTIAL; digest), lane-blocked (item rejected, or lane exited without its
#      result file; urgent), lane-stuck (live lane, no log/transcript growth for 20 min; urgent), queue-low (digest),
#      stall (urgent): a start gate (low memory, inodes, manual PAUSE) held > 15 min with work queued, an item waiting
#      on AFTER/DEPENDS_ON/worktree > 2 h, more than 3 supervisor (re)starts in an hour.
#   4. lane-supervisor-ensure.sh (restarts the watchdog if it died) and notify-webhook.sh --flush (retries, digest).
#   lane-events.sh --seed   mark everything that exists now as seen (no notifications)
#   lane-events.sh --scan   only step 3
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

export TZ="${FACTORY_TZ:-UTC}"
export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}"
B=${LANE_EVENTS_BRIEFS:-${BRIEFS_DIR}}; Q=$B/lane-queue; T=${LANE_EVENTS_TOOLS:-${FACTORY_BIN}}   # overrides: tests only
STATE=$B/.lane-events-state; SUPLOG=$B/lane-supervisor.log
MAX_LANES=5; STUCK_S=1200; QLOW_S=1200
MODE=${1:-all}
exec 5>>"$B/.lane-events.lock"; flock -n 5 || exit 0
touch "$STATE"
# shellcheck source=${FACTORY_LIB}/lane-lib.sh
source "${FACTORY_LIB}/lane-lib.sh"
SINCE=$(cat "$Q/modes/.since" 2>/dev/null); [[ "$SINCE" =~ ^[0-9]+$ ]] || SINCE=$(date +%s)
PRSCAN_S=50; HEADS=$B/.lane-events-heads; touch "$HEADS"
slog(){ printf '%s events: %s\n' "$(date '+%F %T %Z')" "$*" >>"$SUPLOG"; }
seen(){ grep -qxF "$1" "$STATE"; }
fire(){ # key event repo pr sha item detail; the key is marked seen only after notify accepted it (flow fix #9)
  local k=$1; shift
  seen "$k" && return 0
  [[ $MODE == --seed ]] && { echo "$k" >>"$STATE"; return 0; }
  slog "$1 $2#$3 ${4:0:8} $5: $6"
  if "$T/notify-webhook.sh" "$@" >/dev/null 2>&1 5>&-; then echo "$k" >>"$STATE"; else slog "notify failed for $k; will retry next run"; fi
}
rres(){ head -15 "$1" 2>/dev/null | tr -d '\r*' | sed -n 's/^RESULT: *\([A-Z-]*\).*/\1/p' | head -1; }
rhead(){ head -15 "$1" 2>/dev/null | tr -d '\r*' | sed -n 's/^HEAD: *\([0-9a-f-]*\).*/\1/p' | head -1; }
rfield(){ head -15 "$1" 2>/dev/null | tr -d '\r*' | sed -n "s/^$2: *\([A-Za-z-]*\).*/\1/p" | head -1; }
kv(){ sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1 | tr -d '\\'; }
item_pr(){ # $1 item name -> "repo pr" from the slug (core188, pr848, packs4, cloud12), else "box 0"
  if [[ "$1" =~ -(core|packs|cloud)([0-9]+)(-|$) ]]; then echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
  elif [[ "$1" =~ -(pr|plat)([0-9]+)(-|$) ]]; then echo "platform ${BASH_REMATCH[2]}"; else echo "box 0"; fi; }
now=$(date +%s)

if [[ $MODE == all ]]; then
  timeout 300 "$T/auto-chain.sh" </dev/null >/dev/null 2>&1 5>&- || { rc=$?; slog "auto-chain rc=$rc"; (( rc == 124 )) && fire "acto|$((now/1800))" supervisor-error box 0 - auto-chain "auto-chain.sh timed out (300 s)"; }
  timeout 300 "$T/auto-merge.sh" </dev/null >/dev/null 2>&1 5>&- || { rc=$?; slog "auto-merge rc=$rc"; fire "amerr|$((now/1800))" supervisor-error box 0 - auto-merge "auto-merge.sh exited rc=$rc"; }
  timeout 240 "$T/wave-promote.sh" </dev/null >/dev/null 2>&1 5>&- || slog "wave-promote rc=$?"   # Revenue Hub waves: Backlog -> Ready (self-throttled 300 s)
  # Refill (24/11): Ready Revenue Hub issues with no lane get a worktree, brief and build item (rh-refill.sh; FLOW.md 7c).
  # Fully detached (it may run lane-deps-install for minutes); own lock, own log, self-throttled 240 s.
  [[ -x "$T/rh-refill.sh" ]] && { setsid -f "$T/rh-refill.sh" </dev/null >/dev/null 2>&1 5>&- 6>&- || slog "rh-refill launch rc=$?"; }
  # UI catalog (FLOW.md section 12): when the Twenty version pinned in core differs from catalog/twenty-ui/LATEST, queue ONE
  # Sonnet build lane that refreshes the catalog and opens a PR. Queues only; self-throttled 10 min; mode ui-catalog (observe = WOULD only);
  # kill switch lane-queue/UI_CATALOG_OFF.
  [[ -x "$T/ui-catalog-trigger.sh" ]] && { timeout 120 "$T/ui-catalog-trigger.sh" </dev/null >/dev/null 2>&1 5>&- || slog "ui-catalog-trigger rc=$?"; }
  # Core CI fast path: prewarm the box-side baseline of the new dist/2.52 head (18/11). Fully detached since 23/11 23:59:
  # `setsid -f` forks it into its own session and returns at once, so it is never a child of this pump and the pump never
  # waits on it (a plain `setsid ... &` child kept lane-events in wait4 for the whole prewarm, holding .lane-events.lock).
  # Single instance via its own flock (briefs/.core-prewarm.lock); its own log ${TMPDIR:-/tmp}/lci/core/prewarm.log, launch
  # output to prewarm-launch.log. Pump lock fds 5 and 6 are closed for it.
  if [[ -x "$T/core-baseline-prewarm.sh" ]]; then
    mkdir -p ${TMPDIR:-/tmp}/lci/core
    setsid -f "$T/core-baseline-prewarm.sh" </dev/null >>${TMPDIR:-/tmp}/lci/core/prewarm-launch.log 2>&1 5>&- 6>&- || slog "prewarm launch rc=$?"
  fi
fi

# ---- ci-fail
for f in "$B"/ci-results/PR-*-*.md; do
  b=$(basename "$f" .md); [[ "$b" =~ ^PR-(core|platform|packs|cloud)-([0-9]+)$ ]] || continue
  res=$(rres "$f"); hd=$(rhead "$f")
  case "$res" in FAIL) ev=ci-fail ;; INFRA|BLOCKED) ev=ci-infra ;; PASS) ev=ci-pass; (( $(stat -c %Y "$f") >= SINCE )) || continue ;; *) continue;; esac
  cls=$(rfield "$f" CLASS); step=$(rfield "$f" FAILED_STEP)
  fire "ci|$b|$hd|$res" $ev "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$hd" "$b" "RESULT: $res CLASS=${cls:--} FAILED_STEP=${step:--} — $(sed -n '3,10p' "$f" | tr '\n' ' ' | cut -c1-500)"
done
# ---- release-fail
for f in "$B"/release-results/*.md; do
  b=$(basename "$f" .md)
  if [[ "$b" =~ ^(core|platform|cloud)-batch-([0-9]{8}-[0-9]{4})$ ]]; then :   # batched release (FLOW.md 7b): pr = batch-<id>
  else [[ "$b" =~ ^(core|platform|cloud)-([0-9]+)([-.].*)?$ ]] || continue; fi
  res=$(rres "$f"); hd=$(rhead "$f")
  # release split (flow fix #6): only FAIL (staging broken) is urgent
  case "$res" in FAIL) ev=release-fail ;; PASS-GAPS) ev=release-gaps ;; INFRA|BLOCKED|PARTIAL) ev=release-blocked ;; PASS) ev=release-pass; (( $(stat -c %Y "$f") >= SINCE )) || continue ;; *) continue;; esac
  rpr=${BASH_REMATCH[2]}; [[ "$b" == *-batch-* ]] && rpr="batch-$rpr"
  fire "rel|$b|$hd|$res" $ev "${BASH_REMATCH[1]}" "$rpr" "$hd" "$b" "RESULT: $res — $(sed -n '3,8p' "$f" | tr '\n' ' ' | cut -c1-600)"
done
# ---- lane-blocked: rejected items
for f in "$Q"/rejected/*.lane.*; do
  [[ -f "$f" ]] || continue
  rr=$(sed -n 's/^REJECTED_REASON=//p' "$f" | tail -1 | cut -c1-300); rev=lane-blocked
  [[ "$rr" == *superseded:* ]] && rev=lane-superseded
  read -r ipr_repo ipr_n < <(item_pr "$(basename "$f")")
  fire "rej|$(basename "$f")" $rev "$ipr_repo" "$ipr_n" - "$(basename "$f")" "rejected: $rr"
done
# ---- started items: exited without EXPECT result (blocked) / live but silent (stuck)
for f in "$Q"/started/*.lane.*; do
  [[ -f "$f" ]] || continue
  (( now - $(stat -c %Y "$f") > 86400 )) && continue
  grep -q '^REQUEUED_AT=' "$f" && continue
  pid=$(sed -n 's/^STARTED_PID=//p' "$f" | tail -1); lg=$(sed -n 's/^STARTED_LOG=//p' "$f" | tail -1)
  exp=$(sed -n 's/^EXPECT=//p' "$f" | tail -1); cwd=$(sed -n 's/^STARTED_CWD=//p' "$f" | tail -1)
  nm=$(basename "$f"); item=${nm%%.lane*}
  rf=$(sed -n 's/^RESULT_FILE=//p' "$f" | tail -1); [[ -n "$rf" ]] || rf=$exp
  sat=$(date -d "$(kv "$f" STARTED_AT)" +%s 2>/dev/null || stat -c %Y "$f")
  # 11/12/2026: started files can get a fresh mtime (box restore touched all 5757 on 11/12 05:30); judge age by STARTED_AT
  # too, so an old lane's reused PID never raises a false lane-stuck.
  (( now - sat > 86400 )) && continue
  read -r ipr_repo ipr_n < <(item_pr "$item")
  if (( sat >= SINCE )); then
    fire "lstart|$nm" lane-started "$ipr_repo" "$ipr_n" - "$item" "lane started: KIND=$(kv "$f" KIND) MODEL=$(kv "$f" MODEL) ENGINE=$(kv "$f" STARTED_ENGINE | sed 's/^$/claude/') pid ${pid:-?} cwd $cwd; result file ${rf:-none}; $(kv "$f" NOTE | cut -c1-200)"
  fi
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && [[ "$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" =~ ^(claude|codex)\  ]] \
     && [[ -z "$cwd" || "$(readlink "/proc/$pid/cwd" 2>/dev/null)" == "$cwd" ]]; then
    # 13/12/2026 PID reuse guard (same as lane_alive): 20-pr2083-ci's old pid was reused by another lane -> false lane-stuck.
    act=$(stat -c %Y "$lg" 2>/dev/null || echo 0)
    pd="$HOME/.claude/projects/$(printf '%s' "$cwd" | sed 's/[^A-Za-z0-9]/-/g')"
    j=$(ls -t "$pd"/*.jsonl 2>/dev/null | head -1); [[ -n "$j" ]] && { jt=$(stat -c %Y "$j"); (( jt > act )) && act=$jt; }
    # Codex lanes (28/11/2026): newest Codex rollout of this cwd counts as activity too
    if [[ "$(sed -n 's/^STARTED_ENGINE=//p' "$f" | tail -1)" == codex ]]; then
      while IFS= read -r j; do head -c 4000 "$j" 2>/dev/null | grep -qF "\"cwd\":\"$cwd\"" && { jt=$(stat -c %Y "$j"); (( jt > act )) && act=$jt; }; done < <(find "$HOME/.codex/sessions" -name 'rollout-*.jsonl' -mmin -30 2>/dev/null)
    fi
    st=$(stat -c %Y "$f")
    (( act < st )) && act=$st
    # A lane blocked in remote-core-ci.sh / remote-plat-ci.sh is polling a remote-runner run (own 3h timeout); not stuck.
    pstree -a "$pid" 2>/dev/null | grep -qE 'remote-(core|plat)-ci\.sh' && act=$now
    if (( now - act > STUCK_S )); then
      fire "stuck|$nm|$act" lane-stuck box 0 - "$item" "pid $pid: no log/transcript growth for $(( (now-act)/60 )) min (cwd $cwd)"
    fi
    continue
  fi
  # lane-finished: process gone and its result file written after the start (and after the notify-all switch)
  if [[ -n "$rf" && -f "$rf" ]] && (( $(stat -c %Y "$rf") >= sat && $(stat -c %Y "$rf") >= SINCE )); then
    r_res=$(rres "$rf"); r_v=$(rfield "$rf" VERDICT); r_h=$(rhead "$rf"); r_nx=$(rfield "$rf" NEXT)
    fire "lfin|$nm" lane-finished "$ipr_repo" "$ipr_n" "${r_h:--}" "$item" "lane finished: KIND=$(kv "$f" KIND) RESULT: ${r_res:-?}${r_v:+ VERDICT: $r_v} HEAD: ${r_h:--} NEXT: ${r_nx:-?} (result $rf)"
    continue
  fi
  [[ -n "$exp" ]] || continue
  [[ -f "$exp" && "$exp" -nt "$f" ]] && continue
  [[ -n "$lg" ]] && grep -qiE "hit your .*limit" "$lg" 2>/dev/null && continue
  # a later start of the same item supersedes this one
  ls "$Q"/started/"$item".lane.* 2>/dev/null | sort | tail -1 | grep -qxF "$f" || continue
  [[ -e "$Q/$item.lane" ]] && continue
  fire "noexp|$nm" lane-blocked box 0 - "$item" "lane exited without its expected result $exp (see $lg)"
done
# ---- queue-low
nq=$(ls "$Q"/*.lane 2>/dev/null | wc -l); nl=$(pgrep -fc '^(claude --model |codex exec -p factory-lane )' 2>/dev/null || echo 0)
if (( nq < 2 && nl < MAX_LANES )) && [[ ! -e "$Q/PAUSE" ]]; then
  qst="$nq"; prevq=$(sed -n 's/^qstate|//p' "$STATE" | tail -1)
  last=$(sed -n 's/^qlow|//p' "$STATE" | tail -1); last=${last:-0}
  # fire on every change of (queue, lanes) while low, and as a reminder every QLOW_S while it stays low
  if [[ "$qst" != "$prevq" ]] || (( now - last >= QLOW_S )); then
    echo "qlow|$now" >>"$STATE"; echo "qstate|$qst" >>"$STATE"
    if [[ $MODE != --seed ]]; then
      qev=queue-low; (( nq == 0 )) && qev=queue-empty
      slog "$qev queue=$nq lanes=$nl/$MAX_LANES"
      "$T/notify-webhook.sh" $qev box 0 "$now" - "queue=$nq lanes=$nl/$MAX_LANES; ARCH-SIMPLIFY refill needed. WOULD: refill (mode auto-refill=$(ll_mode auto-refill): the Orchestrator picks and queues the next Ready items)" >/dev/null 2>&1 5>&- || true
    fi
  fi
else
  sed -n 's/^qstate|//p' "$STATE" | tail -1 | grep -qx 'ok' || echo "qstate|ok" >>"$STATE"
fi
# ---- stall alerts (flow fix #8)
if [[ -f "$Q/.gate" ]]; then
  read -r gk gs <"$Q/.gate"
  if [[ "$gk" =~ ^(hold-low-memory|hold-inodes|paused)$ ]] && (( now - ${gs:-now} > 900 )) && ls "$Q"/*.lane >/dev/null 2>&1; then
    manual=1; [[ "$gk" == paused ]] && grep -q '^UNTIL=' "$Q/PAUSE" 2>/dev/null && ! grep -q '^OWNER=' "$Q/PAUSE" 2>/dev/null && manual=0
    (( manual )) && fire "gate|$gk|$gs" stall box 0 - "$gk" "start gate '$gk' has held for $(( (now-gs)/60 )) min with $(ls "$Q"/*.lane | wc -l) item(s) queued$([[ $gk == paused ]] && echo "; PAUSE: $(grep -E '^(OWNER|REASON)=' "$Q/PAUSE" 2>/dev/null | tr '\n' ' ' | cut -c1-200)")"
  fi
fi
for w in "$Q"/.waits/*; do
  [[ -f "$w" ]] || continue; it=$(basename "$w")
  [[ -e "$Q/$it.lane" ]] || { rm -f "$w"; continue; }
  ws=$(head -1 "$w")
  (( now - ${ws:-now} > 7200 )) && fire "wait|$it|$ws" stall box 0 - "$it" "queued item has waited $(( (now-ws)/60 )) min: $(sed -n 2p "$w" | cut -c1-300)"
done
hr_ago=$(date -d '-1 hour' '+%F %T')
nre=$(awk -v t="$hr_ago" 'substr($0,1,19) >= t && /ensure: started supervisor/' "$SUPLOG" 2>/dev/null | wc -l)
(( nre > 3 )) && fire "restarts|$(( now / 10800 ))" stall box 0 - lane-supervisor "$nre supervisor (re)starts by the watchdog in the last hour (box pauses, crashes?); see lane-supervisor.log"
# ---- lane-reaped (supervisor reaper stopped a lane that had written its result)
while IFS= read -r ln; do
  t=$(date -d "${ln:0:19}" +%s 2>/dev/null) || continue; (( t >= SINCE )) || continue
  nm=$(sed -n 's/^[0-9-]* [0-9:]* [A-Z]* reap \([^:]*\):.*/\1/p' <<<"$ln"); [[ -n "$nm" ]] || continue
  read -r ipr_repo ipr_n < <(item_pr "${nm%%.lane*}")
  fire "reap|$nm|$t" lane-reaped "$ipr_repo" "$ipr_n" - "${nm%%.lane*}" "reaper stopped the lane: ${ln#* reap }"
done < <(tail -n 400 "$SUPLOG" 2>/dev/null | grep -E '^[0-9-]{10} [0-9:]{8} [A-Z]+ reap ')
# ---- review verdicts (any review file with machine lines written since the switch)
for f in "$B"/reviews/PR-*REVIEW*.md; do
  [[ -f "$f" ]] || continue; b=$(basename "$f" .md)
  [[ "$b" =~ ^PR-((core|packs|cloud)-)?([0-9]+)-REVIEW(-R[0-9]+)?$ ]] || continue
  m=$(stat -c %Y "$f"); (( m >= SINCE )) || continue
  v=$(rfield "$f" VERDICT); [[ -n "$v" ]] || continue
  rr=${BASH_REMATCH[2]:-platform}; rn=${BASH_REMATCH[3]}; hd=$(rhead "$f")
  fire "rv|$b|$hd|$v" review-verdict "$rr" "$rn" "${hd:--}" "$b" "VERDICT: $v HEAD: ${hd:--} NEXT: $(rfield "$f" NEXT) (reviews/$b.md)"
done
# ---- PR scan (gh, at most every PRSCAN_S): new heads, new PRs, merges; claim sweep (holds + expiries)
lastscan=$(sed -n 's/^prscan|//p' "$STATE" | tail -1); lastscan=${lastscan:-0}
if [[ $MODE != --seed ]] && (( now - lastscan >= PRSCAN_S )); then
  echo "prscan|$now" >>"$STATE"
  for short in core platform packs cloud; do
    repo=${TARGET_ORG}/$short
    oj=$(timeout 90 "${FACTORY_LIB}/gh-rest.py" pr-list "$repo" open 60 2>/dev/null) || { slog "pr scan: gh list open failed $repo"; continue; }
    while IFS='|' read -r n hd ca title; do
      [[ -n "$n" ]] || continue
      prev=$(awk -v k="$short#$n" '$1==k{h=$2} END{print h}' "$HEADS")
      [[ "$prev" == "$hd" ]] && continue
      echo "$short#$n $hd" >>"$HEADS"
      cts=$(date -d "$ca" +%s 2>/dev/null || echo 0)
      if [[ -n "$prev" ]]; then
        fire "head|$short#$n|$hd" pr-head "$short" "$n" "$hd" "push" "new head ${hd:0:12} (was ${prev:0:12}): ${title:0:120}"
      elif (( cts >= SINCE )); then
        fire "head|$short#$n|$hd" pr-head "$short" "$n" "$hd" "new-pr" "new PR, head ${hd:0:12}: ${title:0:120}"
      fi
    done < <(jq -r '.[] | [.number, .headRefOid, .createdAt, (.title|gsub("\\|";"/"))] | join("|")' <<<"$oj")
    mj=$(timeout 90 "${FACTORY_LIB}/gh-rest.py" pr-list "$repo" merged 15 2>/dev/null) || continue
    while IFS='|' read -r n hd msha mat base title; do
      [[ "$msha" =~ ^[0-9a-f]{40}$ ]] || continue
      mts=$(date -d "$mat" +%s 2>/dev/null || echo 0); (( mts >= SINCE )) || continue
      seen "merged|$short#$n|$msha" && continue
      by=hand; grep -q "$short#$n MERGED head=$hd" "$B/auto-merge.log" 2>/dev/null && by=auto-merge
      rel="WOULD: tools/queue-release.sh $short $n $msha (mode auto-release=$(ll_mode auto-release))"
      [[ $short == packs ]] && rel="no staging release for packs"
      if [[ $short != packs ]] && ll_auto auto-release && [[ $by == hand ]]; then
        timeout 120 "$T/auto-merge.sh" --release "$short" "$n" "$msha" "$hd" </dev/null >/dev/null 2>&1 5>&- && rel="release queued by auto-merge.sh --release (auto-release=auto)"
      fi
      fire "merged|$short#$n|$msha" merged "$short" "$n" "$msha" "merge" "merged $short#$n into $base by $by at $(date -d "$mat" '+%H:%M %Z'): merge SHA $msha (head ${hd:0:12}); ${title:0:100}. $rel"
    done < <(jq -r '.[] | [.number, .headRefOid, (.mergeCommit.oid // ""), .mergedAt, .baseRefName, (.title|gsub("\\|";"/"))] | join("|")' <<<"$mj")
  done
  while IFS= read -r ln; do
    [[ -n "$ln" ]] || continue
    w=${ln%% *}; ref=$(cut -d' ' -f2 <<<"$ln"); cr=${ref%%#*}; cn=${ref##*#}
    case "$w" in
      released) fire "claimrel|$ln|$now" claim-released "$cr" "$cn" - "claim" "hold auto-released: $ln. Scripts may act on $ref again (per mode flags)." ;;
      expired) fire "claimexp|$ln" claim-expired "$cr" "$cn" - "claim" "claim expired: $ln" ;;
    esac
  done < <(timeout 120 "$T/claim-pr.sh" sweep 2>/dev/null 5>&-)
  if (( $(wc -l <"$HEADS") > 3000 )); then tail -n 1500 "$HEADS" >"$HEADS.tmp" && mv -f "$HEADS.tmp" "$HEADS"; fi
fi
# ---- keep the watchdog alive (ensure restarts it if dead) and flush notifications (retries)
[[ $MODE == all ]] && timeout 60 "$T/lane-supervisor-ensure.sh" </dev/null >/dev/null 2>&1 5>&-
[[ $MODE != --seed ]] && timeout 120 "$T/notify-webhook.sh" --flush </dev/null >/dev/null 2>&1 5>&-
# batched staging releases (FLOW.md 7b; mode release-batch): queue one release lane per ripe batch
[[ $MODE == all ]] && timeout 120 "$T/release-batch.sh" flush </dev/null >/dev/null 2>&1 5>&-
# DoD auto-release (FACT-12): after merges/releases, per planned version with `production: none`, run version-release.sh --dry
# (read only); only when its DoD is all green call the real run. Kill switch lane-queue/VERSION_RELEASE_OFF. Self-throttled
# (10 min, REST reads); a version that released (exit 0) is not tried again. Production-exists versions are never touched.
if [[ $MODE == all && -x "$T/version-release.sh" && ! -e "$Q/VERSION_RELEASE_OFF" ]]; then
  vlast=$(sed -n 's/^vrel|//p' "$STATE" | tail -1); vlast=${vlast:-0}
  if (( now - vlast >= 600 )); then
    echo "vrel|$now" >>"$STATE"
    for vs in "$T"/versions/*/scope.md; do
      [[ -f "$vs" ]] || continue; vv=$(basename "$(dirname "$vs")")
      grep -qx 'status: planned' "$vs" && grep -qx 'production: none' "$vs" || continue
      seen "vreldone|$vv" && continue
      timeout 300 "$T/version-release.sh" "$vv" --dry </dev/null >/dev/null 2>&1 5>&- || continue   # not green: nothing to do
      slog "version-release: $vv DoD all green; releasing"
      if timeout 300 "$T/version-release.sh" "$vv" </dev/null >>"$SUPLOG" 2>&1 5>&-; then echo "vreldone|$vv" >>"$STATE"
      else fire "vrelfail|$vv|$(( now / 21600 ))" supervisor-error box 0 - version-release "version-release.sh $vv failed after a green dry run (see lane-supervisor.log)"; fi
    done
  fi
fi
# off-box watchdog heartbeat (Phase 3, FLOW.md section 11; self-throttled to one push per 4 min)
[[ $MODE == all ]] && timeout 40 "$T/factory-heartbeat.sh" </dev/null >/dev/null 2>&1 5>&-
# Trim only the noisy bookkeeping keys (prscan/qlow/qstate/head); dedupe keys for results (rel, lblk, ci, rv, ...) are kept,
# because results/ still holds old files and dropping their keys re-emitted ~600 stale events on 25/11/2026.
# ci/rel/rv keys are item+SHA(+result/verdict) only — never mtime — so a box replacement that refreshes file mtimes cannot replay them.
if (( $(wc -l <"$STATE") > 5000 )); then { grep -vE '^(prscan|qlow|qstate|head)\|' "$STATE"; grep -E '^(prscan|qlow|qstate|head)\|' "$STATE" | tail -n 300; } >"$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"; fi
exit 0
