#!/usr/bin/env bash
# Antigravity (agy) target: install layout, documented frontmatter, rule triggers,
# /agy-init-skills install + agent wiring (offline), reinstall and clean next to Codex.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export TMPDIR="${TMPDIR:-$ROOT/.tmp-tests}"
mkdir -p "$TMPDIR"
WORK="$(mktemp -d "$TMPDIR/agy.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass() { printf 'PASS: %s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

P="$WORK/project"
mkdir -p "$P" && git init -q "$P"
"$ROOT/init.sh" --agy "$P" > "$WORK/init.out" 2>&1 || { cat "$WORK/init.out"; die "init --agy failed"; }

for r in planner researcher builder builder-expert reviewer visual-reviewer; do
  [ -f "$P/.agents/agents/$r.md" ] || die "missing agent $r"
done
for r in agy-engineering agy-swarm agy-delivery; do
  [ -f "$P/.agents/rules/$r.md" ] || die "missing rule $r"
done
[ -x "$P/.agents/skills/agy-init-skills/scripts/install-skills.sh" ] || die "installer not executable"
[ ! -e "$P/AGENTS.md" ] && [ ! -e "$P/state.json" ] && [ ! -d "$P/.codex" ] || die "no goal-loop files for antigravity"
grep -qxF ".agents/agents/" "$P/.gitignore" && grep -qxF ".agents/rules/agy-*.md" "$P/.gitignore" \
  && ! grep -qxF ".worktrees/" "$P/.gitignore" || die "gitignore entries"
grep -q "goal --list" "$WORK/init.out" && die "antigravity-only install must not print goal-loop hints"
pass "install layout, gitignore, no goal workflow"

# Frontmatter must use only documented keys/values (a bad tool name can hang a subagent;
# a rule without a valid snake_case trigger is silently dropped).
python3 - "$P/.agents" <<'PY'
import re, sys, pathlib
base = pathlib.Path(sys.argv[1])
def front(path):
    text = path.read_text()
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    assert m, f"{path}: no frontmatter"
    data, key = {}, None
    for line in m.group(1).split("\n"):
        if re.match(r"^\s+- ", line):
            if not isinstance(data.get(key), list): data[key] = []
            data[key].append(line.split("- ", 1)[1].strip())
        elif re.match(r"^\s+\S", line) and key:
            data[key] = (data.get(key) or "") + " " + line.strip()
        elif ":" in line:
            key, val = line.split(":", 1)
            data[key] = val.strip() or None
    return data, text
TOOLS = {"read_file", "edit_file", "write_file", "run_command", "send_message", "invoke_subagent"}
KEYS = {"name", "description", "tools", "mainAgent", "subagent", "model", "commandExecutionPolicy", "mcpServers", "skills", "plugins"}
for f in sorted((base / "agents").glob("*.md")):
    d, _ = front(f)
    assert set(d) <= KEYS, (f.name, set(d) - KEYS)
    assert d["name"] == f.stem and d["description"], f.name
    assert set(d["tools"]) <= TOOLS, (f.name, d["tools"])
    assert d["model"] in {"inherit", "flash", "pro"} and d["commandExecutionPolicy"] in {"off", "auto", "eager", "sandbox"}
    assert d["subagent"] == "true" and d["mainAgent"] in {"true", "false"}
    writes = {"edit_file", "write_file"} & set(d["tools"])
    assert bool(writes) == (f.stem in {"builder", "builder-expert"}), (f.name, "write tools")
for f in sorted((base / "rules").glob("*.md")):
    d, text = front(f)
    assert d["trigger"] in {"always_on", "model_decision", "glob", "manual"}, f.name
    assert d["trigger"] != "model_decision" or d.get("description"), f.name
    assert len(text.encode()) < 24000, f.name
for f in (base / "skills").glob("*/SKILL.md"):
    d, _ = front(f)
    assert d["name"] == f.parent.name and d["description"], f
PY
pass "agent, rule and skill frontmatter use documented keys and values"

# Each agent's Related skills == the installer's role map.
for r in planner researcher builder builder-expert reviewer visual-reviewer; do
  want="$(eval "$(sed -n '/^role_skills()/,/^}/p' "$P/.agents/skills/agy-init-skills/scripts/install-skills.sh")"; role_skills "$r" | tr ' ' '\n' | sort | tr '\n' ' ')"
  got="$(sed -n '/^## Related skills/,$p' "$P/.agents/agents/$r.md" | sed -n 's/^- `\(.*\)`$/\1/p' | sort | tr '\n' ' ')"
  [ "$want" = "$got" ] || die "role map drift for $r: script [$want] agent [$got]"
done
pass "agent Related skills match the installer map"

# Offline install from a fake agent-skills checkout (one requested skill missing upstream).
SRC="$WORK/agent-skills"
mkdir -p "$SRC/references"
git init -q "$SRC"
for s in spec-driven-development planning-and-task-breakdown code-review-and-quality security-and-hardening \
         performance-optimization code-simplification browser-testing-with-devtools frontend-ui-engineering; do
  mkdir -p "$SRC/skills/$s"; printf -- '---\nname: %s\ndescription: test %s\n---\n' "$s" "$s" > "$SRC/skills/$s/SKILL.md"
done
echo ref > "$SRC/references/checklist.md"
git -C "$SRC" add -A && git -C "$SRC" -c user.name=t -c user.email=t@t commit -qm skills
INST="$P/.agents/skills/agy-init-skills/scripts/install-skills.sh"
out="$(bash "$INST" --roles planner,reviewer --source "$SRC")"
echo "$out" | grep -q "missing upstream: api-and-interface-design documentation-and-adrs" || die "missing upstream reported: $out"
[ -f "$P/.agents/skills/code-review-and-quality/SKILL.md" ] && [ -f "$P/.agents/references/checklist.md" ] || die "skills/references copied"
[ ! -d "$P/.agents/skills/test-driven-development" ] || die "custom roles install only their skills"
python3 - "$P/.agents/agents" <<'PY' || die "skills frontmatter wiring"
import sys, pathlib, re
d = pathlib.Path(sys.argv[1])
def skills(n):
    m = re.match(r"^---\n(.*?)\n---\n", (d / f"{n}.md").read_text(), re.S).group(1)
    return re.findall(r"^  - (skills/\S+)$", m.split("skills:", 1)[1], re.M) if "\nskills:" in "\n" + m else []
assert skills("reviewer") == ["skills/code-review-and-quality", "skills/security-and-hardening", "skills/performance-optimization", "skills/code-simplification"], skills("reviewer")
assert skills("planner") == ["skills/spec-driven-development", "skills/planning-and-task-breakdown"], skills("planner")
# Agents are wired to whatever of their skills is installed, even if another role brought it.
assert skills("visual-reviewer") == [], skills("visual-reviewer")
assert skills("builder") == ["skills/code-simplification"], skills("builder")
PY
grep -qxF ".agents/skills/code-review-and-quality/" "$P/.gitignore" && grep -qxF ".agents/references/" "$P/.gitignore" || die "installed skills gitignored"
bash "$INST" --roles planner,reviewer --source "$SRC" >/dev/null
[ "$(grep -c '^skills:' "$P/.agents/agents/reviewer.md")" = 1 ] || die "re-run must not duplicate skills:"
mkdir -p "$P/.agents/skills/ui-ux-pro-max" && printf -- '---\nname: ui-ux-pro-max\ndescription: x\n---\n' > "$P/.agents/skills/ui-ux-pro-max/SKILL.md"
bash "$INST" --wire-only >/dev/null
grep -q '^  - skills/ui-ux-pro-max$' "$P/.agents/agents/visual-reviewer.md" || die "--wire-only adds ui-ux-pro-max"
pass "/agy-init-skills installs, wires frontmatter, is idempotent, and rewires"

# Re-running init keeps the wired skills; clean next to Codex keeps Codex and installed skills.
"$ROOT/init.sh" --codex "$P" >/dev/null 2>&1 || die "codex install"
"$ROOT/init.sh" --antigravity "$P" > "$WORK/re.out" 2>&1 || die "reinstall"
grep -q '^  - skills/code-review-and-quality$' "$P/.agents/agents/reviewer.md" || die "reinstall keeps wired skills"
grep -q "Codex is installed too" "$WORK/re.out" || die "warns about shared .agents/skills"
"$ROOT/init.sh" --clean --antigravity "$P" >/dev/null 2>&1 || die "clean"
[ ! -e "$P/.agents/agents" ] && [ ! -e "$P/.agents/rules" ] && [ ! -e "$P/.agents/skills/agy-init-skills" ] || die "clean removes antigravity files"
[ -f "$P/.agents/skills/goal/SKILL.md" ] && [ -d "$P/.codex" ] && [ -f "$P/AGENTS.md" ] || die "clean keeps Codex"
[ -d "$P/.agents/skills/code-review-and-quality" ] || die "clean keeps installed role skills"
! grep -qxF ".agents/agents/" "$P/.gitignore" && grep -qxF ".codex/" "$P/.gitignore" || die "clean gitignore"
pass "reinstall keeps wiring; clean removes only antigravity files"
echo "All antigravity install tests passed."
