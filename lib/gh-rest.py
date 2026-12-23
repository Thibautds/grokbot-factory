#!/usr/bin/env python3
# gh-rest.py: REST stand-ins for the `gh ... --json` GraphQL reads the pump uses (24/11 07:22: the GraphQL budget ran out on
# board reads and the factory stalled at 0/5 lanes). Output keeps the gh --json field names, so callers only swap the command.
#   gh-rest.py pr-list <owner/repo> <open|merged> <limit> [head-branch]
#   gh-rest.py pr-view <owner/repo> <N>            (state OPEN|CLOSED|MERGED, isDraft, head/base, body, labels, title, mergeCommit, comments)
#   gh-rest.py ref-state <short> <N>               -> "PR MERGED <sha>" | "PR OPEN -" | "ISSUE CLOSED -" | ...
#   gh-rest.py issue-prs <short> <N>               -> JSON [{repo,number,state,merged}]: PRs whose body closes issue N (closing keyword), from its timeline
#   gh-rest.py board [max-age-s]                  -> project item-list JSON from a cache refreshed at most every max-age (600) s
import json, os, subprocess, sys, time, fcntl

TARGET_ORG = os.environ.get("TARGET_ORG", "your-org")
STATE_DIR = os.environ.get("STATE_DIR", os.path.join(os.environ.get("BRIEFS_DIR", "./briefs"), "state"))
GH_BIN = os.environ.get("GH_BIN", "gh")
PROJECT_NUMBER = os.environ.get("GITHUB_PROJECT_NUMBER", "1")
def gh(path, paginate=False):
    a = [GH_BIN, "api"] + (["--paginate"] if paginate else []) + [path]
    p = subprocess.run(a, capture_output=True, text=True, timeout=90)
    if p.returncode: sys.stderr.write(p.stderr); sys.exit(1)
    out = p.stdout.strip()
    if paginate and out.startswith("[") and "][" in out: out = out.replace("]\n[", ",").replace("][", ",")
    return json.loads(out or "null")
def pr(j):
    return {"number": j["number"], "title": j["title"], "body": j.get("body") or "", "isDraft": bool(j.get("draft")),
            "state": "MERGED" if j.get("merged_at") else j["state"].upper(), "headRefOid": j["head"]["sha"],
            "headRefName": j["head"]["ref"], "baseRefName": j["base"]["ref"], "createdAt": j["created_at"],
            "mergedAt": j.get("merged_at"), "mergeCommit": {"oid": j["merge_commit_sha"]} if j.get("merged_at") else None,
            "labels": [{"name": l["name"]} for l in j.get("labels", [])], "url": j["html_url"]}
cmd = sys.argv[1]
if cmd == "pr-list":
    repo, state, limit = sys.argv[2], sys.argv[3], int(sys.argv[4]); head = sys.argv[5] if len(sys.argv) > 5 else ""
    q = f"repos/{repo}/pulls?state={'open' if state == 'open' else 'closed'}&per_page=100&sort=updated&direction=desc"
    if head: q += f"&head={repo.split('/')[0]}:{head}"
    rows = [pr(j) for j in gh(q)]
    if state == "merged": rows = sorted([r for r in rows if r["mergedAt"]], key=lambda r: r["mergedAt"], reverse=True)
    elif state == "open": rows.sort(key=lambda r: r["createdAt"], reverse=True)
    print(json.dumps(rows[:limit]))
elif cmd == "pr-view":
    repo, n = sys.argv[2], sys.argv[3]
    r = pr(gh(f"repos/{repo}/pulls/{n}"))
    r["comments"] = [{"body": c.get("body") or "", "author": {"login": (c.get("user") or {}).get("login", "?")}, "createdAt": c["created_at"]}
                     for c in gh(f"repos/{repo}/issues/{n}/comments?per_page=100", paginate=True) or []]
    print(json.dumps(r))
elif cmd == "ref-state":
    short, n = sys.argv[2], sys.argv[3]
    j = gh(f"repos/{short if '/' in short else f'{TARGET_ORG}/{short}'}/issues/{n}")
    if "pull_request" in j:
        p = gh(f"repos/{short if '/' in short else f'{TARGET_ORG}/{short}'}/pulls/{n}")
        print(f"PR MERGED {p['merge_commit_sha']}" if p.get("merged_at") else f"PR {p['state'].upper()} -")
    else: print(f"ISSUE {j['state'].upper()} -")
elif cmd == "issue-prs":
    import re
    short, n = sys.argv[2], int(sys.argv[3])
    full = short if "/" in short else f"{TARGET_ORG}/{short}"
    kw = re.compile(r"(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+(?:" + re.escape(full) + r")?#" + str(n) + r"(?!\d)")
    seen, out = set(), []
    for ev in gh(f"repos/{full}/issues/{n}/timeline?per_page=100", paginate=True) or []:
        iss = (ev.get("source") or {}).get("issue") if ev.get("event") == "cross-referenced" else None
        if not iss or "pull_request" not in iss: continue
        rp = (iss.get("repository") or {}).get("full_name") or full
        if (rp, iss["number"]) in seen or not kw.search(iss.get("body") or ""): continue
        seen.add((rp, iss["number"]))
        out.append({"repo": rp, "number": iss["number"], "state": iss["state"].upper(), "merged": bool(iss["pull_request"].get("merged_at"))})
    print(json.dumps(out))
elif cmd == "board":
    age = int(sys.argv[2]) if len(sys.argv) > 2 else 600
    cache = os.path.join(STATE_DIR, "board-cache.json")
    with open(cache + ".lock", "a") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        fresh = os.path.exists(cache) and time.time() - os.path.getmtime(cache) < age
        if not fresh:
            p = subprocess.run([GH_BIN, "project", "item-list", PROJECT_NUMBER, "--owner", TARGET_ORG, "--format", "json", "-L", "2500"], capture_output=True, text=True, timeout=120)
            if p.returncode == 0 and p.stdout.strip().startswith("{"):
                open(cache + ".tmp", "w").write(p.stdout); os.replace(cache + ".tmp", cache)
            else:
                os.utime(cache) if os.path.exists(cache) else None  # failed refresh: keep the old cache, retry after max-age
                if not os.path.exists(cache): sys.stderr.write("board cache empty and GraphQL read failed\n"); sys.exit(1)
    sys.stdout.write(open(cache).read())
