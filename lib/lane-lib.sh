# lib/lane-lib.sh: shared helpers for auto-chain.sh, auto-merge.sh, lane-events.sh and queue scripts.
# Result contract: every lane's result file starts with fixed machine lines:
#   RESULT: <word>   HEAD: <40-hex or ->   NEXT: <word>     (reviews add VERDICT: APPROVE|FIXES|UNCLEAR)
# Scripts read only those lines (first 15 lines).

# Load central config if not already loaded
if [[ -z "${_FACTORY_CONFIG_LOADED:-}" ]]; then
  # shellcheck source=lib/config.sh
  source "$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
fi

LL_B="${LL_B:-${BRIEFS_DIR}}"
LL_R="${LL_R:-$LL_B/reviews}"
LL_CAPS="${LL_CAPS:-$LL_B/caps}"
LL_REPOS_DIR="${LL_REPOS_DIR:-${REPOS_DIR}}"
LL_CONTRACT_EPOCH="${LL_CONTRACT_EPOCH:-0}"


ll_field() { # $1 file $2 KEY -> value of the first "KEY: value" line in the first 15 lines (trimmed)
  [[ -f "$1" ]] || return 1
  head -15 "$1" | tr -d '\r' | sed -n "s/^\*\{0,2\}$2:\*\{0,2\} *\([^ ]*\).*/\1/p" | head -1 | tr -d '`*' | grep .
}
ll_result() { ll_field "$1" RESULT; }   # PASS | PASS-GAPS | FAIL | BLOCKED | INFRA | DONE ...

ll_verdict_legacy() { # prose heuristic (pre-contract review files only)
  awk '{ l=tolower($0); gsub(/\([^)]*\)/, "", l) }
    st==0 && l ~ /(verdict|approve|fixes required)/ { if (l ~ /fixes required/) {print "fixes"; exit} if (l ~ /(not|cannot|can.t|n.t|no) (be )?approv/) {print "unclear"; exit} if (l ~ /approve/) {print "approve"; exit} st=1; next }
    st==1 && NF { if (l ~ /fixes required/) {print "fixes"; exit} if (l ~ /(not|cannot|can.t|n.t|no) (be )?approv/) {print "unclear"; exit} if (l ~ /approve/) {print "approve"; exit} print "unclear"; exit }' "$1" | head -1 | grep . || echo unclear
}
ll_verdict() { # $1 review file -> approve | fixes | unclear
  local v; v=$(ll_field "$1" VERDICT)
  if [[ -n "$v" ]]; then
    case "${v^^}" in APPROVE|APPROVED) echo approve;; FIXES|FIXES-REQUIRED) echo fixes;; *) echo unclear;; esac; return 0
  fi
  if (( $(stat -c %Y "$1" 2>/dev/null || echo 0) < LL_CONTRACT_EPOCH )); then ll_verdict_legacy "$1"; else echo unclear; fi
}
ll_review_files() { # $1 short $2 pr -> review files (not briefs), newest first
  local s=$1 n=$2
  ls -t "$LL_R"/PR-"$n"-REVIEW.md "$LL_R"/PR-"$n"-REVIEW-R*.md "$LL_R"/PR-"$n"-R*-REVIEW.md "$LL_R"/PR-"$s"-"$n"-REVIEW*.md 2>/dev/null | grep -v BRIEF | grep -E "/PR-($n|$s-$n)-(R[0-9]+-)?REVIEW" | {
    if [[ $s == platform ]]; then grep -E "/PR-$n-REVIEW"; else grep -E "/PR-$s-$n-REVIEW"; fi; }
}
ll_review_sha() { # $1 review file -> reviewed head(s): the HEAD: line; legacy files: every distinct 40-hex SHA named
  local h; h=$(ll_field "$1" HEAD); [[ "$h" =~ ^[0-9a-f]{40}$ ]] && { echo "$h"; return 0; }
  (( $(stat -c %Y "$1" 2>/dev/null || echo 0) < LL_CONTRACT_EPOCH )) || return 1
  grep -oE '\b[0-9a-f]{40}\b' "$1" | awk '!s[$0]++' | head -6 | grep .
}
ll_review_on() { # $1 short $2 pr $3 sha -> newest review file for that exact sha
  local f h; for f in $(ll_review_files "$1" "$2"); do
    h=$(ll_field "$f" HEAD)
    if [[ "$h" =~ ^[0-9a-f]{40}$ ]]; then [[ "$h" == "$3" ]] && { echo "$f"; return 0; }; continue; fi
    grep -q "$3" "$f" && { echo "$f"; return 0; }
  done; return 1
}

# ---- pure rebase: same ordered patch-ids on top of the base (no review needed again)
ll_base_of() { factory_repo_base "$1"; }
ll_patchids() { git -C "$1" log --reverse --no-merges -p "$2" 2>/dev/null | git -C "$1" patch-id --stable 2>/dev/null | awk '{print $1}'; }
ll_pure_rebase() { # $1 short $2 old-sha $3 new-sha -> 0 if new is a pure rebase of old
  local s=$1 o=$2 n=$3 g="$LL_REPOS_DIR/$1" b mo mn a c cache="$LL_B/.pure-rebase-cache" now
  [[ "$o" =~ ^[0-9a-f]{40}$ && "$n" =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ "$o" == "$n" ]] && return 0
  grep -qxF "$s $o $n yes" "$cache" 2>/dev/null && return 0
  now=$(date +%s)
  c=$(awk -v k="$s $o $n" '$1" "$2" "$3==k && $4=="no"{t=$5} END{print t+0}' "$cache" 2>/dev/null)
  (( now - ${c:-0} < 600 )) && return 1
  b=origin/$(ll_base_of "$s")
  git -C "$g" fetch -q origin "$(ll_base_of "$s")" 2>/dev/null
  git -C "$g" cat-file -e "$o^{commit}" 2>/dev/null || git -C "$g" fetch -q origin "$o" 2>/dev/null
  git -C "$g" cat-file -e "$n^{commit}" 2>/dev/null || git -C "$g" fetch -q origin "$n" 2>/dev/null
  mo=$(git -C "$g" merge-base "$o" "$b" 2>/dev/null) && mn=$(git -C "$g" merge-base "$n" "$b" 2>/dev/null) || { echo "$s $o $n no $now" >>"$cache"; return 1; }
  a=$(ll_patchids "$g" "$mo..$o"); c=$(ll_patchids "$g" "$mn..$n")
  # commits of old that are already upstream (e.g. a merged parent of a stacked PR) drop out, as in git rebase
  if [[ "$mo" != "$mn" && -n "$a" ]]; then
    local up; up=$(ll_patchids "$g" "$mo..$b")
    [[ -n "$c" && -n "$up" ]] && up=$(grep -vxF -f <(echo "$c") <<<"$up")
    [[ -n "$up" ]] && a=$(grep -vxF -f <(echo "$up") <<<"$a")
  fi
  if [[ -n "$a" && "$a" == "$c" ]]; then echo "$s $o $n yes" >>"$cache"; return 0; fi
  echo "$s $o $n no $now" >>"$cache"; return 1
}

ll_approved() { # $1 short $2 pr $3 head [$4 ci-results file] -> 0 if head is approved; sets LL_APPROVED_VIA
  local s=$1 n=$2 h=$3 cr=${4:-} f a x k=0
  LL_APPROVED_VIA=""
  if f=$(ll_review_on "$s" "$n" "$h"); then
    [[ $(ll_verdict "$f") == approve ]] && { LL_APPROVED_VIA="review $(basename "$f")"; return 0; }
    return 1   # the newest review of this exact head is not an approval
  fi
  # CI lane attestation (machine lines; legacy prose accepted for pre-contract files)
  if [[ -n "$cr" && -f "$cr" && "$(ll_field "$cr" HEAD)" == "$h" ]]; then
    a=$(ll_field "$cr" REBASED_FROM)
    if [[ "$a" =~ ^[0-9a-f]{40}$ && "$(ll_field "$cr" RANGE_DIFF)" == equal ]] && f=$(ll_review_on "$s" "$n" "$a") && [[ $(ll_verdict "$f") == approve ]]; then
      LL_APPROVED_VIA="ci attestation REBASED_FROM ${a:0:8} ($(basename "$f"))"; return 0
    fi
    if grep -qiE 'range-diff (was )?all ?(`)?=' "$cr"; then
      a=$(grep -oiE 'approved `?[0-9a-f]{40}' "$cr" | grep -oE '[0-9a-f]{40}' | head -1)
      if [[ -n "$a" ]] && f=$(ll_review_on "$s" "$n" "$a") && [[ $(ll_verdict "$f") == approve ]]; then
        LL_APPROVED_VIA="ci prose attestation ${a:0:8}"; return 0; fi
    fi
  fi
  # Approval of SHA X carries over to head Y when Y is a pure rebase of X (same ordered patch-ids)
  for f in $(ll_review_files "$s" "$n"); do
    (( k++ >= 4 )) && break
    [[ $(ll_verdict "$f") == approve ]] || continue
    for x in $(ll_review_sha "$f"); do
      [[ "$x" =~ ^[0-9a-f]{40}$ && "$x" != "$h" ]] || continue
      a=$(ll_review_on "$s" "$n" "$x") || continue
      [[ "$a" == "$f" ]] || continue
      ll_pure_rebase "$s" "$x" "$h" && { LL_APPROVED_VIA="pure rebase of approved ${x:0:8} ($(basename "$f"))"; return 0; }
    done
  done
  return 1
}

# ---- caps (FLOW.md "Caps"): briefs/caps/<repo>-<pr>.tsv  "epoch<TAB>kind<TAB>head"
ll_cap_add() { mkdir -p "$LL_CAPS"; printf '%s\t%s\t%s\n' "$(date +%s)" "$3" "${4:--}" >>"$LL_CAPS/$1-$2.tsv"; }
ll_cap_count() { # $1 short $2 pr $3 kind ("*" = any) $4 head ("*" = any) [$5 window seconds, 0 = forever]
  local since=0; (( ${5:-0} > 0 )) && since=$(( $(date +%s) - $5 ))
  awk -F'\t' -v k="$3" -v h="$4" -v s="$since" '$1>=s && (k=="*"||$2==k) && (h=="*"||$3==h){c++} END{print c+0}' "$LL_CAPS/$1-$2.tsv" 2>/dev/null || echo 0
}
LL_CAP_REVIEWS_PER_HEAD=2; LL_CAP_CI_PER_HEAD=2; LL_CAP_REQUEUES_PER_DAY=6; LL_CAP_BEHIND_PER_PR=2

# ---- claims (FLOW.md "Ownership"): scripts skip PRs a Dev Lead actor (chat or routine) holds
ll_claimed() { local o; o=$($FACTORY_BIN/claim-pr.sh check "$1" "$2" script 2>/dev/null); [[ $? -eq 3 ]] && { LL_CLAIM="$o"; return 0; }; return 1; }

# ---- worktree reservation: a queued item's CWD or a live lane's cwd is reserved
ll_reserved_by() { # $1 path -> echoes the queued item / live pid holding it; 0 if reserved
  local p f c pid; p=$(readlink -f "$1" 2>/dev/null) || return 1
  for f in "$LL_B"/lane-queue/*.lane; do [[ -f "$f" ]] || continue
    c=$(sed -n 's/^CWD=//p' "$f" | tail -1); [[ -n "$c" && "$(readlink -f "$c" 2>/dev/null)" == "$p" ]] && { echo "queued $(basename "$f")"; return 0; }
  done
  for pid in $(pgrep -f '^(claude --model |codex exec -p lunta-lane )' 2>/dev/null); do
    [[ "$(readlink -f "/proc/$pid/cwd" 2>/dev/null)" == "$p" ]] && { echo "live lane pid $pid"; return 0; }
  done
  return 1
}

# ---- observe mode: every decision-making action has a mode flag
# briefs/lane-queue/modes/<action> = observe | auto. Missing or anything else = observe. In observe the script works
# out what it would do, logs one "WOULD:" line to briefs/observe-log.md and sends one `next-step` event to the Dev
# Lead (once per action|repo|pr|head|item), and does NOT do it. Flip with tools/set-mode.sh <action> auto|observe.
# Actions: auto-chain-review auto-chain-fix auto-chain-ci auto-rebase auto-merge auto-release auto-refill
LL_MODES="${LL_MODES_OVERRIDE:-$LL_B/lane-queue/modes}"
LL_OBS_LOG="${LL_OBS_LOG_OVERRIDE:-$LL_B/observe-log.md}"
LL_OBS_SEEN="${LL_OBS_SEEN_OVERRIDE:-$LL_B/.observe-seen}"
LL_NOTIFY="${LL_NOTIFY_OVERRIDE:-$FACTORY_BIN/notify-dev-lead.sh}"
ll_mode() { local v; v=$(tr -d ' \t\r\n' 2>/dev/null <"$LL_MODES/$1"); [[ "$v" == auto ]] && echo auto || echo observe; }
ll_auto() { [[ "$(ll_mode "$1")" == auto ]]; }
ll_would() { # $1 action $2 short $3 pr $4 head $5 item $6 what -> logs + notifies once per action|short|pr|head|item
  local a=$1 s=$2 n=$3 h=$4 it=$5 what=$6 k
  k="$a|$s|$n|$h|$it"
  if [[ "${DRY:-0}" == 1 ]]; then echo "  (dry-run, $a=observe) WOULD: $what"; return 0; fi
  touch "$LL_OBS_SEEN"; grep -qxF "$k" "$LL_OBS_SEEN" && return 0
  echo "$k" >>"$LL_OBS_SEEN"
  printf -- '- %s [%s] %s#%s %s %s: WOULD: %s\n' "$(date '+%F %H:%M %Z')" "$a" "$s" "$n" "${h:0:8}" "$it" "$what" >>"$LL_OBS_LOG"
  "$LL_NOTIFY" next-step "$s" "$n" "$h" "$a" "WOULD: $what
(mode $a=observe: not done by the script; Dev Lead does it or decides otherwise; promote with tools/set-mode.sh $a auto)" </dev/null >/dev/null 2>&1 5>&- 6>&- 7>&- || true
  if (( $(wc -l <"$LL_OBS_SEEN") > 5000 )); then tail -n 3000 "$LL_OBS_SEEN" >"$LL_OBS_SEEN.tmp" && mv -f "$LL_OBS_SEEN.tmp" "$LL_OBS_SEEN"; fi
  return 0
}
