#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Offline selftest for reuse-check.sh: a Forms and a Revenue Hub fixture feature, fixture catalog and
# fixture Lunta modules in a temp dir. Checks relevant hits, deterministic output, no absolute paths.
set -euo pipefail
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
TOOL="$ROOT/bin/reuse-check.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0
ok() { echo "OK:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
has() { # name pattern file
  if grep -Eq -- "$2" "$3"; then ok "$1"; else bad "$1 (no match for: $2)"; sed 's/^/  /' "$3"; fi
}
hasnt() {
  if grep -Eq -- "$2" "$3"; then bad "$1 (unexpected: $2)"; else ok "$1"; fi
}

V=$TMP/versions CAT=$TMP/catalog CORE=$TMP/core PLAT=$TMP/plat
mkdir -p "$V/v1/features" "$CAT/1.0.0"
printf '1.0.0\n' >"$CAT/LATEST"
cat >"$CAT/1.0.0/catalog.json" <<'EOF'
{"components": [
 {"category":"layout/side-panel","key":"twenty-front:SidePanel","name":"SidePanel","package":"twenty-front","path":"packages/twenty-front/src/modules/ui/layout/side-panel/SidePanel.tsx","purpose":"Right sidebar panel with tabs","story_title":"UI/Layout/SidePanel"},
 {"category":"input","key":"twenty-ui:FormFieldRow","name":"FormFieldRow","package":"twenty-ui","path":"packages/twenty-ui/src/components/input/FormFieldRow/FormFieldRow.tsx","purpose":"","story_title":"UI/Input/FormFieldRow"},
 {"category":"data","key":"twenty-front:PipelineKanban","name":"PipelineKanban","package":"twenty-front","path":"packages/twenty-front/src/modules/object-record/record-board/PipelineKanban.tsx","purpose":"Kanban board of opportunities by stage","story_title":"Modules/RecordBoard/PipelineKanban"},
 {"category":"misc","key":"twenty-ui:Avatar","name":"Avatar","package":"twenty-ui","path":"packages/twenty-ui/src/components/Avatar.tsx","purpose":"Round picture","story_title":"UI/Avatar"}
]}
EOF
printf '# Forms builder\n\n- **Slug:** forms-builder\n- **Description:** Form builder with a right sidebar and field rows.\n' >"$V/v1/features/forms-builder.md"
printf '# Revenue Hub pipeline\n\n- **Slug:** revenue-hub-pipeline\n- **Description:** Opportunity pipeline kanban by stage.\n' >"$V/v1/features/revenue-hub-pipeline.md"
mkdir -p "$CORE/packages/twenty-front/src/modules/form-builder/components" \
  "$CORE/packages/twenty-front/src/modules/revenue-hub/components" \
  "$CORE/packages/twenty-front/src/modules/email-builder" "$CORE/packages/twenty-front/src/modules/inline-settings"
: >"$CORE/packages/twenty-front/src/modules/form-builder/components/FormBuilderSidebar.tsx"
: >"$CORE/packages/twenty-front/src/modules/revenue-hub/components/OpportunityPipelineBoard.tsx"
mkdir -p "$PLAT/apps/sales-core/src" "$PLAT/apps/other/node_modules/x"
: >"$PLAT/apps/sales-core/src/opportunity-stage.field.ts"
: >"$PLAT/apps/other/node_modules/x/pipeline.ts"

run() { "$TOOL" "$1" --versions "$V" --catalog "$CAT" --core "$CORE" --platform "$PLAT"; }

run forms-builder >"$TMP/forms.out"
has "forms: SidePanel candidate (purpose + story)" '^  SidePanel ' "$TMP/forms.out"
has "forms: FormFieldRow candidate" '^  FormFieldRow ' "$TMP/forms.out"
has "forms: Lunta form-builder file" 'core/packages/twenty-front/src/modules/form-builder/components/FormBuilderSidebar\.tsx' "$TMP/forms.out"
hasnt "forms: unrelated component not listed" '^  Avatar ' "$TMP/forms.out"

run revenue-hub-pipeline >"$TMP/rh.out"
has "revenue hub: PipelineKanban candidate" '^  PipelineKanban ' "$TMP/rh.out"
has "revenue hub: Lunta revenue-hub file" 'modules/revenue-hub/components/OpportunityPipelineBoard\.tsx' "$TMP/rh.out"
has "revenue hub: platform app file" 'platform/apps/sales-core/src/opportunity-stage\.field\.ts' "$TMP/rh.out"
hasnt "revenue hub: node_modules skipped" 'node_modules' "$TMP/rh.out"
hasnt "revenue hub: SidePanel not listed" '^  SidePanel ' "$TMP/rh.out"

run forms-builder >"$TMP/forms2.out"
if cmp -s "$TMP/forms.out" "$TMP/forms2.out"; then ok "deterministic: two runs are identical"; else bad "deterministic output"; fi
hasnt "no absolute paths in the output" "$TMP" "$TMP/forms.out"

"$TOOL" forms-builder --versions "$V" --catalog "$CAT" --core "$TMP/nope" --platform "$TMP/nope" >"$TMP/missing.out"
has "missing Lunta checkouts are reported, not fatal" 'not found, skipped: core module form-builder' "$TMP/missing.out"
if "$TOOL" no-such-feature --versions "$V" >/dev/null 2>&1; then bad "unknown slug must exit non-zero"; else ok "unknown slug exits non-zero"; fi

echo "reuse-check selftest: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
