#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATES_DIR="$SCRIPT_DIR/templates"

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[init]${NC} $*"; }
err()  { echo -e "${RED}[init]${NC} $*" >&2; }
info() { echo -e "${CYAN}[init]${NC} $*"; }
warn() { echo -e "${CYAN}[init]${NC} Warning: $*" >&2; }

ALL_AGENTS=(opencode cursor claude codex qoder)

usage() {
  cat <<EOF
Usage: init.sh --opencode|--cursor|--claude|--codex|--qoder|--antigravity|--all [--lite|--full] [--clean] <target-project-path>
       init.sh --reset --cursor|--codex|--claude [--lite|--full] [--force] <target-project-path>

Scaffold Goal Architecture Loop Engineering into an existing project.
A target flag is required.

  --opencode   OpenCode  (.opencode/ + AGENTS.md). Invoke /goal
  --cursor     Cursor    (.cursor/ + AGENTS.md). Invoke /goal
  --claude     Claude Code (.claude/ incl. skills + CLAUDE.md). Invoke /goal
  --codex      Codex     (.codex/ + .agents/skills/ + AGENTS.md). Invoke \$goal
  --qoder      Qoder     (.qoder/ + AGENTS.md). Invoke /goal-arch
  --all        All five goal-loop targets (not --antigravity)

  --antigravity  Antigravity / agy CLI (alias --agy). No goal workflow: role agents
               (.agents/agents/), rules (.agents/rules/) and /agy-init-skills for the
               built-in /swarm. Use with --clean to remove only those files.
  --clean      Remove the selected target(s) from a project
  --reset      Fresh runtime for one platform (cursor, codex or claude), then reinstall
               its scripts. Keeps that platform's config and the other platforms.
  --force      With --reset, discard uncommitted worktree changes

Workflow mode (Claude, Cursor, Codex):
  --full       Planner -> Builder/Builder Expert (+ Researcher) -> Reviewer
               (+ Visual Reviewer). Default for a new install.
  --lite       Planner -> Builder/Builder Expert (+ Researcher). No Reviewer or
               Visual Reviewer: verify PASS goes straight to harness done/delivery.
  Re-running init without --lite/--full keeps the mode already installed.

Examples:
  ./init.sh --opencode /path/to/project
  ./init.sh --cursor --claude /path/to/project
  ./init.sh --antigravity /path/to/project
  ./init.sh --claude --lite /path/to/project
  ./init.sh --all /path/to/parent
  ./init.sh --clean --cursor /path/to/project
  ./init.sh --reset --cursor /path/to/project
EOF
  exit 1
}

# --- arg parse ---

TARGETS=()
CLEAN_MODE=false
RESET_MODE=false
RESET_FORCE=false
TARGET_PATH=""
WROTE_AGENTS_MD=false
WORKFLOW_MODE=""   # lite | full | empty (keep installed mode, else full)

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --opencode) TARGETS+=("opencode") ;;
      --cursor)   TARGETS+=("cursor") ;;
      --claude)   TARGETS+=("claude") ;;
      --codex)    TARGETS+=("codex") ;;
      --qoder)    TARGETS+=("qoder") ;;
      --antigravity|--agy) TARGETS+=("antigravity") ;;
      --all)      TARGETS=(opencode cursor claude codex qoder) ;;
      --clean)    CLEAN_MODE=true ;;
      --reset)    RESET_MODE=true ;;
      --force)    RESET_FORCE=true ;;
      --lite|--full)
        local mode="${1#--}"
        if [ -n "$WORKFLOW_MODE" ] && [ "$WORKFLOW_MODE" != "$mode" ]; then
          err "--lite and --full cannot be combined"
          exit 1
        fi
        WORKFLOW_MODE="$mode"
        ;;
      -h|--help)  usage ;;
      --*)        err "Unknown flag: $1"; usage ;;
      *)
        if [ -n "$TARGET_PATH" ]; then
          err "Unexpected argument: $1"
          usage
        fi
        TARGET_PATH="$1"
        ;;
    esac
    shift
  done

  if [ ${#TARGETS[@]} -eq 0 ]; then
    err "Specify at least one agent: --opencode, --cursor, --claude, --codex, --qoder, --antigravity, or --all"
    usage
  fi

  # Dedupe while preserving order
  local seen="" deduped=()
  local t
  for t in "${TARGETS[@]}"; do
    case " $seen " in
      *" $t "*) continue ;;
    esac
    seen="$seen $t"
    deduped+=("$t")
  done
  TARGETS=("${deduped[@]}")

  if [ -z "$TARGET_PATH" ]; then
    err "Missing target project path."
    usage
  fi

  if [ "$RESET_MODE" = true ] && [ "$CLEAN_MODE" = true ]; then
    err "--reset cannot be combined with --clean"
    exit 1
  fi
  if [ -n "$WORKFLOW_MODE" ] && [ "$CLEAN_MODE" = true ]; then
    err "--$WORKFLOW_MODE cannot be combined with --clean"
    exit 1
  fi
  if [ -n "$WORKFLOW_MODE" ]; then
    local t
    for t in "${TARGETS[@]}"; do
      if [ "$t" = antigravity ]; then
        warn "--$WORKFLOW_MODE does not apply to antigravity (no goal workflow)"
      else
        supports_workflow_mode "$t" || warn "--$WORKFLOW_MODE applies to cursor, claude and codex only; $t keeps its full workflow"
      fi
    done
  fi
  if [ "$RESET_FORCE" = true ] && [ "$RESET_MODE" != true ]; then
    err "--force requires --reset"
    exit 1
  fi
  if [ "$RESET_MODE" = true ]; then
    if [ ${#TARGETS[@]} -ne 1 ] || { [ "${TARGETS[0]}" != cursor ] && [ "${TARGETS[0]}" != codex ] && [ "${TARGETS[0]}" != claude ]; }; then
      err "--reset requires exactly one of --cursor, --codex or --claude"
      exit 1
    fi
  fi
}

agent_dir() {
  case "$1" in
    opencode) echo ".opencode" ;;
    cursor)   echo ".cursor" ;;
    claude)   echo ".claude" ;;
    codex)    echo ".codex" ;;
    qoder)    echo ".qoder" ;;
    antigravity) echo ".agents" ;;
  esac
}

agent_root_doc() {
  case "$1" in
    claude) echo "CLAUDE.md" ;;
    *)      echo "AGENTS.md" ;;
  esac
}

agent_run_hint() {
  case "$1" in
    opencode) echo "opencode  then  /init-goal  then  /goal <objective>" ;;
    cursor)   echo "cursor-agent  then  /init-goal  then  /goal <objective>" ;;
    claude)   echo "claude  then  /init-goal  then  /goal <objective>" ;;
    codex)    echo "codex  then  \$init-goal  then  \$goal <objective>  (CLI >= 0.138.0; init writes ~/.codex project trust)" ;;
    qoder)    echo "qoder  then  /init-goal  then  /goal-arch <objective>" ;;
    antigravity) echo "agy  then  /agy-init-skills  then  /swarm <task>  (or @planner / @reviewer …)" ;;
  esac
}

# --- workflow mode (lite | full) ---

supports_workflow_mode() {
  case "$1" in cursor|claude|codex) return 0 ;; *) return 1 ;; esac
}

# Roles a lite install leaves out.
LITE_EXCLUDED_ROLES=(reviewer visual-reviewer)

workflow_file() {
  echo "$1/$(agent_dir "$2")/goal-workflow.json"
}

# Mode recorded in an existing install (full when missing or unreadable).
installed_workflow_mode() {
  local file
  file="$(workflow_file "$1" "$2")"
  if [ -f "$file" ] && grep -Eq '"mode"[[:space:]]*:[[:space:]]*"lite"' "$file"; then
    echo lite
  else
    echo full
  fi
}

# True when the installed workflow mode leaves this role out.
workflow_skips_role() {
  local dest="$1" name="$2" role="$3" excluded
  supports_workflow_mode "$name" || return 1
  [ "$(installed_workflow_mode "$dest" "$name")" = lite ] || return 1
  for excluded in "${LITE_EXCLUDED_ROLES[@]}"; do
    [ "$role" = "$excluded" ] && return 0
  done
  return 1
}

# Remove [agents.<role>] tables from a Codex config.toml.
strip_codex_agent_sections() {
  local config="$1"; shift
  [ -f "$config" ] || return 0
  local roles=" $* "
  awk -v roles="$roles" '
    /^\[/ {
      skip = 0
      if (match($0, /^\[agents\.[A-Za-z0-9_-]+\]/)) {
        role = substr($0, 9, RLENGTH - 9)
        if (index(roles, " " role " ")) { skip = 1; next }
      }
    }
    /^#/ { skip = 0 }
    !skip { print }
  ' "$config" > "$config.tmp" && mv "$config.tmp" "$config"
}

# Record the mode and, for lite, drop the review roles the template just copied.
# Full needs no cleanup: cp -R has already restored every role.
apply_workflow_mode() {
  local name="$1" dest="$2" mode="$3" dir role
  supports_workflow_mode "$name" || return 0
  dir="$(agent_dir "$name")"
  printf '{\n  "mode": "%s"\n}\n' "$mode" > "$(workflow_file "$dest" "$name")"
  if [ "$mode" = lite ]; then
    for role in "${LITE_EXCLUDED_ROLES[@]}"; do
      rm -f "$dest/$dir/agents/$role.md" "$dest/$dir/agents/$role.toml"
    done
    if [ "$name" = codex ]; then
      strip_codex_agent_sections "$dest/$dir/config.toml" "${LITE_EXCLUDED_ROLES[@]}"
    fi
  fi
  log "Workflow mode for $name: $mode"
}

# --- copy / install ---

write_root_doc() {
  local src="$1" dest="$2" label="$3"
  if [ "$(basename "$dest")" = "AGENTS.md" ] && [ "$WROTE_AGENTS_MD" = true ]; then
    {
      echo ""
      echo "---"
      echo ""
      echo "## $label goal-loop"
      echo ""
      tail -n +2 "$src"
    } >> "$dest"
    log "Appended $label section to AGENTS.md"
    return
  fi
  cp "$src" "$dest"
  if [ "$(basename "$dest")" = "AGENTS.md" ]; then
    WROTE_AGENTS_MD=true
  fi
}

install_target() {
  local name="$1"
  local dest="$2"
  local tree="$TEMPLATES_DIR/$name"
  local dir root_doc
  dir="$(agent_dir "$name")"
  root_doc="$(agent_root_doc "$name")"

  if [ ! -d "$tree" ]; then
    err "Template tree missing: $tree"
    exit 1
  fi

  log "Installing $name into: $dest"

  # Resolve before cp: an explicit flag wins, otherwise keep the installed mode.
  local mode="$WORKFLOW_MODE"
  if [ -z "$mode" ]; then
    mode="$(installed_workflow_mode "$dest" "$name")"
  fi

  # Keep the project's own .claude/settings.json; the template adds hooks/permissions.
  local prev_settings=""
  if [ "$name" = claude ] && [ -f "$dest/.claude/settings.json" ]; then
    prev_settings="$(mktemp)"
    cp "$dest/.claude/settings.json" "$prev_settings"
  fi
  # Same for .cursor/hooks.json: keep the project's hooks, add the goal-loop stop hook.
  local prev_cursor_hooks=""
  if [ "$name" = cursor ] && [ -f "$dest/.cursor/hooks.json" ]; then
    prev_cursor_hooks="$(mktemp)"
    cp "$dest/.cursor/hooks.json" "$prev_cursor_hooks"
  fi

  cp -R "$tree/$dir" "$dest/"
  if [ -n "$prev_settings" ]; then
    merge_claude_settings "$prev_settings" "$dest/.claude/settings.json"
    rm -f "$prev_settings"
  fi
  if [ -n "$prev_cursor_hooks" ]; then
    merge_cursor_hooks "$prev_cursor_hooks" "$dest/.cursor/hooks.json"
    rm -f "$prev_cursor_hooks"
  fi
  if [ -d "$tree/.agents" ]; then
    mkdir -p "$dest/.agents/skills"
    cp -R "$tree/.agents/skills/." "$dest/.agents/skills/"
  fi

  apply_workflow_mode "$name" "$dest" "$mode"

  write_root_doc "$tree/$root_doc" "$dest/$root_doc" "$name"

  local script
  for script in "$dest/$dir/scripts/"*.sh; do
    [ -f "$script" ] || continue
    chmod +x "$script"
  done

  # Remove obsolete scaffold files a plain cp -R never deletes.
  case "$name" in
    codex)
      if [ -f "$dest/$dir/agents/qa.toml" ]; then
        rm -f "$dest/$dir/agents/qa.toml"
        log "Removed obsolete $dir/agents/qa.toml"
      fi
      ;;
    cursor)
      if [ -f "$dest/$dir/agents/qa.md" ]; then
        rm -f "$dest/$dir/agents/qa.md"
        log "Removed obsolete $dir/agents/qa.md"
      fi
      ;;
    claude)
      disable_legacy_claude_files "$dest"
      ;;
  esac

  # Strip retired qa_mode from an existing project config (created by /init-goal).
  if [ -f "$dest/$dir/goal-config.json" ] && command -v jq >/dev/null 2>&1; then
    if jq -e 'has("qa_mode")' "$dest/$dir/goal-config.json" >/dev/null 2>&1; then
      jq 'del(.qa_mode)' "$dest/$dir/goal-config.json" > "$dest/$dir/goal-config.json.tmp" \
        && mv "$dest/$dir/goal-config.json.tmp" "$dest/$dir/goal-config.json"
      log "Removed qa_mode from $dir/goal-config.json"
    fi
  fi
}

# --- Antigravity (agy): role agents, rules and skills only; no goal workflow ---

ANTIGRAVITY_ROLES=(planner researcher builder builder-expert reviewer visual-reviewer)
ANTIGRAVITY_RULES=(agy-engineering agy-swarm agy-delivery)
ANTIGRAVITY_SKILLS=(agy-init-skills)

# .agents/ is shared with Codex (.agents/skills/), so install and remove file by
# file and never treat the folder itself as Antigravity's.
install_antigravity() {
  local dest="$1" src="$TEMPLATES_DIR/antigravity/.agents" item
  [ -d "$src" ] || { err "Template tree missing: $src"; exit 1; }
  log "Installing antigravity into: $dest"
  mkdir -p "$dest/.agents/agents" "$dest/.agents/rules" "$dest/.agents/skills"
  for item in "${ANTIGRAVITY_ROLES[@]}"; do
    # Keep the skills: list a previous /agy-init-skills wired in.
    local target="$dest/.agents/agents/$item.md"
    if [ -f "$target" ] && command -v python3 >/dev/null 2>&1; then
      python3 -c '
import re, sys
old, new = (open(p, encoding="utf-8").read() for p in sys.argv[1:3])
front = re.match(r"^---\n.*?\n---\n", old, re.S)
wired = front and re.search(r"^skills:\n(?:  - .*\n)*", front.group(0), re.M)
if wired:
    end = new.index("\n---\n", 4) + 1
    new = new[:end] + wired.group(0) + new[end:]
open(sys.argv[1], "w", encoding="utf-8").write(new)
' "$target" "$src/agents/$item.md"
    else
      cp "$src/agents/$item.md" "$target"
    fi
  done
  for item in "${ANTIGRAVITY_RULES[@]}"; do
    cp "$src/rules/$item.md" "$dest/.agents/rules/$item.md"
  done
  for item in "${ANTIGRAVITY_SKILLS[@]}"; do
    rm -rf "${dest:?}/.agents/skills/$item"
    cp -R "$src/skills/$item" "$dest/.agents/skills/$item"
    find "$dest/.agents/skills/$item" -name '*.sh' -exec chmod +x {} +
  done
  if [ -d "$dest/.agents/workflows" ]; then
    warn "Legacy .agents/workflows/ found; Antigravity skills take precedence over same-named workflows"
  fi
  if [ -d "$dest/.codex" ]; then
    warn "Codex is installed too: both read .agents/skills/, so Antigravity will also list Codex's goal skills"
  fi
}

clean_antigravity() {
  local dest="$1" item
  for item in "${ANTIGRAVITY_ROLES[@]}"; do
    if [ -f "$dest/.agents/agents/$item.md" ]; then
      rm -f "$dest/.agents/agents/$item.md"; log "Removed .agents/agents/$item.md"
    fi
  done
  for item in "${ANTIGRAVITY_RULES[@]}"; do
    if [ -f "$dest/.agents/rules/$item.md" ]; then
      rm -f "$dest/.agents/rules/$item.md"; log "Removed .agents/rules/$item.md"
    fi
  done
  for item in "${ANTIGRAVITY_SKILLS[@]}"; do
    if [ -d "$dest/.agents/skills/$item" ]; then
      rm -rf "${dest:?}/.agents/skills/$item"; log "Removed .agents/skills/$item/"
    fi
  done
  rmdir "$dest/.agents/agents" "$dest/.agents/rules" 2>/dev/null || true
  rmdir "$dest/.agents/skills" "$dest/.agents" 2>/dev/null || true
  log "Kept skills installed by /agy-init-skills (remove .agents/skills/<name>/ by hand if unwanted)"
}

# The OpenCode-derived Claude template shipped commands/{goal,init-goal,init-skills}.md
# and an orchestrator agent. Skills now provide the same slash names, and subagents
# cannot spawn subagents, so the old pieces would shadow or break /goal.
disable_legacy_claude_files() {
  local dest="$1" cmd legacy backup n
  for cmd in goal init-goal init-skills; do
    legacy="$dest/.claude/commands/$cmd.md"
    [ -f "$legacy" ] && grep -q '^agent: orchestrator' "$legacy" || continue
    backup="$legacy.disabled"; n=1
    while [ -e "$backup" ]; do backup="$legacy.disabled.$n"; n=$((n + 1)); done
    mv "$legacy" "$backup"
    log "Disabled legacy Claude command $cmd (recoverable at $backup)"
  done
  legacy="$dest/.claude/agents/orchestrator.md"
  if [ -f "$legacy" ] && grep -q 'Goal-loop orchestrator' "$legacy"; then
    backup="$legacy.disabled"; n=1
    while [ -e "$backup" ]; do backup="$legacy.disabled.$n"; n=$((n + 1)); done
    mv "$legacy" "$backup"
    log "Disabled legacy Claude orchestrator (recoverable at $backup)"
  fi
}

# Merge the template's hooks/permissions into the project's existing settings.json.
# Existing keys win; goal-git.sh hook entries are replaced, never duplicated.
merge_claude_settings() {
  local previous="$1" target="$2"
  command -v jq >/dev/null 2>&1 || { warn "jq required to merge .claude/settings.json; kept template settings (backup: $previous)"; return; }
  if jq -s '
    .[0] as $e | .[1] as $t
    | $e
    | .permissions = (($t.permissions // {}) * ($e.permissions // {}))
    | .hooks = (reduce (($t.hooks // {}) | keys[]) as $k (($e.hooks // {});
        .[$k] = (((.[$k] // []) | map(select((([.hooks[]?.command] | any(test("goal-git.sh harness"))) | not)))) + $t.hooks[$k])))
  ' "$previous" "$target" > "$target.merged" 2>/dev/null; then
    mv "$target.merged" "$target"
    log "Merged goal-loop hooks into existing .claude/settings.json"
  else
    rm -f "$target.merged"
    cp "$previous" "$target.user-backup"
    warn "Could not merge existing .claude/settings.json; kept template (your file: $target.user-backup)"
  fi
}

# Merge the template's stop hook into the project's existing .cursor/hooks.json.
# Existing hooks stay; goal-git.sh entries are replaced, never duplicated.
merge_cursor_hooks() {
  local previous="$1" target="$2"
  if command -v jq >/dev/null 2>&1 && jq -s '
    .[0] as $e | .[1] as $t
    | $e
    | .version = ($e.version // $t.version)
    | .hooks = (reduce (($t.hooks // {}) | keys[]) as $k (($e.hooks // {});
        .[$k] = (((.[$k] // []) | map(select((.command // "") | test("goal-git.sh harness") | not))) + $t.hooks[$k])))
  ' "$previous" "$target" > "$target.merged" 2>/dev/null; then
    mv "$target.merged" "$target"
    log "Merged goal-loop stop hook into existing .cursor/hooks.json"
  else
    rm -f "$target.merged"
    cp "$previous" "$target.user-backup"
    warn "Could not merge existing .cursor/hooks.json; kept template (your file: $target.user-backup)"
  fi
}

# Fresh runtime for one platform, then reinstall its templates.
# Shared state.json is filtered to that platform's goals. The other platforms,
# goal-config.json, figma.env, and mcp.json stay. A customized goal-models.json
# is copied to goal-models.json.bak before the template overwrites it.
# AGENTS.md is left in place when another AGENTS.md platform is still installed,
# because those platforms share that file.
reinstall_for_reset() {
  local name="$1" dest="$2"
  local dir other root_doc models template_models helper saved="" kept_other=""
  dir="$(agent_dir "$name")"
  [ -d "$dest/$dir/scripts" ] || {
    err "No $name install in $dest. Run ./init.sh --$name $dest first."
    exit 1
  }
  models="$dest/$dir/goal-models.json"
  template_models="$TEMPLATES_DIR/$name/$dir/goal-models.json"
  if [ -f "$models" ] && [ -f "$template_models" ] && ! cmp -s "$models" "$template_models"; then
    cp "$models" "$models.bak"
    log "Backed up customized goal-models.json to $models.bak"
  fi

  # The root doc (AGENTS.md) is shared by every platform except Claude (CLAUDE.md).
  root_doc="$(agent_root_doc "$name")"
  for other in "${ALL_AGENTS[@]}"; do
    [ "$other" != "$name" ] || continue
    [ "$(agent_root_doc "$other")" = "$root_doc" ] || continue
    [ -d "$dest/$(agent_dir "$other")" ] || continue
    kept_other="${kept_other:+$kept_other, }$other"
  done
  if [ -f "$dest/$root_doc" ] && [ -n "$kept_other" ]; then
    saved="$(mktemp)"
    cp "$dest/$root_doc" "$saved"
  fi

  install_target "$name" "$dest"
  if [ "$name" = "cursor" ]; then
    disable_legacy_cursor_orchestrator "$dest"
  fi
  if [ -n "$saved" ]; then
    cp "$saved" "$dest/$root_doc"
    rm -f "$saved"
    log "Kept existing $root_doc ($kept_other still installed)"
  fi

  helper="$dest/$dir/scripts/goal-git.sh"
  local reset_args=(reset runtime --yes)
  [ "$RESET_FORCE" = true ] && reset_args+=(--force)
  env -u GOAL_ID -u GOAL_RUN_ID -u GOAL_ISSUE -u GOAL_GROUP -u GOAL_TASK \
    -u GOAL_REPO -u GOAL_ISSUE_REPO \
    "$helper" "${reset_args[@]}"
}

disable_legacy_cursor_orchestrator() {
  local dest="$1"
  local legacy="$dest/.cursor/agents/orchestrator.md"
  [ -e "$legacy" ] || return 0

  local backup="$legacy.disabled" n=1
  while [ -e "$backup" ]; do
    backup="$legacy.disabled.$n"
    n=$((n + 1))
  done
  mv "$legacy" "$backup"
  log "Disabled legacy Cursor orchestrator (recoverable at $backup)"
}

# --- migrate .cursor assets ---

migrate_cursor_assets() {
  local dest="$1"
  local name="$2"
  local cursor_skills="$dest/.cursor/skills"
  local cursor_rules="$dest/.cursor/rules"
  local dir root_doc agents_md skills_dest
  dir="$(agent_dir "$name")"
  root_doc="$(agent_root_doc "$name")"
  agents_md="$dest/$root_doc"

  if [ "$name" = "cursor" ]; then
    return
  fi

  if [ "$name" = "codex" ]; then
    skills_dest="$dest/.agents/skills"
  else
    skills_dest="$dest/$dir/skills"
  fi

  if [ -d "$cursor_skills" ]; then
    mkdir -p "$skills_dest"
    local skill_dir
    for skill_dir in "$cursor_skills"/*/; do
      [ -d "$skill_dir" ] || continue
      [ -f "$skill_dir/SKILL.md" ] || continue
      local skill_name dest_skill
      skill_name=$(basename "$skill_dir")
      dest_skill="$skills_dest/$skill_name"
      if [ -d "$dest_skill" ]; then
        log "Skill already exists, skipping: $skill_name"
        continue
      fi
      mkdir -p "$dest_skill"
      cp "$skill_dir/SKILL.md" "$dest_skill/SKILL.md"
      log "Migrated skill: $skill_name → $skills_dest"
    done
  fi

  if [ -d "$cursor_rules" ] && ls "$cursor_rules"/*.mdc >/dev/null 2>&1; then
    local marker="## Project conventions (migrated from .cursor/rules)"
    if grep -qF "$marker" "$agents_md" 2>/dev/null; then
      log "Cursor rules already migrated to $root_doc, skipping"
    else
      log "Migrating .cursor/rules to $root_doc"
      {
        echo ""
        echo "$marker"
        echo ""
        local rule_file
        for rule_file in "$cursor_rules"/*.mdc; do
          [ -f "$rule_file" ] || continue
          local title
          title=$(basename "$rule_file" .mdc | tr '-' ' ' | awk '{for(i=1;i<=NF;i++) $i=toupper(substr($i,1,1)) tolower(substr($i,2))}1')
          echo "### $title"
          echo ""
          awk 'BEGIN{count=0} /^---$/{count++; next} count>=2{print}' "$rule_file"
          echo ""
        done
      } >> "$agents_md"
    fi
  fi

  if ls "$skills_dest"/*/SKILL.md >/dev/null 2>&1; then
    local skills_marker="## Available skills"
    if grep -qF "$skills_marker" "$agents_md" 2>/dev/null; then
      log "Skills section already exists in $root_doc, skipping"
    else
      {
        echo ""
        echo "$skills_marker"
        echo ""
        local skill_file
        for skill_file in "$skills_dest"/*/SKILL.md; do
          [ -f "$skill_file" ] || continue
          local skill_name skill_desc
          skill_name=$(basename "$(dirname "$skill_file")")
          skill_desc=$(awk '
            /^description:/ {
              sub(/^description: */, "")
              if ($0 ~ /^[>|]/) { getline; sub(/^  */, ""); print; exit }
              else { print; exit }
            }
          ' "$skill_file")
          if [ -n "$skill_desc" ]; then
            echo "- \`$skill_name\` — $skill_desc"
          else
            echo "- \`$skill_name\`"
          fi
        done
        echo ""
      } >> "$agents_md"
    fi
  fi
}

# --- model sync ---

is_vision_model() {
  local model="$1"
  echo "$model" | grep -qiE 'mimo|gpt-4o|gpt-4\.1|gpt-5|claude.*sonnet|sonnet|opus|haiku|gemini.*(pro|flash|vision)|llava|qwen|kimi|glm|cantus|minimax|performance|ultimate|auto|inherit'
}

validate_multimodal_models() {
  local models_file="$1"
  jq -r '
    to_entries[]
    | select(.key | startswith("$") | not)
    | select(.value.capabilities.multimodal == true)
    | "\(.key)\t\(.value.preferred_models[0] // .value.model // "inherit")"
  ' "$models_file" | while IFS=$'\t' read -r name model; do
    [ -n "$name" ] || continue
    if ! is_vision_model "$model"; then
      warn "$name is multimodal but preferred model '$model' may not support vision"
    fi
  done
}

sync_agent_frontmatter_key() {
  local file="$1"
  local key="$2"
  local value="$3"
  awk -v key="$key" -v value="$value" '
    BEGIN { fm = 0; found = 0 }
    /^---$/ {
      if (fm == 1 && !found) {
        print key ": " value
      }
      fm++
      print
      next
    }
    fm == 1 && $0 ~ ("^" key ":") {
      print key ": " value
      found = 1
      next
    }
    { print }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

remove_agent_frontmatter_key() {
  local file="$1"
  local key="$2"
  awk -v key="$key" '
    BEGIN { fm = 0 }
    /^---$/ { fm++; print; next }
    fm == 1 && $0 ~ ("^" key ":") { next }
    { print }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

sync_agent_toml_key() {
  local file="$1"
  local key="$2"
  local value="$3"
  if grep -qE "^${key} = " "$file"; then
    awk -v key="$key" -v value="$value" '
      BEGIN { done = 0 }
      !done && $0 ~ ("^" key " = ") {
        print key " = \"" value "\""
        done = 1
        next
      }
      { print }
    ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  else
    awk -v key="$key" -v value="$value" '
      BEGIN { done = 0 }
      !done && /^description = / {
        print
        print key " = \"" value "\""
        done = 1
        next
      }
      { print }
    ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  fi
}

# Codex locks role-toml `model` / `model_reasoning_effort` over spawn_agent overrides.
# All Codex roles omit those keys so `$routing` from goal-models.json applies at spawn.
remove_agent_toml_key() {
  local file="$1"
  local key="$2"
  grep -qE "^${key} = " "$file" || return 0
  awk -v key="$key" '
    $0 ~ ("^" key " = ") { next }
    { print }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

# Keep [agents] default_subagent_* aligned with the normal builder route (catalog SSOT).
sync_codex_config_defaults() {
  local dest="$1"
  local models_file="$dest/.codex/goal-models.json"
  local config_toml="$dest/.codex/config.toml"
  [ -f "$models_file" ] || return 0
  [ -f "$config_toml" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local model effort
  model="$(jq -r '
    .["$routing"].builder.NORMAL.model
    // .["$routing"].builder.TRIVIAL.model
    // .builder.model
    // empty
  ' "$models_file")"
  effort="$(jq -r '
    .["$routing"].builder.NORMAL.model_reasoning_effort
    // .["$routing"].builder.TRIVIAL.model_reasoning_effort
    // .builder.model_reasoning_effort
    // "medium"
  ' "$models_file")"
  [ -n "$model" ] || return 0

  if grep -qE '^default_subagent_model = ' "$config_toml"; then
    awk -v model="$model" '
      /^default_subagent_model = / { print "default_subagent_model = \"" model "\""; next }
      { print }
    ' "$config_toml" > "$config_toml.tmp" && mv "$config_toml.tmp" "$config_toml"
  else
    awk -v model="$model" '
      BEGIN { done = 0 }
      !done && /^\[agents\]/ {
        print
        print "default_subagent_model = \"" model "\""
        done = 1
        next
      }
      { print }
    ' "$config_toml" > "$config_toml.tmp" && mv "$config_toml.tmp" "$config_toml"
  fi

  if grep -qE '^default_subagent_reasoning_effort = ' "$config_toml"; then
    awk -v effort="$effort" '
      /^default_subagent_reasoning_effort = / { print "default_subagent_reasoning_effort = \"" effort "\""; next }
      { print }
    ' "$config_toml" > "$config_toml.tmp" && mv "$config_toml.tmp" "$config_toml"
  fi

  log "Synced .codex/config.toml default_subagent_model → $model ($effort)"
}

sync_agent_models() {
  local dest="$1"
  local name="$2"
  local dir models_file agents_dir
  dir="$(agent_dir "$name")"
  models_file="$dest/$dir/goal-models.json"

  if [ "$name" = "codex" ]; then
    agents_dir="$dest/$dir/agents"
  elif [ "$name" = "cursor" ] || [ "$name" = "claude" ] || [ "$name" = "qoder" ]; then
    agents_dir="$dest/$dir/agents"
  else
    agents_dir="$dest/$dir/agent"
  fi

  if [ ! -f "$models_file" ]; then
    warn "goal-models.json not found for $name, skipping agent model sync"
    return
  fi

  command -v jq >/dev/null 2>&1 || { warn "jq required for agent model sync"; return; }

  validate_multimodal_models "$models_file"

  if [ "$name" = "opencode" ]; then
    jq -r 'to_entries[] | select(.key | startswith("$") | not) | "\(.key)\t\(.value.preferred_models[0])"' "$models_file" | while IFS=$'\t' read -r agent_name model; do
      [ -n "$agent_name" ] || continue
      [ -n "$model" ] || continue
      local agent_file="$agents_dir/$agent_name.md"
      if [ ! -f "$agent_file" ]; then
        workflow_skips_role "$dest" "$name" "$agent_name" && continue
        warn "Agent file not found for $agent_name: $agent_file"
        continue
      fi
      sync_agent_frontmatter_key "$agent_file" model "$model"
      log "Synced model for $name agent: $agent_name → $model"
    done
  elif [ "$name" = "codex" ]; then
    jq -r 'to_entries[] | select(.key | startswith("$") | not) | "\(.key)\t\(.value.model_reasoning_effort // "")\t\(.value.sandbox_mode // "")\t\(.value.model // "")"' "$models_file" | while IFS=$'\t' read -r agent_name effort sandbox model; do
      [ -n "$agent_name" ] || continue
      local agent_file="$agents_dir/$agent_name.toml"
      if [ ! -f "$agent_file" ]; then
        workflow_skips_role "$dest" "$name" "$agent_name" && continue
        warn "Agent file not found for $agent_name: $agent_file"
        continue
      fi
      [ -n "$sandbox" ] && sync_agent_toml_key "$agent_file" sandbox_mode "$sandbox"
      # Never pin model on Codex role tomls — spawn_agent + goal-models.json `$routing` own it.
      remove_agent_toml_key "$agent_file" model
      remove_agent_toml_key "$agent_file" model_reasoning_effort
      log "Synced $name agent $agent_name (model unpinned — spawn_agent supplies routing)"
    done
    sync_codex_config_defaults "$dest"
    if [ -x "$dest/.codex/scripts/goal-git.sh" ]; then
      "$dest/.codex/scripts/goal-git.sh" codex ensure-user-config \
        || warn "Could not write ~/.codex trust for $dest"
    fi
  elif [ "$name" = "qoder" ]; then
    jq -r 'to_entries[] | select(.key | startswith("$") | not) | "\(.key)\t\(.value.model // "inherit")\t\(.value.effort // "")\t\(.value.readonly // "")"' "$models_file" | while IFS=$'\t' read -r agent_name model effort readonly; do
      [ -n "$agent_name" ] || continue
      local agent_file="$agents_dir/$agent_name.md"
      if [ ! -f "$agent_file" ]; then
        workflow_skips_role "$dest" "$name" "$agent_name" && continue
        warn "Agent file not found for $agent_name: $agent_file"
        continue
      fi
      sync_agent_frontmatter_key "$agent_file" model "$model"
      if [ -n "$effort" ]; then
        sync_agent_frontmatter_key "$agent_file" effort "$effort"
      else
        # Some models (e.g. Kimi-K2.7-Code) reject any reasoning effort.
        remove_agent_frontmatter_key "$agent_file" effort
      fi
      if [ -n "$readonly" ]; then
        local readonly_bool
        readonly_bool=$( [ "$readonly" = "true" ] && echo true || echo false )
        sync_agent_frontmatter_key "$agent_file" readonly "$readonly_bool"
      fi
      log "Synced model for $name agent: $agent_name → $model (effort=${effort:-none})"
    done
  else
    jq -r 'to_entries[] | select(.key | startswith("$") | not) | "\(.key)\t\(.value.model // "inherit")\t\(.value.readonly // "")"' "$models_file" | while IFS=$'\t' read -r agent_name model readonly; do
      [ -n "$agent_name" ] || continue
      local agent_file="$agents_dir/$agent_name.md"
      if [ ! -f "$agent_file" ]; then
        workflow_skips_role "$dest" "$name" "$agent_name" && continue
        warn "Agent file not found for $agent_name: $agent_file"
        continue
      fi
      sync_agent_frontmatter_key "$agent_file" model "$model"
      # Claude agents restrict writes through their `tools:` list, not a readonly key.
      if [ -n "$readonly" ] && [ "$name" != claude ]; then
        local readonly_bool
        readonly_bool=$( [ "$readonly" = "true" ] && echo true || echo false )
        sync_agent_frontmatter_key "$agent_file" readonly "$readonly_bool"
      fi
      log "Synced model for $name agent: $agent_name → $model"
    done
  fi
}

generate_opencode_json() {
  local dest="$1"
  local models_file="$dest/.opencode/goal-models.json"
  local opencode_json="$dest/opencode.json"
  local fallback_config="$dest/.opencode/opencode-model-fallback.json"

  if [ ! -f "$models_file" ]; then
    warn "goal-models.json not found, skipping opencode.json generation"
    return
  fi

  command -v jq >/dev/null 2>&1 || { err "jq required for opencode.json generation"; return 1; }

  local generated fallback_settings
  generated=$(jq '
    . as $models |
    {
      "$schema": "https://opencode.ai/config.json",
      plugin: ["@razroo/opencode-model-fallback"],
      permission: "allow",
      agent: ($models
        | to_entries
        | map({
            key: .key,
            value: ({
              model: .value.preferred_models[0],
              fallback_models: (.value.preferred_models[1:] + .value.fallback_models)
            }
            + if (.value.capabilities.multimodal // false) then
                {description: "Multimodal UI reviewer — vision model required"}
              else {} end)
          })
        | from_entries)
    }
  ' "$models_file")

  fallback_settings=$(jq '
    . as $models |
    ($models
      | to_entries
      | map(.value.preferred_models + .value.fallback_models)
      | map(length)
      | max // 3) as $max_fallback |
    {
      enabled: true,
      retry_on_errors: [429, 500, 502, 503, 504],
      retryable_error_patterns: [
        "MessageAbortedError",
        "operation was aborted",
        "aborted"
      ],
      timeout_seconds: 30,
      max_fallback_attempts: $max_fallback,
      cooldown_seconds: 60,
      notify_on_fallback: true
    }
  ' "$models_file")

  if [ -f "$opencode_json" ]; then
    log "Merging model fallback into existing opencode.json"
    jq -s '
      .[0] as $existing |
      .[1] as $generated |
      ($existing | del(.runtime_fallback, .agents)) as $clean |
      $clean
      | .plugin = ((.plugin // []) + ($generated.plugin // []) | unique)
      | .agent = ((.agent // {}) * ($generated.agent // {}))
      | .permission = ($generated.permission // .permission // "allow")
      | ."$schema" = ($generated["$schema"] // ."$schema")
    ' "$opencode_json" <(echo "$generated") \
      > "$opencode_json.tmp" && mv "$opencode_json.tmp" "$opencode_json"
  else
    echo "$generated" > "$opencode_json"
  fi

  echo "$fallback_settings" > "$fallback_config"
  log "Generated/updated opencode.json and .opencode/opencode-model-fallback.json"
}

generate_qoder_settings() {
  local dest="$1"
  local models_file="$dest/.qoder/goal-models.json"
  local settings_json="$dest/.qoder/settings.json"

  if [ ! -f "$models_file" ]; then
    warn "goal-models.json not found, skipping .qoder/settings.json generation"
    return
  fi

  command -v jq >/dev/null 2>&1 || { err "jq required for .qoder/settings.json generation"; return 1; }

  local overrides
  overrides=$(jq '
    . as $models |
    {
      agents: {
        overrides: (
          $models
          | to_entries
          | map({
              key: .key,
              value: {
                enabled: true,
                modelConfig: (
                  { model: .value.model }
                  + (if (.value.effort // "") != "" then
                      { effort: .value.effort }
                    else {} end)
                )
              }
            })
          | from_entries
        )
      }
    }
  ' "$models_file")

  mkdir -p "$dest/.qoder"
  if [ -f "$settings_json" ]; then
    log "Merging agent model overrides into existing .qoder/settings.json"
    jq -s '
      .[0] as $existing |
      .[1] as $generated |
      $existing
      | .agents = ((.agents // {}) * ($generated.agents // {}))
      | .agents.overrides = ((.agents.overrides // {}) * ($generated.agents.overrides // {}))
    ' "$settings_json" <(echo "$overrides") \
      > "$settings_json.tmp" && mv "$settings_json.tmp" "$settings_json"
  else
    echo "$overrides" > "$settings_json"
  fi

  log "Generated/updated .qoder/settings.json agent model overrides"
}

gitignore_entries_for() {
  local name="$1"
  case "$name" in
    opencode)
      echo ".opencode/"
      echo "AGENTS.md"
      ;;
    cursor)
      echo ".cursor/"
      echo "AGENTS.md"
      ;;
    claude)
      echo ".claude/"
      echo "CLAUDE.md"
      echo ".mcp.json"
      ;;
    codex)
      echo ".codex/"
      echo ".agents/skills/goal/"
      echo ".agents/skills/init-goal/"
      echo ".agents/skills/init-skills/"
      echo ".agents/skills/goal-loop/"
      echo ".agents/skills/create-issues/"
      echo "AGENTS.md"
      ;;
    qoder)
      echo ".qoder/"
      echo "AGENTS.md"
      ;;
    antigravity)
      echo ".agents/agents/"
      echo ".agents/rules/agy-*.md"
      echo ".agents/skills/agy-init-skills/"
      return
      ;;
  esac
  echo ".worktrees/"
  echo ".goal-review/"
  echo "state.json"
}

ensure_gitignore_entries() {
  local dest="$1"
  shift
  local gitignore="$dest/.gitignore"
  local entries=()
  local name entry

  for name in "$@"; do
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      entries+=("$entry")
    done < <(gitignore_entries_for "$name")
  done

  if [ -f "$gitignore" ]; then
    local stale_patterns=(
      "\.opencode/goal-config\.json"
      "\.opencode/figma\.env"
      "state\.\*json"
      "state\.json\.opencode/"
    )
    local pattern
    for pattern in "${stale_patterns[@]}"; do
      sed -i '' "/^${pattern}$/d" "$gitignore" 2>/dev/null || true
    done
  fi

  touch "$gitignore"
  if [ -s "$gitignore" ] && [ "$(tail -c1 "$gitignore" | wc -l)" -eq 0 ]; then
    printf '\n' >> "$gitignore"
  fi

  # unique
  local seen=""
  for entry in "${entries[@]}"; do
    case " $seen " in
      *" $entry "*) continue ;;
    esac
    seen="$seen $entry"
    if ! grep -qxF "$entry" "$gitignore" 2>/dev/null; then
      echo "$entry" >> "$gitignore"
      log "Added $entry to .gitignore"
    fi
  done
}

cmd_clean() {
  local dest="$1"
  shift
  [ -z "$dest" ] && { err "clean requires <target-path>"; exit 1; }
  dest="$(cd "$dest" 2>/dev/null && pwd || echo "")"
  [ -z "$dest" ] || [ ! -d "$dest" ] && { err "Target does not exist"; exit 1; }

  log "Cleaning selected targets from: $dest"

  local name dir
  for name in "$@"; do
    if [ "$name" = antigravity ]; then
      clean_antigravity "$dest"
      continue
    fi
    dir="$(agent_dir "$name")"
    if [ -d "$dest/$dir" ]; then
      rm -rf "$dest/$dir"
      log "Removed $dir/"
    fi
    if [ "$name" = "codex" ]; then
      local skill
      for skill in goal init-goal init-skills goal-loop create-issues; do
        if [ -d "$dest/.agents/skills/$skill" ]; then
          rm -rf "$dest/.agents/skills/$skill"
          log "Removed .agents/skills/$skill/"
        fi
      done
    fi
  done

  still_has_agents_md=false
  still_has_claude=false
  still_has_any=false
  for name in opencode cursor claude codex qoder; do
    dir="$(agent_dir "$name")"
    [ -d "$dest/$dir" ] || continue
    still_has_any=true
    if [ "$(agent_root_doc "$name")" = "AGENTS.md" ]; then
      still_has_agents_md=true
    else
      still_has_claude=true
    fi
  done

  if [ "$still_has_agents_md" = false ] && [ -f "$dest/AGENTS.md" ]; then
    rm -f "$dest/AGENTS.md"
    log "Removed AGENTS.md"
  fi
  if [ "$still_has_claude" = false ] && [ -f "$dest/CLAUDE.md" ]; then
    rm -f "$dest/CLAUDE.md"
    log "Removed CLAUDE.md"
  fi

  if [ "$still_has_any" = false ] && [ -f "$dest/state.json" ]; then
    rm -f "$dest/state.json"
    log "Removed state.json"
  fi

  if [ -f "$dest/opencode.json" ]; then
    warn "opencode.json exists — review and remove manually if needed"
  fi
  if [ -f "$dest/.mcp.json" ]; then
    warn ".mcp.json exists — review and remove manually if needed"
  fi

  if [ -f "$dest/.gitignore" ]; then
    local entry
    for name in "$@"; do
      while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        case "$entry" in
          AGENTS.md|.worktrees/|state.json)
            [ "$still_has_any" = true ] && continue
            ;;
        esac
        # Use # as sed delimiter so paths containing / match
        sed -i '' "\#^$(printf '%s' "$entry" | sed 's/[.[\*^$]/\\&/g')\$#d" "$dest/.gitignore" 2>/dev/null || true
      done < <(gitignore_entries_for "$name")
    done
    log "Cleaned .gitignore"
  fi

  log "Clean complete"
}

auto_detect_and_cleanup() {
  local dest="$1"

  if [ -d "$dest/.git" ]; then
    log "Mode: single-repo"
    return
  fi

  local git_repos=()
  local existing=()
  local dir repo marker
  for dir in "$dest"/*/; do
    [ -d "$dir" ] || continue
    if [ -d "$dir.git" ]; then
      repo="$(basename "$dir")"
      git_repos+=("$repo")
      for marker in .opencode .cursor .claude .codex .qoder .agents/agents; do
        if [ -d "$dir$marker" ]; then
          existing+=("$repo/$marker")
        fi
      done
    fi
  done

  if [ ${#git_repos[@]} -eq 0 ]; then
    warn "No git repos detected. Init at a git repo or a directory containing git repos."
    return
  fi

  log "Mode: multi-repo (detected ${#git_repos[@]} git repos)"

  if [ ${#existing[@]} -gt 0 ]; then
    warn "Found existing goal-loop installs in these repos (from previous single-repo inits):"
    local item
    for item in "${existing[@]}"; do
      warn "  - $item"
    done
    warn ""
    warn "These should be removed for multi-repo mode to work correctly."
    warn "Remove them now?"
    read -r -p "[y/N] " response
    if [ "$response" = "y" ] || [ "$response" = "Y" ]; then
      local prev=""
      for item in "${existing[@]}"; do
        repo="${item%%/*}"
        if [ "$repo" != "$prev" ]; then
          cmd_clean "$dest/$repo" "${TARGETS[@]}"
          prev="$repo"
        fi
      done
      log "Cleaned nested installs"
    else
      warn "Skipped cleanup — you may need to run './init.sh --clean --<agent> <repo>' manually later"
    fi
  fi
}

print_tree() {
  local dest="$1"
  local name="$2"
  local dir mode="" roles="6 specialized"
  dir="$(agent_dir "$name")"
  if supports_workflow_mode "$name"; then
    mode="$(installed_workflow_mode "$dest" "$name")"
    [ "$mode" = full ] || roles="4 specialized (lite)"
  fi

  echo ""
  echo "─── $name  $dest${mode:+  [workflow: $mode]}"
  case "$name" in
    opencode)
      echo "├── state.json          (gitignored, created at runtime)"
      echo "├── opencode.json       (model fallback config, project-level)"
      echo "├── AGENTS.md           (gitignored)"
      echo "└── .opencode/          (gitignored)"
      echo "    ├── agent/          (6 specialized agents)"
      echo "    ├── command/        (/goal, /init-goal, /init-skills, /create-issues)"
      echo "    ├── scripts/        (goal-git.sh, create-issues.sh, run-opencode.sh)"
      echo "    ├── skills/         (goal-loop, create-issues)"
      echo "    └── goal-models.json"
      ;;
    cursor)
      echo "├── state.json          (gitignored, created at runtime; includes harness)"
      echo "├── AGENTS.md           (gitignored)"
      echo "└── .cursor/            (gitignored)"
      echo "    ├── agents/         ($roles workers; MAIN coordinates)"
      echo "    ├── hooks.json      (stop hook → harness stop-check)"
      echo "    ├── skills/         (/goal, /init-goal, /init-skills, /create-issues, goal-loop)"
      echo "    ├── scripts/        (shared harness modules with Codex: goal-git.sh, goal-context.sh,"
      echo "    │                    goal-delegation.sh, goal-delivery.sh, goal-evidence.sh,"
      echo "    │                    forge.sh, delivery-groups.sh, run-cursor.sh)"
      echo "    └── goal-models.json"
      ;;
    claude)
      echo "├── state.json          (gitignored, created at runtime)"
      echo "├── CLAUDE.md           (gitignored)"
      echo "├── .mcp.json           (Figma MCP, created by /init-goal)"
      echo "└── .claude/            (gitignored)"
      echo "    ├── agents/         ($roles workers, Markdown; MAIN coordinates)"
      echo "    ├── skills/         (/goal, /init-goal, /init-skills, /create-issues, goal-loop)"
      echo "    ├── scripts/        (shared harness modules with Codex/Cursor: goal-git.sh, goal-context.sh,"
      echo "    │                    goal-delegation.sh, goal-delivery.sh, goal-evidence.sh,"
      echo "    │                    forge.sh, delivery-groups.sh, run-claude.sh)"
      echo "    ├── settings.json   (SubagentStart/Stop + Stop hooks → harness)"
      echo "    └── goal-models.json"
      ;;
    codex)
      echo "├── state.json          (gitignored, created at runtime; includes harness)"
      echo "├── AGENTS.md           (gitignored)"
      echo "├── .agents/skills/     (\$goal, \$init-goal, \$init-skills, \$create-issues, goal-loop; gitignored)"
      echo "└── .codex/             (gitignored)"
      echo "    ├── agents/         ($roles agents, TOML)"
      echo "    ├── scripts/        (goal-git.sh harness/verify/route, run-codex.sh)"
      echo "    ├── hooks.json      (SubagentStart/Stop + Stop hooks → harness)"
      echo "    ├── config.toml     (agents + hooks + multi_agent_v2, Figma MCP)"
      echo "    └── goal-models.json"
      ;;
    qoder)
      echo "├── state.json          (gitignored, created at runtime)"
      echo "├── AGENTS.md           (gitignored)"
      echo "└── .qoder/             (gitignored)"
      echo "    ├── agents/         (6 specialized agents)"
      echo "    ├── commands/       (/goal-arch, /init-goal, /init-skills)"
      echo "    ├── scripts/        (goal-git.sh, run-qoder.sh)"
      echo "    ├── skills/goal-loop/"
      echo "    ├── settings.json   (agent model overrides + Figma MCP)"
      echo "    └── goal-models.json"
      ;;
    antigravity)
      echo "└── .agents/            (Antigravity; shared with Codex skills)"
      echo "    ├── agents/         (planner, researcher, builder, builder-expert, reviewer,"
      echo "    │                    visual-reviewer; gitignored)"
      echo "    ├── rules/          (agy-engineering always_on, agy-swarm + agy-delivery"
      echo "    │                    model_decision; gitignored)"
      echo "    └── skills/agy-init-skills/  (/agy-init-skills role skill installer; gitignored)"
      ;;
  esac
  echo ""
  log "Next: $(agent_run_hint "$name")"
}

# --- main ---

parse_args "$@"

TARGET="$(cd "$TARGET_PATH" 2>/dev/null && pwd || echo "")"
if [ -z "$TARGET" ] || [ ! -d "$TARGET" ]; then
  err "Target directory does not exist: $TARGET_PATH"
  exit 1
fi

if [ "$CLEAN_MODE" = true ]; then
  cmd_clean "$TARGET" "${TARGETS[@]}"
  exit 0
fi

if [ "$RESET_MODE" = true ]; then
  reinstall_for_reset "${TARGETS[0]}" "$TARGET"
  log "Reset complete."
  exit 0
fi

log "Installing goal-loop (${TARGETS[*]}) into: $TARGET"

auto_detect_and_cleanup "$TARGET"

local_name=""
for local_name in "${TARGETS[@]}"; do
  if [ "$local_name" = antigravity ]; then
    install_antigravity "$TARGET"
    continue
  fi
  install_target "$local_name" "$TARGET"
  if [ "$local_name" = "cursor" ]; then
    disable_legacy_cursor_orchestrator "$TARGET"
  fi
  migrate_cursor_assets "$TARGET" "$local_name"
  if [ "$local_name" = "opencode" ]; then
    generate_opencode_json "$TARGET"
  fi
  if [ "$local_name" = "qoder" ]; then
    generate_qoder_settings "$TARGET"
  fi
  sync_agent_models "$TARGET" "$local_name"
done

ensure_gitignore_entries "$TARGET" "${TARGETS[@]}"

for local_name in "${TARGETS[@]}"; do
  print_tree "$TARGET" "$local_name"
done

log "Setup complete."
goal_loop_installed=false
for local_name in "${TARGETS[@]}"; do
  [ "$local_name" = antigravity ] || goal_loop_installed=true
done
if [ "$goal_loop_installed" = false ]; then
  log "Antigravity: run /agy-init-skills for role skills, then /swarm <task>; workers follow .agents/agents/<role>.md via the agy-swarm rule."
  exit 0
fi
log "Use '/goal --list' (or '\$goal --list' on Codex) to see all goals. Resume with --continue."
log "Codex: \$goal --status / harness progress for live milestones; trust project hooks with /hooks on first run and after hooks change (the Stop hook keeps \$goal going until harness done)."
log "Cursor: /goal runs in the main session; trust the workspace so .cursor/hooks.json runs (the stop hook keeps it going until harness done)."
log "Claude Code: approve the project hooks on first launch; /goal runs in the main session (the Stop hook keeps it going until harness done)."
log "Optionally run /init-skills (or \$init-skills) to install role-matched skills from addyosmani/agent-skills (Claude, Codex, Cursor)."
log "Antigravity: run /agy-init-skills for role skills, then /swarm <task>; workers follow .agents/agents/<role>.md via the agy-swarm rule."
