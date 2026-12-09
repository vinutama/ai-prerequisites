---
name: agy-init-skills
description: Installs the addyosmani/agent-skills matched to this workspace's role agents (planner, researcher, builder, builder-expert, reviewer, visual-reviewer) into .agents/skills/, optionally adds ui-ux-pro-max, and wires each agent's skills frontmatter. Use when the user runs /agy-init-skills or asks to set up or refresh the role skills. Don't use for creating a new custom skill.
---

# Install role skills for Antigravity

Installs an **exact skill list** from
[addyosmani/agent-skills](https://github.com/addyosmani/agent-skills) into the
project's `.agents/skills/` (never a global folder), then lists the installed
skills in each role agent's `skills:` frontmatter in `.agents/agents/`. Do not
install the whole pack.

## Role → skill map

| Agent | Skills |
|---|---|
| `planner` | `spec-driven-development`, `planning-and-task-breakdown`, `api-and-interface-design`, `documentation-and-adrs` |
| `researcher` | `source-driven-development`, `documentation-and-adrs`, `security-and-hardening`, `performance-optimization` |
| `builder` | `incremental-implementation`, `test-driven-development`, `api-and-interface-design`, `frontend-ui-engineering`, `code-simplification` |
| `builder-expert` | `debugging-and-error-recovery`, `test-driven-development`, `security-and-hardening`, `performance-optimization`, `deprecation-and-migration` |
| `reviewer` | `code-review-and-quality`, `security-and-hardening`, `performance-optimization`, `code-simplification` |
| `visual-reviewer` | `browser-testing-with-devtools`, `frontend-ui-engineering`, `ui-ux-pro-max` (optional, step 3) |

The script `scripts/install-skills.sh` holds the same map; keep them in sync.

## Steps

Ask the user one question at a time and wait for each answer.

1. **Install mode**
   - `recommended` (**default**): every role's skills.
   - `custom`: pick one or more roles (`planner`, `researcher`, `builder`,
     `builder-expert`, `reviewer`, `visual-reviewer`).

   Run from the project root (needs `git`, `python3`, and network access):
   ```bash
   bash .agents/skills/agy-init-skills/scripts/install-skills.sh --roles all
   # custom: --roles planner,reviewer
   ```
   Re-running refreshes those skills to upstream's latest; other skills are
   left alone.

2. **Check the result.** Report the script's `installed`, `missing upstream`
   (upstream names can change), the agent-skills commit, and how many agents
   were wired.

3. **UI/UX Pro Max** (optional, for frontend projects): design intelligence
   used by `visual-reviewer` (and helpful to builders).
   - `no` (default when the project has no frontend): skip.
   - `yes`:
     1. Check `python3 --version`; if missing, tell the user to install Python 3
        (design-system search needs it; the static guidelines still work). Do not
        install Python yourself.
     2. Check the CLI's supported targets with
        `npx -y ui-ux-pro-max-cli init --help`. Use `--ai antigravity` if it is
        listed; otherwise install with the generic option it offers and make sure
        the skill ends up in `.agents/skills/ui-ux-pro-max/` (move it there if
        the CLI wrote to another folder).
     3. Rewire the agents:
        `bash .agents/skills/agy-init-skills/scripts/install-skills.sh --wire-only`

4. **Reload.** Tell the user to run `/skills reload` in a running `agy`
   session (or restart it) so the new skills and their slash commands appear,
   and that `/skills` lists them.

## Final summary

Roles covered, skills requested vs installed, the agent-skills commit,
whether ui-ux-pro-max was installed, and example invocations such as
`/code-review-and-quality` or `@reviewer review my uncommitted diff`.

## Notes

- Installed skills and `.agents/references/` are added to `.gitignore`.
- Codex also reads `.agents/skills/`, so a Codex install in the same project
  sees these skills too; that is expected.
- If a role's `## Related skills` changes, update the map here and in the
  script before re-running.
