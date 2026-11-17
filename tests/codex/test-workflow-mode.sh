#!/usr/bin/env bash
# init.sh --lite|--full: installed roles, recorded mode, and harness enforcement.
# Lite = Planner -> Builder/Builder Expert (+ Researcher); no Reviewer/Visual Reviewer.
# Usage: AGENT=claude|codex|cursor bash tests/codex/test-workflow-mode.sh  (default codex)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
AGENT="${AGENT:-codex}"
case "$AGENT" in
  codex)  AGENT_DIR=.codex;  EXT=toml ;;
  cursor) AGENT_DIR=.cursor; EXT=md ;;
  claude) AGENT_DIR=.claude; EXT=md ;;
  *) echo "Unknown AGENT=$AGENT (expected codex|cursor|claude)" >&2; exit 1 ;;
esac
export TMPDIR="${TMPDIR:-$ROOT/.tmp-tests}"
mkdir -p "$TMPDIR"
TEST_ROOT="$(mktemp -d "$TMPDIR/workflow-mode.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
PROJECT="$TEST_ROOT/project"
export CODEX_HOME="$TEST_ROOT/codex-home" HOME="$TEST_ROOT/home"
mkdir -p "$CODEX_HOME" "$HOME"
git init -q -b fixture "$PROJECT"
git -C "$PROJECT" config user.name Fixture
git -C "$PROJECT" config user.email fixture@example.test
printf 'seed\n' > "$PROJECT/README.md"
git -C "$PROJECT" add README.md
git -C "$PROJECT" commit -qm seed
G="$PROJECT/$AGENT_DIR/scripts/goal-git.sh"
STATE="$PROJECT/state.json"
AGENTS="$PROJECT/$AGENT_DIR/agents"
export GOAL_PLATFORM=github
unset GOAL_ID GOAL_RUN_ID GOAL_ISSUE GOAL_GROUP GOAL_TASK GOAL_REPO GOAL_ISSUE_REPO

pass() { printf 'PASS: %s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
install() { bash "$ROOT/init.sh" "--$AGENT" "$@" "$PROJECT" > "$TEST_ROOT/init.log" 2>&1 || { cat "$TEST_ROOT/init.log" >&2; die "init.sh $*"; }; }
mode() { jq -r .mode "$PROJECT/$AGENT_DIR/goal-workflow.json"; }
fresh_goal() {
  jq -n --arg platform "$AGENT" '[{id:"goal-fixture",agent_platform:$platform,goal:"Ship the thing",branch:"fixture",
    base_branch:"main",status:"in_progress",platform:"github",repos:[{path:".",pr_number:null,pr_url:""}],
    source:{type:"prompt",title:"t",body:"b",reference:"",acceptance_criteria:[]}}]' > "$STATE"
}
has_review_roles() { [ -f "$AGENTS/reviewer.$EXT" ] && [ -f "$AGENTS/visual-reviewer.$EXT" ]; }

# --- default install is full ------------------------------------------------------------------
install
[ "$(mode)" = full ] || die "default mode must be full (got $(mode))"
has_review_roles || die "full install must ship reviewer and visual-reviewer"
pass "default install records full and ships every role"

# --- lite drops the review roles --------------------------------------------------------------
install --lite
[ "$(mode)" = lite ] || die "--lite must record lite"
for role in planner researcher builder builder-expert; do
  [ -f "$AGENTS/$role.$EXT" ] || die "lite must keep $role"
done
[ ! -e "$AGENTS/reviewer.$EXT" ] && [ ! -e "$AGENTS/visual-reviewer.$EXT" ] || die "lite must remove reviewer roles"
if [ "$AGENT" = codex ]; then
  ! grep -qE '^\[agents\.(reviewer|visual-reviewer)\]' "$PROJECT/.codex/config.toml" || die "lite codex config.toml still declares reviewer roles"
  grep -q '^\[agents\.builder-expert\]' "$PROJECT/.codex/config.toml" || die "lite codex config.toml lost builder-expert"
  grep -q 'goal-loop figma' "$PROJECT/.codex/config.toml" || die "lite codex config.toml lost the figma block"
fi
! grep -q 'Agent file not found' "$TEST_ROOT/init.log" || die "lite install warns about the removed roles"
pass "--lite keeps planner/researcher/builder/builder-expert and drops reviewers"

# Re-running without a flag keeps the installed mode.
install
[ "$(mode)" = lite ] && [ ! -e "$AGENTS/reviewer.$EXT" ] || die "re-install without a flag must keep lite"
pass "re-install without --lite/--full keeps lite"

# --- harness enforcement in lite ----------------------------------------------------------------
cd "$PROJECT"
fresh_goal
"$G" harness init --route frontend --complexity COMPLEX >/dev/null 2>&1 || die "lite harness init"
jq -e '.[0].harness | .workflow_mode == "lite" and .requirements.reviewer == false and .requirements.visual == false
  and .gates.REVIEW.status == "SKIPPED" and .gates.REVIEW.reason == "workflow=lite"
  and .gates.VISUAL.status == "SKIPPED" and .requirements.planner == true' "$STATE" >/dev/null \
  || die "lite harness must skip REVIEW/VISUAL and keep the planner: $(jq -c '.[0].harness | {workflow_mode,requirements,gates}' "$STATE")"
pass "lite harness init skips REVIEW and VISUAL, keeps PLAN"

if "$G" harness init --route backend --complexity NORMAL --reviewer-required true >/dev/null 2>&1; then
  die "lite must reject --reviewer-required true"
fi
if "$G" harness init --route backend --complexity NORMAL --visual true >/dev/null 2>&1; then
  die "lite must reject --visual true"
fi
pass "lite rejects explicit reviewer/visual requirements"

"$G" complexity classify "add oauth login" | jq -e '.workflow_mode == "lite" and .reviewer_required == false and .planner_required == true' >/dev/null \
  || die "lite classify must drop the reviewer"
pass "lite complexity classify reports reviewer_required=false"

"$G" harness init --route backend --complexity NORMAL >/dev/null 2>&1
jq '.[0].harness.phase = "REVIEWING"' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
if "$G" harness spawn reviewer inherit medium > "$TEST_ROOT/spawn.out" 2>&1; then
  die "lite must refuse a reviewer spawn"
fi
grep -q 'lite' "$TEST_ROOT/spawn.out" || die "reviewer spawn error must name the lite workflow: $(cat "$TEST_ROOT/spawn.out")"
if "$G" harness spawn visual-reviewer inherit medium >/dev/null 2>&1; then
  die "lite must refuse a visual-reviewer spawn"
fi
pass "lite refuses reviewer and visual-reviewer spawns"

# After verification the next step is harness done, never review.
jq '.[0].harness.phase = "VERIFYING"
  | .[0].harness.gates.PLAN = {status:"PASS"} | .[0].harness.gates.IMPLEMENTATION = {status:"PASS"}
  | .[0].harness.gates.ANALYSIS = {status:"PASS"} | .[0].harness.gates.VERIFICATION = {status:"PASS"}' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
next="$("$G" harness status 2>/dev/null | jq -r '.next_action // empty')"
case "$next" in
  *REVIEW*|*reviewer*) die "lite next_action after verify must not ask for review: $next" ;;
esac
pass "lite next_action after verify skips review ($next)"

"$G" context --json 2>/dev/null | jq -e '.workflow_mode == "lite"' >/dev/null || die "context --json must report workflow_mode"
pass "context --json reports workflow_mode"

# --- switching back to full -------------------------------------------------------------------
cd "$ROOT"
install --full
[ "$(mode)" = full ] && has_review_roles || die "--full must restore reviewer roles"
if [ "$AGENT" = codex ]; then
  grep -q '^\[agents\.reviewer\]' "$PROJECT/.codex/config.toml" || die "full codex config.toml must declare reviewer"
fi
cd "$PROJECT"
fresh_goal
"$G" harness init --route frontend --complexity NORMAL >/dev/null 2>&1
jq -e '.[0].harness | .workflow_mode == "full" and .requirements.reviewer == true and .requirements.visual == true' "$STATE" >/dev/null \
  || die "full harness must require reviewer and visual"
"$G" complexity classify "add oauth login" | jq -e '.workflow_mode == "full" and .reviewer_required == true' >/dev/null \
  || die "full classify must require the reviewer"
pass "--full restores reviewer roles and review gates"

# --- flag validation --------------------------------------------------------------------------
cd "$ROOT"
if bash "$ROOT/init.sh" "--$AGENT" --lite --full "$PROJECT" >/dev/null 2>&1; then die "--lite --full must fail"; fi
if bash "$ROOT/init.sh" "--$AGENT" --lite --clean "$PROJECT" >/dev/null 2>&1; then die "--lite --clean must fail"; fi
pass "conflicting flags rejected"

echo "All $AGENT workflow-mode tests passed."
