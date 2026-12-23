#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline selftest for harness-lint.py (FACT-10): fixtures in a temp dir, no network.
set -uo pipefail
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
LINT="$ROOT/bin/harness-lint.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
V="$TMP/versions"; B="$TMP/bodies"
mkdir -p "$V/v1/features" "$V/v1/wireframes" "$B"
printf -- '---\nstatus: draft\n---\n' >"$V/v1/scope.md"
echo "# f" >"$V/v1/features/feat-a.md"
echo "# w" >"$V/v1/wireframes/feat-a.md"

harness() { # version-line epic wireframe reuse tests shots level (each optional via env H_*)
  printf '## Harness\n'
  printf -- '- Version: %s\n' "${H_VER-v1 (versions/v1/scope.md) / feature: feat-a}"
  printf -- '- Epic file: %s\n' "${H_EPIC-docs/crm/epics/forms.md (your-org/platform)}"
  printf -- '- Wireframe: %s\n' "${H_WF-versions/v1/wireframes/feat-a.md}"
  printf -- '- Reuse decision: %s\n' "${H_REUSE-extend (see versions/v1/features/feat-a.md, ## Reuse check)}"
  printf -- '- Test expectations: %s\n' "${H_TEST-unit test for the reducer, one e2e}"
  printf -- '- Screenshot expectations: %s\n' "${H_SHOT-list and detail, light mode (briefs/results/screenshots/v1/feat-a/)}"
  printf -- '- Review level: %s\n' "${H_LEVEL-review:full}"
}
mk() { # name, then env assignments via caller
  { printf '## Goal\n\nSomething.\n\n'; harness; printf '\n## Notes\n\nafter\n'; } >"$B/$1.md"
}

check() { # name expected-rc expected-regex file
  local out rc
  out=$("$LINT" --versions-dir "$V" --body-file "$4" 2>&1); rc=$?
  if [[ $rc -eq $2 ]] && grep -Eq -- "$3" <<<"$out"; then
    echo "OK:   $1 (exit $rc)"; pass=$((pass + 1))
  else
    echo "FAIL: $1 (exit $rc, want $2, pattern: $3)"; sed 's/^/  /' <<<"$out"; fail=$((fail + 1))
  fi
}

mk complete
check "complete Harness passes" 0 "PASS" "$B/complete.md"

H_WF='none: this feature has no screen' mk wf-none
check "wireframe none with a reason passes" 0 "PASS" "$B/wf-none.md"

{ printf '## Goal\n\nx\n\n'; harness | grep -v '^- Test expectations'; } >"$B/missing.md"
check "missing field is named" 1 "Test expectations: field missing" "$B/missing.md"

printf 'Version: v1\n\nNo harness section here.\n' >"$B/nosection.md"
check "missing Harness section" 1 "section '## Harness' is missing" "$B/nosection.md"

H_TEST='<unit/integration/e2e that must exist>' mk ph-angle
check "angle-bracket placeholder" 1 "Test expectations: empty or placeholder" "$B/ph-angle.md"
H_SHOT='TBD' mk ph-tbd
check "TBD placeholder" 1 "Screenshot expectations: empty or placeholder" "$B/ph-tbd.md"
H_EPIC='' mk ph-empty
check "empty value" 1 "Epic file: empty or placeholder" "$B/ph-empty.md"
H_VER='v<n> (versions/v<n>/scope.md) / feature: <slug>' mk ph-template
check "unfilled template" 1 "Version: empty or placeholder" "$B/ph-template.md"

H_VER='v1 (versions/v1/scope.md) / feature: nope' mk unk-feature
check "unknown feature" 1 "unknown feature 'nope'" "$B/unk-feature.md"
H_VER='v9 (versions/v9/scope.md) / feature: feat-a' mk unk-version
check "unknown version" 1 "versions/v9/scope.md does not exist" "$B/unk-version.md"
H_WF='versions/v1/wireframes/ghost.md' mk wf-missing
check "wireframe path missing" 1 "Wireframe: path does not exist" "$B/wf-missing.md"
H_WF='none:' mk wf-noreason
check "wireframe none without reason" 1 "needs a reason" "$B/wf-noreason.md"
H_REUSE='maybe' mk reuse-bad
check "bad reuse decision" 1 "Reuse decision: must start with" "$B/reuse-bad.md"
H_LEVEL='review:none' mk level-bad
check "bad review level" 1 "Review level: must be review:fast or review:full" "$B/level-bad.md"
H_EPIC='the epic' mk epic-bad
check "bad epic path" 1 "Epic file: must name docs/crm/epics" "$B/epic-bad.md"

printf '## Goal\n\nA plain issue with no version.\n' >"$B/noversion.md"
check "issue without a version is skipped" 3 "SKIP" "$B/noversion.md"

printf 'See versions/v1/features/feat-a.md for the feature.\n' >"$B/link-only.md"
check "feature link without Harness is checked" 1 "section '## Harness' is missing" "$B/link-only.md"

# issue ref mode (no network): FACTORY_ISSUE_BODY_DIR
cp "$B/complete.md" "$B/core-7.md"
out=$(FACTORY_ISSUE_BODY_DIR="$B" "$LINT" --versions-dir "$V" your-org/core#7 2>&1); rc=$?
if [[ $rc -eq 0 ]]; then echo "OK:   issue ref mode (exit 0)"; pass=$((pass + 1)); else echo "FAIL: issue ref mode ($rc)"; echo "$out"; fail=$((fail + 1)); fi
FACTORY_ISSUE_BODY_DIR="$B" "$LINT" --versions-dir "$V" your-org/core#8 >/dev/null 2>&1; rc=$?
if [[ $rc -eq 2 ]]; then echo "OK:   unreadable issue is exit 2"; pass=$((pass + 1)); else echo "FAIL: unreadable issue ($rc)"; fail=$((fail + 1)); fi

# precheck: harness check is WARN-only, skips non-version issues
PRE="$ROOT/lib/claude-precheck.py"
python3 -I - "$PRE" "$V" "$B" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pc", sys.argv[1]); pc = importlib.util.module_from_spec(spec); sys.modules["pc"] = pc; spec.loader.exec_module(pc)
os.environ["FACTORY_VERSIONS_DIR"] = sys.argv[2]; os.environ["FACTORY_ISSUE_BODY_DIR"] = sys.argv[3]
b = Path(sys.argv[3])
(b / "core-20.md").write_text((b / "missing.md").read_text())
(b / "core-21.md").write_text((b / "noversion.md").read_text())
bad = pc.check_harness(Path("."), "your-org/core#20")
ok = bad.ok and bad.warnings and not bad.skipped
skip = pc.check_harness(Path("."), "your-org/core#21")
ok2 = skip.ok and skip.skipped and not skip.warnings
good = pc.check_harness(Path("."), "your-org/core#7")
ok3 = good.ok and not good.warnings and not good.skipped
for n, v in (("precheck: findings are WARN only, never FAIL", ok), ("precheck: issue without a version is skipped", ok2), ("precheck: complete Harness passes", ok3)):
    print(("OK:   " if v else "FAIL: ") + n)
sys.exit(0 if ok and ok2 and ok3 else 1)
PY
rc=$?
if [[ $rc -eq 0 ]]; then pass=$((pass + 3)); else fail=$((fail + 1)); fi

echo
echo "Passed: $pass   Failed: $fail"
[[ $fail -eq 0 ]]
