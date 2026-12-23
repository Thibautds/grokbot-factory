#!/usr/bin/env bash
# briefs-archive.sh: move old lane artifacts out of briefs/ into a dated archive (factory Phase 4, 23/11/2026; FLOW.md 9).
#   briefs-archive.sh plan [--days N]       dry run: write the list to briefs-archive/plan-<date>.tsv, print a summary
#   briefs-archive.sh run  [--days N]       move what plan lists (re-computed) to $B-archive/<date>/
#   briefs-archive.sh restore <date>        move everything from that archive back (MANIFEST.tsv), never overwriting
# Archivable = lane artifacts only (briefs, reports, lane logs/pids/run scripts, results, ci/release results, reviews,
# started/rejected queue items, *-ci work dirs, screenshots), mtime older than N days (default 7). Kept always:
# rules/notes/FLOW, live state (lane-queue except started/rejected, notify-outbox, state, caps, claims, modes, templates,
# epics, plans, wireframes, baselines, reference dirs, pipeline logs), anything whose name maps to an OPEN PR or issue
# (platform/core/cloud/packs), any briefs/ path named in an open PR/issue body, and every path a queued or live lane
# item points at (BRIEF/LOG/PIDFILE/RESULT_FILE/EXPECT and briefs/ paths inside those briefs). Moves only, no deletes.
set -uo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/config.sh
source "$ROOT/lib/config.sh"
export TZ="${FACTORY_TZ:-UTC}"

B="${BRIEFS_DIR}"; A="${BRIEFS_ARCHIVE_DIR:-${FACTORY_HOME}/briefs-archive}"; DAYS=7; D=$(date +%F)
cmd=${1:-}; shift || true
while [[ $# -gt 0 ]]; do case $1 in --days) DAYS=$2; shift 2;; *) [[ $cmd == restore ]] && { RD=$1; shift; } || { echo "bad arg $1" >&2; exit 2; };; esac; done
mkdir -p "$A"
if [[ $cmd == restore ]]; then
  M="$A/${RD:?date}/MANIFEST.tsv"; [[ -f $M ]] || { echo "no $M" >&2; exit 1; }
  n=0; s=0
  while IFS=$'\t' read -r rel _; do
    [[ -e "$B/$rel" ]] && { s=$((s+1)); continue; }
    mkdir -p "$(dirname "$B/$rel")" && mv -n "$A/$RD/$rel" "$B/$rel" && n=$((n+1))
  done <"$M"; echo "restored $n, skipped $s (exists)"; exit 0
fi
[[ $cmd == plan || $cmd == run ]] || { sed -n '2,10p' "$0" | sed 's/^# \?//' >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
# open PRs / issues (numbers + briefs paths in bodies)
for r in $(factory_repo_list); do
  for k in pr issue; do
    "$GH_BIN" "$k" list -R "$(factory_repo_slug "$r")" --state open --limit 500 --json number,body 2>/dev/null \
      | jq -r --arg r "$r" '.[] | "\($r)\t\(.number)\t\((.body // "") | [scan("briefs/[A-Za-z0-9._/-]+")] | join(" "))"' >>"$work/open.tsv" \
      || { echo "gh list failed for $r $k: refusing to plan without the open set" >&2; exit 1; }
  done
done
# paths referenced by queued + live lane items
{ for f in "$B"/lane-queue/*.lane; do [[ -f $f ]] && echo "$f"; done
  for f in "$B"/lane-queue/started/*.lane.*; do
    pid=$(sed -n 's/^STARTED_PID=//p' "$f" | tail -1); [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null && echo "$f"; done
} >"$work/items"
while read -r f; do
  echo "${f#$B/}"
  sed -n 's/^\(BRIEF\|LOG\|PIDFILE\|RESULT_FILE\|EXPECT\)=//p' "$f"
  br=$(sed -n 's/^BRIEF=//p' "$f" | tail -1); [[ -f $br ]] && grep -oE '$B/[A-Za-z0-9._/-]+' "$br"
done <"$work/items" | sed "s#^$B/##" | sort -u >"$work/refs"
python3 - "$B" "$DAYS" "$work" <<'PY' >"$work/plan.tsv"
import os, re, sys, time
B, days, W = sys.argv[1], int(sys.argv[2]), sys.argv[3]
cut = time.time() - days * 86400
open_set, body_refs = set(), set()
for l in open(W + '/open.tsv'):
    p = l.rstrip('\n').split('\t')
    if len(p) >= 2 and p[1].isdigit(): open_set.add((p[0], int(p[1])))
    if len(p) >= 3:
        for x in p[2].split(): body_refs.add(x[len('briefs/'):].rstrip('.,)'))
refs = set(l.strip() for l in open(W + '/refs') if l.strip())
KEEP_DIRS = ('lane-queue/', 'notify-outbox/', 'state/', 'caps/', 'claims/', 'templates/', '.gh-state/', 'epics/', 'plans/',
             'wireframes/', 'baselines/', 'documenso-ref/', 'reports/')
ARCH_DIRS = ('results/', 'ci-results/', 'release-results/', 'reviews/', 'lane-queue/started/', 'lane-queue/rejected/',
             'r12-shots/', 'ui-audit/', 'ui-audit-1/', 'old-limit-logs/')
TOP_RE = re.compile(r'(-brief\.md|-BRIEF\.md|-REPORT\.md|-codex\.md|^claude-.*\.(log|pid)|^codex-.*\.log|^run-claude-.*\.sh(\.bak-devlead)?$|^CI-.*\.md|^REL-.*\.md|^run-codex-.*\.sh|-pr-?body\.md|-PR[0-9]*-body\.md|^local-ci-.*\.log|^ci-[0-9]+\.log|^c[0-9]+-.*\.(md|log|sh|png|txt)$|^(install|build|deps)-.*\.log|-ROOTCAUSE\.md|-precheck\.log|-nx\.log|-review\.md|^CLAUDE-QUEUE\.md\.bak-|^\.precheck-.*\.txt)', re.I)
TOP_DIR_RE = re.compile(r'^([A-Za-z0-9]+[-_]?[A-Za-z0-9]*-ci[0-9a-z-]*|[a-z]+[0-9]+[a-z0-9-]*-ci[0-9a-z-]*|c[0-9]+|tmp-.*|part[0-9]+-ci|\.c[0-9]+-tools)/')
PAT = [(re.compile(r'PR-(platform|core|cloud|packs)-(\d+)'), None), (re.compile(r'(?<![a-z])(platform|core|cloud|packs)-(\d+)'), None),
       (re.compile(r'(?i)(?<![a-z])pr-?(\d+)'), 'platform'), (re.compile(r'(?i)plat-?(\d+)'), 'platform'),
       (re.compile(r'(?i)core-?(\d+)'), 'core'), (re.compile(r'(?i)cloud-?(\d+)'), 'cloud'), (re.compile(r'(?i)packs-?(\d+)'), 'packs'),
       (re.compile(r'-i(\d+)-'), None)]
def mapped(rel):
    out = set()
    for rx, repo in PAT:
        for m in rx.finditer(rel):
            g = m.groups()
            if repo is None and len(g) == 2: out.add((g[0], int(g[1])))
            elif repo is None: out.update((r, int(g[0])) for r in ('platform', 'core', 'cloud'))
            else: out.add((repo, int(g[-1])))
    return out
stats = {}
for root, dirs, files in os.walk(B):
    for fn in files:
        p = os.path.join(root, fn); rel = os.path.relpath(p, B)
        if os.path.islink(p): continue
        is_top = '/' not in rel
        arch = (is_top and TOP_RE.search(fn)) or rel.startswith(ARCH_DIRS) or (not is_top and TOP_DIR_RE.match(rel))
        if not arch or (rel.startswith(KEEP_DIRS) and not rel.startswith(('lane-queue/started/', 'lane-queue/rejected/'))):
            stats['keep:not-artifact'] = stats.get('keep:not-artifact', 0) + 1; continue
        st = os.stat(p)
        if st.st_mtime >= cut: stats['keep:newer'] = stats.get('keep:newer', 0) + 1; continue
        why = ''
        if rel in refs: why = 'keep:queued-lane'
        elif rel in body_refs: why = 'keep:open-pr-issue-body'
        elif mapped(rel) & open_set: why = 'keep:open-pr-issue'
        if why: stats[why] = stats.get(why, 0) + 1; print(f'{why}\t{rel}\t{st.st_size}\t{int(st.st_mtime)}'); continue
        stats['archive'] = stats.get('archive', 0) + 1
        print(f'archive\t{rel}\t{st.st_size}\t{int(st.st_mtime)}')
sys.stderr.write(' '.join(f'{k}={v}' for k, v in sorted(stats.items())) + '\n')
PY
P="$A/plan-$D.tsv"; cp "$work/plan.tsv" "$P"
echo "open PR/issue numbers: $(wc -l <"$work/open.tsv"); lane-referenced paths: $(wc -l <"$work/refs"); plan: $P"
awk -F'\t' '{c[$1]++; if($1=="archive") s+=$3} END{for(k in c) printf "  %-26s %6d\n", k, c[k]; printf "  archive size: %.1f MB\n", s/1048576}' "$P"
[[ $cmd == plan ]] && exit 0
T="$A/$D"; mkdir -p "$T"; n=0
while IFS=$'\t' read -r act rel sz mt; do
  [[ $act == archive && -f "$B/$rel" ]] || continue
  mkdir -p "$(dirname "$T/$rel")" && mv -n "$B/$rel" "$T/$rel" && { printf '%s\t%s\t%s\n' "$rel" "$sz" "$mt" >>"$T/MANIFEST.tsv"; n=$((n+1)); }
done <"$P"
# remove only now-empty per-lane work dirs (<x>-ci..., cNN, tmp-...); never the pipeline's own dirs
for d in "$B"/*/; do d=${d%/}; b=$(basename "$d")
  [[ "$b" =~ -ci[0-9a-z-]*$|^c[0-9]+$|^tmp- ]] && [[ -z "$(find "$d" -mindepth 1 -print -quit)" ]] && rmdir "$d"; done
echo "moved $n file(s) to $T (MANIFEST.tsv; undo: tools/briefs-archive.sh restore $D)"
