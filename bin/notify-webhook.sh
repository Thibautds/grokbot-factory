#!/usr/bin/env bash
# bin/notify-webhook.sh — Optional, coalesced, circuit-breaker-protected webhook notifier.
# Records structured events to $BRIEFS/notify-outbox/events.jsonl and optionally posts
# coalesced batches to FACTORY_WEBHOOK_URL when configured.
# Usage:
#   bin/notify-webhook.sh --classify <event>
#   bin/notify-webhook.sh <event> <repo> <pr> <sha> <item> <detail>
#   bin/notify-webhook.sh --flush
#   bin/notify-webhook.sh --status
#   bin/notify-webhook.sh --reset-breaker
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"

B="${NOTIFY_BRIEFS:-$BRIEFS_DIR}"
OUTBOX="$B/notify-outbox"
STATE="$B/state/notify-webhook"
mkdir -p "$OUTBOX" "$STATE"

EVENTS_FILE="$OUTBOX/events.jsonl"
PENDING_FILE="$OUTBOX/pending.jsonl"
BREAKER_FILE="$STATE/breaker.until"
FAIL_COUNT_FILE="$STATE/fail.count"
MAX_FAILS="${WEBHOOK_MAX_FAILS:-5}"
COOLDOWN_SEC="${WEBHOOK_COOLDOWN_SEC:-900}"

classify_event() {
  case "${1:-}" in
    ci-blocked|ci-fail|lane-blocked|lane-stuck|merge-conflict|review-unclear|infra-error|supervisor-stale)
      echo "wake" ;;
    *)
      echo "info" ;;
  esac
}

cmd="${1:---status}"
case "$cmd" in
  --classify)
    classify_event "${2:-}"
    exit 0
    ;;
  --status)
    pending=0
    [[ -f "$PENDING_FILE" ]] && pending=$(wc -l < "$PENDING_FILE" | tr -d ' ')
    until_ts=$(cat "$BREAKER_FILE" 2>/dev/null || echo 0)
    now=$(date +%s)
    state="closed"
    (( until_ts > now )) && state="open (until $until_ts)"
    echo "webhook_configured=$([[ -n "$FACTORY_WEBHOOK_URL" ]] && echo yes || echo no) pending=$pending breaker=$state"
    exit 0
    ;;
  --reset-breaker)
    rm -f "$BREAKER_FILE" "$FAIL_COUNT_FILE"
    echo "breaker reset"
    exit 0
    ;;
  --flush)
    [[ -f "$PENDING_FILE" && -s "$PENDING_FILE" ]] || exit 0
    if [[ -z "$FACTORY_WEBHOOK_URL" ]]; then
      mv -f "$PENDING_FILE" "$OUTBOX/last-flushed.jsonl"
      exit 0
    fi
    now=$(date +%s)
    until_ts=$(cat "$BREAKER_FILE" 2>/dev/null || echo 0)
    if (( until_ts > now )); then
      echo "notify-webhook: circuit breaker open; deferring flush" >&2
      exit 0
    fi
    batch=$(mktemp)
    mv -f "$PENDING_FILE" "$batch"
    payload=$(python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
print(json.dumps({"source": "coding-factory", "count": len(rows), "events": rows}))
' "$batch")
    curl_args=(-fsS --max-time 15 -X POST -H "Content-Type: application/json")
    if [[ -n "$FACTORY_WEBHOOK_SECRET" ]]; then
      curl_args+=(-H "X-Factory-Secret: $FACTORY_WEBHOOK_SECRET")
    fi
    if curl "${curl_args[@]}" -d "$payload" "$FACTORY_WEBHOOK_URL" >/dev/null 2>&1; then
      rm -f "$FAIL_COUNT_FILE" "$BREAKER_FILE"
      cat "$batch" >> "$OUTBOX/sent.jsonl"
      rm -f "$batch"
    else
      cat "$batch" >> "$PENDING_FILE"
      rm -f "$batch"
      fails=$(( $(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
      echo "$fails" > "$FAIL_COUNT_FILE"
      if (( fails >= MAX_FAILS )); then
        echo $(( now + COOLDOWN_SEC )) > "$BREAKER_FILE"
      fi
      echo "notify-webhook: delivery failed (consecutive=$fails)" >&2
      exit 1
    fi
    exit 0
    ;;
  --queue)
    shift
    ev="${1:-event}"; repo="${2:-none}"; pr="${3:-0}"; detail="${4:-}"
    sha="-"; item="-"
    ;;
  *)
    ev="${1:-event}"; repo="${2:-none}"; pr="${3:-0}"; sha="${4:--}"; item="${5:--}"; detail="${6:-}"
    ;;
esac

cls=$(classify_event "$ev")
ts=$(factory_ts)
line=$(python3 -c '
import json, sys
print(json.dumps({
    "ts": sys.argv[1], "event": sys.argv[2], "class": sys.argv[3],
    "repo": sys.argv[4], "pr": sys.argv[5], "sha": sys.argv[6],
    "item": sys.argv[7], "detail": sys.argv[8],
}, separators=(",", ":")))
' "$ts" "$ev" "$cls" "$repo" "$pr" "$sha" "$item" "$detail")
printf '%s\n' "$line" >> "$EVENTS_FILE"
if [[ "$cls" == "wake" ]]; then
  printf '%s\n' "$line" >> "$PENDING_FILE"
fi
