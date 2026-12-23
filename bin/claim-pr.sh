#!/usr/bin/env bash
# claim-pr.sh: one actor per PR (FLOW.md "Ownership"). Dev Lead flow fix #3, 18/11/2026.
#   claim-pr.sh claim   <repo> <pr> <owner> [why] [minutes]   take/refresh a claim (default 30 min)
#   claim-pr.sh release <repo> <pr> <owner>                   drop your own claim
#   claim-pr.sh check   <repo> <pr> [owner]                   print "free" or the holder
#   claim-pr.sh list                                          all fresh claims
#   claim-pr.sh hold    <repo> <pr> <owner> <dep,...> [why] [minutes]   claim that auto-releases when every dep
#                       (repo#N, e.g. core#196) is merged; default and max 1440 min (notify-all 18/11 14:50)
#   claim-pr.sh sweep                                         release holds whose DEPENDS_ON PRs all merged and
#                       print one line per change: "released <repo>#<pr> deps=<..>" / "expired <repo>#<pr> ..."
#                       (lane-events runs it every minute and sends claim-released / claim-expired events)
# <repo>: core|platform|packs|cloud (* accepted) or the word "global" with <pr> 0 (global lock for
#   tool edits, PAUSE, AUTO_MERGE_OFF). <owner>: chat|routine|script.
# Precedence: chat > routine > script. A higher owner may take over a lower owner's fresh claim (logged);
#   a lower owner never overrides a higher one. Expired claims (UNTIL passed) count as free.
# Exit: 0 = claimed / free / held by you; 3 = held by another owner (holder printed); 2 = usage error.
# Scripts (auto-chain, auto-merge, queue-ci) call `check ... script` and skip on exit 3.
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"
D="${CLAIM_DIR:-${BRIEFS_DIR}/claims}"
LOGF="${CLAIM_LOG:-${BRIEFS_DIR}/claims/claims.log}"
mkdir -p "$D"
usage(){ sed -n '2,17p' "$0" | sed 's/^# \?//' >&2; exit 2; }
rank(){ case "$1" in chat) echo 3;; routine) echo 2;; script) echo 1;; *) echo 0;; esac; }
norm_repo(){ local r="${1,,}"; r=${r#}; r=${r#thibautds/}; case "$r" in core|platform|packs|cloud|global) echo "$r";; *) return 1;; esac; }
cmd=${1:-}; shift || true
[[ "$cmd" == list ]] && {
  now=$(date +%s)
  for f in "$D"/*.claim; do [[ -f "$f" ]] || continue
    u=$(sed -n 's/^UNTIL=//p' "$f"); (( ${u:-0} > now )) || continue
    printf '%s %s\n' "$(basename "$f" .claim)" "$(tr '\n' ' ' <"$f")"
  done; exit 0; }
# ---- sweep: auto-release holds whose DEPENDS_ON refs merged; report expiries once (EXPIRY_SEEN marker in the file)
if [[ "$cmd" == sweep ]]; then
  exec 4>>"$D/.lock"; flock -w 10 4 || { echo "claim-pr: lock busy" >&2; exit 3; }
  now=$(date +%s)
  for f in "$D"/*.claim; do [[ -f "$f" ]] || continue
    nm=$(basename "$f" .claim); u=$(sed -n 's/^UNTIL=//p' "$f"); u=${u:-0}; deps=$(sed -n 's/^DEPENDS_ON=//p' "$f")
    if (( u <= now )); then
      grep -q '^EXPIRY_SEEN=' "$f" || { echo "EXPIRY_SEEN=$now" >>"$f"; echo "expired ${nm/-/#} owner=$(sed -n 's/^OWNER=//p' "$f") until=$(date -d "@$u" '+%H:%M %Z') why=$(sed -n 's/^WHY=//p' "$f" | cut -c1-160)"; }
      continue
    fi
    [[ -n "$deps" ]] || continue
    all=1; for d in ${deps//,/ }; do
      dr=${d%%#*}; dn=${d##*#}; st=$(timeout 40 ${FACTORY_BIN}/gh-rest.py ref-state "$dr" "$dn" 2>/dev/null | cut -d" " -f2)
      [[ "$st" == MERGED ]] || { all=0; break; }
    done
    if (( all )); then
      rm -f "$f"; echo "$(date '+%F %T %Z') auto-release ${nm/-/#}: DEPENDS_ON $deps merged" >>"$LOGF"
      echo "released ${nm/-/#} deps=$deps"
    fi
  done
  exit 0
fi
hold=0; if [[ "$cmd" == hold ]]; then hold=1; cmd=claim; fi
[[ "$cmd" =~ ^(claim|release|check)$ ]] || usage
repo=$(norm_repo "${1:-}") || usage; pr=${2:-}; [[ "$pr" =~ ^[0-9]+$ ]] || usage
owner=${3:-}; why=${4:-}; mins=${5:-30}; deps=""
if (( hold )); then
  deps=${4:-}; why=${5:-}; mins=${6:-1440}
  [[ "$deps" =~ ^(core|platform|packs|cloud)#[0-9]+(,(core|platform|packs|cloud)#[0-9]+)*$ ]] || { echo "claim-pr: hold needs deps like core#196[,platform#12]" >&2; exit 2; }
fi
[[ "$cmd" == check && -z "$owner" ]] && owner=script
(( $(rank "$owner") > 0 )) || { echo "claim-pr: owner must be chat, routine or script" >&2; exit 2; }
maxm=240; (( hold )) && maxm=1440
[[ "$mins" =~ ^[0-9]+$ ]] && (( mins >= 1 && mins <= maxm )) || { echo "claim-pr: minutes 1..$maxm" >&2; exit 2; }
f="$D/$repo-$pr.claim"; [[ "$repo" == global ]] && f="$D/global.claim"
exec 4>>"$D/.lock"; flock -w 10 4 || { echo "claim-pr: lock busy" >&2; exit 3; }
now=$(date +%s); h_owner=""; h_until=0
if [[ -f "$f" ]]; then h_owner=$(sed -n 's/^OWNER=//p' "$f"); h_until=$(sed -n 's/^UNTIL=//p' "$f"); h_until=${h_until:-0}; fi
fresh=0; (( h_until > now )) && [[ -n "$h_owner" ]] && fresh=1
holder(){ echo "held OWNER=$h_owner UNTIL=$(date -d "@$h_until" '+%H:%M %Z') WHY=$(sed -n 's/^WHY=//p' "$f")"; }
case "$cmd" in
  check)
    if (( fresh )) && [[ "$h_owner" != "$owner" ]]; then holder; exit 3; fi
    (( fresh )) && { holder; exit 0; }; echo free; exit 0 ;;
  claim)
    if (( fresh )) && [[ "$h_owner" != "$owner" ]]; then
      if (( $(rank "$owner") <= $(rank "$h_owner") )); then holder; exit 3; fi
      echo "$(date '+%F %T %Z') $owner takes over $repo#$pr from $h_owner ($why)" >>"$LOGF"
    fi
    { printf 'OWNER=%s\nSINCE=%s\nUNTIL=%s\nWHY=%s\n' "$owner" "$now" $(( now + mins*60 )) "${why//$'\n'/ }"
      if [[ -n "$deps" ]]; then printf 'DEPENDS_ON=%s\n' "$deps"; fi; } >"$f.tmp" && mv -f "$f.tmp" "$f"
    echo "$(date '+%F %T %Z') claim $repo#$pr owner=$owner ${mins}m${deps:+ depends_on=$deps} $why" >>"$LOGF"
    echo "claimed $repo#$pr by $owner until $(date -d "@$(( now + mins*60 ))" '+%H:%M %Z')"; exit 0 ;;
  release)
    if [[ -f "$f" && "$h_owner" == "$owner" ]]; then rm -f "$f"; echo "$(date '+%F %T %Z') release $repo#$pr owner=$owner" >>"$LOGF"; echo released; exit 0; fi
    if (( fresh )); then holder; exit 3; fi
    rm -f "$f"; echo "released (was free)"; exit 0 ;;
esac
