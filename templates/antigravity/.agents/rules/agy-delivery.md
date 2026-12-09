---
trigger: model_decision
description: "Apply when the user asks to commit, push, open or update a pull/merge request, or write a commit message or PR description."
---

# Delivery

Only commit, push, or open a PR/MR when the user asked for it.

- Before committing: the working tree contains only changes for this task,
  verification has passed (or failures are reported to the user), and no
  secrets or generated junk are staged. Stage explicit paths, not `git add -A`.
- Branch from the target branch; never commit directly to the default branch
  unless the user says so. Name branches `<type>/<short-slug>` (include the
  ticket key when there is one, e.g. `feat/ENG-123-billing-export`).
- Commit and PR titles use Conventional Commits: `type(scope): subject`,
  types `feat|fix|docs|refactor|perf|test|chore|build|ci`, subject lowercase,
  imperative, no trailing period, at most 72 characters.
- PR description: `## Summary` (2–4 sentences on what and why) and
  `## Changes` (grouped list of actual changes). Reference tickets
  (`Closes #12`, `Closes ENG-123`). Do not paste review or test logs.
- Use the forge CLI (`gh` or `glab`) for PRs/MRs. If it is missing or not
  authenticated, stop and give the user the command to fix it; do not fall
  back to the browser.
- Never force-push, merge, or delete remote branches unless asked.
