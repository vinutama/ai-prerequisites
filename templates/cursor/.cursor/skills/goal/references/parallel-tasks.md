# Parallel tasks (`parallel`)

Several tasks from Jira, Linear or a Markdown plan at once: one worktree, one harness
and one PR/MR per task. It uses [delivery groups](delivery-groups.md): one group = one
task. For GitHub/GitLab issues use `--issues` ([issue-queue](issue-queue.md)).

| Arguments after `parallel` | Meaning |
|---|---|
| (none) | 2 tasks from the configured source |
| `4` | 4 tasks in total, still at most `max_parallel_prs` (default 2) at a time |
| `ENG-12 ENG-15`, `T3 T5` | exactly these tasks |
| `docs/plan.md`, an epic / parent / project key or URL | take the tasks from here |
| `--mark` | only write the marks (section 1), start nothing |

`--source jira|linear|markdown` overrides `goal_source`. Single repository only. If the
words after `parallel` are none of the above, it is a normal goal objective.

## 1. Find the tasks and their marks

Discover the Jira/Linear MCP tools at runtime; never guess a tool name. Read each task in
full (description, acceptance criteria, blocking links); a title is not enough.

| Source | A task is | Done when | Mark is stored as |
|---|---|---|---|
| Linear | an issue or sub-issue; or one checklist line of an issue | issue completed / box ticked | line at the end of the issue description; or a sub-bullet under the checklist line |
| Jira | a child of the epic, a sub-task, or a listed ticket | status category Done | label: `parallel-<lane>`, `parallel-no` or `parallel-blocked` (reason in the ticket's links or a comment) |
| Markdown | one `- [ ]` line of the plan | box ticked | sub-bullet under the task line |

The mark says whether a task can run beside others:

| Mark | Meaning |
|---|---|
| `Parallel: yes · lane <lane>` | May run beside tasks of **another** lane. Tasks in one lane touch the same files: one at a time, in order |
| `Parallel: no · <reason>` | Runs alone, as a normal goal |
| `Parallel: blocked · <reason>` | Cannot start until the reason is gone. Never pick it |

`· after <task>` adds a dependency. A lane is a short name for the area a task changes
(`auth`, `billing`).

For every open task without a mark, decide it from its dependencies, its spec and the
files it would touch in the current code:
- same package, screen or table as another open task → same lane;
- changes shared foundations (framework upgrade, wide rename, release work) → `no`;
- waits for a decision, access or a deployment → `blocked`.

Write the mark back and tell the user. Change only the mark: patch the description, keep
the rest as it is, and read it back. With read-only tracker access, show the marks in the
reply instead and continue. Markdown marks are an edit of the plan file, and `start` needs
a clean checkout:
- `--mark`: edit the plan in the root checkout and leave it for the user to commit;
- in a run: add the marks in the first group's worktree, so they arrive with its PR.

## 2. Pick (before any branch)

1. Take a task when it is `yes`, everything it depends on is done, no other picked task
   has its lane, and it has no open PR. Skip `no` and `blocked`.
2. With a count above `max_parallel_prs`, a later task of the same lane may join with
   `depends_on` set to the earlier group.
3. Check the marks against the code as it is now. If two picked tasks would edit the same
   package, put them in sequence and correct the mark.
4. Fewer than 2 tasks fit: say why, then run the one that fits as a normal goal.
5. Show picked tasks with lane, and skipped ones with the reason. Settle the open
   questions of **all** picked tasks in one round. A task whose question stays open is
   dropped, not the whole batch.

## 3. Start

```bash
export GOAL_ID= GOAL_RUN_ID= GOAL_ISSUE= GOAL_GROUP= GOAL_TASK= GOAL_REPO=.
GOAL_SOURCE_OVERRIDE=<jira|linear|markdown> "$GOAL_GIT" start "Parallel <tasks>" --parallel --source-file src.json
"$GOAL_GIT" context --json                   # GOAL_ID: export it from here on
"$GOAL_GIT" groups init groups.json
```

`--parallel` needs no ticket argument and ignores `markdown_pr_strategy`. `src.json` is
the usual snapshot; `reference` lists the keys or the plan path, `body` has one section
per task. `groups.json` has one entry per task:

```json
[{"id":"g1","task_type":"feat","title":"Add login form","branch_slug":"add-login-form",
  "task_ids":["ENG-12"],"reference":"ENG-12","depends_on":[],"files":["src/auth"],
  "acceptance_checks":["npm test -- auth"],"reason":"lane auth",
  "source":{"type":"linear","title":"Add login form","body":"<full issue>","reference":"ENG-12","acceptance_criteria":[]}}]
```

- `id` is `gN`, with exactly one `task_ids` entry.
- `source` is what this group's workers see. Always set it, so they do not see the others.
- `reference`: the ticket key; for Markdown `<plan path> (<task>)`.
- `closes`: Linear only. Set `false` when the task is one checklist line of an issue: the
  PR then says `Part of <KEY>` and the key stays out of the branch, so merging does not
  finish the whole issue. Left out, it is `true` for an issue only one group uses.
- `files`: only the task's own paths. Overlapping entries are made sequential, so leave
  out files every task touches a little (route tables, API specs, lock files).

| Source | Branch | PR reference |
|---|---|---|
| Linear issue | `feat/g1-ENG-12-add-login-form` | `Closes ENG-12` |
| Linear checklist line | `feat/g1-add-login-form` | `Part of ENG-12` |
| Jira | `feat/g1-PROJ-12-add-login-form` | `Jira: PROJ-12` |
| Markdown | `feat/g1-add-login-form` | `Markdown: docs/plan.md (T3)` |

## 4. Build each group

Export `GOAL_GROUP=gN` on every call for that group. State changes and commits come from
MAIN, one call after another.

```bash
export GOAL_GROUP=g1
"$GOAL_GIT" groups start g1                  # branch + worktree from origin/<base>
"$GOAL_GIT" harness init --route … --visual … --complexity <LEVEL> --planner-required … --reviewer-required …
"$GOAL_GIT" context --json                   # TARGET_WORKTREE
```

Then plan → build as in [execution](execution.md). Launch the groups' Planners together,
then their Builders together. Each group has its own brief file. Announce launches with
group and task: `builder g1/t1 ENG-12`. Workers run targeted checks of their own files
only, never the full suite.

## 5. Verify and merge, one group at a time

Never run two `analyze`, `verify run` or integration suites together: they compete for
memory, ports and locks. The first group that is built goes first; other Builders may
keep working.

```bash
W=<TARGET_WORKTREE>
"$GOAL_GIT" commit "feat(scope): subject"
git -C "$W" fetch origin && git -C "$W" merge --no-edit origin/<base>   # always, before the gate
"$GOAL_GIT" harness gate IMPLEMENTATION PASS
"$GOAL_GIT" analyze
"$GOAL_GIT" harness phase VERIFYING
"$GOAL_GIT" verify run
# full mode: review / visual as in execution.md
"$GOAL_GIT" harness done
"$GOAL_GIT" push
"$GOAL_GIT" pr draft --group g1              # rewrite Summary + Changes, keep References
"$GOAL_GIT" groups pr g1 --title "…" --body-file …
"$GOAL_GIT" groups merge g1                  # only if auto_merge; else report ready
```

- Merging the base first verifies each task once, together with everything merged before
  it. If the base moves again, repeat from the merge.
- Conflicts in shared lists (routes, specs, docs): keep both sides. A conflict in
  application code goes to a Builder of that group.
- Ordered files such as migrations: rename the later group's file so it sorts after
  everything on the base, before the gate.
- Inline review (full mode) needs the PR before the Reviewer: push and `groups pr` move up.
- A failed or blocked group does not stop the others. Save its blocker with its
  `GOAL_GROUP`, finish the rest, and report it.
- Without `auto_merge`, a group that depends on another waits until the user merged it.

**Mark the task done** only after its PR is merged:
- Linear issue: `Closes` moves it when the Git integration is on; check, and set it to the
  team's completed state if it did not move.
- Linear checklist line: tick only that box. If Linear completed the issue while boxes are
  still open, set it back to in progress.
- Jira: use the ticket's own transition to Done. If it needs fields or is not allowed,
  report it instead.
- Markdown: tick the box in the group's worktree before `commit`, so it merges with the
  work. Do the same for a mark that this task unblocks.

Then `groups ready`, and start the next group if one is left.

## 6. Finish and resume

When every group is merged or cancelled: `export GOAL_GROUP=`, `state complete`, update
the base branch, check `git worktree list`, and report once: per task the PR, the tracker
update and open points. If a merge unblocks a task, update that task's mark.

Resume with `--continue`: `groups list`, then per unfinished group export `GOAL_GROUP=gN`,
`harness reap`, `harness status`.
