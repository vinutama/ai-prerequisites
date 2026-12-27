# Claude Code goal workflow

`/goal` runs on MAIN (the main Claude Code session). MAIN coordinates Planner,
Researcher, Builder, Builder Expert, Reviewer, and Visual Reviewer directly with
the Agent tool. Subagents cannot spawn subagents, so there is no orchestrator
child. MAIN never edits application source and never edits `.claude/scripts`
during a run.

## Entry

After `init.sh --claude`, run `/init-goal`. Config: `.claude/goal-config.json`.
Routing: `.claude/goal-models.json` (`sonnet|opus|haiku` aliases per complexity).
Skills: `/goal`, `/goal --list|--status|--continue|--issues`, `/goal parallel`, `/create-issues`,
`/init-skills`. Roles are subagents in `.claude/agents/` (`/agents` lists them).

Source intake before branch/worktree mutations. Persist
`{type,title,body,reference,acceptance_criteria}` then
`start … --source-file`. Jira and Linear (`goal_source: linear`, e.g. `/goal ENG-123`)
fetch the full ticket through MCP tools discovered at runtime; their branches are
`<task-type>/<KEY>-<slug>`, and Linear PR drafts add `Closes <KEY>`. Issues: `issues list` then
`issues start <n> --url <url> [--worktree]`.

## Helper

`.claude/scripts/goal-git.sh` is the sole operational entry. Always use the
**project-root** helper from `context --json` (`GOAL_GIT`). Carry
`GOAL_ID`, `GOAL_RUN_ID`, `GOAL_ISSUE`, `GOAL_GROUP`, `GOAL_TASK`, `GOAL_REPO`,
and for issues `GOAL_ISSUE_REPO` on every invocation (every Bash call is a new shell).

Worktrees install shared `.git/info/exclude` rules so workflow files stay clean.
Do not copy `.claude` into worktrees. `worktree sync` refreshes excludes / cleans
old copies only. State lives only at `WORKFLOW_ROOT`.

Workers read their brief file (`harness brief`), edit only `TARGET_WORKTREE`,
and return milestones for MAIN to record. Workers never write harness/review state.

## Launch

```text
models → harness spawn → harness brief → "▶ Spawning <role> <task> · model: <alias> · effort: <effort>"
→ Agent({
  subagent_type: "<role>", model: "<alias>", effort: "<effort>",
  description: "<role> <task> <alias>/<effort>",
  prompt: "Read and follow your brief: <abs path>"
}) → spawn-confirm <reservation> <agentId> → (Agent returns) → spawn-finish --closed
```

Every launch is visible: MAIN announces model/effort before the call, the Agent
description carries `<alias>/<effort>`, and the SubagentStart/Stop hooks print
`<role> <task> (model … · effort …) started|completed`.

Agents run in the background: after `spawn-confirm`, never poll (sleep loops,
`harness progress`). End the turn or do independent work; the completion
notification resumes MAIN. The Stop hook allows stopping while a worker is live.

Missing Agent capability is a saved blocker — never implement in MAIN.
Never fall back to web/browser/raw `gh`/`glab` for forge ops. `issues list` only.
Roles with read-only duties (Planner, Researcher, Reviewer, Visual Reviewer) have
no Write/Edit tools; Builders do. Permissions come from `.claude/settings.json`.

## Browser (Claude in Chrome)

Researcher and Visual Reviewer list `mcp__claude-in-chrome__*` tools. They work only
when the session runs with Chrome on: `"browser": "chrome"` in `goal-config.json` plus
`.claude/scripts/run-claude.sh` (adds `--chrome`), `claude --chrome`, or `/chrome`.
Without it, workers fall back to WebFetch/Playwright and report the gap; it is never
a blocker. Workers use their own tabs, never log in or submit forms for the user, and
never use forge or tracker web UIs.

## Hooks

`.claude/settings.json` wires `SubagentStart`/`SubagentStop` to `harness hook`
(started/completed events in the harness timeline) and `Stop` to
`harness stop-check`. The Stop hook blocks ending the turn while this platform's
goal is unfinished (`next_action` is returned as the reason). It allows the stop
after `harness done`, a saved blocker (`harness event blocker "<reason>"`), a
forge auth error, a FAILED harness with a blocker, long inactivity
(`stop_check_window`, default 180 min), or three blocks without any state change.
It never fails the session.

## Run until terminal

Keep going until `harness done` exits 0 and delivery is recorded, or save a blocker
with `harness event blocker "<reason>"`. After each worker returns: `spawn-finish`,
record the result, then `harness status` and take its `next_action`. Resume with
`harness reap` then `harness status`. Helper errors carry a `corrective_action`;
stop only for authentication/permission errors or a missing delegation capability.

## Gates and delivery

Commit → analyze → `verify run` → review/visual. Evidence is SHA-bound.
`harness context put` accepts any snake_case name; `review_verdict` needs
`{"verdict":"LGTM","sha":"…"}`.

`pr draft` then `pr --title <conventional ≤72> --body-file <edited>`.
Description: summary and detailed changes only, never review or verification results.
Title form: `feat(scope): subject` (subject not Capitalized). Empty diff stops delivery.

## Workflow mode

`init.sh --lite` installs Planner, Researcher, Builder, and Builder Expert only:
verify PASS goes straight to `harness done` and delivery (REVIEW/VISUAL SKIPPED).
`init.sh --full` (default) adds Reviewer and Visual Reviewer and the review loop.
The mode is in `.claude/goal-workflow.json` and `context --json` (`workflow_mode`).
Re-running `init.sh` without a flag keeps it.

## Roles

| Role | Responsibility |
|---|---|
| MAIN | State, launches, gates, commits, delivery |
| Planner | Discovery, tasks, routing, optional `pr_title` |
| Researcher | One unresolved question |
| Builder | Scoped implement/rework + stage |
| Builder Expert | Escalation after Builder + verify FAIL |
| Reviewer | Committed-diff review |
| Visual Reviewer | Conditional UI evidence |

Follow `/goal` and its references for recipes. Ponytail full mode: smallest useful diff.

Optional: `/init-skills` installs curated skills into `.claude/skills/`; agents load
related skills through the Skill tool when present (never via `@mentions`).
