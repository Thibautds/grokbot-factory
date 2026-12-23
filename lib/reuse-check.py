#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline reuse gate helper (offline reuse check). Called by reuse-check.sh; see that file for usage.

Reads versions/<v>/features/<slug>.md, takes keywords from its title, slug and description, then lists
candidate components from the native Twenty UI catalog (catalog.json: name, story title, purpose, category)
and candidate files in the Lunta modules (read only; matched on the path and file name).
Output is deterministic: sorted by score then name, no timestamps, no absolute paths.
"""
import argparse
import json
import os
import re
import sys

STOP = set(
    """a an and are as at be by can for from has have in into is it its of on one or per the their then
this that these those to up use used uses using via was were when where which while with without within
each every any all new old not no more less than also only both other such same own very after before
over under out off per vs native right left pinned screen""".split()
)
LUNTA_CORE_MODULES = ["revenue-hub", "email-builder", "form-builder", "inline-settings"]
CODE_EXT = (".ts", ".tsx")
SKIP_DIRS = {"node_modules", "dist", "build", ".git", "__stories__", "__tests__", "__mocks__", ".next", "coverage"}


def split_words(s):
    s = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", s)
    s = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1 \2", s)
    return [w for w in re.split(r"[^A-Za-z0-9]+", s.lower()) if w]


def stem(w):
    if w.endswith(("ss", "us", "is")):
        return w
    for suf in ("ies", "es", "s"):
        if len(w) > len(suf) + 3 and w.endswith(suf):
            return w[: -len(suf)] + ("y" if suf == "ies" else "")
    return w


def keywords_from(text):
    out = []
    for w in split_words(text):
        if len(w) < 3 or w in STOP or w.isdigit():
            continue
        k = stem(w)
        if k not in out:
            out.append(k)
    return out


def tok_match(kw, tok):
    t = stem(tok)
    if kw == t:
        return True
    return len(kw) >= 4 and len(t) >= 4 and (t.startswith(kw) or kw.startswith(t))


def hits(kws, text):
    toks = split_words(text)
    return {k for k in kws if any(tok_match(k, t) for t in toks)}


def read_feature(vroot, slug, version):
    for v in sorted(d for d in os.listdir(vroot) if os.path.isdir(os.path.join(vroot, d)) and not d.startswith(".")):
        if version and v != version:
            continue
        p = os.path.join(vroot, v, "features", slug + ".md")
        if os.path.isfile(p):
            return v, p
    return None, None


def feature_text(path):
    text = open(path, encoding="utf-8").read()
    title = ""
    m = re.search(r"(?m)^#\s+(.+)$", text)
    if m:
        title = m.group(1).strip()
    m = re.search(r"(?im)^\s*[-*]\s*\*\*Description:\*\*\s*(.*)$", text)
    desc = m.group(1).strip() if m else ""
    return title, desc


def catalog_candidates(cat_root, kws, top):
    latest = os.path.join(cat_root, "LATEST")
    if not os.path.isfile(latest):
        return None, []
    ver = open(latest, encoding="utf-8").read().strip()
    cj = os.path.join(cat_root, ver, "catalog.json")
    if not os.path.isfile(cj):
        return ver, []
    comps = json.load(open(cj, encoding="utf-8")).get("components", [])
    scored = []
    for c in comps:
        h_name = hits(kws, c.get("name", ""))
        h_story = hits(kws, c.get("story_title", ""))
        h_purp = hits(kws, c.get("purpose", ""))
        h_cat = hits(kws, c.get("category", "") + " " + c.get("path", "").rsplit("/", 1)[0])
        allh = h_name | h_story | h_purp | h_cat
        if not allh:
            continue
        score = 4 * len(h_name) + 2 * len(h_story - h_name) + len(h_purp - h_name - h_story) + len(h_cat - h_name - h_story - h_purp)
        scored.append((-score, c.get("name", ""), c.get("package", ""), c.get("story_title", ""), c.get("path", ""), sorted(allh)))
    scored.sort()
    return ver, scored[:top]


def scan_dir(base, label, kws):
    """Files under base whose relative path (dirs + file name) matches a keyword. Returns scored tuples."""
    res = []
    if not os.path.isdir(base):
        return None
    for dp, dns, fns in os.walk(base):
        dns[:] = sorted(d for d in dns if d not in SKIP_DIRS and not d.startswith("."))
        for fn in sorted(fns):
            if not fn.endswith(CODE_EXT) or fn.endswith((".stories.tsx", ".test.ts", ".test.tsx", ".spec.ts", ".spec.tsx", ".d.ts")):
                continue
            rel = os.path.relpath(os.path.join(dp, fn), base).replace(os.sep, "/")
            h_file = hits(kws, fn.rsplit(".", 1)[0])
            h_dir = hits(kws, rel.rsplit("/", 1)[0]) if "/" in rel else set()
            allh = h_file | h_dir
            if not allh:
                continue
            res.append((-(3 * len(h_file) + len(h_dir - h_file)), label + "/" + rel, sorted(allh)))
    res.sort()
    return res


def lunta_candidates(core, platform, kws, top):
    out = []
    missing = []
    if core:
        for m in LUNTA_CORE_MODULES:
            sub = os.path.join(core, "packages", "twenty-front", "src", "modules", m)
            r = scan_dir(sub, f"core/packages/twenty-front/src/modules/{m}", kws)
            if r is None:
                missing.append(f"core module {m}")
            else:
                out += r
    else:
        missing.append("core")
    apps = os.path.join(platform, "apps") if platform else ""
    if apps and os.path.isdir(apps):
        for a in sorted(d for d in os.listdir(apps) if os.path.isdir(os.path.join(apps, d)) and not d.startswith(".")):
            r = scan_dir(os.path.join(apps, a), f"platform/apps/{a}", kws)
            out += r or []
        # the shared platform UI kit holds the form/quote builder screens (extra to the brief's apps/*)
        r = scan_dir(os.path.join(platform, "packages", "ui-kit", "src"), "platform/packages/ui-kit/src", kws)
        out += r or []
    else:
        missing.append("platform/apps")
    out.sort()
    return out[:top], missing


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(prog="reuse-check")
    ap.add_argument("slug")
    ap.add_argument("--versions", default=os.path.join(here, "versions"))
    ap.add_argument("--version", default="")
    ap.add_argument("--catalog", default=os.path.join(here, "catalog", "twenty-ui"))
    ap.add_argument("--core", default=os.path.join(os.environ.get("REPOS_DIR", "./repos"), "core"))
    ap.add_argument("--platform", default=os.path.join(os.environ.get("REPOS_DIR", "./repos"), "platform"))
    ap.add_argument("--keywords", default="", help="extra comma-separated keywords")
    ap.add_argument("--top", type=int, default=12)
    a = ap.parse_args()

    if not os.path.isdir(a.versions):
        print(f"reuse-check: no such versions dir {a.versions}", file=sys.stderr)
        return 2
    ver, path = read_feature(a.versions, a.slug, a.version)
    if not path:
        print(f"reuse-check: no features/{a.slug}.md in {a.versions}", file=sys.stderr)
        return 2
    title, desc = feature_text(path)
    kws = keywords_from(" ".join([title, a.slug.replace("-", " "), desc]))
    for k in a.keywords.split(","):
        k = stem(k.strip().lower())
        if k and k not in kws:
            kws.append(k)

    print(f"reuse-check: {ver}/{a.slug}")
    print(f"keywords: {', '.join(kws)}")
    cver, cands = catalog_candidates(a.catalog, kws, a.top)
    print()
    if cver is None:
        print("catalog: no catalog/twenty-ui/LATEST found (skipped)")
    else:
        print(f"catalog candidates (catalog/twenty-ui/{cver}, top {a.top}; score = name 4, story title 2, purpose 1, category 1 per keyword):")
        if not cands:
            print("  (none)")
        for neg, name, pkg, story, p, h in cands:
            print(f"  {name}  [{pkg}]  story: {story or '-'}  score {-neg}  keywords: {', '.join(h)}")
            print(f"      {p}")
    lc, missing = lunta_candidates(a.core, a.platform, kws, a.top)
    print()
    print(f"lunta candidates (read only; path match on file and folder names, top {a.top}):")
    if not lc:
        print("  (none)")
    for neg, p, h in lc:
        print(f"  {p}  score {-neg}  keywords: {', '.join(h)}")
    for m in missing:
        print(f"  (not found, skipped: {m})")
    print()
    print("Paste this output under '## Reuse check' of the feature file, then record decision: reuse | extend | new.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
