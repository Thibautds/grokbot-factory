#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""harness-lint: check the '## Harness' section of an issue that belongs to a version (FACT-10).

Usage:
  harness-lint.py your-org/app#123      read the issue over REST (issue-json.sh)
  harness-lint.py app#123                same, owner defaults to TARGET_ORG
  harness-lint.py --body-file issue.md          lint a body file
Options: --versions-dir DIR (default FACTORY_VERSIONS_DIR or ./versions next to this script), --quiet-skip.
Env FACTORY_ISSUE_BODY_DIR=DIR reads DIR/<repo>-<N>.md instead of the network (selftests).

Only issues that name a version (a 'Version: v<n>' line or a link to versions/v<n>/features/<slug>.md)
are checked; others are skipped.
Exit: 0 PASS, 1 findings, 2 usage or fetch error, 3 skipped (issue names no version).
"""
import argparse
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FIELDS = [
    "Version",
    "Epic file",
    "Wireframe",
    "Reuse decision",
    "Test expectations",
    "Screenshot expectations",
    "Review level",
]
REUSE = ("reuse", "extend", "new")
LEVELS = ("review:fast", "review:full")
PLACEHOLDER_WORDS = {"tbd", "todo", "tba", "xxx", "...", "…", "?", "-", "n/a", "na", "fixme"}
REF_RE = re.compile(r"^(?:(?P<owner>[\w.-]+)/)?(?P<repo>[\w.-]+)#(?P<n>\d+)$")


def fetch_body(ref):
    m = REF_RE.match(ref)
    if not m:
        raise SystemExit(f"harness-lint: bad issue ref {ref!r} (use <owner>/<repo>#N)")
    owner, repo, n = m.group("owner") or os.environ.get("TARGET_ORG", "your-org"), m.group("repo"), m.group("n")
    d = os.environ.get("FACTORY_ISSUE_BODY_DIR")
    if d:
        p = os.path.join(d, f"{repo}-{n}.md")
        if not os.path.isfile(p):
            raise FileNotFoundError(p)
        return open(p, encoding="utf-8").read()
    r = subprocess.run(
        ["bash", os.path.join(HERE, "issue-json.sh"), f"{owner}/{repo}", n],
        capture_output=True,
        text=True,
        timeout=90,
    )
    if r.returncode != 0:
        raise RuntimeError("cannot read issue over REST")
    return json.loads(r.stdout).get("body") or ""


def harness_lines(body):
    """Lines under '## Harness' up to the next '## ' heading (code fences ignored)."""
    out, on, fence = [], False, False
    for line in body.splitlines():
        if line.lstrip().startswith("```"):
            fence = not fence
            continue
        if fence:
            continue
        if re.match(r"^##\s+", line):
            on = line[2:].strip().lower() == "harness"
            continue
        if on:
            out.append(line)
    return out


def has_harness(body):
    return any(re.match(r"^##\s+Harness\s*$", ln, re.I) for ln in body.splitlines())


def names_version(body):
    m = re.search(r"(?im)^\s*[-*]?\s*Version:\s*(v\d+)\b", body)
    if m:
        return m.group(1).lower()
    m = re.search(r"versions/(v\d+)/features/[\w-]+\.md", body)
    return m.group(1).lower() if m else None


def is_placeholder(val):
    v = val.strip()
    if not v:
        return True
    if re.search(r"<[^<>\n]+>", v):
        return True
    return v.lower().strip(" .") in PLACEHOLDER_WORDS or v.lower() in PLACEHOLDER_WORDS


def parse_fields(lines):
    fields = {}
    for line in lines:
        m = re.match(r"^\s*[-*]\s+([A-Za-z][A-Za-z ]*?):\s*(.*)$", line)
        if m:
            key = next((f for f in FIELDS if f.lower() == m.group(1).strip().lower()), None)
            if key and key not in fields:
                fields[key] = m.group(2).strip()
    return fields


def lint(body, vroot):
    """Return (status, findings): status 'skip' | 'pass' | 'fail'."""
    if not names_version(body):
        return "skip", ["no 'Version: v<n>' line and no versions/v<n>/features link: not a version issue"]
    if not has_harness(body):
        return "fail", ["Harness: section '## Harness' is missing"]
    f = []
    fields = parse_fields(harness_lines(body))
    for name in FIELDS:
        if name not in fields:
            f.append(f"{name}: field missing")
        elif is_placeholder(fields[name]):
            f.append(f"{name}: empty or placeholder value ({fields[name] or 'empty'!r})")
    val = fields.get("Version")
    if val and not is_placeholder(val):
        mv = re.match(r"(v\d+)\b", val)
        ms = re.search(r"feature:\s*([A-Za-z0-9][\w-]*)", val)
        ver = None
        if not mv:
            f.append("Version: must start with v<n> (e.g. 'v1 (versions/v1/scope.md) / feature: <slug>')")
        else:
            ver = mv.group(1)
            if not os.path.isfile(os.path.join(vroot, ver, "scope.md")):
                f.append(f"Version: versions/{ver}/scope.md does not exist")
                ver = None
        if not ms:
            f.append("Version: 'feature: <slug>' is missing")
        elif ver and not os.path.isfile(os.path.join(vroot, ver, "features", ms.group(1) + ".md")):
            f.append(f"Version: unknown feature {ms.group(1)!r} (versions/{ver}/features/{ms.group(1)}.md does not exist)")
    val = fields.get("Epic file")
    if val and not is_placeholder(val) and not re.search(r"docs/crm/epics/[\w.-]+\.md\b", val):
        f.append("Epic file: must name docs/crm/epics/<file>.md")
    val = fields.get("Wireframe")
    if val and not is_placeholder(val):
        mn = re.match(r"none\s*:\s*(.*)$", val, re.I)
        if mn:
            if is_placeholder(mn.group(1)):
                f.append("Wireframe: 'none' needs a reason ('none: <reason>')")
        else:
            mp = re.search(r"versions/(v\d+)/wireframes/([\w.-]+\.md)", val)
            if not mp:
                f.append("Wireframe: must be versions/v<n>/wireframes/<slug>.md or 'none: <reason>'")
            elif not os.path.isfile(os.path.join(vroot, mp.group(1), "wireframes", mp.group(2))):
                f.append(f"Wireframe: path does not exist: versions/{mp.group(1)}/wireframes/{mp.group(2)}")
    val = fields.get("Reuse decision")
    if val and not is_placeholder(val):
        first = re.split(r"[\s(,;:]", val.strip(), maxsplit=1)[0].lower()
        if first not in REUSE:
            f.append(f"Reuse decision: must start with reuse, extend or new (got {val!r})")
    val = fields.get("Review level")
    if val and not is_placeholder(val) and val.strip().strip("`") not in LEVELS:
        f.append(f"Review level: must be review:fast or review:full (got {val!r})")
    return ("fail" if f else "pass"), f


def main(argv=None):
    p = argparse.ArgumentParser(description="Lint the Harness section of a version issue.")
    p.add_argument("ref", nargs="?", help="<owner>/<repo>#N")
    p.add_argument("--body-file", help="lint a body file instead of an issue")
    p.add_argument("--versions-dir", default=os.environ.get("FACTORY_VERSIONS_DIR") or os.path.join(HERE, "versions"))
    p.add_argument("--quiet-skip", action="store_true", help="print nothing when the issue is skipped")
    a = p.parse_args(argv)
    if bool(a.ref) == bool(a.body_file):
        p.print_usage(sys.stderr)
        return 2
    label = a.ref or a.body_file
    try:
        body = open(a.body_file, encoding="utf-8").read() if a.body_file else fetch_body(a.ref)
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 2
    except Exception as e:  # network, missing file
        print(f"harness-lint: {label}: cannot read issue: {e}", file=sys.stderr)
        return 2
    if not os.path.isdir(a.versions_dir):
        print(f"harness-lint: versions dir {a.versions_dir} not found", file=sys.stderr)
        return 2
    status, findings = lint(body, a.versions_dir)
    if status == "skip":
        if not a.quiet_skip:
            print(f"harness-lint: {label}: SKIP ({findings[0]})")
        return 3
    if status == "pass":
        print(f"harness-lint: {label}: PASS (7 fields present, version/feature/wireframe resolve)")
        return 0
    print(f"harness-lint: {label}: FAIL ({len(findings)} finding(s))")
    for x in findings:
        print(f"  - {x}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
