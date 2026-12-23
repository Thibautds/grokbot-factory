#!/usr/bin/env bash
# auto-merge.sh: the Orchestrator's merge automation (owner 18/11: remove all wait time). No LLM.
#   auto-merge.sh [--dry-run] [--ready-drafts] [<repo> <pr>]
# Without <repo> <pr>: every briefs/ci-results/PR-<repo>-<n>.md with RESULT: PASS.
# Merges a PR only when ALL hold (re-checked live via gh right before the merge):
#   - ci-results says RESULT: PASS and HEAD: is exactly the current PR head (40 chars)
#   - the latest `${CI_COMMENT_MARKER}` comment says PASS for exactly that head (PRECHECK-CONTRACT merge rule)
#   - the head is review-approved: the newest review of the head has VERDICT: APPROVE (legacy prose for files
#     before the contract), or the CI lane attests REBASED_FROM/RANGE_DIFF: equal of an approved SHA, or the head is a
#     pure rebase (same ordered patch-ids) of an approved SHA (lane-lib ll_approved; flow fix #7)
#   - not claimed by a Orchestrator actor (tools/claim-pr.sh; flow fix #3)
#   - PR open, base main (platform/packs/cloud) or dist/2.52 (core; stacked PRs are skipped), a review:* label,
#     body first line "Closes ...#N" or "Part of ...#N" (core: "Part of" only), up to date with its base
#   - not in the never-merge list; not a draft (unless --ready-drafts or lane-queue/AUTO_MERGE_READY_DRAFTS
#     exists: then `gh pr ready` first, as in DEV-LEAD-RULES §7)
# Then: gh pr merge --rebase --match-head-commit <head>, and the staging release: release-batch.sh route (risk routing +
# batches, FLOW.md 7b; mode release-batch) or, while that mode is observe, queue-release.sh for the merge SHA.
# Behind its base -> queue-ci.sh re-runs CI (the CI lane rebases); nothing is merged.
# Kill switch: briefs/lane-queue/AUTO_MERGE_OFF. Never callable from a lane (gh pr merge is denied there).
# Never deploys; never production. Merges are sequential: at most one per repo per run.
# Observe mode (FLOW.md, 18/11 14:43): flags in briefs/lane-queue/modes/ (lane-lib ll_auto): auto-merge (gh pr ready +
#   merge), auto-rebase (behind-base CI requeue), auto-release (queue-release.sh after a merge). observe (default) =
#   one WOULD line (ll_would) per head, nothing done. auto-merge.sh --release <short> <pr> <merge-sha> <head> queues the
#   release for a merge done by hand (lane-events calls it only when auto-release=auto).
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

export TZ="${FACTORY_TZ:-UTC}"
export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}"
B=${BRIEFS_DIR}; Q=$B/lane-queue; T=${FACTORY_BIN}; CR="${AUTO_MERGE_CR:-$B/ci-results}"   # AUTO_MERGE_CR: tests only
LOGF="${AUTO_MERGE_LOG:-$B/auto-merge.log}"; SUPLOG=$B/lane-supervisor.log; STATE="${AUTO_MERGE_STATE:-$B/.auto-merge-state}"   # AUTO_MERGE_STATE: tests only
# shellcheck source=${FACTORY_LIB}/lane-lib.sh
source "${LANE_LIB_OVERRIDE:-${FACTORY_LIB}/lane-lib.sh}"   # LANE_LIB_OVERRIDE: tests only
GH="${AUTO_MERGE_GH:-gh}"   # AUTO_MERGE_GH: tests only (mock)
NEVER_core=" 57 40 56 "; NEVER_platform=" 712 714 717 719 720 385 393 401 "; NEVER_packs=" "; NEVER_cloud=" "
RELEASE_HOLD_APPS=" scope ai-dashboards "   # platform apps that need a Orchestrator release decision (Scope on hold, AI frozen)
DRY=0; READY=0; ONE_REPO=""; ONE_PR=""
for a in "$@"; do case "$a" in --dry-run) DRY=1;; --ready-drafts) READY=1;; *) if [[ -z "$ONE_REPO" ]]; then ONE_REPO=$a; else ONE_PR=$a; fi;; esac; done
[[ -e "$Q/AUTO_MERGE_READY_DRAFTS" ]] && READY=1

log(){ local m; m="$(date '+%F %T %Z') $*"; echo "$m" >>"$LOGF"; (( DRY )) && echo "$m"; return 0; }
slog(){ (( DRY )) || printf '%s auto-merge: %s\n' "$(date '+%F %T %Z')" "$*" >>"$SUPLOG"; }
notify(){ (( DRY )) && { echo "  (dry-run) would notify: $*"; return 0; }; "$T/notify-webhook.sh" "$@" >/dev/null 2>&1 || true; }
seen(){ grep -qxF "$1" "$STATE" 2>/dev/null; }
mark(){ (( DRY )) || echo "$1" >>"$STATE"; }

if [[ -e "$Q/AUTO_MERGE_OFF" ]]; then log "AUTO_MERGE_OFF present; nothing done"; exit 0; fi
exec 7>>"${AUTO_MERGE_LOCK:-$B/.auto-merge.lock}"   # AUTO_MERGE_LOCK: tests only
flock -n 7 || { (( DRY )) && echo "another auto-merge run holds the lock"; exit 0; }

# ---- one PR; echoes nothing; returns 0 merged, 1 skipped, 2 transient
try_pr() {
  local short=$1 n=$2 f="$CR/PR-$1-$2.md" gh_repo="${TARGET_ORG}/$1" want_base=main never_var="NEVER_$1"
  [[ $short == core ]] && want_base=dist/2.52
  local never=${!never_var}
  [[ -f "$f" ]] || { log "$short#$n: no ci-results file"; return 1; }
  [[ "$(head -1 "$f" | tr -d '\r')" == "RESULT: PASS" ]] || return 1
  local cihead; cihead=$(sed -n 's/^HEAD: *\([0-9a-f]\{40\}\).*/\1/p' "$f" | head -1)
  [[ -n "$cihead" ]] || { log "$short#$n: ci-results has no 40-char HEAD"; return 1; }
  seen "done $short-$n $cihead" && return 1
  if ll_claimed "$short" "$n"; then log "$short#$n: claimed ($LL_CLAIM); skipped"; return 1; fi
  local why="" ev=ci-pass
  if [[ "$never" == *" $n "* ]]; then why="never-merge list"; fi
  # REST unless a test mock (24/11: GraphQL budget)
  local j; j=$(if [[ -n "${AUTO_MERGE_GH:-}" ]]; then "$GH" pr view "$n" -R "$gh_repo" --json state,isDraft,headRefOid,headRefName,baseRefName,body,labels,comments,title; else timeout 90 "${FACTORY_LIB}/gh-rest.py" pr-view "$gh_repo" "$n"; fi 2>/dev/null) \
    || { log "$short#$n: gh pr view failed"; return 2; }
  local st head base draft body1 labels lci lci_res lci_head
  st=$(jq -r .state <<<"$j"); head=$(jq -r .headRefOid <<<"$j"); base=$(jq -r .baseRefName <<<"$j"); draft=$(jq -r .isDraft <<<"$j")
  body1=$(jq -r '(.body // "") | split("\n") | map(select(test("\\S") and (test("^\\s*<!--.*-->\\s*$") | not))) | .[0] // ""' <<<"$j" | tr -d '\r')
  labels=$(jq -r '[.labels[].name | select(startswith("review:"))] | join(",")' <<<"$j")
  lci=$(jq -r '[.comments[] | select(.body | startswith("${CI_COMMENT_MARKER}"))] | last | .body // ""' <<<"$j")
  lci_res=$(grep -m1 -oE '\*\*Result:\*\* *`?[A-Z]+' <<<"$lci" | grep -oE '[A-Z]+$')
  lci_head=$(grep -m1 -oE '\*\*Head SHA:\*\* *`?[0-9a-f]{40}' <<<"$lci" | grep -oE '[0-9a-f]{40}$')
  if [[ "$st" != OPEN ]]; then mark "done $short-$n $cihead"; log "$short#$n: $st; nothing to do"; return 1; fi
  if [[ -z "$why" && "$head" != "$cihead" ]]; then
    log "$short#$n: ci-results HEAD ${cihead:0:8} is not the live head ${head:0:8} (auto-chain queues CI for the new head)"; return 2
  fi
  [[ -z "$why" && "$base" != "$want_base" ]] && why="base is $base, not $want_base (stacked PR: merge its parent first)"
  [[ -z "$why" && -z "$labels" ]] && { why="no review:* label"; ev=stall; }
  # PO hold (owner 23/11): label po-hold, or head branch prefix listed in lane-queue/MERGE_HOLD_BRANCHES -> never auto-merge
  # review:full does NOT block (owner 23/11 20:37: review:full may auto-merge on green CI); only po-hold / wait-thibaut / the branch list do.
  [[ -z "$why" ]] && jq -e '[.labels[].name] | (index("po-hold") or index("wait-thibaut"))' <<<"$j" >/dev/null && why="po-hold/wait-thibaut label (PO approval needed; Orchestrator merges by hand)"
  # Phase 1 merge-hold record (single writer: merge-hold.sh); blocks even when the label was removed
  [[ -z "$why" ]] && awk -F'\t' -v r="$short" -v n="$n" '$1==r && $2==n{f=1} END{exit !f}' "$B/state/merge-holds.tsv" 2>/dev/null && why="merge-hold record (merge-hold.sh; wait-thibaut)"
  if [[ -z "$why" && -s "$Q/MERGE_HOLD_BRANCHES" ]]; then
    local hbr; hbr=$(jq -r .headRefName <<<"$j")
    while read -r pfx; do [[ -n "$pfx" && "$pfx" != \#* && "$hbr" == "$pfx"* ]] && { why="branch $hbr on MERGE_HOLD_BRANCHES (PO approval needed)"; break; }; done < "$Q/MERGE_HOLD_BRANCHES"
  fi
  if [[ -z "$why" ]]; then
    if [[ $short == core ]]; then [[ "$body1" =~ ^Part\ of\ [A-Za-z/._-]*#[0-9]+ ]] || { why="core body first line must be 'Part of #N' (got: ${body1:0:60})"; ev=stall; }
    else [[ "$body1" =~ ^(Closes|Part\ of)\ [A-Za-z/._-]*#[0-9]+ ]] || { why="body first line must be 'Closes #N' or 'Part of #N' (got: ${body1:0:60})"; ev=stall; }; fi
  fi
  [[ -z "$why" && "$lci_res" != PASS ]] && why="latest Local CI comment is '${lci_res:-missing}', not PASS"
  [[ -z "$why" && "$lci_head" != "$head" ]] && why="latest Local CI comment names ${lci_head:0:8}, not head ${head:0:8}"
  [[ -z "$why" ]] && ! ll_approved "$short" "$n" "$head" "$f" && why="head ${head:0:8} has no Approve review (and no attested pure rebase of an approved SHA)"
  [[ -z "$why" && "$draft" == true && $READY -eq 0 ]] && why="PR is a draft (create lane-queue/AUTO_MERGE_READY_DRAFTS or pass --ready-drafts to let auto-merge run gh pr ready, as in DEV-LEAD-RULES §7)"
  if [[ -n "$why" ]]; then
    log "$short#$n ${head:0:8}: not merged: $why"
    if ! seen "notified $short-$n $head $why"; then
      notify "$ev" "$short" "$n" "$head" "auto-merge" "CI PASS but not auto-merged: $why"; mark "notified $short-$n $head $why"
    fi
    return 1
  fi
  # Up to date with the base? (CI must have tested on the current base tip; DEV-LEAD-RULES §5 sequential merges)
  local behind; behind=$("$GH" api "repos/$gh_repo/compare/$want_base...$head" -q .behind_by 2>/dev/null)
  [[ "$behind" =~ ^[0-9]+$ ]] || { log "$short#$n: compare failed; retry later"; return 2; }
  if (( behind > 0 )); then
    local slug; case $short in platform) slug="pr$n";; *) slug="$short$n";; esac   # exact item name (flow fix #4: no *-*N-ci glob)
    if [[ -e "$Q/20-$slug-ci.lane" ]] || pgrep -f "^(claude --model |codex exec -p factory-lane ).*CI-$short-$n-brief.md" >/dev/null; then
      log "$short#$n: $behind behind $want_base; a CI lane is already queued/running"; return 2
    fi
    # caps (flow fix #2): 2 behind-base requeues per PR per 24 h, 2 CI runs per head, 6 automatic queues per PR per 24 h
    local nb nh na; nb=$(ll_cap_count "$short" "$n" behind "*" 86400); nh=$(ll_cap_count "$short" "$n" ci "$head"); na=$(ll_cap_count "$short" "$n" "*" "*" 86400)
    if (( nb >= LL_CAP_BEHIND_PER_PR || nh >= LL_CAP_CI_PER_HEAD || na >= LL_CAP_REQUEUES_PER_DAY )); then
      log "$short#$n ${head:0:8}: $behind behind $want_base; cap reached (behind=$nb/24h ci-on-head=$nh auto=$na/24h); not re-queuing"
      if ! seen "notified-cap $short-$n $head"; then
        notify cap-reached "$short" "$n" "$head" auto-merge "CI PASS but $behind behind $want_base and the requeue cap is reached (behind-base $nb/$LL_CAP_BEHIND_PER_PR per 24 h, CI on head $nh/$LL_CAP_CI_PER_HEAD, automatic $na/$LL_CAP_REQUEUES_PER_DAY per 24 h). Orchestrator decides."
        mark "notified-cap $short-$n $head"
      fi
      return 1
    fi
    if ! ll_auto auto-rebase && (( ! DRY )); then
      ll_would auto-rebase "$short" "$n" "$head" "behind-base" "tools/queue-ci.sh $short $n $head (CI PASS, approved, but $behind commit(s) behind $want_base: CI lane rebases and re-runs CI)"
      return 1
    fi
    log "$short#$n ${head:0:8}: $behind commit(s) behind $want_base -> queue-ci.sh (lane rebases, re-runs CI)"
    (( DRY )) && return 2
    if CLAIM_OWNER=script "$T/queue-ci.sh" "$short" "$n" "$head" >>"$LOGF" 2>&1; then
      ll_cap_add "$short" "$n" behind "$head"; ll_cap_add "$short" "$n" ci "$head"
    else log "$short#$n: queue-ci failed"; notify lane-blocked "$short" "$n" "$head" auto-merge "behind $want_base and queue-ci.sh failed"; fi
    slog "$short#$n behind $want_base by $behind; re-queued CI"
    return 2
  fi
  if ! ll_auto auto-merge && (( ! DRY )); then
    ll_would auto-merge "$short" "$n" "$head" "merge" "$([[ $draft == true ]] && echo "gh pr ready $n -R $gh_repo + ")gh pr merge $n -R $gh_repo --rebase --match-head-commit $head (CI PASS on exact head, Local CI PASS, approved: ${LL_APPROVED_VIA:-review}, up to date with $want_base), then queue-release"
    return 1
  fi
  if (( DRY )); then log "$short#$n ${head:0:8}: DRY-RUN would$([[ $draft == true ]] && echo " gh pr ready +") gh pr merge --rebase --match-head-commit $head"; return 0; fi
  if [[ "$draft" == true ]]; then "$GH" pr ready "$n" -R "$gh_repo" >>"$LOGF" 2>&1 || { log "$short#$n: gh pr ready failed"; return 2; }; fi
  if ! "$GH" pr merge "$n" -R "$gh_repo" --rebase --match-head-commit "$head" >>"$LOGF" 2>&1; then
    log "$short#$n ${head:0:8}: gh pr merge failed"; slog "$short#$n merge FAILED (see auto-merge.log)"
    notify ci-pass "$short" "$n" "$head" auto-merge "CI PASS; gh pr merge failed (see briefs/auto-merge.log)"; return 2
  fi
  local msha="" i
  for i in 1 2 3 4 5 6; do
    msha=$("$GH" pr view "$n" -R "$gh_repo" --json state,mergeCommit -q 'select(.state=="MERGED") | .mergeCommit.oid' 2>/dev/null)
    [[ "$msha" =~ ^[0-9a-f]{40}$ ]] && break; sleep 5
  done
  mark "done $short-$n $cihead"
  log "$short#$n MERGED head=$head merge=$msha"; slog "MERGED $short#$n head=${head:0:8} merge=${msha:0:8} ($(jq -r .title <<<"$j" | cut -c1-80))"
  queue_release "$short" "$n" "$msha" "$head"; ll_auto auto-release && mark "released $short-$n $msha"
  return 0
}

queue_release() { # $1 short $2 pr $3 merge sha $4 head
  local short=$1 n=$2 msha=$3 head=$4 apps=() hold="" a after="" f
  if [[ $short == packs ]]; then log "packs#$n: no staging release lane for packs"; return 0; fi
  if ! ll_auto auto-release && (( ! DRY )); then
    ll_would auto-release "$short" "$n" "$msha" "release" "tools/queue-release.sh $short $n $msha [apps from the PR's apps/* paths] (staging 00000000-0000-0000-0000-000000000000 release lane after the merge)"
    return 0
  fi
  [[ "$msha" =~ ^[0-9a-f]{40}$ ]] || { log "$short#$n: merge SHA unknown; release not queued"; notify release-fail "$short" "$n" "$head" auto-merge "merged but merge SHA unknown; release not queued"; return 0; }
  if [[ $short == platform ]]; then
    for a in $("$GH" pr view "$n" -R ${TARGET_ORG}/platform --json files -q '.files[].path' 2>/dev/null | sed -n 's#^apps/\([a-z0-9._-]*\)/.*#\1#p' | sort -u); do
      if [[ "$RELEASE_HOLD_APPS" == *" $a "* ]]; then hold="$hold $a"; else apps+=("$a"); fi
    done
  fi
  if [[ -n "$hold" ]]; then
    log "$short#$n: release NOT queued: touches held app(s)$hold"
    notify release-fail "$short" "$n" "$msha" auto-merge "merged; release not queued: touches held app(s)$hold (Orchestrator decides)"
    return 0
  fi
  # batching + risk routing (FLOW.md 7b): release-batch.sh decides (none / batch / immediate full-smoke). Exit 3 = mode
  # release-batch=observe (shadow only): keep the one-lane-per-merge release below. Any other error: fall back to it too.
  local rb=0; "$T/release-batch.sh" route "$short" "$n" "$msha" "${apps[@]+"${apps[@]}"}" $( (( DRY )) && echo --dry-run ) >>"$LOGF" 2>&1 || rb=$?
  if (( rb == 0 )); then log "$short#$n: release routed by release-batch.sh (see release-batch.log)"; return 0; fi
  # one staging release at a time: wait for a queued or running release lane
  local own; case "$short" in core) own="20-core${n}-release";; cloud) own="20-cloud${n}-release";; *) own="20-pr${n}-release";; esac
  for f in $(ls -1t "$Q"/*-release.lane 2>/dev/null) $(ls -1t "$Q"/started/*-release.lane.* 2>/dev/null | head -5); do
    local nm; nm=$(basename "$f"); nm=${nm%%.lane*}
    if [[ "$f" == "$Q"/started/* ]]; then
      local pid; pid=$(sed -n 's/^STARTED_PID=//p' "$f" | tail -1); [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || continue
    fi
    # 19/11/2026: a release lane for this same PR is already queued/running -> do not queue a duplicate (was: AFTER points at itself)
    if [[ "$nm" == "$own" ]]; then log "$short#$n: release already queued/running ($nm), not queueing a duplicate"; return 0; fi
    after=$nm; break
  done
  # only a FAIL (staging broken) holds the chain (flow fix #6): chain behind the newest release if it ended FAIL
  if [[ -z "$after" ]]; then
    f=$(ls -1t "$Q"/started/*-release.lane.* 2>/dev/null | head -1)
    if [[ -n "$f" ]]; then
      local rf; rf=$(sed -n 's/^EXPECT=//p' "$f" | tail -1)
      if [[ -n "$rf" && -f "$rf" && "$rf" -nt "$f" && "$(ll_result "$rf")" == FAIL ]]; then after=$(basename "$f"); after=${after%%.lane*}; fi
    fi
  fi
  if "$T/queue-release.sh" "$short" "$n" "$msha" "${apps[@]+"${apps[@]}"}" ${after:+--after=$after} >>"$LOGF" 2>&1; then
    log "$short#$n: release queued (apps: ${apps[*]:-none}${after:+, after $after})"; slog "release queued for $short#$n merge ${msha:0:8}"
  else
    log "$short#$n: queue-release failed"; notify release-fail "$short" "$n" "$msha" auto-merge "merged; queue-release.sh failed (see auto-merge.log)"
  fi
}

declare -A merged_repo=()
if [[ "$ONE_REPO" == --release ]]; then   # --release <short> <pr> <merge-sha> <head>: release for a merge done by hand
  set -- "$@"; shift_args=("$@")
  rs=${shift_args[1]:-}; rn=${shift_args[2]:-}; rm_sha=${shift_args[3]:-}; rh=${shift_args[4]:-}
  rs=${rs#lunta-}; [[ "$rs" =~ ^(core|platform|packs|cloud)$ && "$rn" =~ ^[0-9]+$ && "$rm_sha" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 --release <short> <pr> <merge-sha> [head]" >&2; exit 2; }
  if seen "released $rs-$rn $rm_sha"; then log "$rs#$rn: release for ${rm_sha:0:8} already handled"; exit 0; fi
  queue_release "$rs" "$rn" "$rm_sha" "${rh:--}"; ll_auto auto-release && mark "released $rs-$rn $rm_sha"; exit 0
fi
if [[ -n "$ONE_REPO" ]]; then
  case "$ONE_REPO" in lunta-*) ONE_REPO=${ONE_REPO#lunta-};; esac
  [[ "$ONE_PR" =~ ^[0-9]+$ ]] || { echo "usage: $0 [--dry-run] [--ready-drafts] [<repo> <pr>]" >&2; exit 2; }
  try_pr "$ONE_REPO" "$ONE_PR"; exit 0
fi
for f in "$CR"/PR-*-*.md; do
  b=$(basename "$f" .md); [[ "$b" =~ ^PR-(core|platform|packs|cloud)-([0-9]+)$ ]] || continue
  short=${BASH_REMATCH[1]}; n=${BASH_REMATCH[2]}
  [[ -n "${merged_repo[$short]:-}" ]] && continue
  [[ "$(head -1 "$f" | tr -d '\r')" == "RESULT: PASS" ]] || continue
  try_pr "$short" "$n"; rc=$?
  (( rc == 0 && DRY == 0 )) && merged_repo[$short]=1
done
exit 0
