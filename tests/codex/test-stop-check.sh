#!/usr/bin/env bash
# Stop hook (harness stop-check) block/allow matrix, the consecutive-block
# guard, and the SubagentStart/Stop hook handler. Local only.
# Usage: AGENT=claude|codex|cursor bash tests/codex/test-stop-check.sh  (default codex)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
AGENT="${AGENT:-${PLATFORM:-codex}}"
case "$AGENT" in
  codex)  AGENT_DIR=.codex;  AGENTS_GLOB='*.toml' ;;
  cursor) AGENT_DIR=.cursor; AGENTS_GLOB='*.md' ;;
  claude) AGENT_DIR=.claude; AGENTS_GLOB='*.md' ;;
  *) echo "Unknown AGENT=$AGENT (expected codex|cursor|claude)" >&2; exit 1 ;;
esac
SRC="$ROOT/templates/$AGENT/$AGENT_DIR"
export TMPDIR="${TMPDIR:-$ROOT/.tmp-tests}"
mkdir -p "$TMPDIR"
TEST_ROOT="$(mktemp -d "$TMPDIR/stop-check.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
PROJECT="$TEST_ROOT/project"
mkdir -p "$PROJECT/$AGENT_DIR/scripts" "$PROJECT/$AGENT_DIR/agents"
git init -q -b fixture "$PROJECT"
git -C "$PROJECT" config user.name Fixture
git -C "$PROJECT" config user.email fixture@example.test
printf 'seed\n' > "$PROJECT/README.md"
printf '%s/\nstate.json\n' "$AGENT_DIR" > "$PROJECT/.gitignore"
git -C "$PROJECT" add README.md .gitignore
git -C "$PROJECT" commit -qm seed
cp "$SRC/scripts/"*.sh "$PROJECT/$AGENT_DIR/scripts/"
cp "$SRC/agents/"$AGENTS_GLOB "$PROJECT/$AGENT_DIR/agents/"
cp "$SRC/goal-models.json" "$PROJECT/$AGENT_DIR/goal-models.json"
printf '%s\n' '{"platform":"github","concurrency":2}' > "$PROJECT/$AGENT_DIR/goal-config.json"
G="$PROJECT/$AGENT_DIR/scripts/goal-git.sh"
STATE="$PROJECT/state.json"
GUARD="$PROJECT/$AGENT_DIR/stop-guard.json"
CACHE="$PROJECT/$AGENT_DIR/cache/forge"
export GOAL_PLATFORM=github
unset GOAL_ID GOAL_RUN_ID GOAL_ISSUE GOAL_GROUP GOAL_TASK GOAL_REPO GOAL_ISSUE_REPO

pass() { printf 'PASS: %s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mutate() { jq "$1" "$STATE" > "$TEST_ROOT/state.tmp" && mv "$TEST_ROOT/state.tmp" "$STATE"; }
fresh() {
  rm -f "$GUARD"; rm -rf "$CACHE"
  jq -n --arg platform "$AGENT" '[{id:"goal-fixture",agent_platform:$platform,goal:"Ship the thing",branch:"fixture",
    base_branch:"main",status:"in_progress",platform:"github",repos:[{path:".",pr_number:null,pr_url:""}],
    source:{type:"prompt",title:"t",body:"b",reference:"",acceptance_criteria:[]}}]' > "$STATE"
  "$G" harness init --route backend --complexity NORMAL --visual false >/dev/null 2>&1
  mutate '.[0].harness.phase = "BUILDING"'
}
# stop <stdin-json>: prints the hook output; the exit code must always be 0.
stop() {
  local payload="${1:-{\}}" rc=0
  printf '%s' "$payload" | "$G" harness stop-check > "$TEST_ROOT/stop.out" 2> "$TEST_ROOT/stop.err" || rc=$?
  [ "$rc" = 0 ] || die "stop-check must exit 0 (got $rc)"
  cat "$TEST_ROOT/stop.out"
}
# Cursor continues through followup_message; Claude and Codex through decision/reason.
BLOCK_REASON='.reason'; [ "$AGENT" = cursor ] && BLOCK_REASON='.followup_message'
is_block() { if [ "$AGENT" = cursor ]; then jq -e 'has("decision") | not' >/dev/null; else jq -e '.decision == "block"' >/dev/null; fi; }
expect_block() {
  local out; out="$(stop "${2:-{\}}")"
  printf '%s' "$out" | is_block && printf '%s' "$out" | jq -e "($BLOCK_REASON | length > 20)" >/dev/null || die "expected block: $1 (got: ${out:-<empty>})"
}
expect_allow() {
  local out; out="$(stop "${2:-{\}}")"
  [ -z "$out" ] || die "expected allow: $1 (got: $out)"
}

# --- no state / no goal / other platform / no harness: always allow -------------------
rm -f "$STATE"
expect_allow "no state file"
echo '[]' > "$STATE"; expect_allow "empty state"
jq -n '[{id:"o",agent_platform:"nobody",goal:"x",status:"in_progress",harness:{phase:"BUILDING",events:[]}}]' > "$STATE"
expect_allow "goal of another platform"
fresh; mutate 'del(.[0].harness)'; expect_allow "goal without harness"
echo 'not json {' > "$STATE"; expect_allow "corrupt state"
(unset GOAL_PLATFORM; cd "$PROJECT" && git remote remove origin 2>/dev/null || true; printf '' | "$G" harness stop-check >/dev/null 2>&1) || die "unconfigured platform must exit 0"
pass "no goal, other platform, no harness, corrupt state: allowed"

# --- block while unfinished, with the next action -----------------------------------------
fresh
out="$(stop '{"hook_event_name":"Stop","stop_hook_active":false}')"
printf '%s' "$out" | is_block || die "block shape: $out"
printf '%s' "$out" | jq -e "$BLOCK_REASON"' as $r | ($r | test("Ship the thing")) and ($r | test("BUILDING")) and ($r | test("Next:")) and ($r | test("harness event blocker"))' >/dev/null || die "block payload: $out"
rm -f "$GUARD"
pass "unfinished goal blocks stopping and names the next action"

# --- the installed hook config reaches stop-check, and an unfinished goal blocks through it --------
case "$AGENT" in
  claude) hook_file=settings.json; hook_cmd='.hooks.Stop[0].hooks[0].command' ;;
  codex)  hook_file=hooks.json;    hook_cmd='.hooks.Stop[0].hooks[0].command' ;;
  cursor) hook_file=hooks.json;    hook_cmd='.hooks.stop[0].command' ;;
esac
cmd="$(jq -r "$hook_cmd" "$SRC/$hook_file")"
case "$cmd" in *"harness stop-check"*) ;; *) die "$hook_file does not wire stop-check: $cmd" ;; esac
fresh
out="$(cd "$PROJECT" && CLAUDE_PROJECT_DIR="$PROJECT" bash -c "$cmd" <<< '{}')"
printf '%s' "$out" | is_block || die "wired hook command did not block: ${out:-<empty>}"
if [ "$AGENT" = cursor ]; then
  jq -e '.version == 1 and (.hooks.stop[0] | has("loop_limit") and .loop_limit == null)' "$SRC/hooks.json" >/dev/null || die "cursor hook must set version and loop_limit null"
  fresh; expect_block "completed turn" '{"status":"completed","loop_count":1}'
  fresh; expect_allow "user abort" '{"status":"aborted","loop_count":0}'
  fresh; expect_allow "errored turn" '{"status":"error","loop_count":0}'
fi
pass "$hook_file wires Stop to stop-check"

# --- allow: DONE, saved blocker, FAILED with blocker, auth error, inactivity ------------------
fresh; mutate '.[0].harness.phase = "DONE"'; expect_allow "harness DONE"
fresh; "$G" harness event blocker "needs a human decision" >/dev/null 2>&1; expect_allow "saved blocker"
"$G" harness event builder note "more work" >/dev/null 2>&1 # still last event is not a blocker
expect_block "work continued after the blocker"
fresh; mutate '.[0].harness.phase = "FAILED" | .[0].harness.blocker = {kind:"retry_budget"}'; expect_allow "FAILED with blocker"
fresh; mutate '.[0].harness.phase = "FAILED"'; expect_block "FAILED without a blocker is recoverable"
fresh; mkdir -p "$CACHE"; printf '{"category":"auth","cli":"gh","at":%s}\n' "$(date +%s)" > "$CACHE/auth-error.json"
expect_allow "pending forge auth error"
printf '{"category":"auth","cli":"gh","at":%s}\n' "$(( $(date +%s) - 200000 ))" > "$CACHE/auth-error.json"
expect_block "old auth error no longer excuses stopping"
fresh; mutate '.[0].harness.events |= map(.at = "2020-01-01T00:00:00+00:00")'; expect_allow "long inactivity"
printf '%s\n' '{"platform":"github","stop_check_window":100000000}' > "$PROJECT/$AGENT_DIR/goal-config.json"
expect_block "window raised through config"
printf '%s\n' '{"platform":"github","concurrency":2}' > "$PROJECT/$AGENT_DIR/goal-config.json"
pass "DONE, blocker, FAILED+blocker, auth error and inactivity allow stopping"

# --- consecutive-block guard ---------------------------------------------------------------------
fresh
expect_block "first"; expect_block "second"
expect_block "third" '{"stop_hook_active":true}'
expect_allow "fourth, no state change" '{"stop_hook_active":true}'
expect_allow "fifth, still unchanged"
mutate '.[0].harness.tasks += [{id:"t1",role:"builder",title:"x",state:"PENDING",attempts:0}]'
expect_block "any state change resets the counter"
pass "three blocks without progress release the stop; state change re-arms it"

# --- never breaks the session ---------------------------------------------------------------------
fresh; chmod 000 "$STATE" 2>/dev/null || true
out="$(stop)"; chmod 644 "$STATE"
[ -z "$out" ] || die "unreadable state must allow"
fresh; printf 'garbage' | "$G" harness stop-check >/dev/null 2>&1 || die "garbage stdin must not fail"
fresh; mkdir -p "$GUARD"; expect_allow "unwritable guard path degrades to allow"; rmdir "$GUARD"
pass "internal errors never produce output or a failing exit"

# --- SubagentStart / SubagentStop hook handler ------------------------------------------------------
fresh
if [ "$AGENT" = cursor ]; then
  echo '{"hook_event_name":"SubagentStart","agent_type":"builder"}' | "$G" harness hook | jq -e '.continue == true' >/dev/null
  pass "harness hook is a no-op on cursor"
else
  echo '{"hook_event_name":"SubagentStart","agent_type":"builder","agent_id":"agent-9"}' | "$G" harness hook | jq -e '.continue == true' >/dev/null
  echo '{"hook_event_name":"SubagentStop","agent_type":"builder","agent_id":"agent-9","last_assistant_message":"all done\nmore"}' | "$G" harness hook | jq -e '.continue == true and (.systemMessage | test("builder completed: all done"))' >/dev/null
  jq -e '[.[0].harness.events[] | select(.agent == "builder") | .event] == ["started","completed"]' "$STATE" >/dev/null || die "hook events recorded on the platform goal"
  echo '' | "$G" harness hook | jq -e '.continue == true' >/dev/null
  rm -f "$STATE"
  echo '{"hook_event_name":"SubagentStart","agent_type":"builder"}' | "$G" harness hook | jq -e '.continue == true' >/dev/null
  [ ! -e "$STATE" ] || die "hook must not create state"
  pass "harness hook records start/stop on this platform's goal without selectors"

  # A delivery-group worker's completion lands in that group's harness.
  fresh
  mutate '.[0].delivery_groups = [{id:"g1",branch:"g1",harness:{phase:"BUILDING",events:[]}}]
    | .[0].spawn_reservations = [{id:"r1",state:"confirmed",agent_id:"agent-g1",group_id:"g1",role:"builder"}]'
  echo '{"hook_event_name":"SubagentStop","agent_type":"builder","agent_id":"agent-g1","last_assistant_message":"g1 done"}' | "$G" harness hook >/dev/null
  jq -e '[.[0].delivery_groups[0].harness.events[] | select(.agent == "builder") | .event] == ["completed"]' "$STATE" >/dev/null \
    || die "group worker completion must be recorded on its delivery group"
  pass "harness hook attributes a group worker's events to its delivery group"

  # Start/stop messages name the worker's model and effort from its reservation.
  fresh
  mutate '.[0].spawn_reservations = [{id:"r1",state:"pending",agent_id:null,role:"builder",task:"t1",model:"opus",effort:"high"}]'
  start_out="$(echo '{"hook_event_name":"SubagentStart","agent_type":"builder","agent_id":"agent-7"}' | "$G" harness hook)"
  if [ "$AGENT" = claude ]; then
    printf '%s' "$start_out" | jq -e '.systemMessage == "builder t1 (model opus · effort high) started"' >/dev/null \
      || die "claude SubagentStart must show model/effort: $start_out"
  else
    printf '%s' "$start_out" | jq -e '.continue == true and (has("systemMessage") | not)' >/dev/null || die "non-claude start stays silent"
  fi
  jq -e '[.[0].harness.events[] | select(.event == "started") | .detail] == ["id=agent-7 model=opus effort=high"]' "$STATE" >/dev/null \
    || die "start event records model/effort"
  mutate '.[0].spawn_reservations[0] |= (.state = "confirmed" | .agent_id = "agent-7")'
  echo '{"hook_event_name":"SubagentStop","agent_type":"builder","agent_id":"agent-7","last_assistant_message":"done"}' | "$G" harness hook \
    | jq -e '.systemMessage | startswith("builder t1 (model opus · effort high) completed: done")' >/dev/null || die "stop message shows model/effort"
  fresh
  mutate '.[0].spawn_reservations = [{id:"r1",state:"pending",agent_id:null,role:"builder",task:"t1",model:"opus",effort:"high"},
    {id:"r2",state:"pending",agent_id:null,role:"builder",task:"t2",model:"sonnet",effort:"low"}]'
  echo '{"hook_event_name":"SubagentStart","agent_type":"builder","agent_id":"agent-8"}' | "$G" harness hook \
    | jq -e '(.systemMessage // "") | test("model") | not' >/dev/null || die "ambiguous parallel launches must not guess a model"
  pass "harness hook shows the worker's model and effort"
fi

# --- a live background worker lets MAIN end its turn instead of polling ---------------------------------
fresh
mutate '.[0].spawn_reservations = [{id:"r1",state:"confirmed",agent_id:"agent-1",role:"builder"}]'
expect_allow "confirmed live worker allows the stop"
mutate '.[0].spawn_reservations[0].state = "completed"'
expect_block "returned but unrecorded worker must still block"
pass "stop-check allows waiting on live workers only"

# --- launch line in worker briefs ----------------------------------------------------------------------
fresh
mutate '.[0].harness.tasks = [{id:"t1",role:"builder",title:"x",state:"PENDING",attempts:0}]'
brief="$("$G" harness brief builder --task t1 2>/dev/null)"
case "$AGENT" in
  claude) grep -q 'Agent(subagent_type="builder"' "$brief" && grep -q 'agentId' "$brief" || die "claude brief launch line" ;;
  cursor) grep -q 'Agent/Task tool' "$brief" || die "cursor brief launch line" ;;
  codex)  grep -q 'spawn_agent' "$brief" || die "codex brief launch line" ;;
esac
pass "worker brief carries the $AGENT launch recipe"

echo "PASS: stop-check ($AGENT)"
