#!/usr/bin/env bash
# Install the addyosmani/agent-skills matched to the Antigravity role agents into
# .agents/skills/, then list the installed ones in each agent's `skills:` frontmatter.
#
# Usage: install-skills.sh [--roles all|planner,builder,...] [--source <dir>] [--wire-only]
#   --roles      roles whose skills to install (default: all)
#   --source     use a local agent-skills checkout instead of cloning (offline/tests)
#   --wire-only  skip installing; only refresh agents' skills: frontmatter and .gitignore
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
AGENTS_DIR="$ROOT/.agents/agents"
SKILLS_DIR="$ROOT/.agents/skills"
REPO_URL="https://github.com/addyosmani/agent-skills"

# Role -> skills. Keep in sync with each agent's "## Related skills" section.
role_skills() {
  case "$1" in
    planner)         echo "spec-driven-development planning-and-task-breakdown api-and-interface-design documentation-and-adrs" ;;
    researcher)      echo "source-driven-development documentation-and-adrs security-and-hardening performance-optimization" ;;
    builder)         echo "incremental-implementation test-driven-development api-and-interface-design frontend-ui-engineering code-simplification" ;;
    builder-expert)  echo "debugging-and-error-recovery test-driven-development security-and-hardening performance-optimization deprecation-and-migration" ;;
    reviewer)        echo "code-review-and-quality security-and-hardening performance-optimization code-simplification" ;;
    visual-reviewer) echo "browser-testing-with-devtools frontend-ui-engineering ui-ux-pro-max" ;;
    *) return 1 ;;
  esac
}
ALL_ROLES="planner researcher builder builder-expert reviewer visual-reviewer"
# Installed separately (its own CLI), never from agent-skills.
EXTERNAL_SKILLS=" ui-ux-pro-max "

roles="all" source="" wire_only=false
while [ $# -gt 0 ]; do
  case "$1" in
    --roles) roles="${2:?--roles needs a value}"; shift 2 ;;
    --source) source="${2:?--source needs a directory}"; shift 2 ;;
    --wire-only) wire_only=true; shift ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ "$roles" = all ] && roles="$ALL_ROLES"
roles="${roles//,/ }"

wanted=""
for role in $roles; do
  list="$(role_skills "$role")" || { echo "Unknown role: $role (expected: $ALL_ROLES)" >&2; exit 2; }
  for s in $list; do
    case " $EXTERNAL_SKILLS " in *" $s "*) continue ;; esac
    case " $wanted " in *" $s "*) ;; *) wanted="$wanted $s" ;; esac
  done
done

mkdir -p "$SKILLS_DIR"
installed="" missing="" commit=""
if [ "$wire_only" = false ]; then
  tmp=""
  if [ -z "$source" ]; then
    command -v git >/dev/null 2>&1 || { echo "git is required" >&2; exit 1; }
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    git clone --quiet --depth 1 "$REPO_URL" "$tmp/agent-skills"
    source="$tmp/agent-skills"
  fi
  [ -d "$source/skills" ] || { echo "Not an agent-skills checkout: $source" >&2; exit 1; }
  commit=unknown
  if [ -e "$source/.git" ]; then commit="$(git -C "$source" rev-parse --verify -q HEAD 2>/dev/null || echo unknown)"; fi
  for s in $wanted; do
    if [ -f "$source/skills/$s/SKILL.md" ]; then
      rm -rf "${SKILLS_DIR:?}/$s"
      cp -R "$source/skills/$s" "$SKILLS_DIR/$s"
      installed="$installed $s"
    else
      missing="$missing $s"
    fi
  done
  # Skills link to ../../references/*.md, which resolves to .agents/references/.
  if [ -d "$source/references" ]; then
    mkdir -p "$ROOT/.agents/references"
    cp -R "$source/references/." "$ROOT/.agents/references/"
  fi
fi

# Wire every role agent to the role skills that are actually installed.
command -v python3 >/dev/null 2>&1 || { echo "python3 is required to update agent frontmatter" >&2; exit 1; }
for role in $ALL_ROLES; do
  agent="$AGENTS_DIR/$role.md"
  [ -f "$agent" ] || continue
  have=""
  for s in $(role_skills "$role"); do
    [ -f "$SKILLS_DIR/$s/SKILL.md" ] && have="$have $s"
  done
  python3 - "$agent" $have <<'PY'
import sys, re
path, skills = sys.argv[1], sys.argv[2:]
text = open(path, encoding="utf-8").read()
m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
if not m:
    sys.exit(f"{path}: missing YAML frontmatter")
lines, out, skip = m.group(1).split("\n"), [], False
for line in lines:
    if re.match(r"^skills:", line):
        skip = True
        continue
    if skip and (line.startswith("  ") or line.startswith("- ")):
        continue
    skip = False
    out.append(line)
if skills:
    out.append("skills:")
    out.extend(f"  - skills/{s}" for s in skills)
open(path, "w", encoding="utf-8").write("---\n" + "\n".join(out) + "\n---\n" + text[m.end():])
PY
done

# Installed skills are project-local tooling: keep them out of git.
gitignore="$ROOT/.gitignore"
touch "$gitignore"
if [ -s "$gitignore" ] && [ "$(tail -c1 "$gitignore" | wc -l)" -eq 0 ]; then printf '\n' >> "$gitignore"; fi
entries=".agents/references/"
for s in $installed; do entries="$entries .agents/skills/$s/"; done
[ -d "$SKILLS_DIR/ui-ux-pro-max" ] && entries="$entries .agents/skills/ui-ux-pro-max/"
for e in $entries; do
  grep -qxF "$e" "$gitignore" || echo "$e" >> "$gitignore"
done

echo "roles:      $roles"
echo "requested: ${wanted:- (none)}"
[ "$wire_only" = true ] || echo "installed: ${installed:- (none)}"
[ -z "$missing" ] || echo "missing upstream:$missing"
[ -z "$commit" ] || echo "agent-skills commit: $commit"
echo "agents wired: $(grep -l '^skills:' "$AGENTS_DIR"/*.md 2>/dev/null | wc -l | tr -d ' ') of $(ls "$AGENTS_DIR"/*.md 2>/dev/null | wc -l | tr -d ' ')"
