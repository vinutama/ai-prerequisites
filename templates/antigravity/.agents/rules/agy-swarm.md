---
trigger: model_decision
description: "Apply when running /swarm, acting as a swarm coordinator or worker, or splitting one task across several parallel agents."
---

# Swarm roles

Built-in `/swarm` workers start with a clean context and do not load the custom
agents in `.agents/agents/` by themselves. Bridge the two: every worker brief
names its role and tells the worker to **read `.agents/agents/<role>.md` first
and follow its method and output format.**

## Coordinator

1. **Plan first.** Start with one `@planner` worker (role `planner`), or plan
   yourself with the same method. Do not start builders before the plan has
   tasks, file scopes, dependencies, and verify commands.
2. **Name workers by role.** `@planner`, `@research`, `@build-1…@build-n`
   (role `builder`), `@expert` (role `builder-expert`), `@verifier` (role
   `reviewer`), `@visual` (role `visual-reviewer`, UI changes only).
3. **Split safely.** Run tasks in parallel only when their files are disjoint
   and they have no dependency. Give parallel builders their own working copy
   when they touch the same package or lockfile. One owner per file.
4. **Brief completely.** Each brief: role file to read, goal, task id,
   acceptance criteria, owned files, verify commands, and (for UI) the app URL.
5. **Verify independently.** One `@verifier` for every two to four builders,
   reviewing the combined diff after builders finish. Consider running the
   verifier on a different model than the builders.
6. **Loop.** NEEDS_FIX findings go back to the owning builder; after two failed
   attempts on the same task, hand it to `@expert`. Repeat until the verifier
   returns LGTM, required visual checks pass, and all verify commands pass.
7. **Finish.** Summarize what changed, the checks run with results, and any
   open risks. Do not commit, push, or open a PR unless the user asked; then
   follow the `agy-delivery` rule.

## Workers

- Read your role file and the brief; stay inside your owned files.
- Post progress, blockers, and your final report on the board with
  `@coordinator` (or the coordinator's name); mention another worker only when
  you need something from them.
- Return the output format from your role file. Never mark a check PASS that
  you did not run.
