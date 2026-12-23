#!/usr/bin/env bash
# Deterministic tests for `start --parallel`: one delivery group per Jira, Linear or Markdown task.
# Usage: AGENT=codex|cursor|claude bash tests/codex/test-parallel-tasks.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
AGENT="${AGENT:-codex}"
case "$AGENT" in codex|cursor|claude) ;; *) echo "Unknown AGENT=$AGENT" >&2; exit 1 ;; esac
SRC="$ROOT/templates/$AGENT/.$AGENT"
unset GOAL_ID GOAL_RUN_ID GOAL_ISSUE GOAL_GROUP GOAL_TASK GOAL_REPO GOAL_SOURCE_OVERRIDE
WORK="$(mktemp -d "${TMPDIR:-/tmp}/parallel-tasks.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
echo "=== parallel task tests (AGENT=$AGENT) ==="
ok() { PASS=$((PASS + 1)); echo "  PASS  $*"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL  $*"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else fail "$3 (got '$1' want '$2')"; fi; }
assert_has() { if grep -qF -- "$2" <<<"$1"; then ok "$3"; else fail "$3 (missing '$2')"; fi; }
assert_lacks() { if grep -qF -- "$2" <<<"$1"; then fail "$3 (unexpected '$2')"; else ok "$3"; fi; }

setup() { # setup <name> <goal_source>
  PROJ="$WORK/$1"
  mkdir -p "$PROJ/.$AGENT/scripts" "$PROJ/bin"
  cp "$SRC/scripts/"*.sh "$PROJ/.$AGENT/scripts/"
  cp "$SRC/goal-models.json" "$PROJ/.$AGENT/"
  cp -R "$SRC/agents" "$PROJ/.$AGENT/"
  # Strategy "single" is the config default for these projects: --parallel must not depend on it.
  jq -n --arg s "$2" '{goal_source:$s,goal_file:"PLAN.md",forge_repo:"example/repo",target_branch:"main",
    platform:"github",markdown_pr_strategy:"single",max_parallel_prs:2}' > "$PROJ/.$AGENT/goal-config.json"
  # gitnexus stand-in: rewrites the tracked docs like the real one. rtk stand-in: no-op.
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/npx.log"\ncase "$*" in *analyze*) mkdir -p .gitnexus; echo reindexed >> AGENTS.md ;; esac\n' "$PROJ" > "$PROJ/bin/npx"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$PROJ/bin/rtk"
  chmod +x "$PROJ/bin/"* "$PROJ/.$AGENT/scripts/"*.sh
  (
    cd "$PROJ"
    git init -q; git checkout -q -b main 2>/dev/null || true
    git config user.email test@example.com; git config user.name Test
    printf '.%s/\nstate.json\n.worktrees/\nbin/\n.gitnexus/\nnpx.log\n' "$AGENT" > .gitignore
    printf -- '- [ ] T1 one\n- [ ] T2 two\n' > PLAN.md; echo docs > AGENTS.md
    git add .gitignore PLAN.md AGENTS.md; git commit -qm "chore: seed"
    git init -q --bare bin/origin.git; git remote add origin "$PROJ/bin/origin.git"; git push -qu origin main
  )
}
G() { env GOAL_PLATFORM=github PATH="$PROJ/bin:$PATH" "$PROJ/.$AGENT/scripts/goal-git.sh" "$@"; }
snapshot() { jq -n --arg t "$1" --arg r "$2" '{type:$t,title:"Parallel tasks",body:"task one\ntask two",reference:$r,acceptance_criteria:[]}' > "$WORK/src.json"; }
group() { # group <id> <title> <task-id> <reference> [extra jq object]
  local extra="${5:-}"; [ -n "$extra" ] || extra='{}'
  jq -n --arg id "$1" --arg t "$2" --arg task "$3" --arg r "$4" --argjson x "$extra" \
    '{id:$id,task_type:"feat",title:$t,branch_slug:$t,task_ids:[$task],depends_on:[],files:["src/"+$id],reason:"lane",reference:$r} + $x'
}
state() { jq -r ".[-1]|$1" "$PROJ/state.json"; }
draft() { # commit something in the group, print its PR draft body
  local wt; wt="$PROJ/$(state ".delivery_groups[]|select(.id==\"$1\").worktree")"
  (cd "$wt" && echo "$1" > "$1.txt" && git add "$1.txt" && git commit -qm "feat: $1")
  GOAL_GROUP=$1 G pr draft --group "$1" 2>/dev/null > "$WORK/draft.json"
  cat "$(jq -r .body_file "$WORK/draft.json")"
}

echo "== Linear: separate issues"
setup linear linear; snapshot linear "ENG-1, ENG-2"
G start "Parallel ENG-1 ENG-2" --parallel --source-file "$WORK/src.json" >/dev/null 2>&1
assert_eq "$(state .delivery_mode)/$(state .markdown_pr_strategy)" "multi-pr/task" "no ticket argument or config switch needed"
assert_eq "$(git -C "$PROJ" branch --show-current)" main "root checkout stays on the base branch"
SRC1='{"source":{"type":"linear","title":"Login","body":"ONLY-LOGIN","reference":"ENG-1","acceptance_criteria":[]}}'
jq -s . <(group g1 "Login" ENG-1 ENG-1 "$SRC1") <(group g2 "eng-2 logout" ENG-2 ENG-2) > "$WORK/groups.json"
G groups validate "$WORK/groups.json" >/dev/null 2>&1 && ok "groups validate uses the goal's strategy" || fail "groups validate refused the plan"
G groups init "$WORK/groups.json" >/dev/null 2>&1
assert_eq "$(state '[.delivery_groups[].branch]|join(",")')" "feat/g1-ENG-1-login,feat/g2-ENG-2-logout" "branches carry the issue key once"
G groups start g1 >/dev/null 2>&1; G groups start g2 >/dev/null 2>&1
assert_eq "$(git -C "$PROJ" worktree list | wc -l | tr -d ' ')" 3 "one worktree per task"

for g in g1 g2; do
  GOAL_GROUP=$g G harness init --route backend --visual false --complexity TRIVIAL --planner-required false --reviewer-required false >/dev/null 2>&1
  GOAL_GROUP=$g G harness brief builder >/dev/null 2>&1
done
b1=$(ls "$PROJ/.$AGENT/briefs/"*-g1.md); b2=$(ls "$PROJ/.$AGENT/briefs/"*-g2.md)
[ -n "$b1" ] && [ "$b1" != "$b2" ] && ok "each group has its own brief" || fail "groups share a brief"
assert_has "$(cat "$b1")" "ONLY-LOGIN" "brief uses the group's own source"
assert_lacks "$(cat "$b1")" "task two" "brief hides the sibling task"
assert_has "$(cat "$b2")" "Work only on this group" "brief states the scope"
assert_has "$(cat "$b2")" "task two" "group without a source falls back to the goal source"

body=$(draft g1)
assert_has "$body" "Closes ENG-1" "PR draft closes its own issue"
assert_lacks "$body" "ENG-2" "PR draft does not mention the sibling issue"
assert_has "$(jq -r .title_suggestion "$WORK/draft.json")" "login" "PR title comes from the group"

wt="$PROJ/$(state '.delivery_groups[0].worktree')"
if GOAL_GROUP=g1 G analyze >"$WORK/analyze.log" 2>&1; then ok "analyze passes in a group worktree"; else fail "analyze: $(tail -3 "$WORK/analyze.log")"; fi
assert_eq "$(git -C "$wt" status --porcelain)" "" "analyze leaves tracked docs clean"
G groups cancel g1 >/dev/null 2>&1
[ ! -d "$wt" ] && ok "worktree removed" || fail "worktree still there"
assert_has "$(cat "$PROJ/npx.log")" "clean --force" "removed worktree leaves the gitnexus list"

echo "== Linear: tasks of one checklist issue"
setup checklist linear; snapshot linear ENG-9
G start "Parallel T1 T2" --parallel --source-file "$WORK/src.json" >/dev/null 2>&1
jq -s . <(group g1 one T1 ENG-9) <(group g2 two T2 ENG-9) > "$WORK/groups.json"
G groups init "$WORK/groups.json" >/dev/null 2>&1
assert_eq "$(state '[.delivery_groups[].branch]|join(",")')" "feat/g1-one,feat/g2-two" "shared issue key stays out of the branches"
G groups start g1 >/dev/null 2>&1
body=$(draft g1)
assert_has "$body" "Part of ENG-9" "shared issue is referenced"
assert_lacks "$body" "Closes" "shared issue is not closed"
jq -s . <(group g1 one T1 ENG-9 '{"closes":false}') > "$WORK/groups.json"
setup single-item linear; snapshot linear ENG-9
G start "One item" --parallel --source-file "$WORK/src.json" >/dev/null 2>&1
G groups init "$WORK/groups.json" >/dev/null 2>&1
assert_eq "$(state '.delivery_groups[0]|"\(.branch) \(.closes)"')" "feat/g1-one false" "closes:false is kept for a single checklist item"

echo "== Jira"
setup jira jira; snapshot jira "PROJ-1, PROJ-2"
G start "Parallel PROJ-1 PROJ-2" --parallel --source-file "$WORK/src.json" >/dev/null 2>&1
jq -s . <(group g1 one PROJ-1 PROJ-1) <(group g2 two PROJ-2 PROJ-2) > "$WORK/groups.json"
G groups init "$WORK/groups.json" >/dev/null 2>&1
G groups start g2 >/dev/null 2>&1
assert_eq "$(git -C "$PROJ/$(state '.delivery_groups[1].worktree')" branch --show-current)" "feat/g2-PROJ-2-two" "Jira key is in the branch"
assert_has "$(draft g2)" "Jira: PROJ-2" "PR draft names its own ticket"
jq -s . <(group g3 bad X "not a key") > "$WORK/bad.json"
if G groups init "$WORK/bad.json" >/dev/null 2>"$WORK/bad.err"; then fail "bad ticket key accepted"; else assert_has "$(cat "$WORK/bad.err")" "must be a ticket key" "bad ticket key refused"; fi

echo "== Markdown"
setup markdown markdown; snapshot markdown PLAN.md
G start "Parallel T1 T2" --parallel --source-file "$WORK/src.json" >/dev/null 2>&1
jq -s . <(group g1 one T1 "PLAN.md (T1)") <(group g2 two T2 "PLAN.md (T2)" '{"depends_on":["g1"]}') > "$WORK/groups.json"
G groups init "$WORK/groups.json" >/dev/null 2>&1
assert_eq "$(state '[.delivery_groups[].branch]|join(",")')" "feat/g1-one,feat/g2-two" "Markdown branches"
if G groups start g2 >/dev/null 2>"$WORK/dep.err"; then fail "dependent group started early"; else assert_has "$(cat "$WORK/dep.err")" "blocked on g1" "same-lane task waits"; fi
G groups start g1 >/dev/null 2>&1
assert_has "$(draft g1)" "Markdown: PLAN.md (T1)" "PR draft names the plan task"

echo "== refusals"
setup refuse prompt; snapshot prompt x
if G start "x" --parallel --source-file "$WORK/src.json" >/dev/null 2>"$WORK/r.err"; then fail "prompt source accepted"; else assert_has "$(cat "$WORK/r.err")" "markdown, jira and linear" "other sources refused"; fi
setup nosource linear
if G start "x" --parallel >/dev/null 2>"$WORK/r.err"; then fail "missing source accepted"; else assert_has "$(cat "$WORK/r.err")" "requires --source-file" "source file required"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
