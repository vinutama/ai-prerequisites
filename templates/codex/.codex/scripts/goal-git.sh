#!/usr/bin/env bash
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
RUNTIME_ROOT="$(cd "$SCRIPTS_DIR/../.." && pwd)"
AGENT_CONFIG_DIR="$(basename "$(cd "$SCRIPTS_DIR/.." && pwd)")"   # .codex | .cursor | .claude
case "$AGENT_CONFIG_DIR" in
  .codex) AGENT_PLATFORM=codex ;;
  .cursor) AGENT_PLATFORM=cursor ;;
  .claude) AGENT_PLATFORM=claude ;;
  *) printf '%s\n' "Unsupported agent config dir: $AGENT_CONFIG_DIR (expected .codex, .cursor or .claude)" >&2; exit 1 ;;
esac
PROJECT_ROOT="$RUNTIME_ROOT"
if [ -f "$RUNTIME_ROOT/$AGENT_CONFIG_DIR/workflow-root" ]; then
  IFS= read -r PROJECT_ROOT < "$RUNTIME_ROOT/$AGENT_CONFIG_DIR/workflow-root"
  [ -d "$PROJECT_ROOT/$AGENT_CONFIG_DIR/scripts" ] || { printf '%s\n' 'Shared workflow root is missing' >&2; exit 1; }
  PROJECT_ROOT="$(cd "$PROJECT_ROOT" && pwd)"
fi
STATE_FILE="$PROJECT_ROOT/state.json"
STATE_LOCK_DIR="$PROJECT_ROOT/$AGENT_CONFIG_DIR/.state.lock"
PROGRESS_LOG="$PROJECT_ROOT/$AGENT_CONFIG_DIR/goal-progress.log"
CONFIG_FILE="$PROJECT_ROOT/$AGENT_CONFIG_DIR/goal-config.json"
WORKFLOW_FILE="$PROJECT_ROOT/$AGENT_CONFIG_DIR/goal-workflow.json"
FIGMA_ENV_FILE="$PROJECT_ROOT/$AGENT_CONFIG_DIR/figma.env"
MCP_JSON="$PROJECT_ROOT/$AGENT_CONFIG_DIR/mcp.json"
# Claude Code reads project MCP servers from the project-root .mcp.json.
[ "$AGENT_PLATFORM" != claude ] || MCP_JSON="$PROJECT_ROOT/.mcp.json"
WORKTREES_DIR="$PROJECT_ROOT/.worktrees"
REVIEW_DIR="$PROJECT_ROOT/.goal-review"
CODEX_TOML="$PROJECT_ROOT/$AGENT_CONFIG_DIR/config.toml"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[goal]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[goal]${NC} $*" >&2; }
err()  { echo -e "${RED}[goal]${NC} $*" >&2; }

usage() {
  cat <<EOF
Usage: goal-git.sh <command> [args]

Commands:
  start <goal> [ticket] [task_type] [--source-file JSON]  Create branch (jira/linear: task_type/TICKET-slug)
  start <goal> --parallel --source-file JSON
                            Several markdown/jira/linear tasks, one delivery group each (then groups init)
  continue [id]             Continue active goal (or switch to goal by branch/text)
  list                      List all goals with status and active marker
  stage <file>...           Stage specific files for commit
  commit [msg]              Commit staged changes (conventional commit)
  push                      Push branch to origin
  pr [--title t] --body-file f  Create or update the PR (GitHub) / MR (GitLab)
  pr draft [--group id]         Suggest conventional title + body draft (JSON)
  pending                   Check for unresolved review threads (exit 0 = clean)
  threads                   List review threads as JSON
  comment <path> <line> <body>  Post inline review comment
  resolve <thread-id>       Resolve a review thread/discussion
  analyze                   Run gitnexus analyze && rtk gain (pinned version, timeout)
  verify detect             Detect project verification commands (JSON)
  verify run [--only a,b] [--none-detected-ok]
                            Run deterministic verification checks (timeout: config verify_timeout)
  route detect              Classify route: backend|feature|frontend
  harness init [--route r] [--visual true|false]
                            Seed harness object on active goal (visual default from route)
  harness phase <STATE>     Transition harness phase (validated)
  harness task add <role> <title> [--parent tN]
  harness task set <id> <state>
                            state: PENDING|SPAWNING|RUNNING|DONE|BLOCKED|FAILED
  harness task retry <id> [reason]
                            FAILED/BLOCKED/stuck task back to PENDING; releases its reservation
  harness task cancel <id> [reason]
                            CANCELLED task: accepted by VERIFYING and harness done
  harness gate <NAME> <STATUS> [reason]
                            Evidence-backed PASS for IMPLEMENTATION/VERIFICATION/REVIEW/VISUAL
  harness retry <counter>   Increment retry counter (exit 1 if limit exceeded)
  harness limit set <max_rework|max_escalations|max_verify_retries> <n>
                            Raise a retry limit (after a retry_budget FAILED)
  harness visual add <viewport> <PASS|FAIL> <note>
  harness visual pending    Exit 1 if any viewport's latest observation is an unresolved FAIL
  harness visual resolve <id>
                            Mark a historical visual FAIL superseded (keeps the audit row)
  harness event <agent> <event> [detail]
                            Append typed milestone to harness.events (best-effort);
                            'harness event blocker <reason>' saves a blocker (lets the Stop hook stop)
  harness progress [-n N] [--json]
                            Render recent harness timeline (default last 20)
  harness hook              Read Codex/Claude hook JSON on stdin; emit START/END event
  harness stop-check        Stop hook: block stopping while a goal is unfinished (never errors)
  harness spawn <role> <model> <effort> [--task tN]
                            Reserve a launch; returns reservation JSON
  harness spawn-confirm <reservation> <agent-id>
  harness spawn-fail <reservation> <category> <reason>
  harness spawn-finish <agent-id> completed|failed [--closed]
  harness budget set <key> <n>
                            Raise a live spawn cap (e.g. max_reviewer_runs) without re-init
  harness metrics           Print spawn/run metrics
  harness context put <name> [file|-]
                            Store compact handoff (any snake_case name; review_verdict
                            requires {"verdict":"LGTM","sha":"<commit>"})
  harness context get <name>
                            Print stored handoff artifact
  harness brief <role> [--task tN]
                            Write worker brief markdown; print absolute path
  harness status            Print harness object plus computed next_action
  harness reap [--older-than <min>]
                            Release spawn reservations left over from a previous session
  harness done              Exit 0 only when required gates PASS (from requirements)
  harness recover-spawn     Unstick FAILED/SPAWNING/BLOCKED after a launch was withheld
  codex ensure-user-config  Trust this project in ~/.codex/config.toml
  groups persist            Save active group harness/PR overlay back into delivery_groups
  groups list               List delivery groups on the active Markdown goal
  groups init [file|-]      Persist planner delivery_groups JSON (stdin or file)
  groups validate [file|-]  Validate delivery_groups JSON without writing state
  groups status [group-id]  Show one group or all groups
  groups activate <group-id>
                            Overlay group branch/worktree/harness onto the root goal
  groups start <group-id>   Create typed branch + isolated worktree; activate group
  groups continue <group-id>
                            Resume an existing group (idempotent)
  groups ready              Print groups whose dependencies are merged
  groups pr <group-id>      Create/reuse this group's PR/MR
  groups merge <group-id>   Merge the group PR and remove its worktree
  groups complete <group-id>
                            Mark a group completed without merge
  groups cancel <group-id>  Cancel a group and remove its worktree
  context                   Resolve checkout, shared state, and immutable assignment (JSON)
  doctor --json             Show local CLI versions, capabilities, auth, and role errors
  help                      Show commands without requiring setup
  selfcheck                 Run platform detection self-check
  models                    Print full goal-models.json
  models <role>             Print model, effort, and fallbacks for a role (TAB-separated)
  models <role> --next <m>  Print next fallback after model <m> (exit 1 if exhausted)
  models <role> --complexity <LEVEL>
                            Resolve model/effort from \$routing for TRIVIAL|NORMAL|COMPLEX|ARCHITECTURAL
  models <role> --require-multimodal [m]
                            Resolve a vision-capable model for multimodal roles
  complexity classify <text> [--files a,b]
                            Cheap heuristic complexity classification (JSON)
  config set <source> <target> <platform> [concurrency] [auto_merge] [review_mode] [review_max_iterations] [max_rework] [max_escalations] [max_verify_retries] [visual_mode]
  config get                Print goal-config.json
  config put <key> <value>  Set one key (JSON value or plain string), e.g. verify_cmd, verify_timeout,
                            fingerprint_ignore, forge_max_wait, gitnexus_version, analyze_timeout
  run-id                    Print a fresh GOAL_RUN_ID for issue/queue runs
  forge pending [clear [--reconcile]]
                            List/clear unresolved PR/MR create ledgers (reconcile adopts an existing PR/MR)
  state                     Print active goal JSON from state.json
  state complete            Mark active goal status as completed
  merge                     Merge active PR/MR into target branch (after clean review)
  status                    Show working tree status
  restore <file>...         Restore files to HEAD
  diff                      Show diff against base branch for active goal
  worktree add <task-slug|tN>  Create isolated git worktree for parallel task
  worktree list             List active task worktrees
  worktree sync [path]      Install shared excludes; clean old copied workflow files
  reset runtime [--force] [--yes]
                            Fresh runtime for this platform only (goals, reviews,
                            worktrees, progress). Keeps the other platform and config.
  worktree merge <task-slug|tN> [--abort]  Merge worktree branch into goal branch (--abort cancels a conflicted merge)
  worktree remove <task-slug|tN> Remove worktree without merging
  figma setup <token>       Store Figma PAT and enable figma MCP (.codex/config.toml, .cursor/mcp.json, or root .mcp.json for Claude)
  figma design set <url>    Set default Figma design link in goal-config.json
  figma disable             Disable Figma integration
  figma status              Show Figma integration status
  issues list [url] [limit]     List open issues from GitHub/GitLab issue list URL
  issues start <number> [--worktree] [--url URL]  Start goal for issue (branch off base)
  issues queue                  Print current issue run queue from state
  issues plan begin [--url u] [--count n]
                            Create run-scoped queue record + harness (no branch)
  issues plan done              Mark queue planning complete (requires queue_plan)
  issues plan show              Print queue record status and plan for this run
  issues finish <number>        Mark issue goal complete and remove worktree
  review init [repo_path]       Initialize local review findings file
  review add <path> <line> <severity> <body> [repo_path]  Add local finding
  review list [repo_path]       List local findings as JSON (auto-inits)
  review resolve <id> [repo_path]  Mark local finding resolved
  review pending [repo_path]    Check unresolved local findings (exit 0 = clean)
  review iterate [repo_path]      Increment review iteration counter (no cap; loop until clean)
EOF
  return 0
}

# Unattended runs must never wait on a credential or host-key prompt.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -oBatchMode=yes}"

# Portable timeout (GNU timeout, Homebrew gtimeout, or a perl alarm fallback).
# Usage: goal_timeout <seconds> <command...>; 0 disables. Exit 124 on timeout.
goal_timeout() {
  local secs="$1"; shift
  if [ "$secs" = 0 ] || [ -z "$secs" ]; then "$@"; return; fi
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; return; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"; return; fi
  command -v perl >/dev/null 2>&1 || { "$@"; return; }
  perl -e '
    my $t = shift; my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV or exit 127; }
    $SIG{ALRM} = sub { kill "TERM", -$pid; select(undef, undef, undef, 2); kill "KILL", -$pid; waitpid($pid, 0); exit 124; };
    alarm $t; waitpid($pid, 0);
    exit(($? & 127) ? 128 + ($? & 127) : ($? >> 8));
  ' "$secs" "$@"
}

require_cmd() {
  local dependency
  for dependency in "$@"; do
    command -v "$dependency" >/dev/null 2>&1 || { err "Missing required command: $dependency"; return 1; }
  done
}

cd "$PROJECT_ROOT"

# --- Config Helpers ---

config_read() {
  local field="$1"
  if [ -f "$CONFIG_FILE" ]; then
    jq -r --arg f "$field" '.[$f] // empty' "$CONFIG_FILE" 2>/dev/null || true
  fi
}

# Install-time workflow mode written by init.sh --lite|--full (missing file = full).
# lite: Planner -> Builder/Builder Expert (+ Researcher); no Reviewer or Visual Reviewer.
workflow_mode() {
  local mode=""
  if [ -f "$WORKFLOW_FILE" ]; then
    mode="$(jq -r '.mode // empty' "$WORKFLOW_FILE" 2>/dev/null || true)"
  fi
  case "$mode" in
    lite) echo lite ;;
    *) echo full ;;
  esac
}

workflow_role_allowed() {
  case "$1" in
    reviewer|visual-reviewer) [ "$(workflow_mode)" != lite ] ;;
    *) return 0 ;;
  esac
}

get_repos() {
  local repos
  repos=$(config_read repos 2>/dev/null || true)
  if [ -z "$repos" ] || [ "$repos" = "null" ]; then
    echo "."
  else
    echo "$repos" | jq -r '.[]'
  fi
}


is_multi_repo() {
  local repos
  repos=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].repos // [] | length' "$STATE_FILE" 2>/dev/null || echo "0")
  [ "$repos" -gt 1 ] && return 0 || return 1
}

get_state_pr_number() {
  local repo_path="${1:-${GOAL_REPO:-.}}"
  if [ -z "$repo_path" ] || [ "$repo_path" = "." ]; then
    jq -r --argjson idx "$GOAL_IDX" '.[$idx].pr_number // null' "$STATE_FILE"
  else
    jq -r --argjson idx "$GOAL_IDX" --arg r "$repo_path" '.[$idx].repos[]? | select(.path == $r) | .pr_number' "$STATE_FILE"
  fi
}

get_state_pr_url() {
  local repo_path="${1:-${GOAL_REPO:-.}}"
  if [ -z "$repo_path" ] || [ "$repo_path" = "." ]; then
    jq -r --argjson idx "$GOAL_IDX" '.[$idx].pr_url // ""' "$STATE_FILE"
  else
    jq -r --argjson idx "$GOAL_IDX" --arg r "$repo_path" '.[$idx].repos[]? | select(.path == $r) | .pr_url // ""' "$STATE_FILE"
  fi
}

# Cap unattended rate-limit sleeps in forge.sh (seconds).
FORGE_MAX_WAIT="$(config_read forge_max_wait)"; FORGE_MAX_WAIT="${FORGE_MAX_WAIT:-120}"
export FORGE_MAX_WAIT

# --- Platform Detection ---

detect_platform() {
  local remote_url
  remote_url=$(git remote get-url origin 2>/dev/null || true)
  case "$remote_url" in
    *gitlab* | *@gitlab.*) echo "gitlab" ;;
    *github* | *@github.*) echo "github" ;;
    *) echo "unknown" ;;
  esac
}

platform="${GOAL_PLATFORM:-$(config_read platform)}"
[ -z "$platform" ] && platform="$(detect_platform)"
case "$platform" in
  github|gitlab) ;;
  *)
    case "${1:-}" in
      help|--help|-h|doctor|models|config|context|selfcheck|codex|complexity|issues|reset|run-id|forge) ;;
      harness)
        # Hooks must degrade quietly when the project is not configured yet.
        case "${2:-}" in
          hook) echo '{"continue":true}'; exit 0 ;;
          stop-check) exit 0 ;;
          *) err "Cannot detect platform. Run '/init-goal' or set GOAL_PLATFORM=github|gitlab"; exit 1 ;;
        esac ;;
      *) err "Cannot detect platform. Run '/init-goal' or set GOAL_PLATFORM=github|gitlab"; exit 1 ;;
    esac
    ;;
esac

require_vcs_cli() {
  case "$platform" in
    github) require_cmd gh ;;
    gitlab) require_cmd glab ;;
  esac
}

# --- Goal index (GOAL_ISSUE selects entry; default -1 = active goal) ---




# --- State Helpers ---

state_lock_acquire() {
  local max_attempts="${1:-100}"
  local stale_secs="${2:-30}"
  local attempt=0
  local lock_mtime now lock_age lock_pid
  mkdir -p "$(dirname "$STATE_LOCK_DIR")"
  while ! mkdir "$STATE_LOCK_DIR" 2>/dev/null; do
    attempt=$((attempt + 1))
    if [ -d "$STATE_LOCK_DIR" ]; then
      lock_mtime="$(stat -f %m "$STATE_LOCK_DIR" 2>/dev/null || true)"
      if [ -z "$lock_mtime" ]; then
        lock_mtime="$(stat -c %Y "$STATE_LOCK_DIR" 2>/dev/null || true)"
      fi
      now="$(date +%s)"
      if [ -n "$lock_mtime" ] && [ "$lock_mtime" -gt 0 ] 2>/dev/null; then
        lock_age=$((now - lock_mtime))
      else
        lock_age=0
      fi
      lock_pid="$(cat "$STATE_LOCK_DIR/pid" 2>/dev/null || true)"
      # Break only when lock is old AND holder is gone (or pid unknown)
      if [ "$lock_age" -ge "$stale_secs" ]; then
        if [ -z "$lock_pid" ] || ! kill -0 "$lock_pid" 2>/dev/null; then
          warn "Breaking stale state lock (age=${lock_age}s pid=${lock_pid:-none})"
          rm -rf "$STATE_LOCK_DIR"
          continue
        fi
      fi
    fi
    if [ "$attempt" -ge "$max_attempts" ]; then
      err "Could not acquire state lock after $max_attempts attempts"
      return 1
    fi
    sleep 0.05
  done
  printf '%s\n' "$$" > "$STATE_LOCK_DIR/pid" 2>/dev/null || true
  return 0
}

state_lock_release() {
  rm -rf "$STATE_LOCK_DIR"
}

# Run jq write under lock: state_mutate [jq args...]  (STATE_FILE is the input)


GOAL_IDX="-1"

state_active() {
  state_ensure_array
  jq -r --argjson idx "$GOAL_IDX" '.[$idx]' "$STATE_FILE"
}

state_update() {
  local field="$1" value="$2"
  state_mutate --argjson idx "$GOAL_IDX" --arg v "$value" ".[\$idx].$field = \$v"
}

require_active_goal() {
  require_cmd jq
  [ ! -f "$STATE_FILE" ] && { err "No state found — run 'start' first"; exit 1; }
  state_ensure_array
  jq -e --argjson idx "$GOAL_IDX" 'type == "array" and (.[$idx] | type) == "object"' "$STATE_FILE" >/dev/null || { goal_error assignment "No active goal exists"; return 1; }
}

is_queue_record() {
  [ -f "$STATE_FILE" ] || return 1
  jq -e --argjson idx "$GOAL_IDX" '.[$idx].kind == "queue"' "$STATE_FILE" >/dev/null 2>&1
}

# Issue/branch work commands must not run against a queue planning record.
require_work_goal() {
  require_active_goal || return 1
  refresh_goal_idx || return 1
  if is_queue_record; then
    goal_error assignment "Queue record selected; this command needs an issue/work goal" \
      "Clear GOAL_ID of the queue record and set GOAL_ISSUE (and GOAL_RUN_ID) for an issue goal"
    return 1
  fi
}

pr_number_active() {
  require_active_goal
  local repo_path="${1:-${GOAL_REPO:-.}}"
  local pr_number

  if [ -n "$repo_path" ] && { [ "$repo_path" != . ] || [ "$(jq -r --argjson idx "$GOAL_IDX" '(.[$idx].repos // []) | length' "$STATE_FILE")" -gt 0 ]; }; then
    pr_number=$(jq -r --argjson idx "$GOAL_IDX" --arg r "$repo_path" '.[$idx].repos[]? | select(.path == $r) | .pr_number' "$STATE_FILE")
    if [ "$pr_number" = "null" ] || [ -z "$pr_number" ]; then
      err "No PR/MR yet for $repo_path — run 'goal-git.sh pr' first"
      exit 1
    fi
  else
    pr_number=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].pr_number' "$STATE_FILE")
    if [ "$pr_number" = "null" ] || [ -z "$pr_number" ]; then
      err "No PR/MR yet — run 'goal-git.sh pr' first"
      exit 1
    fi
  fi

  [[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || { goal_error delivery "Recorded PR/MR number is invalid"; return 1; }
  echo "$pr_number"
}

github_owner_repo() {
  forge_target "${1:-$PROJECT_ROOT}" || return
  printf '%s %s\n' "${FORGE_TARGET_PATH%%/*}" "${FORGE_TARGET_PATH#*/}"
}

gitlab_project_path() {
  forge_target "${1:-$PROJECT_ROOT}" || return
  printf '%s %s\n' "$FORGE_TARGET_PATH" "$FORGE_TARGET_ENCODED"
}

# --- Commands ---

detect_base() {
  local configured base
  configured=$(config_read target_branch)
  if [ -n "$configured" ]; then printf '%s\n' "$configured"; return; fi
  base=$(git -C "$PROJECT_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD) || {
    goal_error configuration "Set target_branch explicitly; origin/HEAD is unavailable"; return 1;
  }
  printf '%s\n' "${base#origin/}"
}

slugify() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g' | sed 's/--*/-/g' \
    | sed 's/^-//;s/-$//' | head -c 50 | sed 's/-$//'
}

normalize_ticket() {
  echo "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//'
}

normalize_task_type() {
  local raw
  raw=$(echo "${1:-feat}" | tr '[:upper:]' '[:lower:]')
  case "$raw" in
    bug|bugfix|fix|defect) echo bug ;;
    feat|feature) echo feat ;;
    chore|refactor|docs|test|perf) echo "$raw" ;;
    *) echo feat ;;
  esac
}

# Path for a task worktree, namespaced by the goal/issue branch so parallel
# issues cannot collide on harness IDs like t1.
task_worktree_rel() {
  local slug="$1" goal_branch goal_slug
  require_active_goal
  refresh_goal_idx
  goal_branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch // empty' "$STATE_FILE")
  goal_slug="$(slugify "${goal_branch:-goal}")"
  echo ".worktrees/${goal_slug}--$(slugify "$slug")"
}

worktree_path() {
  # Absolute path for a task slug (namespaced under the active goal branch).
  echo "$PROJECT_ROOT/$(task_worktree_rel "$1")"
}

task_branch_name() {
  local goal_branch slug
  goal_branch="$1"
  slug="$2"
  echo "${goal_branch}--${slug}"
}


cmd_worktree_sync() {
  worktree_install_excludes || return
  if [ -n "${1:-}" ]; then
    sync_worktree_config "$1"
    return
  fi
  require_cmd git
  local line wt_path
  while IFS= read -r line; do
    case "$line" in
      'worktree '*)
        wt_path="${line#worktree }"
        [ "$wt_path" = "$PROJECT_ROOT" ] && continue
        sync_worktree_config "$wt_path" || return
        ;;
    esac
  done < <(git worktree list --porcelain)
}

cmd_start() {
  require_cmd git jq
  local goal="${1:-}" ticket="${2:-}" task_type="${3:-}"
  [ -z "$goal" ] && { err "start requires a goal description"; exit 1; }

  local source_file="" positional=0 parallel=false
  shift || true
  ticket=""; task_type=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --source-file) [ $# -ge 2 ] || return 1; source_file="$2"; shift 2 ;;
      --parallel) parallel=true; shift ;;
      --*) goal_error usage "Unknown start argument: $1"; return 1 ;;
      *)
        case "$positional" in
          0) ticket="$1" ;;
          1) task_type="$1" ;;
          *) goal_error usage "Too many start arguments"; return 1 ;;
        esac
        positional=$((positional + 1)); shift ;;
    esac
  done
  state_ensure_array

  if [ -f "$STATE_FILE" ]; then
    local old_status old_kind
    old_status=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].status // "unknown"' "$STATE_FILE" 2>/dev/null || echo "unknown")
    old_kind=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].kind // empty' "$STATE_FILE" 2>/dev/null || true)
    if [ "${GOAL_SUPPRESS_IN_PROGRESS_WARN:-}" != "1" ] && [ "$old_kind" != "queue" ] && [ "$old_status" = "in_progress" ]; then
      warn "A goal is already in progress. Starting a new goal will append to history. Use 'continue' to extend the existing goal instead."
    fi
  fi

  local base branch goal_source ticket_key="" type_slug delivery_mode strategy
  base=$(detect_base)
  goal_source="${GOAL_SOURCE_OVERRIDE:-$(config_read goal_source)}"
  strategy="$(markdown_pr_strategy_effective)"
  delivery_mode="single"

  if [ "$parallel" = true ]; then
    # One delivery group (branch, worktree, harness, PR) per task, for every tracker.
    case "$goal_source" in
      markdown|jira|linear) ;;
      *) goal_error usage "start --parallel supports markdown, jira and linear sources (got ${goal_source:-prompt})" \
           "Set GOAL_SOURCE_OVERRIDE to the source of the tasks; for forge issues use issues plan begin"; return 1 ;;
    esac
    [ -n "$source_file" ] || { goal_error usage "start --parallel requires --source-file with every picked task"; return 1; }
    [ "$(get_repos | grep -c .)" -le 1 ] || { goal_error usage "start --parallel supports a single repository only"; return 1; }
    strategy="task"
    delivery_mode="multi-pr"
    branch=""
  elif [ "$goal_source" = "jira" ] || [ "$goal_source" = "linear" ]; then
    if [ -z "$ticket" ]; then
      ticket="$(config_read "${goal_source}_ticket")"
    fi
    if [ -z "$ticket" ]; then
      err "$goal_source goal_source requires a ticket key — pass start <goal> <ticket> [task_type] or set ${goal_source}_ticket via /init-goal"
      exit 1
    fi
    ticket_key="$(normalize_ticket "$ticket")"
    type_slug="$(normalize_task_type "$task_type")"
    branch="${type_slug}/${ticket_key}-$(slugify "$goal")"
  elif [ "$goal_source" = "markdown" ] && { [ "$strategy" = "auto" ] || [ "$strategy" = "task" ]; }; then
    delivery_mode="multi-pr"
    branch=""
  else
    branch="goal/$(slugify "$goal")"
  fi

  log "Platform: $platform"
  log "Base: $base"
  if [ "$delivery_mode" = "multi-pr" ]; then
    log "Multi-PR: no aggregation branch (strategy=$strategy)"
  else
    log "Branch: $branch"
  fi

  goal_source="${goal_source:-prompt}"
  local snapshot reference=""
  case "$goal_source" in
    markdown) reference="$(config_read goal_file)"; [ -n "$reference" ] || reference="$(config_read markdown_file)" ;;
    jira|linear) reference="$ticket_key" ;;
    prompting|prompt) goal_source=prompt ;;
    *) goal_error source "Unsupported start source: $goal_source"; return 1 ;;
  esac
  snapshot=$(source_snapshot "$goal_source" "$goal" "$goal" "$reference" "$source_file") || return
  local repos_json="[]"
  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    local rd
    rd="$PROJECT_ROOT"; [ "$repo" = . ] || rd="$PROJECT_ROOT/$repo"
    log "Preparing repo: $repo"
    delivery_clean "$rd" || return
    git -C "$rd" fetch origin "refs/heads/$base:refs/remotes/origin/$base" >&2 || return
    if [ "$delivery_mode" != "multi-pr" ]; then
      git -C "$rd" checkout -b "$branch" "origin/$base" >&2 || return
      context_assert_branch "$rd" "$branch" || return
    fi
    repos_json=$(echo "$repos_json" | jq --arg path "$repo" '. + [{"path": $path, "pr_number": null, "pr_url": ""}]')
  done < <(get_repos)

  local user_task_type=""
  if [ -n "$task_type" ] && [ "$goal_source" = "markdown" ]; then
    user_task_type="$(canonical_delivery_task_type "$task_type")" || exit 1
  fi

  local new_goal
  local repo_count
  repo_count=$(echo "$repos_json" | jq 'length')

  new_goal=$(jq -n \
    --arg id "goal-$(python3 -c 'import uuid; print(uuid.uuid4())')" \
    --argjson snapshot "$snapshot" \
    --arg goal "$goal" \
    --arg branch "$branch" \
    --arg base "$base" \
    --arg source "$goal_source" \
    --arg platform "$platform" \
    --arg mode "$delivery_mode" \
    --arg strategy "$strategy" \
    --arg user_tt "$user_task_type" \
    --argjson repos "$repos_json" \
    --arg agent_platform "$AGENT_PLATFORM" \
    '{
      id: $id, platform:$platform, agent_platform:$agent_platform, source: $snapshot, goal: $goal,
      branch: $branch,
      base_branch: $base,
      pr_number: null,
      pr_url: "",
      status: "in_progress",
      goal_source: $source,
      delivery_mode: $mode,
      markdown_pr_strategy: $strategy,
      user_task_type: (if $user_tt == "" then null else $user_tt end),
      delivery_groups: [],
      active_group_id: null,
      repos: $repos
    }')

  state_append_goal "$new_goal" || return
  worktree_install_excludes || true
  log "Goal #$(jq 'length' "$STATE_FILE") started ($repo_count repos, delivery_mode=$delivery_mode)"
}

cmd_commit() {
  require_work_goal || return 1
  local msg="${1:-chore: automated changes}" wd
  wd=$(repo_dir "${GOAL_REPO:-.}") || return
  context_assert_branch "$wd" || return
  git -C "$wd" diff --cached --quiet && {
    goal_error empty_commit "Nothing staged" \
      "Run goal-git.sh stage <files> for the intended paths (see goal-git.sh status), then commit again; if the work is already committed, continue with verify/analyze"; return 1;
  }
  if ! git -C "$wd" commit -m "$msg" </dev/null >&2; then
    goal_error commit_hook_failed "git commit failed (pre-commit/commit-msg hook, signing, or identity)" \
      "Read the hook output above, fix the reported files, restage them with stage <files>, and commit again; never bypass hooks with --no-verify"
    return 1
  fi
  harness_invalidate "implementation commit changed"
  log "Committed: $msg"
}

cmd_push() {
  require_active_goal; refresh_goal_idx
  local wd branch sha remote_sha
  wd=$(repo_dir "${GOAL_REPO:-.}") || return
  context_assert_branch "$wd" || return
  delivery_clean "$wd" || return
  branch=$(git -C "$wd" branch --show-current); sha=$(git -C "$wd" rev-parse HEAD)
  git -C "$wd" push -u origin "HEAD:refs/heads/$branch" >&2 || return
  remote_sha=$(git -C "$wd" ls-remote --heads origin "refs/heads/$branch" | awk '{print $1}')
  [ "$remote_sha" = "$sha" ] || { goal_error unpublished "Remote branch SHA differs after push"; return 1; }
  log "Pushed: $branch from $wd"
}



fetch_threads_json() {
  local pr_number="$1" repo_path="${2:-.}" wd repo
  wd=$(repo_dir "${repo_path:-.}") || return
  repo=$(delivery_repo "$wd") || return
  delivery_current_pr "$wd" "$pr_number" >/dev/null || return
  forge_threads "$platform" "$repo" "$pr_number"
}

cmd_threads() {
  local repo_path="${1:-${GOAL_REPO:-.}}"
  local pr_number
  pr_number="$(pr_number_active "$repo_path")"
  fetch_threads_json "$pr_number" "$repo_path"
}

cmd_pending() {
  require_cmd jq
  local repo_path="${1:-${GOAL_REPO:-.}}"
  local pr_number
  pr_number="$(pr_number_active "$repo_path")"
  local threads_json total unresolved
  threads_json="$(fetch_threads_json "$pr_number" "$repo_path")"
  total=$(echo "$threads_json" | jq 'length')
  unresolved=$(echo "$threads_json" | jq '[.[] | select(.resolved == false)] | length')

  echo "{\"total\": ${total:-0}, \"unresolved\": ${unresolved:-0}}"

  if [ "${unresolved:-0}" -gt 0 ]; then
    warn "$unresolved unresolved thread(s) remain — loop continues"
    exit 1
  fi

  log "No unresolved threads — PR/MR is clean"
  exit 0
}

cmd_comment() {
  local path="${1:-}" line="${2:-}" body="${3:-}" repo_path="${4:-${GOAL_REPO:-.}}" wd pn payload result meta branch base
  [ -n "$path" ] && [[ "$line" =~ ^[1-9][0-9]*$ ]] && [ -n "$body" ] || { goal_error usage "comment requires path, positive line, body"; return 1; }
  wd=$(repo_dir "${repo_path:-.}") || return
  forge_target "$wd" || return
  pn=$(pr_number_active "$repo_path") || return
  delivery_current_pr "$wd" "$pn" >/dev/null || return
  branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch' "$STATE_FILE")
  base=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].base_branch' "$STATE_FILE")
  payload=$(mktemp)
  if [ "$platform" = github ]; then
    meta=$(forge_pr_metadata "$platform" "$FORGE_TARGET_REPO" "$branch" "$base") || { rm -f "$payload"; return 1; }
    jq -n --arg body "$body" --arg path "$path" --arg sha "$(printf '%s' "$meta" | jq -r .sha)" --argjson line "$line" \
      '{body:$body,path:$path,commit_id:$sha,line:$line,side:"RIGHT"}' > "$payload"
    forge_run write gh api "$FORGE_API_PATH/pulls/$pn/comments" --hostname "$FORGE_API_HOST" --method POST --input "$payload" || { rm -f "$payload"; return 1; }
  else
    meta=$(forge_run read glab api "$FORGE_API_PATH/merge_requests/$pn/versions" --hostname "$FORGE_API_HOST" --method GET) || { rm -f "$payload"; return 1; }
    printf '%s' "$meta" | jq -e '.[0] | .base_commit_sha != null and .head_commit_sha != null' >/dev/null || { rm -f "$payload"; return 1; }
    jq -n --arg body "$body" --arg path "$path" --argjson line "$line" --argjson version "$(printf '%s' "$meta" | jq '.[0]')" \
      '{body:$body,position:{position_type:"text",base_sha:$version.base_commit_sha,head_sha:$version.head_commit_sha,start_sha:($version.start_commit_sha // $version.base_commit_sha),new_path:$path,new_line:$line}}' > "$payload"
    forge_run write glab api "$FORGE_API_PATH/merge_requests/$pn/discussions" --hostname "$FORGE_API_HOST" --method POST --input "$payload" || { rm -f "$payload"; return 1; }
  fi
  rm -f "$payload"
}

cmd_resolve() {
  local id="${1:-}" repo_path="${2:-${GOAL_REPO:-.}}" wd pn payload data threads
  [ -n "$id" ] || return 1
  wd=$(repo_dir "${repo_path:-.}") || return
  forge_target "$wd" || return
  pn=$(pr_number_active "$repo_path") || return
  threads=$(fetch_threads_json "$pn" "$repo_path") || return
  printf '%s' "$threads" | jq -e --arg id "$id" 'any(.[]; .id == $id)' >/dev/null || {
    goal_error assignment "Review thread does not belong to this assignment"; return 1;
  }
  payload=$(mktemp)
  if [ "$platform" = github ]; then
    jq -n --arg id "$id" '{query:"mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{isResolved}}}",variables:{id:$id}}' > "$payload"
    data=$(forge_run write gh api graphql --hostname "$FORGE_API_HOST" --method POST --input "$payload") || { rm -f "$payload"; return 1; }
    printf '%s' "$data" | jq -e '((.errors // []) | length) == 0 and .data.resolveReviewThread.thread.isResolved == true' >/dev/null || { rm -f "$payload"; return 1; }
  else
    printf '%s\n' '{"resolved":true}' > "$payload"
    forge_run write glab api "$FORGE_API_PATH/merge_requests/$pn/discussions/$id" --hostname "$FORGE_API_HOST" --method PUT --input "$payload" >/dev/null || { rm -f "$payload"; return 1; }
    data=$(forge_threads "$platform" "$FORGE_TARGET_REPO" "$pn") || { rm -f "$payload"; return 1; }
    printf '%s' "$data" | jq -e --arg id "$id" 'any(.[]; .id == $id and .resolved == true)' >/dev/null || { rm -f "$payload"; return 1; }
  fi
  rm -f "$payload"
}

cmd_continue() {
  require_cmd git jq
  [ ! -f "$STATE_FILE" ] && {
    goal_error assignment "No existing goal to continue" "Run goal-git.sh start <goal> (or issues start <n>) first"; return 1;
  }

  state_ensure_array
  local identifier="${1:-}" idx branch

  if [ -n "$identifier" ]; then
    # Goal id first, then exact branch, then branch text. A goal without a
    # branch (multi-PR Markdown, queue record) must not crash the lookup.
    idx=$(jq --arg id "$identifier" '
      (map(.id == $id) | index(true)) // (map((.branch // "") == $id) | index(true))
      // (map((.branch // "") | contains($id)) | index(true))' "$STATE_FILE")
    if [ "$idx" = "null" ]; then
      goal_error assignment "Goal not found: $identifier" "Run goal-git.sh list, then continue <goal-id|branch> (or export GOAL_ID)"
      return 1
    fi
  elif [ -z "${REQUESTED_GOAL_ID:-}${GOAL_ISSUE:-}" ]; then
    # No selector: resume the most recent unfinished goal of THIS platform.
    # Completed goals, queue records and other platforms' goals are skipped.
    idx=$(jq -r --arg me "$AGENT_PLATFORM" "$(goal_platform_program)"'
      to_entries | map(select(.value.status == "in_progress" and (.value.kind // "") != "queue"
        and ((.value | goal_platform) | (. == $me or . == "unknown")))) | last | .key // "null"' "$STATE_FILE")
    if [ "$idx" = "null" ]; then
      goal_error assignment "No in-progress $AGENT_PLATFORM goal to continue" \
        "Run goal-git.sh list; reopen a finished goal explicitly with continue <goal-id|branch>, or start a new goal"
      return 1
    fi
  fi

  if [ -n "${idx:-}" ]; then
    GOAL_ID=$(jq -r --argjson idx "$idx" '.[$idx].id' "$STATE_FILE")
    GOAL_ISSUE=""; GOAL_RUN_ID=""; GOAL_ISSUE_REPO=""
    refresh_goal_idx
    state_mutate --argjson idx "$idx" '.[:$idx] + .[($idx+1):] + [.[$idx]]'
    refresh_goal_idx
    branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch // "(no aggregation branch)"' "$STATE_FILE")
    log "Switched to goal on branch: $branch"
  fi

  state_mutate --argjson idx "$GOAL_IDX" '.[$idx].status = "in_progress"'
  if jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness != null' "$STATE_FILE" >/dev/null 2>&1; then
    delegation_stale_report || true
  fi

  local delivery_mode
  delivery_mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // "single"' "$STATE_FILE")"
  branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch // empty' "$STATE_FILE")
  if [ "$delivery_mode" = "multi-pr" ]; then
    log "Continuing multi-PR goal (no aggregation checkout)"
    log "Goal: $(jq -r --argjson idx "$GOAL_IDX" '.[$idx].goal' "$STATE_FILE")"
    cmd_groups_list
    return 0
  fi
  if [ -n "$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].worktree // empty' "$STATE_FILE")" ]; then
    local wd
    wd="$(goal_workdir)"
    log "Continuing issue in its existing worktree: $wd"
    return 0
  fi
  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    local rd
    rd=$(repo_dir "$repo")
    [ -z "$branch" ] || git -C "$rd" checkout "$branch" >&2 || return
    context_assert_branch "$rd" "$branch" || return
  done < <(get_repos)
  log "Continuing on branch: $branch"
  log "Goal: $(jq -r --argjson idx "$GOAL_IDX" '.[$idx].goal' "$STATE_FILE")"
}

cmd_stage() {
  require_active_goal; refresh_goal_idx
  [ $# -gt 0 ] || { goal_error usage "add requires file paths"; return 1; }
  local wd; wd=$(repo_dir "${GOAL_REPO:-.}") || return
  context_assert_branch "$wd" || return
  git -C "$wd" add -- "$@" >&2 || return
  harness_invalidate "working files changed"
}

cmd_list() {
  require_cmd jq
  if [ ! -f "$STATE_FILE" ]; then
    log "No goals yet. Run 'start' to create one."
    return
  fi
  state_ensure_array
  local count
  count=$(jq 'length' "$STATE_FILE")
  log "$count goal(s):"
  jq -r '
    length as $total |
    to_entries | .[] |
    "  \(.key + 1) [\(.value.status)] " +
    (if .key + 1 == $total then "* " else "  " end) +
    "\(.value.branch) — \(.value.goal)"
  ' "$STATE_FILE"
  echo ""
  log "* = active goal"
}

cmd_analyze() {
  require_cmd npx
  require_work_goal || return 1
  local wd gn_version gn_timeout gn_status=0 f
  local -a gn_docs=()
  wd="$(repo_dir "${GOAL_REPO:-.}")"
  implementation_fingerprint >/dev/null || return
  # Pinned gitnexus (config gitnexus_version) instead of @latest; bounded by analyze_timeout.
  gn_version="$(config_read gitnexus_version)"; gn_version="${gn_version:-1.6.9}"
  gn_timeout="$(config_read analyze_timeout)"; gn_timeout="${gn_timeout:-600}"
  cd "$wd" || { err "Cannot cd into goal workdir: $wd"; exit 1; }
  log "Running gitnexus analyze (gitnexus@$gn_version, timeout ${gn_timeout}s)…"
  local -a gn_cmd=(npx --yes "gitnexus@$gn_version" analyze)
  # gitnexus rewrites its block in tracked docs; a dirty tree would fail verify run.
  for f in AGENTS.md CLAUDE.md; do
    if git ls-files --error-unmatch "$f" >/dev/null 2>&1 && git diff --quiet HEAD -- "$f"; then gn_docs+=("$f"); fi
  done
  goal_timeout "$gn_timeout" "${gn_cmd[@]}" </dev/null || gn_status=$?
  if [ "${#gn_docs[@]}" -gt 0 ]; then git checkout -q HEAD -- "${gn_docs[@]}" || return; fi
  if [ "$gn_status" -ne 0 ]; then
    if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
      cmd_harness_gate ANALYSIS FAIL "gitnexus analyze failed" || true
    fi
    goal_error analyze "gitnexus analyze failed or timed out" \
      "Run goal-git.sh doctor --json (tools.gitnexus/npx), fix the cause or pin config gitnexus_version / raise analyze_timeout (config put), then re-run analyze"
    return 1
  fi
  log "Running rtk gain…"
  if ! goal_timeout 120 rtk gain </dev/null; then
    if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
      cmd_harness_gate ANALYSIS FAIL "rtk gain failed" || true
    fi
    goal_error analyze "rtk gain failed (is rtk installed?)" \
      "Run goal-git.sh doctor --json (tools.rtk); install or fix rtk, then re-run analyze"
    return 1
  fi
  if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
    HARNESS_GATE_SOURCE=analyze cmd_harness_gate ANALYSIS PASS
  fi
  log "Analyze complete"
}

# --- Figma Helpers ---

config_ensure_exists() {
  mkdir -p "$(dirname "$CONFIG_FILE")"
  if [ ! -f "$CONFIG_FILE" ]; then
    echo '{}' > "$CONFIG_FILE"
  fi
}

parse_figma_url() {
  local url="$1"
  if ! echo "$url" | grep -qE 'figma\.com/(design|file|board)/'; then
    err "Invalid Figma URL — must contain figma.com/design/, file/, or board/"
    return 1
  fi
  FIGMA_FILE_KEY="$(echo "$url" | grep -oE 'figma\.com/(design|file|board)/[^/?]+' | sed -E 's|.*/||' | head -1)"
  [ -z "$FIGMA_FILE_KEY" ] && { err "Could not parse file key from Figma URL"; return 1; }
  FIGMA_NODE_ID="$(echo "$url" | sed -nE 's/.*[?&]node-id=([^&]+).*/\1/p' | head -1)"
  if [ -n "$FIGMA_NODE_ID" ]; then
    FIGMA_NODE_ID="${FIGMA_NODE_ID//-/:}"
  fi
}

merge_figma_mcp() {
  local enabled="${1:-true}"
  if [ "$AGENT_PLATFORM" = "cursor" ] || [ "$AGENT_PLATFORM" = "claude" ]; then
    require_cmd jq
    local mcp_json="$MCP_JSON"
    local figma_block
    figma_block=$(jq -n --arg key '${FIGMA_API_KEY}' '{
      command: "npx",
      args: ["-y", "figma-developer-mcp", "--stdio"],
      env: {FIGMA_API_KEY: $key}
    }')
    if [ "$enabled" != "true" ]; then
      if [ -f "$mcp_json" ]; then
        jq 'if .mcpServers.figma then del(.mcpServers.figma) else . end' \
          "$mcp_json" > "$mcp_json.tmp" && mv "$mcp_json.tmp" "$mcp_json"
      fi
      return
    fi
    mkdir -p "$(dirname "$mcp_json")"
    if [ -f "$mcp_json" ]; then
      jq --argjson figma "$figma_block" \
        '.mcpServers = ((.mcpServers // {}) * {figma: $figma})' \
        "$mcp_json" > "$mcp_json.tmp" && mv "$mcp_json.tmp" "$mcp_json"
    else
      jq -n --argjson figma "$figma_block" \
        '{mcpServers: {figma: $figma}}' \
        > "$mcp_json"
    fi
    return
  fi

  local config_toml="$CODEX_TOML"
  local start="# >>> goal-loop figma >>>"
  local end="# <<< goal-loop figma <<<"
  mkdir -p "$(dirname "$config_toml")"
  if [ ! -f "$config_toml" ]; then
    cat > "$config_toml" <<'TOML'
[agents]
enabled = true
max_depth = 1
max_concurrent_threads_per_session = 8

[sandbox_workspace_write]
network_access = true
TOML
  fi

  local tmp_block
  tmp_block=$(mktemp)
  if [ "$enabled" = "true" ]; then
    cat > "$tmp_block" <<'TOML'
# >>> goal-loop figma >>>
[mcp_servers.figma]
command = "npx"
args = ["-y", "figma-developer-mcp", "--stdio"]

[mcp_servers.figma.env]
FIGMA_API_KEY = "${FIGMA_API_KEY}"
# <<< goal-loop figma <<<
TOML
  else
    cat > "$tmp_block" <<'TOML'
# >>> goal-loop figma >>>
# managed by goal-git.sh figma setup
# <<< goal-loop figma <<<
TOML
  fi

  if grep -qF "$start" "$config_toml"; then
    awk -v start="$start" -v end="$end" -v blockfile="$tmp_block" '
      BEGIN { skip=0 }
      $0 == start {
        while ((getline line < blockfile) > 0) print line
        close(blockfile)
        skip=1
        next
      }
      $0 == end { skip=0; next }
      skip==0 { print }
    ' "$config_toml" > "$config_toml.tmp" && mv "$config_toml.tmp" "$config_toml"
  else
    printf '
' >> "$config_toml"
    cat "$tmp_block" >> "$config_toml"
  fi
  rm -f "$tmp_block"
}

cmd_figma_setup() {
  require_cmd jq
  local token="${1:-}"
  [ -z "$token" ] && { err "figma setup requires <token>"; exit 1; }

  mkdir -p "$(dirname "$FIGMA_ENV_FILE")"
  printf 'FIGMA_API_KEY=%s\n' "$token" > "$FIGMA_ENV_FILE"
  chmod 600 "$FIGMA_ENV_FILE"

  merge_figma_mcp true
  config_ensure_exists
  jq '.figma_enabled = true' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"

  log "Figma PAT saved to $FIGMA_ENV_FILE"
  if [ "$AGENT_PLATFORM" = "claude" ]; then
    log "Figma MCP enabled in $MCP_JSON (mcpServers.figma)"
    warn "Load secrets before Claude Code: set -a && source $AGENT_CONFIG_DIR/figma.env && set +a && claude"
    warn "Or use: $AGENT_CONFIG_DIR/scripts/run-claude.sh (approve the project MCP server on first launch)"
  elif [ "$AGENT_PLATFORM" = "cursor" ]; then
    log "Figma MCP enabled in $MCP_JSON"
    warn "Load secrets before Cursor: set -a && source $AGENT_CONFIG_DIR/figma.env && set +a && cursor-agent"
    warn "Or use: $AGENT_CONFIG_DIR/scripts/run-cursor.sh"
  else
    log "Figma MCP enabled in $CODEX_TOML"
    warn "Load secrets before Codex: set -a && source $AGENT_CONFIG_DIR/figma.env && set +a && codex"
    warn "Or use: $AGENT_CONFIG_DIR/scripts/run-codex.sh"
  fi
}

cmd_figma_design_set() {
  require_cmd jq
  local url="${1:-}"
  [ -z "$url" ] && { err "figma design set requires <url>"; exit 1; }

  config_ensure_exists
  local figma_enabled
  figma_enabled=$(jq -r '.figma_enabled // false' "$CONFIG_FILE")
  if [ "$figma_enabled" != "true" ]; then
    err "Figma not enabled — run 'figma setup <token>' first"
    exit 1
  fi

  parse_figma_url "$url" || exit 1

  jq \
    --arg url "$url" \
    --arg file_key "$FIGMA_FILE_KEY" \
    --arg node_id "${FIGMA_NODE_ID:-}" \
    '.figma_design_url = $url
     | .figma_file_key = $file_key
     | if ($node_id | length) > 0 then .figma_node_id = $node_id else del(.figma_node_id) end' \
    "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"

  log "Figma design link saved"
  log "  URL: $url"
  log "  file_key: $FIGMA_FILE_KEY"
  [ -n "${FIGMA_NODE_ID:-}" ] && log "  node_id: $FIGMA_NODE_ID"
}

cmd_figma_disable() {
  require_cmd jq
  config_ensure_exists
  jq '.figma_enabled = false
      | del(.figma_design_url, .figma_file_key, .figma_node_id)' \
    "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"

  merge_figma_mcp false

  if [ -f "$FIGMA_ENV_FILE" ]; then
    rm -f "$FIGMA_ENV_FILE"
    log "Removed $FIGMA_ENV_FILE"
  fi

  log "Figma integration disabled"
}

cmd_figma_status() {
  require_cmd jq
  log "Figma status:"
  if [ -f "$CONFIG_FILE" ]; then
    jq '{
      figma_enabled: (.figma_enabled // false),
      figma_design_url: (.figma_design_url // null),
      figma_file_key: (.figma_file_key // null),
      figma_node_id: (.figma_node_id // null)
    }' "$CONFIG_FILE"
  else
    warn "  No goal-config.json"
  fi
  if [ -f "$FIGMA_ENV_FILE" ]; then
    log "  figma.env: present ($FIGMA_ENV_FILE)"
  else
    warn "  figma.env: missing"
  fi
  if [ "$AGENT_PLATFORM" = "cursor" ] || [ "$AGENT_PLATFORM" = "claude" ]; then
    local mcp_label="${MCP_JSON#"$PROJECT_ROOT"/}"
    if [ -f "$MCP_JSON" ] && jq -e '.mcpServers.figma' "$MCP_JSON" >/dev/null 2>&1; then
      log "  $mcp_label mcpServers.figma: configured"
    else
      warn "  $mcp_label mcpServers.figma: not configured"
    fi
  else
    if [ -f "$CODEX_TOML" ] && grep -q '^\[mcp_servers.figma\]' "$CODEX_TOML"; then
      log "  $AGENT_CONFIG_DIR/config.toml [mcp_servers.figma]: configured"
    else
      warn "  $AGENT_CONFIG_DIR/config.toml [mcp_servers.figma]: not configured"
    fi
  fi
}

cmd_config_set() {
  require_cmd jq
  local source="${1:-}" target="${2:-}" plat="${3:-}" concurrency="${4:-1}" auto_merge="${5:-false}" review_mode="${6:-inline}" review_max_iterations="${7:-0}"
  local max_rework="${8:-3}" max_escalations="${9:-2}" max_verify_retries="${10:-3}" visual_mode="${11:-auto}"

  [ -z "$source" ] || [ -z "$target" ] || [ -z "$plat" ] && {
    err "config set requires: <goal_source> <target_branch> <platform> [concurrency] [auto_merge] [review_mode] [review_max_iterations] [max_rework] [max_escalations] [max_verify_retries] [visual_mode]"
    exit 1
  }

  case "$source" in
    jira|linear|markdown|prompt|issues) ;;
    *) err "goal_source must be: jira, linear, markdown, prompt, or issues"; exit 1 ;;
  esac

  case "$plat" in
    github|gitlab) ;;
    *) err "platform must be: github or gitlab"; exit 1 ;;
  esac

  if ! [[ "$concurrency" =~ ^[0-9]+$ ]] || [ "$concurrency" -lt 1 ]; then
    err "concurrency must be a positive integer (1 = sequential only)"
    exit 1
  fi

  case "$auto_merge" in
    true|false) ;;
    *) err "auto_merge must be true or false"; exit 1 ;;
  esac

  case "$review_mode" in
    inline|local) ;;
    *) err "review_mode must be: inline or local"; exit 1 ;;
  esac

  if ! [[ "$review_max_iterations" =~ ^[0-9]+$ ]]; then
    err "review_max_iterations must be a non-negative integer (0 = unlimited, loop until pending is clean)"
    exit 1
  fi

  for pair in "max_rework:$max_rework" "max_escalations:$max_escalations" "max_verify_retries:$max_verify_retries"; do
    local k="${pair%%:*}" v="${pair#*:}"
    if ! [[ "$v" =~ ^[0-9]+$ ]] || [ "$v" -lt 1 ]; then
      err "$k must be a positive integer"
      exit 1
    fi
  done

  case "$visual_mode" in
    auto|always|never) ;;
    *) err "visual_mode must be: auto, always, or never"; exit 1 ;;
  esac

  local auto_merge_json
  auto_merge_json=$( [ "$auto_merge" = "true" ] && echo true || echo false )

  mkdir -p "$(dirname "$CONFIG_FILE")"
  if [ -f "$CONFIG_FILE" ]; then
    jq \
      --arg source "$source" \
      --arg target "$target" \
      --arg platform "$plat" \
      --arg review_mode "$review_mode" \
      --arg visual_mode "$visual_mode" \
      --argjson concurrency "$concurrency" \
      --argjson auto_merge "$auto_merge_json" \
      --argjson review_max_iterations "$review_max_iterations" \
      --argjson max_rework "$max_rework" \
      --argjson max_escalations "$max_escalations" \
      --argjson max_verify_retries "$max_verify_retries" \
      '.goal_source = $source
       | .target_branch = $target
       | .platform = $platform
       | .concurrency = $concurrency
       | .auto_merge = $auto_merge
       | .review_mode = $review_mode
       | .review_max_iterations = $review_max_iterations
       | .max_rework = $max_rework
       | .max_escalations = $max_escalations
       | .max_verify_retries = $max_verify_retries
       | .visual_mode = $visual_mode
       | del(.qa_mode)' \
      "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  else
    jq -n \
      --arg source "$source" \
      --arg target "$target" \
      --arg platform "$plat" \
      --arg review_mode "$review_mode" \
      --arg visual_mode "$visual_mode" \
      --argjson concurrency "$concurrency" \
      --argjson auto_merge "$auto_merge_json" \
      --argjson review_max_iterations "$review_max_iterations" \
      --argjson max_rework "$max_rework" \
      --argjson max_escalations "$max_escalations" \
      --argjson max_verify_retries "$max_verify_retries" \
      '{
        goal_source: $source,
        target_branch: $target,
        platform: $platform,
        concurrency: $concurrency,
        auto_merge: $auto_merge,
        review_mode: $review_mode,
        review_max_iterations: $review_max_iterations,
        max_rework: $max_rework,
        max_escalations: $max_escalations,
        max_verify_retries: $max_verify_retries,
        visual_mode: $visual_mode,
        figma_enabled: false
      }' \
      > "$CONFIG_FILE"
  fi

  log "Config written to $CONFIG_FILE"
  jq '
    .markdown_pr_strategy = (.markdown_pr_strategy // (if .goal_source == "markdown" then "auto" else "single" end))
    | .max_tasks_per_pr = (.max_tasks_per_pr // 3)
    | .max_files_per_pr = (.max_files_per_pr // 25)
    | .max_parallel_prs = (.max_parallel_prs // 2)
  ' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  jq . "$CONFIG_FILE"
}

cmd_config_get() {
  require_cmd jq
  if [ ! -f "$CONFIG_FILE" ]; then
    err "No goal config found — run '/init-goal' first"
    exit 1
  fi
  jq . "$CONFIG_FILE"
}

# Set one goal-config.json key. The value is parsed as JSON when valid
# (numbers, booleans, arrays), otherwise stored as a plain string.
cmd_config_put() {
  require_cmd jq
  local key="${1:-}" value="${2:-}"
  [[ "$key" =~ ^[a-z][a-z0-9_]{1,48}$ ]] && [ $# -ge 2 ] || {
    goal_error usage "config put requires <snake_case_key> <value>" "Example: goal-git.sh config put verify_cmd 'npm test' ; config put verify_timeout 1800"
    return 1
  }
  config_ensure_exists
  if printf '%s' "$value" | jq . >/dev/null 2>&1; then
    jq --arg k "$key" --argjson v "$value" '.[$k] = $v' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  else
    jq --arg k "$key" --arg v "$value" '.[$k] = $v' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  fi
  log "Config $key set"
}

cmd_state() {
  require_cmd jq
  [ ! -f "$STATE_FILE" ] && { err "No state found — run 'start' first"; exit 1; }
  state_ensure_array
  state_active
}

cmd_state_complete() {
  [ -z "${GOAL_GROUP:-}" ] || { goal_error assignment "Use groups complete for a group; clear GOAL_GROUP before completing the root"; return 1; }
  require_active_goal
  refresh_goal_idx
  groups_persist_active 2>/dev/null || true
  local mode incomplete
  mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // "single"' "$STATE_FILE")"
  if [ "$mode" = "multi-pr" ]; then
    incomplete="$(jq -r --argjson idx "$GOAL_IDX" '
      [.[$idx].delivery_groups[]? | select(.status != "merged" and .status != "completed" and .status != "cancelled") | .id] | join(",")
    ' "$STATE_FILE")"
    if [ -n "$incomplete" ]; then
      err "Root goal is not complete — unfinished groups: $incomplete"
      exit 1
    fi
    harness_event "main" "root_goal_completed" "all delivery groups merged/completed"
  else
    cmd_harness_done >/dev/null || return
    delivery_require_complete || return
  fi
  state_update status completed
  log "Goal marked completed"
}

cmd_merge() {
  [ -z "${GOAL_TASK:-}" ] || { goal_error assignment "Clear GOAL_TASK before merging delivery"; return 1; }
  require_cmd jq
  refresh_goal_idx
  local delivery_mode active_gid
  delivery_mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // "single"' "$STATE_FILE")"
  active_gid="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].active_group_id // empty' "$STATE_FILE")"
  if [ "$delivery_mode" = "multi-pr" ]; then
    if [ -z "$active_gid" ] || [ "$active_gid" = "null" ]; then
      err "Refusing aggregation merge for a multi-PR goal. Use: goal-git.sh groups merge <group-id>"
      exit 1
    fi
    cmd_groups_merge "$active_gid"
    return
  fi
  require_vcs_cli
  cmd_harness_done >/dev/null || return
  delivery_require_complete || return

  local repos
  repos=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].repos // []' "$STATE_FILE")

  if [ "$repos" = "[]" ] || [ "$repos" = "null" ]; then
    local pr_number pr_url
    pr_number="$(pr_number_active)"
    pr_url=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].pr_url // ""' "$STATE_FILE")
    merge_pr "$pr_number" "$pr_url"
    return
  fi

  local repo_count repo_idx
  repo_count=$(echo "$repos" | jq 'length')
  repo_idx=0

  while [ "$repo_idx" -lt "$repo_count" ]; do
    local repo_path repo_pr repo_url repos_dir
    repo_path=$(echo "$repos" | jq -r ".[$repo_idx].path")
    repo_pr=$(echo "$repos" | jq -r ".[$repo_idx].pr_number")
    repo_url=$(echo "$repos" | jq -r ".[$repo_idx].pr_url // \"\"")
    repos_dir=$(repo_dir "$repo_path") || return

    if [ "$repo_pr" = "null" ] || [ -z "$repo_pr" ]; then
      goal_error delivery "No validated PR for $repo_path"; return 1
    fi

    merge_pr_in_dir "$repos_dir" "$repo_pr" "$repo_url" || return
    repo_idx=$((repo_idx + 1))
  done
}

merge_pr() {
  local pr_number="$1" pr_url="$2"
  merge_pr_in_dir "$(goal_workdir)" "$pr_number" "$pr_url"
}

merge_pr_in_dir() {
  local wd="$1" pn="$2" url="$3" sha branch base repo meta key mode
  key="${wd#"$PROJECT_ROOT"/}"; [ "$wd" != "$PROJECT_ROOT" ] || key=.
  case "$key" in .worktrees/*) key=. ;; esac
  delivery_clean "$wd" || return
  context_assert_branch "$wd" || return
  sha=$(git -C "$wd" rev-parse HEAD)
  branch=$(git -C "$wd" branch --show-current)
  base=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].base_branch' "$STATE_FILE")
  repo=$(delivery_repo "$wd") || return
  meta=$(delivery_remote_request "$wd" "$pn") || return
  if ! delivery_merged_request_ok "$meta" "$pn" "$branch" "$base" "$sha"; then
  mode=$(config_read review_mode); mode="${mode:-inline}"
  if [ "$mode" = inline ]; then (cmd_pending "$key" >/dev/null) || return 1;
  elif [ "$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].harness.requirements.reviewer' "$STATE_FILE")" != false ]; then (cmd_review_pending "$key" >/dev/null) || return 1; fi
  meta=$(forge_pr_metadata "$platform" "$repo" "$branch" "$base") || return
  printf '%s' "$meta" | jq -e --argjson n "$pn" '.number == $n' >/dev/null || { goal_error stale_delivery "Recorded PR/MR identity differs from the current open request"; return 1; }
  delivery_validate_metadata "$meta" "$branch" "$base" "$sha" || return
  if [ "$platform" = github ]; then
    forge_require_flags gh 'pr merge' --repo --merge --match-head-commit || return
    forge_run write gh pr merge "$pn" --repo "$repo" --merge --match-head-commit "$sha" >&2 || return
  else
    forge_require_flags glab 'mr merge' --repo --sha --yes --auto-merge || return
    forge_run write glab mr merge "$pn" --repo "$repo" --sha "$sha" --yes --auto-merge=false >&2 || return
  fi
  meta=$(delivery_remote_request "$wd" "$pn") || return
  delivery_merged_request_ok "$meta" "$pn" "$branch" "$base" "$sha" || { goal_error merge_pending "PR/MR has not merged at the reviewed SHA; retain worktree"; return 1; }
  fi
  state_mutate --arg repo "$key" --argjson idx "$GOAL_IDX" --argjson n "$pn" '
    .[$idx].repos |= ((. // []) | map(if .path == $repo and .pr_number == $n then .delivery.merged = true else . end))
    | if $repo == "." and .[$idx].pr_number == $n then .[$idx].delivery.merged = true else . end
  ' || return
  log "Confirmed merged: $url"
}

cmd_status() {
  require_cmd git
  refresh_goal_idx
  local wd
  wd="$(goal_workdir)"
  (cd "$wd" && git status)
}

cmd_restore() {
  require_active_goal; refresh_goal_idx
  [ $# -gt 0 ] || { goal_error usage "restore requires file paths"; return 1; }
  local wd; wd=$(repo_dir "${GOAL_REPO:-.}") || return
  context_assert_branch "$wd" || return
  git -C "$wd" restore -- "$@" >&2 || return
  harness_invalidate "working files changed"
}

cmd_diff() {
  require_active_goal; refresh_goal_idx
  local wd base anchor
  wd=$(repo_dir "${1:-${GOAL_REPO:-.}}") || return
  context_assert_branch "$wd" || return
  base=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].base_branch' "$STATE_FILE")
  anchor=$(git -C "$wd" merge-base "origin/$base" HEAD) || return
  git -C "$wd" diff "$anchor" --
  git -C "$wd" ls-files --others --exclude-standard | sed 's/^/Untracked file: /' >&2
}

cmd_worktree_add() {
  require_cmd git jq
  local slug="${1:-}"
  [ -z "$slug" ] && { err "worktree add requires <task-slug|tN>"; exit 1; }

  # Preserve harness task IDs like t1 as the state key; slugify only the path segment.
  local key="$slug"
  if [[ "$slug" =~ ^t[0-9]+$ ]]; then
    key="$slug"
  else
    key="$(slugify "$slug")"
  fi
  require_active_goal
  refresh_goal_idx

  local delivery_mode
  delivery_mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // "single"' "$STATE_FILE")"
  if [ "$delivery_mode" = "multi-pr" ]; then
    err "Multi-PR goals use isolated group worktrees via: goal-git.sh groups start <group-id>"
    err "Do not create nested task worktrees or a goal/ aggregation branch."
    exit 1
  fi

  local goal_branch task_branch wt_path wt_rel
  goal_branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch' "$STATE_FILE")
  task_branch="$(task_branch_name "$goal_branch" "$key")"
  wt_rel="$(task_worktree_rel "$key")"
  wt_path="$PROJECT_ROOT/$wt_rel"

  mkdir -p "$WORKTREES_DIR"
  if [ -d "$wt_path" ]; then
    err "Worktree already exists: $wt_path"
    exit 1
  fi

  # Prefer branching from the goal/issue worktree HEAD when the goal lives there.
  local start_ref="$goal_branch" parent_wd
  parent_wd=$(GOAL_TASK= goal_workdir) || return
  if [ -n "$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].worktree // empty' "$STATE_FILE")" ]; then
    start_ref="$(git -C "$parent_wd" rev-parse HEAD)"
  fi

  git -C "$PROJECT_ROOT" worktree add -b "$task_branch" "$wt_path" "$start_ref" >&2 || return
  worktree_install_excludes || return
  state_mutate --argjson idx "$GOAL_IDX" --arg task "$key" --arg branch "$task_branch" --arg wt "$wt_rel" \
    '.[$idx].task_worktrees = ((.[$idx].task_worktrees // {}) + {($task): {branch:$branch,worktree:$wt}})' || return

  echo "$wt_path"
  log "Worktree created: $wt_path (branch: $task_branch, task=$key)"
}

cmd_worktree_list() {
  require_cmd git
  if [ -d "$WORKTREES_DIR" ]; then
    log "Task worktrees in $WORKTREES_DIR:"
    for d in "$WORKTREES_DIR"/*/; do
      [ -d "$d" ] || continue
      echo "  $(basename "$d") -> $d"
    done
  else
    log "No task worktrees yet"
  fi
  echo ""
  git worktree list
}

cmd_worktree_merge() {
  require_active_goal; refresh_goal_idx
  local slug="" abort=false wd wt branch key arg
  for arg in "$@"; do
    case "$arg" in
      --abort) abort=true ;;
      -*) goal_error usage "Unknown worktree merge argument: $arg"; return 1 ;;
      *) slug="$arg" ;;
    esac
  done
  wd=$(GOAL_TASK= goal_workdir) || return
  if [ "$abort" = true ]; then
    if git -C "$wd" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
      git -C "$wd" merge --abort >&2 || return
      log "Aborted the in-progress merge in $wd"
    else
      warn "No merge in progress in $wd"
    fi
    return 0
  fi
  [ -n "$slug" ] || { goal_error usage "worktree merge requires <task-slug|tN> [--abort]"; return 1; }
  if [[ "$slug" =~ ^t[0-9]+$ ]]; then key="$slug"; else key=$(slugify "$slug"); fi
  wt=$(worktree_path "$key")
  context_assert_branch "$wd" || return
  delivery_clean "$wd" || return
  delivery_clean "$wt" || return
  branch=$(git -C "$wt" branch --show-current)
  [ "$branch" = "$(task_branch_name "$(git -C "$wd" branch --show-current)" "$key")" ] || {
    goal_error assignment "Task worktree $key is not on its task branch" "Check out the task branch in $wt, commit the task's work there, then re-run worktree merge $key"; return 1;
  }
  if ! git -C "$wd" merge "$branch" -m "merge: $key" </dev/null >&2; then
    goal_error merge_conflict "Merging $branch into the goal branch conflicted" \
      "Resolve the conflicts in $wd (edit, stage <files>, commit) and re-run worktree merge $key, or run worktree merge $key --abort and rework the overlapping tasks"
    return 1
  fi
  harness_invalidate "task branch integrated"
  git -C "$PROJECT_ROOT" worktree remove "$wt" >&2 || return
  # The root checkout may still be on main while the goal lives in a worktree.
  git -C "$wd" merge-base --is-ancestor "$branch" HEAD || return
  git -C "$PROJECT_ROOT" branch -D "$branch" >&2 || return
  state_mutate --argjson idx "$GOAL_IDX" --arg task "$key" 'del(.[$idx].task_worktrees[$task])'
}

cmd_worktree_remove() {
  require_cmd git jq
  local slug="${1:-}" key
  [ -z "$slug" ] && { err "worktree remove requires <task-slug|tN>"; exit 1; }

  if [[ "$slug" =~ ^t[0-9]+$ ]]; then key="$slug"; else key="$(slugify "$slug")"; fi
  require_active_goal
  refresh_goal_idx

  local delivery_mode
  delivery_mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // "single"' "$STATE_FILE")"
  if [ "$delivery_mode" = "multi-pr" ]; then
    err "Multi-PR worktrees are removed only after merge or explicit cancellation."
    err "Use: goal-git.sh groups merge <group-id>  or  goal-git.sh groups cancel <group-id>"
    exit 1
  fi

  local goal_branch task_branch wt_path
  goal_branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch' "$STATE_FILE")
  task_branch="$(task_branch_name "$goal_branch" "$key")"
  wt_path="$(worktree_path "$key")"

  [ -d "$wt_path" ] || { err "Worktree not found: $wt_path"; exit 1; }

  delivery_clean "$wt_path" || return
  git -C "$PROJECT_ROOT" worktree remove "$wt_path" >&2 || return
  git -C "$PROJECT_ROOT" branch -d "$task_branch" >&2 || warn "Retained unmerged task branch $task_branch"
  state_mutate --argjson idx "$GOAL_IDX" --arg task "$key" 'del(.[$idx].task_worktrees[$task])'
  log "Removed worktree: $wt_path"
}

# --- Issue list / queue helpers ---

generate_run_id() {
  echo "run-$(date +%s)-$$"
}

issue_worktree_rel() {
  echo ".worktrees/issue-${1}"
}


task_type_from_issue_labels() {
  local labels_json="${1:-[]}"
  local label
  while IFS= read -r label; do
    [ -z "$label" ] && continue
    label=$(echo "$label" | tr '[:upper:]' '[:lower:]')
    case "$label" in
      bug|defect) echo bug; return ;;
      documentation|docs) echo docs; return ;;
      enhancement|feature|new-feature) echo feat; return ;;
      performance|perf) echo perf; return ;;
      chore|tech-debt|spike) echo chore; return ;;
      test) echo test; return ;;
      refactor) echo refactor; return ;;
    esac
  done < <(echo "$labels_json" | jq -r '.[]? | if type == "string" then . else .name // empty end')
  echo feat
}

normalize_issue_list() {
  local raw_json="$1"
  if ! printf '%s\n' "$raw_json" | jq -se 'length == 1 and (.[0] | type) == "array"' >/dev/null 2>&1; then
    err "Issue list command returned invalid JSON or a non-array response; check CLI warnings and authentication"
    return 1
  fi
  printf '%s\n' "$raw_json" | jq '[.[]? | {
    number: (.number // .iid),
    title: (.title // ""),
    body: (.body // .description // ""),
    labels: (.labels // []),
    url: (.url // .web_url // ""),
    created_at: (.createdAt // .created_at // "")
  }]'
}

fetch_issue_by_number() {
  local repo="$1" number="$2"
  case "$platform" in
    github)
      forge_run read gh issue view "$number" --repo "$repo" --json number,title,body,labels,url,createdAt
      ;;
    gitlab)
      forge_run read glab issue view "$number" --repo "$repo" --output json
      ;;
  esac
}

cmd_issues_list() {
  require_cmd jq
  local url="${1:-$(config_read issue_list_url)}"
  local limit="${2:-$(config_read issue_limit)}"
  [ -z "$limit" ] || [ "$limit" = "null" ] && limit="3"
  [ -z "$url" ] && { err "issues list requires <url> or issue_list_url in config"; exit 1; }

  [[ "$limit" =~ ^[0-9]+$ ]] && [ "$limit" -gt 0 ] && [ "$limit" -le 100 ] || { goal_error usage "Issue limit must be 1..100"; return 1; }
  parse_issue_list_url "$url" || exit 1
  platform="$ISSUE_LIST_PLATFORM"; require_vcs_cli

  local raw_json
  case "$ISSUE_LIST_PLATFORM" in
    github)
      local search="$ISSUE_LIST_QUERY"
      if [ -z "$search" ]; then
        search="is:issue is:open"
      fi
      if ! echo "$search" | grep -q 'sort:'; then
        search="${search} sort:created-asc"
      fi
      raw_json=$(forge_run read gh issue list --repo "$ISSUE_LIST_REPO" --state open --limit "$limit" \
        --search "$search" --json number,title,body,labels,url,createdAt)
      ;;
    gitlab)
      # Open issues are the default; deprecated --opened prints a warning on stdout.
      local glab_cmd=(forge_run read glab issue list --repo "$ISSUE_LIST_REPO" --per-page "$limit" --order created_at --sort asc --output json)
      if [ -n "$ISSUE_LIST_QUERY" ]; then
        glab_cmd+=(--label "$ISSUE_LIST_QUERY")
      fi
      local field value
      for field in search assignee_username author_username; do
        value=$(printf '%s' "$ISSUE_LIST_FILTERS" | jq -r --arg f "$field" '.[$f][0] // empty')
        [ -z "$value" ] || case "$field" in
          search) glab_cmd+=(--search "$value") ;;
          assignee_username) glab_cmd+=(--assignee "$value") ;;
          author_username) glab_cmd+=(--author "$value") ;;
        esac
      done
      raw_json=$("${glab_cmd[@]}")
      ;;
  esac

  normalize_issue_list "$raw_json"
}

cmd_issues_queue() {
  require_cmd jq
  [ ! -f "$STATE_FILE" ] && { echo "[]"; return; }
  state_ensure_array
  local run_id="${GOAL_RUN_ID:-}"
  if [ -z "$run_id" ]; then
    run_id=$(jq -r '[.[] | select(.run_id != null and (.kind // "") != "queue") | .run_id] | last // empty' "$STATE_FILE")
  fi
  if [ -z "$run_id" ]; then
    echo "[]"
    return
  fi
  jq --arg rid "$run_id" '[.[] | select(.run_id == $rid and (.kind // "") != "queue")]' "$STATE_FILE"
}

# Minimal harness for run-scoped queue planning (no branch / worktree).
queue_plan_harness_json() {
  jq -n '{
    phase: "PLANNED",
    route: "feature",
    complexity: "NORMAL",
    requirements: {
      visual: false,
      planner: true,
      reviewer: false,
      source: "queue-plan"
    },
    tasks: [],
    gates: {
      PLAN: {status: "NOT_RUN"},
      IMPLEMENTATION: {status: "NOT_RUN"},
      ANALYSIS: {status: "NOT_RUN"},
      VERIFICATION: {status: "NOT_RUN"},
      REVIEW: {status: "NOT_RUN"},
      VISUAL: {status: "NOT_RUN"}
    },
    visual_findings: [],
    counters: {rework: 0, escalations: 0, verify_retries: 0},
    limits: {max_rework: 0, max_escalations: 0, max_verify_retries: 0},
    budget: {
      max_total_spawns: 4,
      max_planner_runs: 2,
      max_researcher_runs: 1,
      max_builder_expert_runs: 0,
      max_reviewer_runs: 0,
      max_visual_runs: 0
    },
    metrics: {
      agent_spawns: 0, planner_runs: 0, researcher_runs: 0, builder_runs: 0,
      expert_runs: 0, reviewer_runs: 0, visual_runs: 0, rework_cycles: 0
    },
    context: {},
    events: []
  }'
}

cmd_issues_plan_begin() {
  require_cmd jq
  local url="" count=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --url) [ $# -ge 2 ] || { err "issues plan begin --url requires a value"; exit 1; }; url="$2"; shift 2 ;;
      --count) [ $# -ge 2 ] || { err "issues plan begin --count requires a value"; exit 1; }; count="$2"; shift 2 ;;
      *) err "Unknown issues plan begin argument: $1"; exit 1 ;;
    esac
  done
  [ -z "${GOAL_GROUP:-}${GOAL_TASK:-}${GOAL_ISSUE:-}" ] || {
    goal_error assignment "Clear GOAL_GROUP, GOAL_TASK, and GOAL_ISSUE before issues plan begin"; return 1;
  }

  local run_id goal_id issues_json existing harness
  run_id="${GOAL_RUN_ID:-$(generate_run_id)}"
  goal_id="queue-${run_id}"

  state_ensure_array
  if [ -f "$STATE_FILE" ]; then
    existing=$(jq -c --arg rid "$run_id" --arg id "$goal_id" \
      '[.[] | select((.id == $id) or (.kind == "queue" and .run_id == $rid))]
       | if length > 1 then error("Ambiguous queue plan records") else .[0] // empty end' "$STATE_FILE") || return
    if [ -n "$existing" ]; then
      log "Reusing existing queue plan record for run $run_id"
      printf '%s\n' "$existing" | jq -c '{goal_id:.id, run_id:.run_id, status:.status, issues:.issues}'
      return 0
    fi
  fi

  issues_json="$(cmd_issues_list "${url:-}" "${count:-}")" || return
  printf '%s' "$issues_json" | jq -e 'type == "array" and length > 0' >/dev/null || {
    err "issues plan begin requires at least one open issue from issues list"; exit 1;
  }

  harness="$(queue_plan_harness_json)"
  local entry
  entry=$(jq -n \
    --arg id "$goal_id" \
    --arg run_id "$run_id" \
    --argjson issues "$issues_json" \
    --argjson harness "$harness" \
    --arg agent_platform "$AGENT_PLATFORM" \
    '{
      id: $id,
      agent_platform: $agent_platform,
      kind: "queue",
      goal_source: "issues",
      source: {
        type: "issue_queue",
        title: ("Issue queue plan (" + ($issues | length | tostring) + " issues)"),
        body: "Order dependencies and form parallel batches before any issue branch exists.",
        reference: "",
        acceptance_criteria: []
      },
      goal: ("Plan issue queue for run " + $run_id),
      branch: null,
      worktree: null,
      status: "planning",
      run_id: $run_id,
      issues: $issues,
      harness: $harness,
      spawn_reservations: []
    }')

  state_append_goal "$entry" || return
  GOAL_RUN_ID="$run_id"
  log "Queue plan record created: $goal_id (run_id=$run_id, issues=$(printf '%s' "$issues_json" | jq length))"
  jq -n --arg id "$goal_id" --arg rid "$run_id" --argjson issues "$issues_json" \
    '{goal_id:$id, run_id:$rid, status:"planning", issues:$issues}'
}

cmd_issues_plan_done() {
  require_active_goal
  refresh_goal_idx
  is_queue_record || {
    goal_error assignment "issues plan done requires the queue record (GOAL_ID=queue-<run_id>)"; return 1;
  }
  local run_id plan status
  run_id=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].run_id // empty' "$STATE_FILE")
  [ -n "$run_id" ] || { err "Queue record missing run_id"; exit 1; }
  plan=$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].harness.context.queue_plan // empty' "$STATE_FILE")
  [ -n "$plan" ] && [ "$plan" != "null" ] || {
    goal_error incomplete "queue_plan missing on queue record" \
      "Store the Planner output with: harness context put queue_plan -"; return 1;
  }
  status=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].status // empty' "$STATE_FILE")
  if [ "$status" = "planned" ]; then
    log "Queue plan already marked planned for run $run_id"
  else
    state_mutate --argjson idx "$GOAL_IDX" '.[$idx].status = "planned"' || return
  fi
  mkdir -p "$PROJECT_ROOT/$AGENT_CONFIG_DIR/queue-plans"
  printf '%s\n' "$plan" > "$PROJECT_ROOT/$AGENT_CONFIG_DIR/queue-plans/${run_id}.json"
  printf '%s\n' "$plan" > "$PROJECT_ROOT/$AGENT_CONFIG_DIR/queue-plan.json"
  log "Queue plan done for run $run_id"
  jq -n --arg rid "$run_id" --argjson plan "$plan" \
    '{run_id:$rid, status:"planned", queue_plan:$plan}'
}

cmd_issues_plan_show() {
  require_cmd jq
  [ -f "$STATE_FILE" ] || { echo '{"status":"missing"}'; return; }
  state_ensure_array
  local run_id="${GOAL_RUN_ID:-}" record
  if [ -n "${GOAL_ID:-}" ]; then
    record=$(jq -c --arg id "$GOAL_ID" \
      '[.[] | select(.id == $id and .kind == "queue")] | .[0] // empty' "$STATE_FILE")
  else
    if [ -z "$run_id" ]; then
      run_id=$(jq -r '[.[] | select(.kind == "queue" and .run_id != null) | .run_id] | last // empty' "$STATE_FILE")
    fi
    [ -n "$run_id" ] || { echo '{"status":"missing"}'; return; }
    record=$(jq -c --arg rid "$run_id" \
      '[.[] | select(.kind == "queue" and .run_id == $rid)] | last // empty' "$STATE_FILE")
  fi
  [ -n "$record" ] || { echo '{"status":"missing"}'; return; }
  printf '%s\n' "$record" | jq '{
    goal_id: .id,
    run_id: .run_id,
    status: .status,
    issues: .issues,
    queue_plan: (.harness.context.queue_plan // null)
  }'
}

cmd_issues_plan() {
  case "${1:-}" in
    begin) shift; cmd_issues_plan_begin "$@" ;;
    done)  shift; cmd_issues_plan_done "$@" ;;
    show)  shift; cmd_issues_plan_show "$@" ;;
    *) err "issues plan subcommand must be begin, done, or show"; exit 1 ;;
  esac
}

cmd_issues_start() {
  require_cmd git jq
  local number="${1:-}"
  local use_worktree=false override_url=""
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --worktree) use_worktree=true; shift ;;
      --url) [ $# -ge 2 ] || return 1; override_url="$2"; shift 2 ;;
      *) goal_error usage "Unknown issues start argument: $1"; return 1 ;;
    esac
  done
  [ -z "$number" ] && { err "issues start requires <number>"; exit 1; }

  local url repo run_id batch wt_rel wt_path base branch goal title labels_json task_type
  url="${override_url:-$(config_read issue_list_url)}"
  [ -z "$url" ] && { err "issue_list_url not configured — run /init-goal"; exit 1; }
  parse_issue_list_url "$url" || exit 1
  platform="$ISSUE_LIST_PLATFORM"; require_vcs_cli
  repo="$ISSUE_LIST_REPO"
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || { goal_error usage "Issue number must be positive"; return 1; }
  [ -z "${GOAL_ISSUE:-}" ] || [ "$GOAL_ISSUE" = "$number" ] || {
    goal_error assignment "GOAL_ISSUE differs from the requested issue number"; return 1;
  }
  [ -z "${GOAL_GROUP:-}${GOAL_TASK:-}" ] || {
    goal_error assignment "Clear GOAL_GROUP and GOAL_TASK before issue intake"; return 1;
  }
  local requested_repo="${GOAL_ISSUE_REPO:-}" repo_path
  repo_path=$(python3 - "$url" <<'PY'
import sys
from urllib.parse import urlsplit
p=urlsplit(sys.argv[1]).path
print(p.split('/-/issues')[0].strip('/') if '/-/issues' in p else p.split('/issues')[0].strip('/'))
PY
  ) || return
  [ -z "$requested_repo" ] || [ "$requested_repo" = "$repo" ] || [ "$requested_repo" = "$repo_path" ] ||
    [ "$(normalize_forge_identity "$requested_repo")" = "$(normalize_forge_identity "$repo")" ] ||
    [ "$(normalize_forge_identity "$requested_repo")" = "$(normalize_forge_identity "$repo_path")" ] || {
    goal_error assignment "GOAL_ISSUE_REPO differs from the supplied issue URL"; return 1;
  }

  local issue_json
  issue_json="$(fetch_issue_by_number "$repo" "$number")"
  printf '%s' "$issue_json" | jq -e --argjson n "$number" '(.number // .iid) == $n and (.title | type == "string" and length > 0)' >/dev/null || return 1
  title=$(echo "$issue_json" | jq -r '.title // ""')
  goal="${title}"
  local body
  body=$(echo "$issue_json" | jq -r '.body // .description // ""')
  if [ -n "$body" ]; then
    goal="${title}

${body}"
  fi
  labels_json=$(echo "$issue_json" | jq -c '.labels // []')
  task_type="$(task_type_from_issue_labels "$labels_json")"
  branch="${task_type}/${number}-$(slugify "$title")"
  base=$(detect_base)
  run_id="${GOAL_RUN_ID:-$(generate_run_id)}"
  batch="${GOAL_ISSUE_BATCH:-0}"

  state_ensure_array
  local existing=""
  if [ -f "$STATE_FILE" ]; then
    existing=$(jq -c --arg rid "$run_id" --argjson n "$number" \
      --arg repo "$repo" '[.[] | select((.kind // "") != "queue" and .run_id == $rid and .issue.number == $n and (.issue.repo // $repo) == $repo)]
      | if length > 1 then error("Ambiguous issue assignment in state") else .[0] // empty end' "$STATE_FILE") || return
  fi
  if [ -n "${REQUESTED_GOAL_ID:-}" ]; then
    [ -n "$existing" ] && [ "$(printf '%s' "$existing" | jq -r .id)" = "$REQUESTED_GOAL_ID" ] || {
      goal_error assignment "GOAL_ID does not identify the requested issue/run/repository"; return 1;
    }
  fi
  if [ -n "$existing" ]; then
    if [ "$(echo "$existing" | jq -r '.status')" = "completed" ]; then
      err "Issue #$number is already completed in run $run_id"
      exit 1
    fi
    log "Resuming existing issue #$number in run $run_id"
    GOAL_ID=$(printf '%s' "$existing" | jq -r .id)
    GOAL_ISSUE="$number"; GOAL_RUN_ID="$run_id"; GOAL_ISSUE_REPO="$repo"
    refresh_goal_idx || return
    local existing_wt existing_dir
    existing_dir=$(goal_workdir) || return
    context_assert_branch "$existing_dir" || return
    existing_wt="$(echo "$existing" | jq -r '.worktree // empty')"
    worktree_install_excludes || return
    [ -z "$existing_wt" ] || sync_worktree_config "$PROJECT_ROOT/$existing_wt"
    echo "$existing" | jq -r '.worktree // empty'
    return 0
  fi
  if [ "$use_worktree" = true ] && [ "$(get_repos)" != "." ]; then
    err "Parallel issue worktrees require a single root repository"
    exit 1
  fi

  local repos_json="[]"
  while IFS= read -r r; do
    [ -z "$r" ] && continue
    local rd
    rd="$PROJECT_ROOT"; [ "$r" = . ] || rd="$PROJECT_ROOT/$r"
    log "Preparing issue #$number branch in: $r"
    git -C "$rd" fetch origin "refs/heads/$base:refs/remotes/origin/$base" >&2 || return
    repos_json=$(echo "$repos_json" | jq --arg path "$r" '. + [{"path": $path, "pr_number": null, "pr_url": ""}]')
  done < <(get_repos)

  wt_rel=""
  wt_path=""
  if [ "$use_worktree" = true ]; then
    wt_rel="$(issue_worktree_rel "$number")"
    wt_path="$PROJECT_ROOT/$wt_rel"
    mkdir -p "$WORKTREES_DIR"
    [ -d "$wt_path" ] && { err "Issue worktree already exists: $wt_path"; exit 1; }
    local rd
    rd="$PROJECT_ROOT"
    (cd "$rd" && git worktree add -b "$branch" "$wt_path" "origin/$base")
    worktree_install_excludes || return
    log "Issue worktree: $wt_rel (branch: $branch)"
  else
    while IFS= read -r r; do
      [ -z "$r" ] && continue
      local rd
      rd="$PROJECT_ROOT"; [ "$r" = . ] || rd="$PROJECT_ROOT/$r"
      delivery_clean "$rd" || return
      git -C "$rd" checkout -b "$branch" "origin/$base" >&2 || return
      context_assert_branch "$rd" "$branch" || return
    done < <(get_repos)
  fi

  local issue_url
  issue_url=$(echo "$issue_json" | jq -r '.url // .web_url // ""')
  local new_goal
  local repo_count
  repo_count=$(echo "$repos_json" | jq 'length')

  new_goal=$(jq -n \
    --arg id "goal-$(python3 -c 'import uuid; print(uuid.uuid4())')" \
    --arg repo "$repo" \
    --arg host "$ISSUE_LIST_HOST" \
    --arg platform "$platform" \
    --arg body "$body" \
    --arg goal "$goal" \
    --arg branch "$branch" \
    --arg base "$base" \
    --arg run_id "$run_id" \
    --argjson batch "$batch" \
    --arg wt "$wt_rel" \
    --argjson issue_num "$number" \
    --arg issue_url "$issue_url" \
    --arg issue_title "$title" \
    --argjson repos "$repos_json" \
    --arg agent_platform "$AGENT_PLATFORM" \
    '{
      id:$id, agent_platform:$agent_platform, goal_source:"issues", source:{type:"issues",platform:$platform,repo:$repo,host:$host,title:$issue_title,body:$body,reference:$issue_url,acceptance_criteria:[]},
      goal: $goal,
      branch: $branch,
      base_branch: $base,
      pr_number: null,
      pr_url: "",
      status: "in_progress",
      run_id: $run_id,
      batch: $batch,
      worktree: (if ($wt | length) > 0 then $wt else null end),
      issue: {repo:$repo, host:$host, number: $issue_num, url: $issue_url, title: $issue_title},
      repos: $repos
    }')

  state_append_goal "$new_goal" || return

  GOAL_RUN_ID="$run_id"; GOAL_ISSUE_REPO="$repo"; GOAL_ID=""
  GOAL_ISSUE="$number"
  refresh_goal_idx
  log "Issue #$number started on branch $branch (run_id=$run_id)"
  if [ -n "$wt_rel" ]; then
    echo "$wt_rel"
  fi
}

cmd_issues_finish() {
  require_cmd git jq
  local number="${1:-}"
  [ -z "$number" ] && { err "issues finish requires <number>"; exit 1; }

  GOAL_ID="${REQUESTED_GOAL_ID:-}"
  GOAL_ISSUE="$number"
  refresh_goal_idx
  cmd_harness_done
  if ! jq -e --argjson idx "$GOAL_IDX" '
    .[$idx] | if (.repos // [] | length) > 0
      then all(.repos[]; (.pr_url // "") != "")
      else (.pr_url // "") != "" end
  ' "$STATE_FILE" >/dev/null; then
    err "Issue #$number has no completed PR/MR delivery"
    exit 1
  fi

  delivery_require_complete || return

  local wt_rel wt_path
  wt_rel=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].worktree // ""' "$STATE_FILE")
  if [ -n "$wt_rel" ] && [ "$wt_rel" != "null" ]; then
    wt_path="$PROJECT_ROOT/$wt_rel"
    if [ -d "$wt_path" ]; then
      git worktree remove "$wt_path" || { err "Issue #$number worktree is not clean; keep it for recovery"; exit 1; }
      log "Removed issue worktree: $wt_rel"
    fi
    state_mutate --argjson idx "$GOAL_IDX" 'del(.[$idx].worktree)'
  fi

  state_mutate --argjson idx "$GOAL_IDX" '.[$idx].status = "completed"'
  log "Issue #$number marked completed"
}

# --- Local review findings (.goal-review/) ---

# Normalize a review [repo_path] argument: accept ., configured repo keys,
# worktree-relative paths, or absolute paths that resolve to the goal checkout.
review_normalize_repo() {
  local arg="${1:-${GOAL_REPO:-.}}" abs wd
  case "$arg" in
    ""|.) echo "."; return 0 ;;
    .worktrees/*|worktrees/*)
      # Worktree path → the assignment's primary repo key (usually ".")
      echo "."
      return 0
      ;;
    /*)
      abs=$(cd "$arg" 2>/dev/null && pwd) || {
        goal_error assignment "Review path does not exist: $arg" "Pass . or a configured GOAL_REPO key, not a missing path."
        return 1
      }
      wd=$(repo_dir "${GOAL_REPO:-.}") || return
      if [ "$abs" = "$wd" ] || [ "$abs" = "$PROJECT_ROOT" ]; then
        echo "${GOAL_REPO:-.}"
        return 0
      fi
      # Absolute path under a configured multi-repo service
      local key="${abs#"$PROJECT_ROOT"/}"
      if [ "$key" != "$abs" ] && jq -e --arg r "$key" '.repos // [] | index($r) != null' "$CONFIG_FILE" >/dev/null 2>&1; then
        echo "$key"
        return 0
      fi
      echo "."
      return 0
      ;;
    *)
      # Configured repo key
      if [ -f "$CONFIG_FILE" ] && jq -e --arg r "$arg" '(.repos // []) | index($r) != null' "$CONFIG_FILE" >/dev/null 2>&1; then
        echo "$arg"
        return 0
      fi
      # Treat unknown relative paths like worktree hints as "."
      echo "."
      return 0
      ;;
  esac
}

review_file_key() {
  local repo_path
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  repo_dir "${repo_path:-.}" >/dev/null || return
  local branch
  branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch' "$STATE_FILE")
  local key
  key="$(slugify "$branch")"
  if [ -n "$repo_path" ] && [ "$repo_path" != "." ]; then
    key="${key}__$(slugify "$repo_path")"
  fi
  echo "$key"
}

review_file_path() {
  local key; key=$(review_file_key "${1:-}") || return
  printf '%s/%s.json\n' "$REVIEW_DIR" "$key"
}

review_ensure_file() {
  local repo_path rf
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  rf="$(review_file_path "$repo_path")"
  if [ ! -f "$rf" ]; then
    cmd_review_init "$repo_path" >/dev/null
  fi
  echo "$rf"
}

review_require_file() {
  local repo_path="${1:-${GOAL_REPO:-.}}"
  review_ensure_file "$repo_path"
}

cmd_review_init() {
  require_cmd jq
  require_work_goal || return 1
  local repo_path
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  local branch max_iter rf
  branch=$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch' "$STATE_FILE")
  local max_iter="$(config_read review_max_iterations)"
  [ -z "$max_iter" ] || [ "$max_iter" = "null" ] && max_iter="0"
  mkdir -p "$REVIEW_DIR"
  rf="$(review_file_path "$repo_path")"
  [ ! -f "$rf" ] || { log "Preserving existing review: $rf"; return 0; }
  jq -n \
    --arg branch "$branch" \
    --argjson max_iterations "$max_iter" \
    '{
      branch: $branch,
      iterations: 0,
      max_iterations: $max_iterations,
      findings: []
    }' > "$rf"
  log "Local review initialized: $rf"
}

cmd_review_add() {
  require_cmd jq
  local path="${1:-}" line="${2:-}" severity="${3:-}" body="${4:-}" repo_path="${5:-${GOAL_REPO:-.}}"
  [ -z "$path" ] || [ -z "$line" ] || [ -z "$severity" ] || [ -z "$body" ] && {
    err "review add requires: <path> <line> <severity> <body> [repo_path]"
    exit 1
  }
  refresh_goal_idx
  repo_path="$(review_normalize_repo "$repo_path")" || return
  local rf new_id
  rf="$(review_ensure_file "$repo_path")"
  new_id=$(jq -r '.findings | length + 1 | "f\(.)"' "$rf")
  jq \
    --arg id "$new_id" \
    --arg path "$path" \
    --argjson line "$line" \
    --arg severity "$severity" \
    --arg body "$body" \
    '.findings += [{
      id: $id,
      path: $path,
      line: $line,
      severity: $severity,
      body: $body,
      resolved: false
    }]' \
    "$rf" > "$rf.tmp" && mv "$rf.tmp" "$rf"
  log "Added finding $new_id on $path:$line"
}

cmd_review_list() {
  require_cmd jq
  refresh_goal_idx
  local repo_path rf
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  rf="$(review_ensure_file "$repo_path")"
  jq '.findings' "$rf"
}

cmd_review_resolve() {
  require_cmd jq
  local id="${1:-}" repo_path="${2:-${GOAL_REPO:-.}}"
  [ -z "$id" ] && { err "review resolve requires <id> [repo_path]"; exit 1; }
  refresh_goal_idx
  repo_path="$(review_normalize_repo "$repo_path")" || return
  local rf found
  rf="$(review_ensure_file "$repo_path")"
  found=$(jq --arg id "$id" '[.findings[]? | select(.id == $id)] | length' "$rf")
  if [ "${found:-0}" -eq 0 ]; then
    err "Finding not found: $id"
    exit 1
  fi
  jq --arg id "$id" \
    '.findings = [.findings[] | if .id == $id then . + {resolved: true} else . end]' \
    "$rf" > "$rf.tmp" && mv "$rf.tmp" "$rf"
  log "Resolved finding: $id"
}

cmd_review_pending() {
  require_cmd jq
  refresh_goal_idx
  local repo_path rf total unresolved
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  rf="$(review_ensure_file "$repo_path")"
  total=$(jq '.findings | length' "$rf")
  unresolved=$(jq '[.findings[] | select(.resolved == false)] | length' "$rf")

  echo "{\"total\": ${total:-0}, \"unresolved\": ${unresolved:-0}}"

  if [ "${unresolved:-0}" -gt 0 ]; then
    warn "$unresolved unresolved finding(s) remain — loop continues"
    exit 1
  fi

  log "No unresolved findings — local review is clean"
  exit 0
}

cmd_review_iterate() {
  require_cmd jq
  refresh_goal_idx
  local repo_path rf iterations
  repo_path="$(review_normalize_repo "${1:-${GOAL_REPO:-.}}")" || return
  rf="$(review_ensure_file "$repo_path")"
  iterations=$(jq -r '.iterations // 0' "$rf")
  iterations=$((iterations + 1))
  jq --argjson n "$iterations" \
    '.iterations = $n | .max_iterations = 0' \
    "$rf" > "$rf.tmp" && mv "$rf.tmp" "$rf"
  log "Review iteration $iterations — continue until review pending is clean (no cap)"
}

models_vision_list() {
  local models_file="$1"
  jq -r '."$capabilities".vision_models // [] | .[]' "$models_file" 2>/dev/null || true
}

models_is_vision() {
  local models_file="$1" model="$2"
  [ -z "$model" ] && return 1
  # Cursor catalogs use inherit; session/frontmatter owns the real model.
  [ "$model" = "inherit" ] && return 0
  models_vision_list "$models_file" | grep -Fxq "$model"
}


cmd_complexity_classify() {
  require_cmd jq
  local text="" files=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --files)
        files="${2:-}"
        shift 2
        ;;
      *)
        if [ -z "$text" ]; then
          text="$1"
        else
          text="$text $1"
        fi
        shift
        ;;
    esac
  done
  [ -z "$text" ] && { err "complexity classify requires <text>"; exit 1; }

  local lower file_count=0
  lower="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]')"
  if [ -n "$files" ]; then
    file_count="$(printf '%s' "$files" | awk -F',' '{print NF}')"
  fi

  local complexity="NORMAL"
  local planner_required=true reviewer_required=true
  local reason_list=()

  if echo "$lower" | grep -qiE '\b(migration|migrate|redesign|re-architect|cross[- ]service|multi[- ]service|irreversible|security model|data model rewrite|sharding|rewrite architecture)\b'; then
    complexity="ARCHITECTURAL"
    reason_list+=("architectural_keywords")
  elif echo "$lower" | grep -qiE '\b(concurrency|race condition|deadlock|auth(entication|orization)?|oauth|rbac|permission|security|multi[- ]module|distributed|consistency|transaction|unfamiliar|integration|broad regression|performance critical)\b'; then
    complexity="COMPLEX"
    reason_list+=("complex_keywords")
  elif echo "$lower" | grep -qiE '\b(typo|spelling|copy[- ]?edit|rename|wording|one[- ]?liner|trivial|simple fix|config(uration)? (tweak|adjust|change)|test[- ]only|docs?[- ]only|readme)\b'; then
    if ! echo "$lower" | grep -qiE '\b(auth|migration|concurrency|security|redesign)\b'; then
      complexity="TRIVIAL"
      planner_required=false
      reviewer_required=false
      reason_list+=("trivial_keywords")
    fi
  elif [ "$file_count" -gt 0 ] && [ "$file_count" -le 2 ] && echo "$lower" | grep -qiE '\b(fix|update|adjust|tweak|change)\b'; then
    if ! echo "$lower" | grep -qiE '\b(auth|migration|concurrency|security|redesign)\b'; then
      complexity="TRIVIAL"
      planner_required=false
      reviewer_required=false
      reason_list+=("tiny_file_scope")
    fi
  else
    reason_list+=("default_normal")
  fi

  if [ "$file_count" -gt 5 ] && [ "$complexity" = "NORMAL" ]; then
    complexity="COMPLEX"
    reason_list+=("many_files")
  fi

  local mode
  mode="$(workflow_mode)"
  if [ "$mode" = lite ]; then
    reviewer_required=false
  fi

  local reasons_json
  if [ ${#reason_list[@]} -eq 0 ]; then
    reasons_json='[]'
  else
    reasons_json="$(printf '%s\n' "${reason_list[@]}" | jq -R . | jq -s .)"
  fi

  jq -n \
    --arg complexity "$complexity" \
    --argjson planner "$planner_required" \
    --argjson reviewer "$reviewer_required" \
    --argjson reasons "$reasons_json" \
    --arg mode "$mode" \
    '{
      complexity: $complexity,
      planner_required: $planner,
      reviewer_required: $reviewer,
      workflow_mode: $mode,
      reasons: $reasons,
      baseline: true
    }'
}


cmd_selfcheck() {
  require_cmd git jq
  log "selfcheck: start"
  log "Project root: $PROJECT_ROOT"
  log "State file: $STATE_FILE"
  log "Config file: $CONFIG_FILE"
  log "Worktrees dir: $WORKTREES_DIR"

  if [ -f "$STATE_FILE" ]; then
    state_ensure_array
    log "Goals in state.json: $(jq 'length' "$STATE_FILE") ($(jq -r --argjson idx "$GOAL_IDX" '.[$idx].status' "$STATE_FILE"))"
  else
    log "No state.json yet"
  fi

  if [ -f "$CONFIG_FILE" ]; then
    log "Goal config:"
    jq . "$CONFIG_FILE"
  else
    warn "No goal-config.json — run '/init-goal' to configure"
  fi

  local url
  url="$(git remote get-url origin 2>/dev/null || echo '<no origin remote>')"
  log "Origin URL: $url"
  log "Platform (GOAL_PLATFORM override=${GOAL_PLATFORM:-<unset>}): $platform"

  case "$platform" in
    github)
      command -v gh >/dev/null 2>&1 && log "  gh CLI: OK" || { err "  gh CLI: NOT FOUND — install with: brew install gh"; exit 1; }
      forge_run read gh auth status 2>&1 | head -1 || warn "  gh not logged in (run 'gh auth login')"
      log "  PR URL format: https://github.com/<owner>/<repo>/pull/<number>"
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 && log "  glab CLI: OK" || { err "  glab CLI: NOT FOUND — install with: brew install glab"; exit 1; }
      forge_run read glab auth status 2>&1 | head -1 || warn "  glab not logged in (run 'glab auth login')"
      log "  MR URL format: https://gitlab.com/<namespace>/<project>/-/merge_requests/<iid>"
      ;;
  esac

  log "selfcheck: complete"
}

# --- Harness / Verify / Route ---

harness_require() {
  require_active_goal
  require_cmd jq
  refresh_goal_idx
  if ! jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
    err "No harness on active goal — run 'harness init' first"
    exit 1
  fi
}

harness_get() {
  jq --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE"
}

harness_put() {
  local harness_json="$1"
  state_mutate --argjson idx "$GOAL_IDX" --argjson h "$harness_json" \
    '.[$idx].harness = $h'
  groups_persist_active 2>/dev/null || true
}

harness_now() {
  # Local timestamp with colon in offset: 2026-09-13T20:12:00+07:00
  # Avoid bash 4+ ${var: -2} (macOS ships bash 3.2).
  local raw prefix suffix
  raw="$(date +"%Y-%m-%dT%H:%M:%S%z")"
  prefix="${raw%??}"
  suffix="${raw#"$prefix"}"
  printf '%s:%s\n' "$prefix" "$suffix"
}

harness_active_issue() {
  # Prints issue number or empty. GOAL_IDX=-1 means last/active goal (jq convention).
  if [ ! -f "$STATE_FILE" ]; then
    echo ""
    return 0
  fi
  jq -r --argjson idx "${GOAL_IDX:--1}" \
    '(.[$idx].issue.number // empty)' \
    "$STATE_FILE" 2>/dev/null || true
}

progress_mirror_line() {
  local at="$1" agent="$2" event="$3" detail="${4:-}" tag="" issue_num group_id
  mkdir -p "$(dirname "$PROGRESS_LOG")"
  issue_num="$(harness_active_issue)"
  group_id="${GOAL_GROUP:-}"
  if [ -z "$group_id" ] && [ -f "$STATE_FILE" ]; then
    group_id=$(jq -r --argjson idx "${GOAL_IDX:--1}" '.[$idx].active_group_id // empty' "$STATE_FILE" 2>/dev/null || true)
  fi
  if [ -n "$issue_num" ]; then
    tag="#${issue_num} "
  elif [ -n "$group_id" ]; then
    tag="[${group_id}] "
  fi
  if [ -n "$detail" ]; then
    printf '%s  %-16s  %-12s  %s%s\n' "$at" "$agent" "$event" "$tag" "$detail" >> "$PROGRESS_LOG"
  else
    printf '%s  %-16s  %-12s  %s\n' "$at" "$agent" "$event" "${tag%% }" >> "$PROGRESS_LOG"
  fi
}

# Typed event append. agent + event required. Returns 0 always for agent-facing use.
harness_event() {
  local agent="${1:-}" event="${2:-}" detail="${3:-}"
  local at issue_num issue_json

  if [ -z "$agent" ] || [ -z "$event" ]; then
    return 0
  fi

  at="$(harness_now)"
  refresh_goal_idx 2>/dev/null || true
  issue_num="$(harness_active_issue)"
  if [ -n "$issue_num" ]; then
    issue_json="$issue_num"
  else
    issue_json="null"
  fi

  progress_mirror_line "$at" "$agent" "$event" "$detail"

  # Best-effort: no state / no harness / lock failure → still exit 0
  if [ ! -f "$STATE_FILE" ]; then
    return 0
  fi
  if ! jq -e --argjson idx "${GOAL_IDX:--1}" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
    return 0
  fi

  state_mutate --argjson idx "${GOAL_IDX:--1}" \
    --arg at "$at" \
    --arg agent "$agent" \
    --arg event "$event" \
    --arg detail "$detail" \
    --argjson issue "$issue_json" \
    '.[$idx].harness.events += [{
      at: $at,
      agent: $agent,
      event: $event,
      issue: $issue,
      detail: $detail
    }]' || true

  return 0
}

# Compatibility wrapper for internal call sites that previously passed a free-form string
harness_append_event() {
  local msg="$1"
  harness_event "harness" "internal" "$msg"
}

harness_phase_allowed() {
  local from="$1" to="$2"
  case "${from}->${to}" in
    "PLANNED->RESEARCHING"|"PLANNED->BUILDING") return 0 ;;
    "RESEARCHING->BUILDING"|"RESEARCHING->PLANNED") return 0 ;;
    "BUILDING->ESCALATED"|"BUILDING->VERIFYING") return 0 ;;
    "ESCALATED->BUILDING") return 0 ;;
    "VERIFYING->REWORK"|"VERIFYING->REVIEWING"|"VERIFYING->DONE"|"VERIFYING->VISUAL_REVIEW") return 0 ;;
    "REVIEWING->REWORK"|"REVIEWING->DONE"|"REVIEWING->VISUAL_REVIEW") return 0 ;;
    # Legacy stuck goals may still be in phase QA; allow exit only.
    "QA->REWORK"|"QA->VISUAL_REVIEW"|"QA->DONE") return 0 ;;
    "VISUAL_REVIEW->REWORK"|"VISUAL_REVIEW->DONE") return 0 ;;
    "REWORK->BUILDING"|"REWORK->VERIFYING"|"REWORK->ESCALATED"|"REWORK->FAILED") return 0 ;;
    # Recovery: a FAILED harness or a DONE one with late findings/conflicts can re-enter rework.
    "FAILED->REWORK"|"DONE->REWORK") return 0 ;;
    *)
      [ "$to" = "FAILED" ] && return 0
      return 1
      ;;
  esac
}

# A verification pass closes the implementation queue for this iteration.
# Do not let a late task registration turn a successful verification into an
# illegal VERIFYING -> BUILDING transition.
harness_tasks_reconciled() {
  local incomplete
  incomplete="$(jq -r --argjson idx "$GOAL_IDX" '
    .[$idx].harness.tasks
    | map(select(.state != "DONE" and .state != "CANCELLED"))
    | map("\(.id)=\(.state)")
    | join(", ")
  ' "$STATE_FILE")"
  if [ -n "$incomplete" ]; then
    goal_error tasks "VERIFYING rejected — task queue is not reconciled: $incomplete" \
      "Finish each task (spawn-finish, harness task set tN DONE), re-run it with harness task retry tN, or drop it with harness task cancel tN; then retry harness phase VERIFYING"
    return 1
  fi
  return 0
}

harness_phase_allows_task_add() {
  local role="$1" phase="$2"
  case "$role:$phase" in
    builder:BUILDING|builder-expert:BUILDING) return 0 ;;
    *)
      err "Task registration rejected — role '$role' may not be added during $phase. Create work only in BUILDING; VERIFYING is frozen."
      return 1
      ;;
  esac
}

harness_phase_allows_spawn() {
  local role="$1" phase="$2"
  case "$role:$phase" in
    planner:PLANNED|researcher:RESEARCHING|builder:BUILDING|builder-expert:BUILDING|reviewer:REVIEWING|visual-reviewer:VISUAL_REVIEW) return 0 ;;
    *)
      err "Spawn rejected — role '$role' may not be spawned during $phase. VERIFYING is a no-spawn barrier; use REWORK -> BUILDING for a new iteration."
      return 1
      ;;
  esac
}

cmd_harness_init() {
  require_work_goal || return 1
  require_cmd jq
  refresh_goal_idx

  local route="feature"
  local qa_flag="" visual_flag=""
  local complexity="NORMAL"
  local planner_flag="" reviewer_flag=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --route)
        route="${2:-}"
        shift 2
        ;;
      --qa)
        qa_flag="${2:-}"
        shift 2
        ;;
      --visual)
        visual_flag="${2:-}"
        shift 2
        ;;
      --complexity)
        complexity="${2:-}"
        shift 2
        ;;
      --planner-required)
        planner_flag="${2:-}"
        shift 2
        ;;
      --reviewer-required)
        reviewer_flag="${2:-}"
        shift 2
        ;;
      *)
        err "Unknown harness init arg: $1"
        exit 1
        ;;
    esac
  done

  case "$route" in
    backend|feature|frontend) ;;
    *) err "route must be: backend, feature, or frontend"; exit 1 ;;
  esac

  case "$complexity" in
    TRIVIAL|NORMAL|COMPLEX|ARCHITECTURAL) ;;
    *) err "complexity must be: TRIVIAL, NORMAL, COMPLEX, or ARCHITECTURAL"; exit 1 ;;
  esac

  # --qa true is rejected; --qa false (legacy) is accepted and ignored.
  if [ -n "$qa_flag" ]; then
    case "$qa_flag" in
      true) err "QA was removed from the goal workflow"; exit 1 ;;
      false) ;;
      *) err "--qa must be true or false"; exit 1 ;;
    esac
  fi

  # Route-based defaults (backward compatible when --visual omitted)
  local visual_req=false req_source="route-default"
  case "$route" in
    backend)  visual_req=false ;;
    feature)  visual_req=false ;;
    frontend) visual_req=true  ;;
  esac

  if [ -n "$visual_flag" ]; then
    case "$visual_flag" in
      true|false) visual_req="$visual_flag"; req_source="explicit" ;;
      *) err "--visual must be true or false"; exit 1 ;;
    esac
  fi

  # Complexity defaults for planner/reviewer
  local planner_req=true reviewer_req=true
  if [ "$complexity" = "TRIVIAL" ]; then
    planner_req=false
    reviewer_req=false
  fi
  if [ -n "$planner_flag" ]; then
    case "$planner_flag" in
      true|false) planner_req="$planner_flag" ;;
      *) err "--planner-required must be true or false"; exit 1 ;;
    esac
  fi
  if [ "$complexity" != "TRIVIAL" ] && [ "$planner_req" = false ]; then
    err "harness init: --planner-required false is only allowed when --complexity TRIVIAL (got $complexity). Honor classify and spawn @planner. A markdown/plan file is planner input, not a skip."
    exit 1
  fi
  if [ -n "$reviewer_flag" ]; then
    case "$reviewer_flag" in
      true|false) reviewer_req="$reviewer_flag" ;;
      *) err "--reviewer-required must be true or false"; exit 1 ;;
    esac
  fi

  # Lite workflow: no Reviewer or Visual Reviewer, whatever the route or complexity.
  local mode skip_reason
  mode="$(workflow_mode)"
  if [ "$mode" = lite ]; then
    if [ "$reviewer_flag" = true ] || [ "$visual_flag" = true ]; then
      err "harness init: workflow is lite (no reviewer/visual-reviewer). Drop --reviewer-required/--visual true, or reinstall with init.sh --full."
      exit 1
    fi
    reviewer_req=false
    visual_req=false
    req_source="workflow-lite"
  fi

  local max_rework max_escalations max_verify_retries
  max_rework="$(config_read max_rework)"; max_rework="${max_rework:-3}"
  max_escalations="$(config_read max_escalations)"; max_escalations="${max_escalations:-2}"
  max_verify_retries="$(config_read max_verify_retries)"; max_verify_retries="${max_verify_retries:-3}"

  local max_total max_planner max_researcher max_expert max_reviewer_runs max_visual
  max_planner="$(config_read max_planner_runs)"; max_planner="${max_planner:-1}"
  max_researcher="$(config_read max_researcher_runs)"; max_researcher="${max_researcher:-1}"
  max_expert="$(config_read max_builder_expert_runs)"; max_expert="${max_expert:-1}"
  max_reviewer_runs="$(config_read max_reviewer_runs)"
  if [ -z "$max_reviewer_runs" ]; then
    # Initial review + one re-review after each allowed rework (avoids 2-reviewer deadlock).
    max_reviewer_runs=$((max_rework + 1))
  fi
  max_visual="$(config_read max_visual_runs)"; max_visual="${max_visual:-1}"
  max_total="$(config_read max_total_spawns)"
  if [ -z "$max_total" ]; then
    # planner + researcher + builders(1+rework) + reviewers + expert + visual
    max_total=$((1 + 1 + 1 + max_rework + max_reviewer_runs + 1 + 1))
  fi

  # Re-init must not wipe handoffs/metrics already recorded (spawn/context put before final init).
  local prev_context='{}' prev_events='[]' prev_tasks='[]' prev_metrics=''
  if jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness != null' "$STATE_FILE" >/dev/null 2>&1; then
    prev_context="$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].harness.context // {}' "$STATE_FILE")"
    prev_events="$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].harness.events // []' "$STATE_FILE")"
    prev_tasks="$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].harness.tasks // []' "$STATE_FILE")"
    prev_metrics="$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].harness.metrics // empty' "$STATE_FILE")"
  fi
  if [ -z "$prev_metrics" ] || [ "$prev_metrics" = "null" ]; then
    prev_metrics='{"agent_spawns":0,"planner_runs":0,"researcher_runs":0,"builder_runs":0,"expert_runs":0,"reviewer_runs":0,"visual_runs":0,"rework_cycles":0}'
  fi

  local harness
  harness="$(jq -n \
    --arg route "$route" \
    --arg complexity "$complexity" \
    --argjson visual "$visual_req" \
    --argjson planner_req "$planner_req" \
    --argjson reviewer_req "$reviewer_req" \
    --arg req_source "$req_source" \
    --argjson max_rework "$max_rework" \
    --argjson max_escalations "$max_escalations" \
    --argjson max_verify_retries "$max_verify_retries" \
    --argjson max_total "$max_total" \
    --argjson max_planner "$max_planner" \
    --argjson max_researcher "$max_researcher" \
    --argjson max_expert "$max_expert" \
    --argjson max_reviewer_runs "$max_reviewer_runs" \
    --argjson max_visual "$max_visual" \
    --argjson prev_context "$prev_context" \
    --argjson prev_events "$prev_events" \
    --argjson prev_tasks "$prev_tasks" \
    --argjson prev_metrics "$prev_metrics" \
    '{
      phase: "PLANNED",
      route: $route,
      complexity: $complexity,
      requirements: {
        visual: $visual,
        planner: $planner_req,
        reviewer: $reviewer_req,
        source: $req_source
      },
      tasks: $prev_tasks,
      gates: {
        PLAN: {status: "NOT_RUN"},
        IMPLEMENTATION: {status: "NOT_RUN"},
        ANALYSIS: {status: "NOT_RUN"},
        VERIFICATION: {status: "NOT_RUN"},
        REVIEW: {status: "NOT_RUN"},
        VISUAL: {status: "NOT_RUN"}
      },
      visual_findings: [],
      counters: {rework: 0, escalations: 0, verify_retries: 0},
      limits: {
        max_rework: $max_rework,
        max_escalations: $max_escalations,
        max_verify_retries: $max_verify_retries
      },
      budget: {
        max_total_spawns: $max_total,
        max_planner_runs: $max_planner,
        max_researcher_runs: $max_researcher,
        max_builder_expert_runs: $max_expert,
        max_reviewer_runs: $max_reviewer_runs,
        max_visual_runs: $max_visual
      },
      metrics: $prev_metrics,
      context: $prev_context,
      events: $prev_events
    }')"

  harness="$(echo "$harness" | jq --arg mode "$mode" '.workflow_mode = $mode')"
  if [ "$visual_req" = false ]; then
    skip_reason="requirements.visual=false"
    [ "$mode" != lite ] || skip_reason="workflow=lite"
    harness="$(echo "$harness" | jq --arg r "$skip_reason" '.gates.VISUAL = {status:"SKIPPED",reason:$r}')"
  fi
  if [ "$planner_req" = false ]; then
    harness="$(echo "$harness" | jq --arg c "$complexity" '.gates.PLAN = {status:"SKIPPED",reason:("complexity="+$c)}')"
  fi
  if [ "$reviewer_req" = false ]; then
    skip_reason="complexity=$complexity"
    [ "$mode" != lite ] || skip_reason="workflow=lite"
    harness="$(echo "$harness" | jq --arg r "$skip_reason" '.gates.REVIEW = {status:"SKIPPED",reason:$r}')"
  fi

  harness_put "$harness"
  harness_event "harness" "init" "workflow=$mode route=$route complexity=$complexity visual=$visual_req planner=$planner_req reviewer=$reviewer_req"
  log "Harness initialized (workflow=$mode, route=$route, complexity=$complexity, visual=$visual_req, reviewer=$reviewer_req, phase=PLANNED)"
  harness_get
}

cmd_harness_phase() {
  harness_require
  local to="${1:-}"
  [ -z "$to" ] && { err "harness phase requires <STATE>"; exit 1; }

  if [ "$to" = "QA" ]; then
    err "QA was removed from the goal workflow"
    exit 1
  fi

  case "$to" in
    PLANNED|RESEARCHING|BUILDING|ESCALATED|VERIFYING|REVIEWING|VISUAL_REVIEW|REWORK|DONE|FAILED) ;;
    *) err "Invalid phase: $to"; exit 1 ;;
  esac

  local from
  from="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].harness.phase' "$STATE_FILE")"

  if [ "$from" = "$to" ]; then
    log "Harness already in phase $to"
    return 0
  fi

  if ! harness_phase_allowed "$from" "$to"; then
    local legal="" candidate
    for candidate in PLANNED RESEARCHING BUILDING ESCALATED VERIFYING REVIEWING VISUAL_REVIEW REWORK DONE FAILED; do
      [ "$candidate" != "$from" ] && harness_phase_allowed "$from" "$candidate" && legal="$legal $candidate"
    done
    goal_error phase "Illegal phase transition: $from -> $to" \
      "From $from the legal next phases are:${legal:- (none)}. For new implementation work use harness retry rework, harness phase REWORK, harness phase BUILDING"
    return 1
  fi

  if [ "$to" = "VERIFYING" ]; then
    harness_tasks_reconciled || exit 1
    if ! jq -e --argjson idx "$GOAL_IDX" \
      '.[$idx].harness.gates.ANALYSIS.status == "PASS"' "$STATE_FILE" >/dev/null; then
      err "VERIFYING rejected — ANALYSIS is not PASS. Run 'goal-git.sh analyze' once after the reconciled implementation batch."
      exit 1
    fi
  fi

  state_mutate --argjson idx "$GOAL_IDX" --arg to "$to" --arg from "$from" \
    '.[$idx].harness.phase = $to
     | if $from == "FAILED" and $to == "REWORK" then .[$idx].harness |= del(.blocker, .spawn_failure) else . end'
  [ "$to" != REWORK ] || harness_invalidate "rework entered"
  harness_event "harness" "phase" "$from -> $to"
  groups_persist_active 2>/dev/null || true
  log "Harness phase: $from -> $to"
}

cmd_harness_task_add() {
  harness_require
  local role="${1:-}" title="${2:-}" parent=""
  shift 2 || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --parent) parent="${2:-}"; shift 2 ;;
      *) err "Unknown harness task add arg: $1"; exit 1 ;;
    esac
  done

  [ -z "$role" ] || [ -z "$title" ] && { err "harness task add requires <role> <title>"; exit 1; }

  local phase
  phase="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].harness.phase' "$STATE_FILE")"
  harness_phase_allows_task_add "$role" "$phase" || exit 1

  local id
  id="$(jq -r --argjson idx "$GOAL_IDX" '
    .[$idx].harness.tasks | length as $n
    | "t" + (($n + 1) | tostring)
  ' "$STATE_FILE")"

  local parent_json="null"
  [ -n "$parent" ] && parent_json="$(jq -n --arg p "$parent" '$p')"

  state_mutate --argjson idx "$GOAL_IDX" \
    --arg id "$id" \
    --arg role "$role" \
    --arg title "$title" \
    --argjson parent "$parent_json" \
    '.[$idx].harness.tasks += [{
      id: $id,
      parent: $parent,
      role: $role,
      title: $title,
      state: "PENDING",
      attempts: 0
    }]'

  case "$role" in builder|builder-expert) harness_invalidate "new implementation task" ;; esac
  harness_event "harness" "task_add" "$id role=$role"
  groups_persist_active 2>/dev/null || true
  printf '%s\n' "$id"
}

cmd_harness_task_set() {
  harness_require
  local id="${1:-}" state="${2:-}"
  [ -z "$id" ] || [ -z "$state" ] && { err "harness task set requires <id> <state>"; exit 1; }

  case "$state" in
    PENDING|SPAWNING|RUNNING|DONE|BLOCKED|FAILED) ;;
    *) err "Task state must be: PENDING, SPAWNING, RUNNING, DONE, BLOCKED, or FAILED (use harness task retry|cancel tN to recover or drop a task)"; exit 1 ;;
  esac

  if ! jq -e --argjson idx "$GOAL_IDX" --arg id "$id" \
    '.[$idx].harness.tasks | any(.id == $id)' "$STATE_FILE" >/dev/null; then
    err "Unknown task id: $id"
    exit 1
  fi

  if [ "$state" = RUNNING ] || [ "$state" = DONE ]; then
    jq -e --argjson idx "$GOAL_IDX" --arg id "$id" --arg state "$state" '
      any((.[$idx].harness.spawn_reservations // [])[];
        .task == $id and .agent_id != null and
        (if $state == "DONE" then .state == "completed" else .state == "confirmed" end))
    ' "$STATE_FILE" >/dev/null || {
      goal_error missing_agent "Task $id has no confirmed agent for state $state" \
        "Reserve and launch it: harness spawn <role> <model> <effort> --task $id, then spawn-confirm <reservation> <agent-id>; after it returns run spawn-finish <agent-id> completed --closed before harness task set $id DONE"
      return 1
    }
  fi
  state_mutate --argjson idx "$GOAL_IDX" --arg id "$id" --arg state "$state" '
    .[$idx].harness.tasks |= map(
      if .id == $id then
        .state = $state
        | if $state == "RUNNING" then .attempts += 1 else . end
      else . end
    )
  '

  harness_event "harness" "task_set" "$id=$state"
  groups_persist_active 2>/dev/null || true
  log "Task $id -> $state"
}

harness_impl_tasks_ready() {
  # Returns 0 if at least one builder/builder-expert task exists and all are DONE.
  local info
  info="$(jq -r --argjson idx "$GOAL_IDX" '
    .[$idx].harness.tasks as $t
    | ($t | map(select((.role == "builder" or .role == "builder-expert") and .state != "CANCELLED"))) as $impl
    | {
        count: ($impl | length),
        not_done: ($impl | map(select(.state != "DONE")) | map("\(.id)=\(.state)") | join(", "))
      }
    | "\(.count)\t\(.not_done)"
  ' "$STATE_FILE")"
  local count not_done
  jq -e --argjson idx "$GOAL_IDX" '
    .[$idx].harness as $h | all($h.tasks[] | select((.role == "builder" or .role == "builder-expert") and .state != "CANCELLED");
      . as $t | any(($h.spawn_reservations // [])[]; .task == $t.id and .agent_id == $t.agent_id and .state == "completed"))
  ' "$STATE_FILE" >/dev/null || {
    goal_error missing_agent "Builder tasks require confirmed completed agents" \
      "For each builder task run spawn-confirm after launching and spawn-finish <agent-id> completed --closed when it returns; for a task whose agent was lost use harness task retry tN or harness task cancel tN"
    return 1
  }
  count="$(echo "$info" | cut -f1)"
  not_done="$(echo "$info" | cut -f2-)"
  if [ "${count:-0}" -eq 0 ]; then
    err "IMPLEMENTATION PASS requires at least one non-cancelled builder/builder-expert task (harness task add builder <title>)"
    return 1
  fi
  if [ -n "$not_done" ]; then
    err "IMPLEMENTATION PASS rejected — incomplete tasks: $not_done (finish them, harness task retry tN, or harness task cancel tN)"
    return 1
  fi
  return 0
}

harness_review_evidence_ok() {
  local mode
  mode="$(config_read review_mode)"; mode="${mode:-inline}"
  harness_review_verdict_ok || return
  case "$mode" in
    local)
      if ! (cmd_review_pending >/dev/null 2>&1); then
        err "REVIEW PASS rejected — review pending reports unresolved findings (or no review file). Record UNKNOWN if evidence unavailable."
        return 1
      fi
      ;;
    *)
      if ! (cmd_pending >/dev/null 2>&1); then
        err "REVIEW PASS rejected — pending reports unresolved threads (or PR/gh unavailable). Record UNKNOWN if evidence unavailable."
        return 1
      fi
      ;;
  esac
  return 0
}

harness_discovery_context_ok() {
  # When Planner ran (or is required), discovery_context must be persisted.
  local planner_req
  planner_req="$(jq -r --argjson idx "$GOAL_IDX" \
    'if .[$idx].harness.requirements.planner == false then false else true end' "$STATE_FILE")"
  if [ "$planner_req" != "true" ]; then
    return 0
  fi
  if ! jq -e --argjson idx "$GOAL_IDX" \
    '.[$idx].harness.context.discovery_context
     | type == "object" or (type == "string" and length > 0)' \
    "$STATE_FILE" >/dev/null 2>&1; then
    err "Gate rejected — discovery_context missing (run: harness context put discovery_context)"
    return 1
  fi
  return 0
}

harness_visual_evidence_ok() {
  local req total failed visual_runs
  req="$(jq -r --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" '.[$idx].harness.requirements.visual // false' "$STATE_FILE")"
  if [ "$req" != "true" ]; then
    err "VISUAL PASS rejected — requirements.visual is false"
    return 1
  fi
  harness_completed_role visual-reviewer || return
  visual_runs="$(jq -r --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" '.[$idx].harness.metrics.visual_runs // 0' "$STATE_FILE")"
  if [ "${visual_runs:-0}" -lt 1 ]; then
    err "VISUAL PASS rejected — Visual agent was not spawned (harness spawn visual-reviewer + @visual-reviewer)"
    return 1
  fi
  total="$(jq -r --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" '.[$idx].harness.visual_findings // [] | length' "$STATE_FILE")"
  failed="$(jq -r --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" \
    '((.[$idx].harness.visual_findings // [] | map(select((.repo // ".") == $repo))) | group_by(.viewport) | map(.[-1]) | map(select(.result == "FAIL" and .resolved != true)) | length)' \
    "$STATE_FILE")"
  if [ "${total:-0}" -eq 0 ]; then
    err "VISUAL PASS rejected — no visual observations recorded (run harness visual add)"
    return 1
  fi
  if [ "${failed:-0}" -ne 0 ]; then
    err "VISUAL PASS rejected — $failed open failing observation(s) (harness visual pending; latest result per viewport, unresolved FAILs only)"
    return 1
  fi
  local sha; sha=$(implementation_fingerprint) || return
  jq -e --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" --arg sha "$sha" '
    (.[$idx].harness.visual_findings // [] | map(select((.repo // ".") == $repo))) | group_by(.viewport) | map(.[-1]) | all(.[]; .sha == $sha)
  ' "$STATE_FILE" >/dev/null || { goal_error stale_evidence "viewport observations belong to an older commit" \
    "Re-run the visual-reviewer on the current commit and record every viewport again with harness visual add"; return 1; }
  return 0
}

# Slots that must remain free for required agents not yet spawned.
# Excludes the role currently being spawned when it is itself reserved.
harness_spawn_reserved_remaining() {
  local spawning_role="${1:-}"
  jq -r --argjson idx "$GOAL_IDX" --arg role "$spawning_role" '
    .[$idx].harness as $h
    | ($h.requirements // {}) as $r
    | ($h.metrics // {}) as $m
    | 0
      + (if ($r.visual == true) and (($m.visual_runs // 0) == 0) and ($role != "visual-reviewer") then 1 else 0 end)
  ' "$STATE_FILE"
}

cmd_harness_gate() {
  harness_require
  local name="${1:-}" status="${2:-}" reason="${3:-}"
  [ -z "$name" ] || [ -z "$status" ] && { err "harness gate requires <NAME> <STATUS> [reason]"; exit 1; }

  if [ "$name" = "QA" ]; then
    err "QA was removed from the goal workflow"
    exit 1
  fi

  case "$name" in
    PLAN|IMPLEMENTATION|ANALYSIS|VERIFICATION|REVIEW|VISUAL) ;;
    *) err "Unknown gate: $name"; exit 1 ;;
  esac

  case "$status" in
    NOT_RUN|PASS|FAIL|SKIPPED|UNKNOWN) ;;
    *) err "Gate status must be: NOT_RUN, PASS, FAIL, SKIPPED, UNKNOWN"; exit 1 ;;
  esac

  if [ "$status" = "FAIL" ] || [ "$status" = "SKIPPED" ]; then
    [ -z "$reason" ] && { err "FAIL and SKIPPED require a reason"; exit 1; }
  fi

  # Evidence-backed PASS checks
  if [ "$status" = "PASS" ]; then
    case "$name" in
      PLAN)
        harness_discovery_context_ok || exit 1
        ;;
      IMPLEMENTATION)
        harness_impl_tasks_ready || exit 1
        harness_discovery_context_ok || exit 1
        ;;
      ANALYSIS)
        if [ "${HARNESS_GATE_SOURCE:-}" != "analyze" ]; then
          err "ANALYSIS PASS may only be set by 'analyze' (gitnexus analyze + rtk gain), not manually"
          exit 1
        fi
        ;;
      VERIFICATION)
        if [ "${HARNESS_GATE_SOURCE:-}" != "verify" ]; then
          err "VERIFICATION PASS may only be set by 'verify run' (not manually)"
          exit 1
        fi
        ;;
      REVIEW)
        harness_review_evidence_ok || exit 1
        ;;
      VISUAL)
        harness_visual_evidence_ok || exit 1
        ;;
    esac
  fi

  local sha=""
  if [ "$status" = PASS ] && [ "$name" != PLAN ] && [ "$name" != IMPLEMENTATION ]; then sha=$(implementation_fingerprint) || return; fi
  if [ -n "$reason" ]; then
    state_mutate --argjson idx "$GOAL_IDX" --arg name "$name" --arg status "$status" --arg sha "$sha" --arg reason "$reason" \
      '.[$idx].harness.gates[$name] = {status: $status, reason: $reason, sha:$sha}'
  else
    state_mutate --argjson idx "$GOAL_IDX" --arg name "$name" --arg status "$status" --arg sha "$sha" \
      '.[$idx].harness.gates[$name] = {status: $status, sha:$sha}'
  fi

  case "$name" in ANALYSIS|VERIFICATION|REVIEW|VISUAL)
    state_mutate --argjson idx "$GOAL_IDX" --arg repo "${GOAL_REPO:-.}" --arg name "$name" '
      .[$idx].harness.repo_gates[$repo][$name] = .[$idx].harness.gates[$name]
    ' || return ;;
  esac
  harness_event "harness" "gate" "$name=$status${reason:+ ($reason)}"
  log "Gate $name -> $status"
}

cmd_harness_retry() {
  harness_require
  local counter="${1:-}"
  [ -z "$counter" ] && { err "harness retry requires <rework|escalations|verify_retries>"; exit 1; }

  local field limit_field
  case "$counter" in
    rework) field="rework"; limit_field="max_rework" ;;
    escalations) field="escalations"; limit_field="max_escalations" ;;
    verify_retries) field="verify_retries"; limit_field="max_verify_retries" ;;
    *) err "counter must be: rework, escalations, or verify_retries"; exit 1 ;;
  esac

  local next limit
  next="$(jq -r --argjson idx "$GOAL_IDX" --arg f "$field" \
    '.[$idx].harness.counters[$f] + 1' "$STATE_FILE")"
  limit="$(jq -r --argjson idx "$GOAL_IDX" --arg lf "$limit_field" \
    '.[$idx].harness.limits[$lf]' "$STATE_FILE")"

  state_mutate --argjson idx "$GOAL_IDX" --arg f "$field" --argjson n "$next" \
    '.[$idx].harness.counters[$f] = $n'

  harness_event "harness" "retry" "$field=$next (limit=$limit)"

  if [ "$next" -gt "$limit" ]; then
    state_mutate --argjson idx "$GOAL_IDX" --arg counter "$field" --argjson next "$next" --argjson limit "$limit" '
      .[$idx].harness.phase = "FAILED"
      | .[$idx].harness.blocker = {kind:"retry_budget",counter:$counter,attempt:$next,limit:$limit}
    ' || return
    goal_error retry_budget "Retry limit exceeded for $field: $next > $limit; harness is FAILED (state saved)" \
      "Ask the user whether to continue; if approved raise it with: goal-git.sh harness limit set $limit_field $next, then harness phase REWORK. Otherwise save the blocker: goal-git.sh harness event blocker \"$field limit reached\" and report"
    return 1
  fi

  log "Retry $field: $next / $limit"
}

cmd_harness_visual_add() {
  harness_require
  local viewport="${1:-}" result="${2:-}" note="${3:-}"
  [ -z "$viewport" ] || [ -z "$result" ] && { err "harness visual add requires <viewport> <PASS|FAIL> <note>"; exit 1; }
  case "$result" in
    PASS|FAIL) ;;
    *) err "Visual result must be PASS or FAIL"; exit 1 ;;
  esac
  [ -z "$note" ] && note=""

  local observed_sha
  observed_sha=$(implementation_fingerprint) || return
  local id
  id="$(jq -r --argjson idx "$GOAL_IDX" '
    (.[$idx].harness.visual_findings // []) | length as $n
    | "v" + (($n + 1) | tostring)
  ' "$STATE_FILE")"

  state_mutate --argjson idx "$GOAL_IDX" \
    --arg repo "${GOAL_REPO:-.}" --arg sha "$observed_sha" \
    --arg id "$id" \
    --arg viewport "$viewport" \
    --arg result "$result" \
    --arg note "$note" \
    '
    .[$idx].harness.visual_findings = (
      (.[$idx].harness.visual_findings // [])
      | map(
          if $result == "PASS" and .viewport == $viewport and (.repo // ".") == $repo and .result == "FAIL" and .resolved != true
          then . + {resolved: true, superseded_by: $id}
          else .
          end
        )
      + [{id: $id, viewport: $viewport, result: $result, note: $note, sha:$sha, repo:$repo}]
    )'

  harness_event "harness" "visual" "$id $result $viewport"
  printf '%s\n' "$id"
}

cmd_harness_visual_pending() {
  harness_require
  local failed
  failed="$(jq -r --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" \
    '((.[$idx].harness.visual_findings // [] | map(select((.repo // ".") == $repo))) | group_by(.viewport) | map(.[-1]) | map(select(.result == "FAIL" and .resolved != true)) | length)' \
    "$STATE_FILE")"
  jq --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" '
    ((.[$idx].harness.visual_findings // [] | map(select((.repo // ".") == $repo))) | group_by(.viewport) | map(.[-1])) as $latest
    | {
        total: ((.[$idx].harness.visual_findings // [] | map(select((.repo // ".") == $repo))) | length),
        failed: ($latest | map(select(.result == "FAIL" and .resolved != true)) | length),
        latest: $latest
      }
  ' "$STATE_FILE"
  [ "$failed" -eq 0 ] || exit 1
}

cmd_harness_visual_resolve() {
  harness_require
  local id="${1:-}"
  [ -z "$id" ] && { err "harness visual resolve requires <id>"; exit 1; }
  local found
  found="$(jq -r --argjson idx "$GOAL_IDX" --arg id "$id" \
    '[(.[$idx].harness.visual_findings // [])[] | select(.id == $id)] | length' "$STATE_FILE")"
  if [ "${found:-0}" -eq 0 ]; then
    err "Visual finding not found: $id"
    exit 1
  fi
  state_mutate --argjson idx "$GOAL_IDX" --arg id "$id" \
    '.[$idx].harness.visual_findings = [((.[$idx].harness.visual_findings // [])[]) | if .id == $id then . + {resolved: true} else . end]'
  harness_event "harness" "visual_resolve" "$id"
  log "Resolved visual finding $id (historical row kept)"
}

# Computed (never stored) hint: what MAIN should do next from phase and gates.
harness_next_action_jq() {
  cat <<'JQ'
    def next_action:
      . as $h
      | ($h.gates // {}) as $g
      | ($h.requirements // {}) as $r
      | ($h.tasks // []) as $tasks
      | [$tasks[] | select(.state == "PENDING")] as $pending
      | [$tasks[] | select(.state == "RUNNING" or .state == "SPAWNING")] as $running
      | [$tasks[] | select(.state == "FAILED" or .state == "BLOCKED")] as $broken
      | ($g.REVIEW.status // "NOT_RUN") as $review
      | ($g.VISUAL.status // "NOT_RUN") as $visual
      | (($r.reviewer == false) or $review == "PASS" or $review == "SKIPPED") as $review_ok
      | (($r.visual != true) or $visual == "PASS" or $visual == "SKIPPED") as $visual_ok
      | if $h.phase == "FAILED" then
          "Harness is FAILED" + (if $h.blocker != null then " (" + ($h.blocker.kind // "blocker") + ")" else "" end)
          + ". Fix the cause (harness limit set <key> <n> after user approval, harness reap, harness task retry <id>), then harness phase REWORK; if it needs the user, run harness event blocker \"<reason>\" and report."
        elif $h.phase == "DONE" then
          "Harness is DONE. Deliver: push, pr (pr draft first), clear review threads, then state complete (or issues finish)."
        elif $h.phase == "PLANNED" then
          if ($r.planner != false) and (($g.PLAN.status // "NOT_RUN") != "PASS" and ($g.PLAN.status // "NOT_RUN") != "SKIPPED") then
            "Run the planner: harness brief planner; harness spawn planner <model> <effort>; launch it; spawn-confirm; store harness context put discovery_context; harness gate PLAN PASS."
          else "harness phase BUILDING, then register tasks with harness task add builder <title> (tasks can only be added in BUILDING)." end
        elif $h.phase == "RESEARCHING" then
          "Collect the researcher result, harness context put research_report, then harness phase BUILDING (or PLANNED to re-plan)."
        elif $h.phase == "BUILDING" or $h.phase == "ESCALATED" then
          if ($pending | length) > 0 then
            "Launch " + (if $h.phase == "ESCALATED" then "builder-expert" else ($pending[0].role // "builder") end) + " for task " + $pending[0].id + ": harness brief <role> --task " + $pending[0].id + "; harness spawn <role> <model> <effort> --task " + $pending[0].id + "; launch; spawn-confirm."
          elif ($running | length) > 0 then
            "Running worker(s) " + ($running | map(.id) | join(", ")) + ". Do not poll or sleep: end the turn or do other work; the worker's completion notification resumes you. When each returns: spawn-finish <agent-id> completed --closed, then harness task set <id> DONE (or harness task retry <id> / reap if the agent is gone)."
          elif ($broken | length) > 0 then
            "Task " + ($broken[0].id) + " is " + $broken[0].state + ": harness task retry " + $broken[0].id + ", harness task cancel " + $broken[0].id + ", or escalate (harness phase ESCALATED + builder-expert)."
          elif ($tasks | length) == 0 then "Register implementation tasks: harness task add builder <title>."
          elif ($g.IMPLEMENTATION.status // "NOT_RUN") != "PASS" then "Commit the work (stage <files>, commit), then harness gate IMPLEMENTATION PASS."
          elif ($g.ANALYSIS.status // "NOT_RUN") != "PASS" then "Run goal-git.sh analyze, then harness phase VERIFYING."
          else "harness phase VERIFYING" end
        elif $h.phase == "VERIFYING" then
          if ($g.VERIFICATION.status // "NOT_RUN") != "PASS" then "Run goal-git.sh verify run (fix failures: harness retry verify_retries / REWORK)."
          elif ($review_ok | not) then "harness phase REVIEWING"
          elif ($visual_ok | not) then "harness phase VISUAL_REVIEW"
          else "Run goal-git.sh harness done." end
        elif $h.phase == "REVIEWING" then
          if ($review_ok | not) then
            "Run the reviewer (harness brief reviewer; spawn; launch; spawn-confirm). Findings open: harness retry rework, harness phase REWORK. Clean: harness context put review_verdict, harness gate REVIEW PASS."
          elif ($visual_ok | not) then "harness phase VISUAL_REVIEW"
          else "Run goal-git.sh harness done." end
        elif $h.phase == "VISUAL_REVIEW" then
          if ($visual_ok | not) then "Run the visual-reviewer, record harness visual add per viewport, then harness gate VISUAL PASS (or rework on FAIL)."
          else "Run goal-git.sh harness done." end
        elif $h.phase == "REWORK" then
          "Address the findings: harness phase BUILDING, add or retry tasks (harness task add / task retry), rebuild, analyze, verify and review again."
        else "Run goal-git.sh harness status and follow the phase." end;
JQ
}

cmd_harness_status() {
  harness_require
  jq --argjson idx "$GOAL_IDX" "$(harness_next_action_jq)"'.[$idx].harness | . + {next_action: next_action}' "$STATE_FILE"
}

cmd_harness_event() {
  # Agent-facing: never fails the caller
  # `harness event blocker <reason...>` saves a blocker as a main/blocker event.
  if [ "${1:-}" = blocker ]; then
    shift
    set -- main blocker "$*"
  fi
  local agent="${1:-}" event="${2:-}" detail="${3:-}"
  if [ -z "$agent" ] || [ -z "$event" ]; then
    # Still exit 0 — malformed milestone must not break an agent turn
    return 0
  fi
  shift 2 || true
  if [ $# -gt 0 ]; then
    detail="$*"
  fi
  harness_event "$agent" "$event" "$detail"
  return 0
}

harness_humanize_event() {
  # stdin: snake_case event → "Title case with spaces"
  local e="$1"
  echo "$e" | sed 's/_/ /g' | awk '{
    for (i = 1; i <= NF; i++) {
      $i = toupper(substr($i,1,1)) tolower(substr($i,2))
    }
    print
  }'
}

harness_humanize_agent() {
  local a="$1"
  case "$a" in
    main) echo "MAIN" ;;
    orchestrator) echo "Orchestrator" ;;
    planner) echo "Planner" ;;
    researcher) echo "Researcher" ;;
    builder) echo "Builder" ;;
    builder-expert) echo "Builder Expert" ;;
    reviewer) echo "Reviewer" ;;
    qa) echo "QA" ;;
    visual-reviewer) echo "Visual Reviewer" ;;
    harness) echo "Harness" ;;
    *) echo "$a" | awk '{print toupper(substr($0,1,1)) substr($0,2)}' ;;
  esac
}

cmd_harness_progress() {
  local limit=20 json=false
  while [ $# -gt 0 ]; do
    case "$1" in
      -n)
        limit="${2:-20}"
        shift 2
        ;;
      --json)
        json=true
        shift
        ;;
      *)
        err "Unknown harness progress arg: $1"
        exit 1
        ;;
    esac
  done

  if [ ! -f "$STATE_FILE" ]; then
    err "No state found"
    exit 1
  fi
  require_cmd jq
  refresh_goal_idx

  if [ "$json" = true ]; then
    if jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
      jq --argjson idx "$GOAL_IDX" --argjson n "$limit" \
        '.[$idx].harness.events[-$n:]' "$STATE_FILE"
    else
      echo '[]'
    fi
    return 0
  fi

  local issue phase branch
  issue="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].issue.number // empty' "$STATE_FILE")"
  branch="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].branch // empty' "$STATE_FILE")"
  phase="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].harness.phase // "—"' "$STATE_FILE" 2>/dev/null || echo "—")"

  if [ -n "$issue" ]; then
    echo "Issue #$issue"
  elif [ -n "$branch" ]; then
    echo "Goal: $branch"
  else
    echo "Goal: (active)"
  fi
  echo "Phase: $phase"
  echo ""

  local mode
  mode="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].delivery_mode // empty' "$STATE_FILE")"
  if [ "$mode" = "multi-pr" ]; then
    echo "Delivery groups:"
    jq -r --argjson idx "$GOAL_IDX" '
      .[$idx].delivery_groups // [] | .[] |
      "  \(.id) [\(.status // "planned")] \(.task_type // "?") \(.branch // "")  deps=[\((.depends_on // []) | join(","))]  phase=\(.harness.phase // "—")"
    ' "$STATE_FILE"
    echo ""
  fi

  # Normalize legacy {ts,event} and typed {at,agent,event,issue,detail}
  local events
  events="$(jq -c --argjson idx "$GOAL_IDX" --argjson n "$limit" '
    (.[$idx].harness.events // []) as $ev
    | ($ev | length) as $len
    | ($ev[([0, $len - $n] | max):])
    | map(
        if has("agent") then
          {
            at: (.at // .ts // ""),
            agent: .agent,
            event: .event,
            detail: (.detail // "")
          }
        else
          {
            at: (.ts // .at // ""),
            agent: "harness",
            event: "legacy",
            detail: (.event // "")
          }
        end
      )
  ' "$STATE_FILE" 2>/dev/null || echo '[]')"

  if [ "$(echo "$events" | jq 'length')" -eq 0 ]; then
    echo "(no events yet)"
    return 0
  fi

  echo "$events" | jq -r '.[] | [.at, .agent, .event, .detail] | @tsv' | while IFS=$'\t' read -r at agent event detail; do
    clock="$(echo "$at" | sed -E 's/.*T([0-9]{2}:[0-9]{2}:[0-9]{2}).*/\1/')"
    [ "$clock" = "$at" ] && clock="--:--:--"
    label="$(harness_humanize_agent "$agent")"
    if [ "$event" = "legacy" ]; then
      human="$detail"
      detail=""
    else
      human="$(harness_humanize_event "$event")"
    fi
    if [ -n "$detail" ]; then
      printf '%-8s  %-14s  %s — %s\n' "$clock" "$label" "$human" "$detail"
    else
      printf '%-8s  %-14s  %s\n' "$clock" "$label" "$human"
    fi
  done
}

# Index of the newest unfinished goal of this platform that has a harness
# (hooks run without GOAL_* selectors). Prints nothing when there is none.
platform_goal_idx() {
  [ -f "$STATE_FILE" ] || return 0
  jq -r --arg me "$AGENT_PLATFORM" "$(goal_platform_program)"'
    to_entries | map(select(.value.status == "in_progress" and (.value.kind // "") != "queue"
      and (.value.harness != null) and ((.value | goal_platform) == $me))) | last | .key // empty' "$STATE_FILE" 2>/dev/null || true
}

cmd_harness_hook() {
  # Read Codex/Claude hook JSON from stdin. Emit START/END event. Print JSON for SubagentStop.
  if [ "$AGENT_PLATFORM" = "cursor" ]; then
    echo '{"continue":true,"note":"harness hook not applicable on cursor"}'
    return 0
  fi
  require_cmd jq
  local payload
  payload="$(cat)"
  if [ -z "$payload" ]; then
    # SubagentStop requires valid JSON on exit 0
    echo '{"continue":true}'
    return 0
  fi

  local hook_event agent_type agent_id last_msg first_line hook_idx=""
  hook_event="$(echo "$payload" | jq -r '.hook_event_name // empty')"
  agent_type="$(echo "$payload" | jq -r '.agent_type // "unknown"')"
  agent_id="$(echo "$payload" | jq -r '.agent_id // empty')"
  last_msg="$(echo "$payload" | jq -r '.last_assistant_message // empty')"
  first_line="$(echo "$last_msg" | head -n 1 | tr '\n' ' ' | cut -c1-120)"

  # No GOAL_* selectors in a hook process: target this platform's unfinished goal.
  if [ -n "${GOAL_ID:-}" ]; then refresh_goal_idx 2>/dev/null && hook_idx="$GOAL_IDX" || hook_idx=""
  else hook_idx="$(platform_goal_idx)"; fi
  if [ -z "$hook_idx" ]; then
    echo '{"continue":true}'
    return 0
  fi
  GOAL_IDX="$hook_idx"

  # Show which model/effort this worker runs with. Match its confirmed reservation
  # by agent id; at start it is usually not confirmed yet, so fall back to the
  # unconfirmed reservations of this role when they agree on model and effort.
  local run_task="" run_model="" run_effort="" run_label=""
  IFS='|' read -r run_task run_model run_effort < <(jq -r --argjson idx "$hook_idx" \
    --arg a "$agent_id" --arg role "$agent_type" '
    (.[$idx].spawn_reservations // []) as $all
    | ([$all[] | select($a != "" and .agent_id == $a)] | last) as $mine
    | (if $mine != null then [$mine]
       else [$all[] | select(.role == $role and .agent_id == null and .state == "pending")] end) as $c
    | if ($c | length) > 0 and (($c | map([.model, .effort]) | unique | length) == 1)
        and (($c[0].model // "") != "")
      then [(if ($c | length) == 1 then ($c[0].task // "") else "" end), $c[0].model, ($c[0].effort // "")] | join("|")
      else empty end
  ' "$STATE_FILE" 2>/dev/null) || true
  if [ -n "$run_model" ]; then
    run_label="${run_task:+$run_task }(model $run_model · effort $run_effort)"
  fi

  # A worker launched for a delivery group logs to that group, so per-group
  # progress and status see its completion. The confirmed reservation names it.
  local hook_group=""
  if [ -z "${GOAL_GROUP:-}" ] && [ -n "$agent_id" ]; then
    hook_group="$(jq -r --argjson idx "$hook_idx" --arg a "$agent_id" \
      '[.[$idx].spawn_reservations[]? | select(.agent_id == $a) | .group_id // empty] | last // empty' \
      "$STATE_FILE" 2>/dev/null || true)"
  fi
  if [ -n "$hook_group" ]; then
    local hook_view
    hook_view="$(mktemp)"
    GOAL_ID="$(jq -r --argjson idx "$hook_idx" '.[$idx].id' "$STATE_FILE")"
    GOAL_GROUP="$hook_group" SHARED_STATE_FILE="$STATE_FILE"
    if context_project_group "$STATE_FILE" "$hook_view" 2>/dev/null; then
      GROUP_STATE_VIEW="$hook_view" STATE_FILE="$hook_view"
      trap 'rm -f "$GROUP_STATE_VIEW"' EXIT
    else
      rm -f "$hook_view"; GOAL_GROUP="" STATE_FILE="$SHARED_STATE_FILE"
    fi
  fi

  case "$hook_event" in
    SubagentStart)
      harness_event "$agent_type" "started" \
        "${agent_id:+id=$agent_id}${run_model:+ model=$run_model effort=$run_effort}"
      if [ "$AGENT_PLATFORM" = claude ] && [ -n "$run_label" ]; then
        jq -n --arg msg "${agent_type} ${run_label} started" '{continue: true, systemMessage: $msg}'
      else
        echo '{"continue":true}'
      fi
      ;;
    SubagentStop)
      harness_event "$agent_type" "completed" \
        "${first_line:-id=$agent_id}${run_model:+ [model=$run_model effort=$run_effort]}"
      jq -n --arg msg "${agent_type}${run_label:+ $run_label} completed${first_line:+: $first_line}" \
        '{continue: true, systemMessage: $msg}'
      ;;
    *)
      harness_event "${agent_type:-hook}" "hook" "$hook_event"
      echo '{"continue":true}'
      ;;
  esac
  return 0
}

# Stop hook. Blocks stopping while this platform's goal is unfinished and prints
# {"decision":"block","reason":...} (Claude, Codex) or {"followup_message":...}
# (Cursor). Everything else, including any internal error, allows the stop
# silently: it must never break a session.
cmd_harness_stop_check() {
  local payload=""
  [ -t 0 ] || payload="$(cat 2>/dev/null || true)"
  harness_stop_check_eval "$payload" 2>/dev/null || true
  return 0
}

harness_stop_check_eval() (
  set +e
  command -v jq >/dev/null 2>&1 || exit 0
  [ -f "$STATE_FILE" ] || exit 0
  local idx verdict count fp guard_file guard_fp window now_epoch auth_file auth_at reason
  # Cursor also fires its stop hook when the user aborts or the turn errors: never resume those.
  if [ "$AGENT_PLATFORM" = cursor ]; then
    case "$(printf '%s' "${1:-}" | jq -r '.status // empty' 2>/dev/null)" in aborted|error) exit 0 ;; esac
  fi
  idx="$(platform_goal_idx)"
  [ -n "$idx" ] || exit 0

  # Recent activity only: a goal abandoned long ago must not trap unrelated sessions.
  window="$(config_read stop_check_window)"; window="${window:-180}"
  case "$window" in ''|*[!0-9]*) window=180 ;; esac
  now_epoch="$(date +%s)"
  verdict="$(jq -c --argjson idx "$idx" --argjson now "$now_epoch" --argjson window "$window" \
    "$(harness_next_action_jq)$(delegation_epoch_jq)"'
    .[$idx] as $g | $g.harness as $h
    | ($h.events // []) as $events
    | ($events | map(select(.event != "started" and .event != "completed" and .event != "hook")) | last) as $last
    | (($events | last | .at // "" | epoch) // 0) as $at
    | if $h.phase == "DONE" then {block:false, why:"done"}
      elif any(($g.spawn_reservations // [])[]; .state == "confirmed" and .agent_id != null)
        then {block:false, why:"workers_running"}
      elif $last.event == "blocker" then {block:false, why:"blocker"}
      elif $h.phase == "FAILED" and $h.blocker != null then {block:false, why:"failed_blocker"}
      elif $at == 0 or ($now - $at) > ($window * 60) then {block:false, why:"inactive"}
      else {block:true, goal:($g.goal // $g.branch // ""), phase:$h.phase, next:($h | next_action)} end' \
    "$STATE_FILE")" || exit 0
  [ "$(printf '%s' "$verdict" | jq -r .block)" = true ] || exit 0

  # A forge authentication/permission failure needs the user: allow stopping.
  auth_file="${FORGE_CACHE_DIR:-$PROJECT_ROOT/$AGENT_CONFIG_DIR/cache/forge}/auth-error.json"
  if [ -f "$auth_file" ]; then
    auth_at="$(jq -r '.at // 0' "$auth_file" 2>/dev/null)"
    case "$auth_at" in ''|*[!0-9]*) auth_at=0 ;; esac
    [ $((now_epoch - auth_at)) -gt 86400 ] || exit 0
  fi

  # Consecutive blocks without any state change: stop after 3 so a stuck loop
  # (or a model that cannot make progress) is always allowed to end.
  fp="$(cksum < "$STATE_FILE" | awk '{print $1 "-" $2}')"
  guard_file="$PROJECT_ROOT/$AGENT_CONFIG_DIR/stop-guard.json"
  count=0
  if [ -f "$guard_file" ]; then
    guard_fp="$(jq -r '.fp // ""' "$guard_file" 2>/dev/null)"
    [ "$guard_fp" != "$fp" ] || count="$(jq -r '.count // 0' "$guard_file" 2>/dev/null)"
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
  fi
  [ "$count" -lt 3 ] || exit 0
  jq -cn --arg fp "$fp" --argjson count "$((count + 1))" '{fp:$fp,count:$count}' > "$guard_file" 2>/dev/null || exit 0

  reason="$(printf '%s' "$verdict" | jq -r '
    "Goal \"" + .goal + "\" is not finished (harness phase " + .phase + "). Do not stop yet. Next: " + .next
    + " Keep going until goal-git.sh harness done exits 0 and delivery is recorded. If you are genuinely blocked (needs the user, authentication, a decision), save it with goal-git.sh harness event blocker \"<reason>\" and then stop."')" || exit 0
  if [ "$AGENT_PLATFORM" = cursor ]; then
    jq -cn --arg reason "$reason" '{followup_message:$reason}'
  else
    jq -cn --arg reason "$reason" '{decision:"block",reason:$reason}'
  fi
)

cmd_harness_done() {
  require_work_goal || return 1
  harness_require

  harness_require_current_evidence || return
  jq -e --argjson idx "$GOAL_IDX" '.[$idx] |
    .harness.phase != "FAILED" and
    all(.harness.tasks[]?; .state == "DONE" or .state == "CANCELLED") and
    all((.harness.spawn_reservations // [])[]; .state == "failed" or (.state == "completed" and .closed == true))' "$STATE_FILE" >/dev/null || {
    goal_error incomplete "Harness is failed, tasks remain, or agents/reservations are still active" \
      "Run harness status (next_action). FAILED: harness phase REWORK after fixing the cause. Open tasks: harness task retry|cancel tN. Live agents: spawn-finish <agent-id> completed --closed, or harness reap after a restart"; return 1;
  }
  local required
  required="$(jq -c --argjson idx "$GOAL_IDX" '
    .[$idx].harness.requirements as $r
    | (if ($r.planner == false) then [] else ["PLAN"] end)
      + ["IMPLEMENTATION","ANALYSIS","VERIFICATION"]
      + (if ($r.reviewer == false) then [] else ["REVIEW"] end)
      + (if ($r.visual == true) then ["VISUAL"] else [] end)
  ' "$STATE_FILE")"

  local blockers
  blockers="$(jq -c --argjson idx "$GOAL_IDX" --argjson req "$required" '
    .[$idx].harness.gates as $g
    | $req
    | map(
        . as $name
        | $g[$name] as $gate
        | if ($gate.status == "PASS") then empty
          elif ($gate.status == "SKIPPED" and ($name == "PLAN" or $name == "REVIEW")) then empty
          else {gate: $name, status: ($gate.status // "NOT_RUN"), reason: ($gate.reason // "")}
          end
      )
  ' "$STATE_FILE")"

  local count
  count="$(echo "$blockers" | jq 'length')"
  if [ "$count" -gt 0 ]; then
    err "Definition of DONE not met — blocking gates (see harness status next_action):"
    echo "$blockers" | jq .
    exit 1
  fi

  local phase
  phase="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].harness.phase' "$STATE_FILE")"
  if [ "$phase" != "DONE" ]; then
    if harness_phase_allowed "$phase" "DONE"; then
      state_mutate --argjson idx "$GOAL_IDX" '.[$idx].harness.phase = "DONE"'
      harness_event "harness" "phase" "$phase -> DONE (harness done)"
    else
      err "Cannot mark DONE from phase $phase — transition to DONE first or fix gates"
      exit 1
    fi
  fi

  log "Harness DONE — all required gates passed"
  harness_get
}


cmd_harness_budget_set() {
  harness_require
  local key="${1:-}" val="${2:-}"
  [ -z "$key" ] || [ -z "$val" ] && { err "harness budget set requires <key> <n>"; exit 1; }
  case "$key" in
    max_total_spawns|max_planner_runs|max_researcher_runs|max_builder_expert_runs|max_reviewer_runs|max_visual_runs) ;;
    *) err "Unknown budget key: $key"; exit 1 ;;
  esac
  if ! [[ "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ]; then
    err "budget value must be a positive integer"
    exit 1
  fi
  state_mutate --argjson idx "$GOAL_IDX" --arg k "$key" --argjson v "$val" \
    '.[$idx].harness.budget[$k] = $v'
  harness_event "harness" "budget_set" "$key=$val"
  log "Budget $key -> $val"
  jq --argjson idx "$GOAL_IDX" '.[$idx].harness.budget' "$STATE_FILE"
}

cmd_harness_limit_set() {
  harness_require
  local key="${1:-}" val="${2:-}"
  case "$key" in
    max_rework|max_escalations|max_verify_retries) ;;
    *) err "harness limit set <max_rework|max_escalations|max_verify_retries> <n>"; return 1 ;;
  esac
  [[ "$val" =~ ^[0-9]+$ ]] && [ "$val" -ge 1 ] || { err "limit value must be a positive integer"; return 1; }
  state_mutate --argjson idx "$GOAL_IDX" --arg k "$key" --argjson v "$val" '.[$idx].harness.limits[$k] = $v'
  harness_event "harness" "limit_set" "$key=$val"
  log "Limit $key -> $val"
}

cmd_harness_metrics() {
  harness_require
  jq --argjson idx "$GOAL_IDX" '{metrics: .[$idx].harness.metrics, budget: .[$idx].harness.budget, complexity: .[$idx].harness.complexity}' "$STATE_FILE"
}

cmd_harness_context_put() {
  harness_require
  local name="${1:-}" src="${2:--}"
  [ -z "$name" ] && { err "harness context put requires <name> [file|-]"; exit 1; }
  [[ "$name" =~ ^[a-z][a-z0-9_]{2,40}$ ]] || {
    err "Context name must be snake_case (^[a-z][a-z0-9_]{2,40}\$); got: $name"
    exit 1
  }

  local payload
  if [ "$src" = "-" ] || [ -z "$src" ]; then
    payload="$(cat)"
  else
    [ -f "$src" ] || { err "Context file not found: $src"; exit 1; }
    payload="$(cat "$src")"
  fi
  echo "$payload" | jq -e . >/dev/null || { err "Context payload must be valid JSON"; exit 1; }

  if [ "$name" = "review_verdict" ]; then
    echo "$payload" | jq -e '
      .verdict == "LGTM" and (.sha | type) == "string" and (.sha | length) > 0
    ' >/dev/null || {
      err "review_verdict requires JSON {\"verdict\":\"LGTM\",\"sha\":\"<commit>\"}"
      exit 1
    }
  fi

  # Mirror well-known handoffs for resume convenience
  mkdir -p "$PROJECT_ROOT/$AGENT_CONFIG_DIR"
  case "$name" in
    discovery_context) printf '%s\n' "$payload" > "$PROJECT_ROOT/$AGENT_CONFIG_DIR/discovery-context.json" ;;
    repo_context) printf '%s\n' "$payload" > "$PROJECT_ROOT/$AGENT_CONFIG_DIR/repo-context.json" ;;
    queue_plan) printf '%s\n' "$payload" > "$PROJECT_ROOT/$AGENT_CONFIG_DIR/queue-plan.json" ;;
  esac

  state_mutate --argjson idx "$GOAL_IDX" --arg repo "${GOAL_REPO:-.}" --arg name "$name" --argjson payload "$payload" \
    '.[$idx].harness.context[$name] = $payload
      | if $name == "review_verdict" then .[$idx].harness.context.repo_review_verdict[$repo] = $payload else . end'
  harness_event "harness" "context_put" "$name"
  log "Stored harness context: $name"
}

cmd_harness_context_get() {
  harness_require
  local name="${1:-}"
  [ -z "$name" ] && { err "harness context get requires <name>"; exit 1; }
  jq --argjson idx "$GOAL_IDX" --arg name "$name" \
    '.[$idx].harness.context[$name] // empty' "$STATE_FILE"
}

# Write a worker brief file so spawn_agent messages stay short (no backticks).
cmd_harness_brief() {
  harness_require
  require_active_goal
  refresh_goal_idx
  local role="${1:-}" task=""
  [ -n "$role" ] || { err "harness brief requires <role> [--task tN]"; exit 1; }
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) [ $# -ge 2 ] || return 1; task="$2"; shift 2 ;;
      *) err "Unknown brief argument: $1"; exit 1 ;;
    esac
  done
  case "$role" in
    qa) err "QA was removed from the goal workflow"; exit 1 ;;
    planner|researcher|builder|builder-expert|reviewer|visual-reviewer) ;;
    *) err "Unknown role for brief: $role"; exit 1 ;;
  esac

  local ctx wd goal_id run_id issue group repo issue_repo branch base source_json task_json group_json='null'
  # Temporarily apply GOAL_TASK for path resolution when provided.
  if [ -n "$task" ]; then
    GOAL_TASK="$task"
  fi
  ctx=$(cmd_context) || return
  wd=$(printf '%s' "$ctx" | jq -r .TARGET_WORKTREE)
  goal_id=$(printf '%s' "$ctx" | jq -r .GOAL_ID)
  run_id=$(printf '%s' "$ctx" | jq -r '.GOAL_RUN_ID // empty')
  issue=$(printf '%s' "$ctx" | jq -r '.GOAL_ISSUE // empty')
  group=$(printf '%s' "$ctx" | jq -r '.GOAL_GROUP // empty')
  repo=$(printf '%s' "$ctx" | jq -r '.GOAL_REPO // "."')
  issue_repo=$(printf '%s' "$ctx" | jq -r '.GOAL_ISSUE_REPO // empty')
  branch=$(printf '%s' "$ctx" | jq -r .branch)
  base=$(printf '%s' "$ctx" | jq -r '.base_branch // empty')
  source_json=$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].source // {}' "$STATE_FILE")
  if [ -n "$group" ]; then
    # A group with its own source snapshot must not see its siblings' tasks.
    group_json=$(jq -c --argjson idx "$GOAL_IDX" --arg gid "$group" \
      '((.[$idx].delivery_groups // []) | map(select(.id == $gid)) | .[0]) // null' "$STATE_FILE")
    source_json=$(jq -cn --argjson g "$group_json" --argjson s "$source_json" '$g.source // $s')
  fi
  task_json='null'
  if [ -n "$task" ]; then
    task_json=$(jq -c --argjson idx "$GOAL_IDX" --arg task "$task" \
      '((.[$idx].harness.tasks // []) | map(select(.id == $task)) | .[0]) // null' "$STATE_FILE")
  fi

  local briefs_dir slug out is_queue=false issues_json goal_git_path
  briefs_dir="$PROJECT_ROOT/$AGENT_CONFIG_DIR/briefs"
  mkdir -p "$briefs_dir"
  # slugify cuts at 50 characters; a goal uuid would push the role and task out.
  slug="$(slugify "$goal_id")-$(slugify "${role}-${task:-root}")"
  # Groups of one goal run at the same time: never share a brief path.
  [ -z "$group" ] || slug="${slug}-${group}"
  out="$briefs_dir/${slug}.md"
  goal_git_path="$PROJECT_ROOT/$AGENT_CONFIG_DIR/scripts/goal-git.sh"
  if jq -e --argjson idx "$GOAL_IDX" '.[$idx].kind == "queue"' "$STATE_FILE" >/dev/null 2>&1; then
    is_queue=true
    issues_json=$(jq -c --argjson idx "$GOAL_IDX" '.[$idx].issues // []' "$STATE_FILE")
  fi

  {
    printf '# Worker brief: %s\n\n' "$role"
    printf '## Selectors (export in every shell)\n\n'
    printf '```bash\n'
    printf "export GOAL_ID='%s'\n" "$goal_id"
    printf "export GOAL_RUN_ID='%s'\n" "$run_id"
    printf "export GOAL_ISSUE='%s'\n" "$issue"
    printf "export GOAL_GROUP='%s'\n" "$group"
    printf "export GOAL_TASK='%s'\n" "${task}"
    printf "export GOAL_REPO='%s'\n" "$repo"
    printf "export GOAL_ISSUE_REPO='%s'\n" "$issue_repo"
    printf "GOAL_GIT='%s'\n" "$goal_git_path"
    printf '```\n\n'
    printf '## Paths\n\n'
    printf -- '- WORKFLOW_ROOT: `%s`\n' "$PROJECT_ROOT"
    printf -- '- TARGET_WORKTREE: `%s`\n' "$wd"
    printf -- '- GOAL_GIT: `%s`\n' "$goal_git_path"
    if [ "$is_queue" = true ]; then
      printf -- '- Queue planning: no issue branch yet — do not mutate branches or worktrees.\n\n'
    else
      printf -- '- branch: `%s` (base: `%s`)\n\n' "$branch" "$base"
    fi
    printf '## Rules\n\n'
    printf -- '- Use only the root GOAL_GIT above. Do not invent helper paths from the worktree.\n'
    printf -- '- Carry every selector on every shell invocation.\n'
    if [ "$is_queue" = true ]; then
      printf -- '- Queue mode: return ## Issue Execution Plan only. Do not start issues or create branches.\n'
      printf -- '- After planning, MAIN stores the plan with harness context put queue_plan and issues plan done.\n'
    else
      printf -- '- Edit/check only TARGET_WORKTREE. Do not write harness/review/state.\n'
    fi
    printf -- '- Never run raw gh/glab or web search for forge operations.\n'
    printf -- '- Never edit `%s/scripts` during a run.\n\n' "$AGENT_CONFIG_DIR"
    if [ "$group_json" != "null" ]; then
      printf '## Your delivery group\n\n'
      printf 'Work only on this group. Other workers build the other groups of this goal in\n'
      printf 'their own worktrees: do not start, edit or fix their tasks.\n\n```json\n'
      printf '%s\n' "$group_json" | jq '{id,title,task_ids,reference,files,acceptance_checks,depends_on,reason}'
      printf '```\n\n'
    fi
    printf '## Source\n\n```json\n'
    printf '%s\n' "$source_json" | jq .
    printf '```\n\n'
    if [ "$is_queue" = true ]; then
      printf '## Queue issues\n\n```json\n'
      printf '%s\n' "$issues_json" | jq .
      printf '```\n\n'
      printf '## Queue planning instructions\n\n'
      printf 'Order dependencies, predict file ownership, and form batches of disjoint issues\n'
      printf '(width at most configured concurrency). Multi-repo queues are sequential.\n'
      printf 'Return JSON suitable for harness context put queue_plan under ## Issue Execution Plan.\n\n'
    fi
    if [ "$task_json" != "null" ]; then
      printf '## Assigned task\n\n```json\n'
      printf '%s\n' "$task_json" | jq .
      printf '```\n\n'
    fi
    printf '## Compact context\n\n'
    jq -r --argjson idx "$GOAL_IDX" '
      .[$idx].harness.context // {}
      | to_entries
      | map(select(.key | IN("discovery_context","research_report","implementation_plan","queue_plan")))
      | if length == 0 then "(none stored)" else
          map("### " + .key + "\n\n```json\n" + (.value | tostring) + "\n```") | join("\n\n")
        end
    ' "$STATE_FILE"
    printf '\n\n## Handoff required\n\n'
    if [ "$is_queue" = true ]; then
      printf 'Return ## Issue Execution Plan (JSON for queue_plan) plus ## Agent output / ## Handoff.\n'
    else
      printf 'Return ## Agent output, ## Milestones, and ## Handoff with task_id, task_result,\n'
      printf 'status, files_staged, checks_run, findings_addressed, decisions, notes, next_action.\n'
    fi
    printf '\n## Launch\n\n'
    if [ "$AGENT_PLATFORM" = "claude" ]; then
      printf 'Agent(subagent_type="%s", model=<reserved model>, description="%s %s", prompt="Read and follow your brief: %s")\n' "$role" "$role" "${task:-root}" "$out"
      printf 'Then run harness spawn-confirm <reservation> <agentId from the Agent tool result>.\n'
    elif [ "$AGENT_PLATFORM" = "cursor" ]; then
      printf 'Launch with the Agent/Task tool: subagent `%s`, prompt `Read and follow your brief: %s`\n' "$role" "$out"
    else
      printf 'spawn_agent({agent_type, model, reasoning_effort, fork_context:false, message:"Read and follow your brief: %s"})\n' "$out"
    fi
    printf '\n## Notes from MAIN\n\n'
    printf '(MAIN may append rework findings below this line.)\n'
  } > "$out"

  log "Wrote worker brief: $out"
  printf '%s\n' "$out"
}

cmd_harness() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    init) cmd_harness_init "$@" ;;
    phase) cmd_harness_phase "$@" ;;
    task)
      case "${1:-}" in
        add) shift; cmd_harness_task_add "$@" ;;
        set) shift; cmd_harness_task_set "$@" ;;
        retry) shift; cmd_harness_task_retry "$@" ;;
        cancel) shift; cmd_harness_task_cancel "$@" ;;
        *) err "harness task subcommand must be add, set, retry or cancel"; exit 1 ;;
      esac
      ;;
    gate) cmd_harness_gate "$@" ;;
    retry) cmd_harness_retry "$@" ;;
    limit)
      case "${1:-}" in
        set) shift; cmd_harness_limit_set "$@" ;;
        *) err "harness limit subcommand must be set"; exit 1 ;;
      esac
      ;;
    qa)
      err "QA was removed from the goal workflow"
      exit 1
      ;;
    visual)
      case "${1:-}" in
        add) shift; cmd_harness_visual_add "$@" ;;
        pending) cmd_harness_visual_pending ;;
        resolve) shift; cmd_harness_visual_resolve "$@" ;;
        *) err "harness visual subcommand must be add, pending, or resolve"; exit 1 ;;
      esac
      ;;
    status) cmd_harness_status ;;
    event) cmd_harness_event "$@" ;;
    progress) cmd_harness_progress "$@" ;;
    hook) cmd_harness_hook "$@" ;;
    stop-check) cmd_harness_stop_check "$@" ;;
    reap) cmd_harness_reap "$@" ;;
    spawn) cmd_harness_spawn "$@" ;;
    spawn-confirm) cmd_harness_spawn_confirm "$@" ;;
    spawn-fail) cmd_harness_spawn_fail "$@" ;;
    spawn-finish) cmd_harness_spawn_finish "$@" ;;
    metrics) cmd_harness_metrics ;;
    budget)
      case "${1:-}" in
        set) shift; cmd_harness_budget_set "$@" ;;
        *) err "harness budget subcommand must be set"; exit 1 ;;
      esac
      ;;
    context)
      case "${1:-}" in
        put) shift; cmd_harness_context_put "$@" ;;
        get) shift; cmd_harness_context_get "$@" ;;
        *) err "harness context subcommand must be put or get"; exit 1 ;;
      esac
      ;;
    brief) cmd_harness_brief "$@" ;;
    done) cmd_harness_done ;;
    recover-spawn) cmd_harness_recover_spawn ;;
    *) err "harness subcommand must be: init, phase, task, gate, retry, limit, visual, event, progress, hook, stop-check, spawn, spawn-confirm, spawn-fail, spawn-finish, reap, metrics, budget, context, brief, status, done, recover-spawn"; exit 1 ;;
  esac
}

# --- Verify ---

verify_detect_checks() {
  local wd="$1"
  local checks='[]'

  if [ -f "$CONFIG_FILE" ]; then
    local override
    override="$(jq -c '.verify_commands // empty' "$CONFIG_FILE" 2>/dev/null || true)"
    if [ -n "$override" ] && [ "$override" != "null" ] && [ "$override" != "[]" ]; then
      echo "$override"
      return 0
    fi
  fi

  add_check() {
    local name="$1" cmd="$2"
    checks="$(echo "$checks" | jq -c --arg n "$name" --arg c "$cmd" '. + [{name: $n, cmd: $c}]')"
  }

  # Single-command override (config put verify_cmd '<command>').
  if [ -f "$CONFIG_FILE" ]; then
    local single
    single="$(jq -r '.verify_cmd // empty | select(type == "string")' "$CONFIG_FILE" 2>/dev/null || true)"
    if [ -n "$single" ]; then
      add_check verify "$single"
      echo "$checks"
      return 0
    fi
  fi

  if [ -f "$wd/package.json" ]; then
    local pkg_mgr="npm run"
    [ -f "$wd/pnpm-lock.yaml" ] && pkg_mgr="pnpm run"
    [ -f "$wd/yarn.lock" ] && pkg_mgr="yarn"
    if [ -f "$wd/bun.lockb" ] || [ -f "$wd/bun.lock" ]; then
      pkg_mgr="bun run"
    fi
    for script in build test lint typecheck "format:check"; do
      if jq -e --arg s "$script" '.scripts[$s]' "$wd/package.json" >/dev/null 2>&1; then
        if [ "$pkg_mgr" = "yarn" ]; then
          add_check "$script" "yarn $script"
        else
          add_check "$script" "$pkg_mgr $script"
        fi
      fi
    done
  fi

  if [ -f "$wd/go.mod" ]; then
    if command -v go >/dev/null 2>&1; then
      add_check "go-build" "go build ./..."
      add_check "go-test" "go test ./..."
      add_check "go-vet" "go vet ./..."
    fi
  fi

  if [ -f "$wd/Cargo.toml" ]; then
    if command -v cargo >/dev/null 2>&1; then
      add_check "cargo-build" "cargo build"
      add_check "cargo-test" "cargo test"
      add_check "cargo-clippy" "cargo clippy -- -D warnings"
      add_check "cargo-fmt" "cargo fmt --check"
    fi
  fi

  if [ -f "$wd/pyproject.toml" ] || [ -f "$wd/pytest.ini" ] || [ -d "$wd/tests" ]; then
    command -v pytest >/dev/null 2>&1 && add_check "pytest" "pytest"
    command -v ruff >/dev/null 2>&1 && add_check "ruff" "ruff check"
    command -v mypy >/dev/null 2>&1 && add_check "mypy" "mypy ."
  fi

  if [ -f "$wd/pom.xml" ]; then
    command -v mvn >/dev/null 2>&1 && add_check "maven-verify" "mvn -q -B verify"
  fi

  if [ -f "$wd/gradlew" ]; then
    add_check "gradle-build" "./gradlew build test"
  elif [ -f "$wd/build.gradle" ] || [ -f "$wd/build.gradle.kts" ]; then
    command -v gradle >/dev/null 2>&1 && add_check "gradle-build" "gradle build test"
  fi

  if [ -f "$wd/Makefile" ]; then
    for t in build test lint; do
      if grep -qE "^${t}:" "$wd/Makefile" 2>/dev/null; then
        add_check "make-$t" "make $t"
      fi
    done
  fi

  if [ -f "$wd/composer.json" ]; then
    for script in test lint; do
      if jq -e --arg s "$script" '.scripts[$s]' "$wd/composer.json" >/dev/null 2>&1; then
        add_check "composer-$script" "composer $script"
      fi
    done
  fi

  echo "$checks"
}

cmd_verify_detect() {
  require_cmd jq
  refresh_goal_idx
  local wd
  wd="$(goal_workdir)"
  verify_detect_checks "$wd" | jq .
}

cmd_verify_run() {
  require_cmd jq
  require_work_goal || return 1
  local wd only="" none_ok=false vtimeout
  wd="$(repo_dir "${GOAL_REPO:-.}")"
  local verified_sha
  verified_sha=$(implementation_fingerprint) || return
  vtimeout="$(config_read verify_timeout)"; vtimeout="${vtimeout:-900}"
  [[ "$vtimeout" =~ ^[0-9]+$ ]] || vtimeout=900

  while [ $# -gt 0 ]; do
    case "$1" in
      --only)
        only="${2:-}"
        shift 2
        ;;
      --none-detected-ok)
        none_ok=true
        shift
        ;;
      *)
        err "Unknown verify run arg: $1"
        exit 1
        ;;
    esac
  done

  local checks full_count
  checks="$(verify_detect_checks "$wd")"
  full_count=$(printf '%s' "$checks" | jq length)

  if [ -n "$only" ]; then
    checks="$(echo "$checks" | jq -c --arg only "$only" '
      ($only | split(",")) as $want
      | map(select(.name as $n | $want | index($n)))
    ')"
  fi

  local count
  count="$(echo "$checks" | jq "length")"
  if [ "$count" -eq 0 ]; then
    local trivial=false allow_none
    allow_none="$(config_read verify_allow_none)"
    if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness.complexity == "TRIVIAL"' "$STATE_FILE" >/dev/null 2>&1; then trivial=true; fi
    if [ "$none_ok" = true ] && [ -z "$only" ] && { [ "$trivial" = true ] || [ "$allow_none" = true ]; }; then
      warn "No verification checks detected; accepted (--none-detected-ok on a TRIVIAL goal / verify_allow_none)"
      local empty_report
      empty_report="$(jq -n --arg sha "$verified_sha" '{sha:$sha,overall:"PASS",results:[],note:"no checks detected"}')"
      echo "$empty_report" | jq .
      if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
        state_mutate --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" --argjson report "$empty_report" '.[$idx].harness.context.verification_report = $report | .[$idx].harness.context.verification_reports[$repo] = $report'
        HARNESS_GATE_SOURCE=verify cmd_harness_gate VERIFICATION PASS "no checks detected (accepted)"
      fi
      return 0
    fi
    warn "No verification checks detected"
    if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
      cmd_harness_gate VERIFICATION UNKNOWN "no checks detected"
    fi
    echo '{"overall":"UNKNOWN","results":[]}'
    goal_error verify_none "No verification checks detected for $wd" \
      "Define one: goal-git.sh config put verify_cmd '<command>' (or verify_commands as [{name,cmd}]); for a TRIVIAL goal with nothing to run use verify run --none-detected-ok"
    return 1
  fi

  local results='[]'
  local overall="PASS"
  [ "$count" -eq "$full_count" ] || overall="UNKNOWN"
  local i=0
  while [ "$i" -lt "$count" ]; do
    local name cmd
    name="$(echo "$checks" | jq -r --argjson i "$i" '.[$i].name')"
    cmd="$(echo "$checks" | jq -r --argjson i "$i" '.[$i].cmd')"

    log "verify: $name → $cmd"
    local outfile exit_code status suggested
    outfile="$(mktemp)"
    set +e
    # No stdin, CI=1 and a hard timeout: a check must never wait on a prompt or hang the run.
    (cd "$wd" && CI=1 goal_timeout "$vtimeout" bash -c "$cmd") </dev/null >"$outfile" 2>&1
    exit_code=$?
    set -e

    if [ "$exit_code" -eq 0 ]; then
      status="PASS"
      suggested="none"
    elif [ "$exit_code" -eq 124 ] || [ "$exit_code" -eq 137 ]; then
      status="FAIL"
      overall="FAIL"
      suggested="check exceeded verify_timeout (${vtimeout}s): fix the hang, or raise it with config put verify_timeout <seconds>; then re-run verify"
    elif [ "$exit_code" -eq 127 ] || \
         printf '%s' "$(cat "$outfile")" | grep -Eqi \
           'command not found|not found in PATH|No such file or directory:.*(lint|go|node|npm|yarn|pnpm|cargo|python)|golangci-lint:.*(not found|No such file)|make:.*No rule to make target'; then
      status="UNKNOWN"
      suggested="install missing tooling or set verify_commands in goal-config.json; then re-run verify"
      [ "$overall" = "PASS" ] && overall="UNKNOWN"
    else
      status="FAIL"
      overall="FAIL"
      suggested="fix failing check then re-run verify"
    fi

    local tail_out
    tail_out="$(tail -n 40 "$outfile" | tr "\n" " " | cut -c1-500)"
    rm -f "$outfile"

    printf "%s | %s | exit=%s | %s | %s | %s\n" \
      "$name" "$cmd" "$exit_code" "$status" "$name" "$suggested" >&2

    results="$(echo "$results" | jq -c \
      --arg name "$name" \
      --arg cmd "$cmd" \
      --argjson code "$exit_code" \
      --arg status "$status" \
      --arg affected "$name" \
      --arg suggested "$suggested" \
      --arg output "$tail_out" \
      '. + [{name:$name,command:$cmd,exit:$code,status:$status,affected:$affected,suggested:$suggested,output:$output}]')"

    i=$((i + 1))
  done

  local report
  report="$(jq -n --arg sha "$verified_sha" --arg overall "$overall" --argjson results "$results" \
    '{sha:$sha,overall: $overall, results: $results}')"
  echo "$report" | jq .

  if [ -f "$STATE_FILE" ] && jq -e --argjson idx "$GOAL_IDX" '.[$idx].harness' "$STATE_FILE" >/dev/null 2>&1; then
    state_mutate --arg repo "${GOAL_REPO:-.}" --argjson idx "$GOAL_IDX" --argjson report "$report" '.[$idx].harness.context.verification_report = $report | .[$idx].harness.context.verification_reports[$repo] = $report'
    case "$overall" in
      PASS) HARNESS_GATE_SOURCE=verify cmd_harness_gate VERIFICATION PASS ;;
      FAIL) HARNESS_GATE_SOURCE=verify cmd_harness_gate VERIFICATION FAIL "one or more checks failed" ;;
      UNKNOWN) HARNESS_GATE_SOURCE=verify cmd_harness_gate VERIFICATION UNKNOWN "one or more checks unknown" ;;
    esac
  fi

  [ "$overall" = "PASS" ] || exit 1
}

cmd_verify() {
  case "${1:-}" in
    detect) cmd_verify_detect ;;
    run) shift; cmd_verify_run "$@" ;;
    *) err "verify subcommand must be detect or run"; exit 1 ;;
  esac
}

# --- Route ---

cmd_route_detect() {
  require_cmd git jq
  [ ! -f "$STATE_FILE" ] && { err "No state found — run 'start' first"; exit 1; }
  state_ensure_array
  refresh_goal_idx

  local base files figma_enabled visual_mode
  base="$(jq -r --argjson idx "$GOAL_IDX" '.[$idx].base_branch // "main"' "$STATE_FILE")"
  figma_enabled="$(config_read figma_enabled)"; figma_enabled="${figma_enabled:-false}"
  visual_mode="$(config_read visual_mode)"; visual_mode="${visual_mode:-auto}"

  local wd
  wd="$(goal_workdir)"
  files="$(cd "$wd" && (git diff --name-only "origin/$base...HEAD" 2>/dev/null || git diff --name-only "$base...HEAD" 2>/dev/null || true))"

  local ui=0 business=0
  local evidence=""
  local biz_re='/(api|routes|controllers|handlers|resolvers|graphql|services|usecases|domain|features|workflows|migrations)/|(openapi|swagger)|schema\.prisma|\.proto$'
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    if echo "$f" | grep -qiE '\.(tsx|jsx|vue|svelte|css|scss|sass|less|html)$|/(components|pages|views|ui|app)/'; then
      ui=1
      if [ -z "$evidence" ]; then
        evidence="$f"
      else
        evidence="$evidence, $f"
      fi
    elif echo "$f" | grep -qiE "$biz_re"; then
      business=1
      if [ -z "$evidence" ]; then
        evidence="$f"
      else
        evidence="$evidence, $f"
      fi
    fi
  done <<< "$files"

  local route="backend"
  local reasons=""

  add_reason() {
    if [ -z "$reasons" ]; then
      reasons="$1"
    else
      reasons="$reasons,$1"
    fi
  }

  if [ "$visual_mode" = "always" ] || [ "$figma_enabled" = "true" ] || [ "$ui" -eq 1 ]; then
    if [ "$visual_mode" != "never" ]; then
      route="frontend"
      [ "$ui" -eq 1 ] && add_reason "ui_files"
      [ "$figma_enabled" = "true" ] && add_reason "figma_enabled"
      [ "$visual_mode" = "always" ] && add_reason "visual_mode=always"
    fi
  fi

  if [ "$route" != "frontend" ]; then
    if [ "$business" -eq 1 ]; then
      route="feature"
      add_reason "business_paths"
    elif [ -n "$files" ]; then
      route="backend"
      add_reason "internal_non_ui"
    else
      route="backend"
      add_reason "no_diff_default_backend"
    fi
  fi

  local figma_json
  figma_json="$([ "$figma_enabled" = "true" ] && echo true || echo false)"

  jq -n \
    --arg route "$route" \
    --arg evidence "${evidence:-none}" \
    --arg reasons "$reasons" \
    --arg visual_mode "$visual_mode" \
    --argjson figma_enabled "$figma_json" \
    '{
      route: $route,
      baseline: true,
      evidence: $evidence,
      reasons: $reasons,
      visual_mode: $visual_mode,
      figma_enabled: $figma_enabled
    }'
}

cmd_route() {
  case "${1:-}" in
    detect) cmd_route_detect ;;
    *) err "route subcommand must be detect"; exit 1 ;;
  esac
}

cmd_codex_ensure_user_config() {
  if [ "$AGENT_PLATFORM" != "codex" ]; then
    log "codex ensure-user-config: not applicable on $AGENT_PLATFORM"
    return 0
  fi
  local codex_home="${CODEX_HOME:-$HOME/.codex}"
  local cfg="$codex_home/config.toml"
  mkdir -p "$codex_home"

  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not found — appending Codex trust to $cfg"
    if ! grep -qF "[projects.\"$PROJECT_ROOT\"]" "$cfg"; then
      printf '\n[projects."%s"]\ntrust_level = "trusted"\n' "$PROJECT_ROOT" >> "$cfg"
    fi
    log "Wrote $cfg (fallback). Start a NEW Codex session so it loads."
    return 0
  fi

  GOAL_PROJECT_ROOT="$PROJECT_ROOT" python3 - "$cfg" <<'PY'
import os, pathlib, re, sys

cfg_path = pathlib.Path(sys.argv[1])
project = os.environ["GOAL_PROJECT_ROOT"]
text = cfg_path.read_text() if cfg_path.exists() else ""

escaped = project.replace("\\", "\\\\").replace('"', '\\"')
header = f'[projects."{escaped}"]'
block_re = re.compile(r"(?ms)^" + re.escape(header) + r"[^\[]*")
m = block_re.search(text)
if m:
    block = m.group(0)
    if re.search(r"(?m)^trust_level\s*=", block):
        new_block = re.sub(r'(?m)^trust_level\s*=\s*.*$', 'trust_level = "trusted"', block, count=1)
    else:
        new_block = block.rstrip() + '\ntrust_level = "trusted"\n'
    text = text[: m.start()] + new_block + text[m.end() :]
else:
    if text and not text.endswith("\n"):
        text += "\n"
    text += f'\n{header}\ntrust_level = "trusted"\n'

cfg_path.write_text(text)
print(str(cfg_path))
PY

  log "Ensured $cfg has trust_level=trusted for $PROJECT_ROOT (existing max_depth preserved)"
}

# shellcheck source=delivery-groups.sh
for module in forge goal-context delivery-groups goal-delivery goal-delegation goal-evidence; do
  [ -f "$SCRIPTS_DIR/$module.sh" ] || { err "Missing workflow module: $module.sh; reinstall the $AGENT_PLATFORM template"; exit 1; }
  . "$SCRIPTS_DIR/$module.sh"
done
context_init "${1:-help}" "${2:-}"

# Ownership of a goal in the shared state.json. New goals set agent_platform.
# Older goals are inferred from spawn models: inherit is Cursor, the
# sonnet/opus/haiku aliases are Claude, any other model name is Codex, and a
# goal with no reservations stays unknown.
goal_platform_program() {
  cat <<'EOF'
def goal_platform:
  if (.agent_platform == "cursor" or .agent_platform == "codex" or .agent_platform == "claude") then .agent_platform
  else
    (
      ((.spawn_reservations // []) | map(.model // empty))
      + ((.harness.spawn_reservations // []) | map(.model // empty))
      + (((.delivery_groups // []) | map(.harness.spawn_reservations // []) | add) // [] | map(.model // empty))
    ) as $models
    | if ($models | length) == 0 then "unknown"
      elif any($models[]; . == "inherit") then "cursor"
      elif any($models[]; . == "sonnet" or . == "opus" or . == "haiku") then "claude"
      else "codex"
      end
  end;
EOF
}

reset_worktree_abs() {
  local rel="$1" path
  [ -n "$rel" ] || return 0
  case "$rel" in
    /*) path="$rel" ;;
    *) path="$PROJECT_ROOT/$rel" ;;
  esac
  if [ -d "$path" ]; then
    path="$(cd "$path" && pwd)"
  fi
  [ "$path" = "$PROJECT_ROOT" ] && return 0
  printf '%s\n' "$path"
}

reset_worktree_dirty() {
  local path="$1"
  [ -d "$path" ] || return 1
  [ -n "$(git -C "$path" status --porcelain 2>/dev/null || true)" ]
}

reset_remove_worktree() {
  local path="$1" force="$2"
  [ -n "$path" ] && [ "$path" != "$PROJECT_ROOT" ] || return 0
  if git -C "$PROJECT_ROOT" worktree list --porcelain | grep -qxF "worktree $path"; then
    if [ "$force" = true ]; then
      git -C "$PROJECT_ROOT" worktree remove --force "$path" >&2 || return 1
    else
      git -C "$PROJECT_ROOT" worktree remove "$path" >&2 || return 1
    fi
  fi
  rm -rf "$path"
}

cmd_reset() {
  local scope="${1:-}" force=false yes=false answer=""
  [ "$scope" = runtime ] || { err "reset subcommand must be runtime"; exit 1; }
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=true ;;
      --yes|-y) yes=true ;;
      *) err "Unknown reset argument: $1"; exit 1 ;;
    esac
    shift
  done
  require_cmd jq git
  if [ -d "$STATE_LOCK_DIR" ]; then
    # A lock whose holder is gone (dead PID, or no PID and older than 30s) is stale.
    local lock_pid lock_mtime lock_age=0 lock_live=false
    lock_pid="$(cat "$STATE_LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "$lock_pid" ]; then
      kill -0 "$lock_pid" 2>/dev/null && lock_live=true
    else
      lock_mtime="$(stat -f %m "$STATE_LOCK_DIR" 2>/dev/null || stat -c %Y "$STATE_LOCK_DIR" 2>/dev/null || echo 0)"
      lock_age=$(( $(date +%s) - lock_mtime ))
      [ "$lock_age" -ge 30 ] || lock_live=true
    fi
    if [ "$lock_live" = true ]; then
      err "State lock exists ($STATE_LOCK_DIR); a run may be active. Reset refused."
      goal_error locked "State lock held by ${lock_pid:+process $lock_pid}${lock_pid:-a recent writer} ($STATE_LOCK_DIR)" \
        "Wait for that process to finish (or stop it), then retry reset runtime; a lock whose process is gone is removed automatically"
      return 1
    fi
    warn "Removing stale state lock (holder ${lock_pid:-unknown} is gone)"
    rm -rf "$STATE_LOCK_DIR"
  fi

  local prog owned removed_ids kept_ids unknown_ids
  prog="$(goal_platform_program)"
  if [ -f "$STATE_FILE" ]; then
    owned="$(jq -c --arg platform "$AGENT_PLATFORM" "$prog
      [.[] | select(goal_platform == \$platform)]
    " "$STATE_FILE")" || return 1
    removed_ids="$(jq -r --arg platform "$AGENT_PLATFORM" "$prog
      [.[] | select(goal_platform == \$platform) | .id] | join(\" \")
    " "$STATE_FILE")"
    kept_ids="$(jq -r --arg platform "$AGENT_PLATFORM" "$prog
      [.[] | select(goal_platform != \$platform and goal_platform != \"unknown\") | .id] | join(\" \")
    " "$STATE_FILE")"
    unknown_ids="$(jq -r --arg platform "$AGENT_PLATFORM" "$prog
      [.[] | select(goal_platform == \"unknown\") | .id] | join(\" \")
    " "$STATE_FILE")"
  else
    owned='[]'
    removed_ids="" kept_ids="" unknown_ids=""
  fi

  local paths_file split_branches split_paths rel branch slug extra
  split_branches="$(mktemp)"
  split_paths="$(mktemp)"
  paths_file="$(mktemp)"
  if [ "$owned" != "[]" ]; then
    jq -r '.[] | [.worktree, ((.delivery_groups // [])[] | .worktree)] | .[] | select(type == "string" and length > 0)' <<<"$owned" \
      | while IFS= read -r rel; do
          reset_worktree_abs "$rel"
        done > "$paths_file"
    jq -r '.[] | [.branch, ((.delivery_groups // [])[] | .branch)] | .[] | select(type == "string" and length > 0)' <<<"$owned" \
      > "$split_branches"
    while IFS= read -r branch; do
      slug="$(slugify "$branch")"
      [ -n "$slug" ] || continue
      if [ -d "$WORKTREES_DIR/$slug" ]; then
        reset_worktree_abs "$WORKTREES_DIR/$slug"
      fi
      for extra in "$WORKTREES_DIR/${slug}--"*; do
        [ -e "$extra" ] || continue
        reset_worktree_abs "$extra"
      done
    done < "$split_branches" >> "$paths_file"
  fi
  sort -u "$paths_file" -o "$split_paths"
  sort -u "$split_branches" -o "$split_branches"

  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if reset_worktree_dirty "$path" && [ "$force" != true ]; then
      err "Worktree has uncommitted changes: $path"
      err "Re-run with --force to discard them, or commit/clean the worktree first."
      rm -f "$paths_file" "$split_branches" "$split_paths"
      exit 1
    fi
  done < "$split_paths"

  log "Reset $AGENT_PLATFORM runtime"
  log "  remove goals: ${removed_ids:-<none>}"
  log "  keep goals: ${kept_ids:-<none>}"
  [ -n "$unknown_ids" ] && log "  keep unknown-owner goals: $unknown_ids"
  if [ "$yes" != true ]; then
    if [ ! -r /dev/tty ]; then
      err "reset runtime requires --yes when there is no terminal"
      rm -f "$paths_file" "$split_branches" "$split_paths"
      exit 1
    fi
    printf 'Continue? [y/N] ' >/dev/tty
    IFS= read -r answer </dev/tty || answer=""
    case "$answer" in
      y|Y|yes|YES) ;;
      *) log "Reset cancelled"; rm -f "$paths_file" "$split_branches" "$split_paths"; exit 1 ;;
    esac
  fi

  local config_dir="$PROJECT_ROOT/$AGENT_CONFIG_DIR" backup=""
  if [ -f "$STATE_FILE" ]; then
    mkdir -p "$config_dir/backups"
    backup="$config_dir/backups/state-$(date +%Y%m%dT%H%M%S).json"
    if [ -e "$backup" ]; then
      backup="$config_dir/backups/state-$(date +%Y%m%dT%H%M%S)-$$.json"
    fi
    cp "$STATE_FILE" "$backup"
    log "Backed up state.json to $backup"
    unset GOAL_ID GOAL_GROUP GROUP_STATE_VIEW
    state_mutate --arg platform "$AGENT_PLATFORM" "$prog map(select(goal_platform != \$platform))" || {
      rm -f "$paths_file" "$split_branches" "$split_paths"
      return 1
    }
    if jq -e 'length == 0' "$STATE_FILE" >/dev/null; then
      rm -f "$STATE_FILE"
      log "Removed empty state.json"
    fi
  fi

  local branch key
  while IFS= read -r branch; do
    [ -n "$branch" ] || continue
    key="$(slugify "$branch")"
    [ -n "$key" ] || continue
    rm -f "$REVIEW_DIR/${key}.json"
    rm -f "$REVIEW_DIR/${key}__"*.json
  done < "$split_branches"
  rmdir "$REVIEW_DIR" 2>/dev/null || true

  while IFS= read -r path; do
    [ -n "$path" ] || continue
    reset_remove_worktree "$path" "$force" || {
      rm -f "$paths_file" "$split_branches" "$split_paths"
      return 1
    }
  done < "$split_paths"
  git -C "$PROJECT_ROOT" worktree prune >&2 || true
  rmdir "$WORKTREES_DIR" 2>/dev/null || true

  rm -f \
    "$config_dir/goal-progress.log" \
    "$config_dir/queue-plan.json" \
    "$config_dir/discovery-context.json" \
    "$config_dir/repo-context.json" \
    "$config_dir/workflow-root" \
    "$config_dir/workflow-manifest"
  rm -rf "$config_dir/briefs" "$config_dir/pr-drafts" "$config_dir/queue-plans" "$config_dir/cache/forge"
  rmdir "$config_dir/cache" 2>/dev/null || true

  worktree_install_excludes || true
  rm -f "$paths_file" "$split_branches" "$split_paths"

  jq -n \
    --arg platform "$AGENT_PLATFORM" \
    --arg backup "${backup:-}" \
    --arg removed "$removed_ids" \
    --arg kept "$kept_ids" \
    --arg unknown "$unknown_ids" \
    '{platform:$platform, backup:(if $backup == "" then null else $backup end),
      removed:($removed | split(" ") | map(select(length > 0))),
      kept:($kept | split(" ") | map(select(length > 0))),
      unknown:($unknown | split(" ") | map(select(length > 0)))}'
  log "Reset complete for $AGENT_PLATFORM"
}

case "${1:-}" in
  help|--help|-h) usage ;;
  context) cmd_context ;;
  doctor) cmd_doctor ;;
  start)    shift; cmd_start "$@" ;;
  continue) cmd_continue "${2:-}" ;;
  list)     cmd_list ;;
  stage)    shift; cmd_stage "$@" ;;
  commit)   cmd_commit "${2:-}" ;;
  push)     cmd_push ;;
  pr)       shift; case "${1:-}" in draft) shift; cmd_pr_draft "$@" ;; *) cmd_pr "$@" ;; esac ;;
  pending)  cmd_pending "${2:-}" ;;
  threads)  cmd_threads "${2:-}" ;;
  comment)  cmd_comment "${2:-}" "${3:-}" "${4:-}" "${5:-}" ;;
  resolve)  cmd_resolve "${2:-}" "${3:-}" ;;
  analyze)  cmd_analyze ;;
  run-id)   generate_run_id ;;
  forge)
    case "${2:-}" in
      pending)
        case "${3:-}" in
          ""|list)
            forge_cache_dir || exit 1
            ls -d "$FORGE_CACHE_DIR"/create-*.pending 2>/dev/null | while IFS= read -r d; do jq -c --arg dir "$d" '. + {pending:$dir}' "$d/operation.json" 2>/dev/null || jq -cn --arg dir "$d" '{pending:$dir}'; done || true
            ;;
          clear)
            case "${4:-}" in
              "") forge_pending_clear "$platform" clear ;;
              --reconcile) forge_pending_clear "$platform" reconcile ;;
              *) err "forge pending clear [--reconcile]"; exit 2 ;;
            esac
            ;;
          *) err "forge pending [clear [--reconcile]]"; exit 2 ;;
        esac
        ;;
      *) err "forge subcommand must be: pending"; exit 2 ;;
    esac
    ;;
  verify)   shift; cmd_verify "$@" ;;
  route)    shift; cmd_route "$@" ;;
  harness)  shift; cmd_harness "$@" ;;
  groups)   shift; cmd_groups "$@" ;;
  codex)
    case "${2:-}" in
      ensure-user-config) cmd_codex_ensure_user_config ;;
      *) err "codex subcommand must be ensure-user-config"; exit 1 ;;
    esac
    ;;
  config)
    case "${2:-}" in
      set) cmd_config_set "${3:-}" "${4:-}" "${5:-}" "${6:-1}" "${7:-false}" "${8:-inline}" "${9:-2}" "${10:-3}" "${11:-2}" "${12:-3}" "${13:-auto}" "${14:-auto}" ;;
      get) cmd_config_get ;;
      put) cmd_config_put "${@:3}" ;;
      *)   err "config subcommand must be 'set', 'get' or 'put'"; exit 1 ;;
    esac
    ;;
  state)
    case "${2:-}" in
      complete) cmd_state_complete ;;
      *) cmd_state ;;
    esac
    ;;
  merge)    cmd_merge ;;
  status)   cmd_status ;;
  restore)  shift; cmd_restore "$@" ;;
  diff)     cmd_diff "${2:-}" ;;
  worktree)
    case "${2:-}" in
      add)    cmd_worktree_add "${3:-}" ;;
      list)   cmd_worktree_list ;;
      sync)   cmd_worktree_sync "${3:-}" ;;
      merge)  shift 2; cmd_worktree_merge "$@" ;;
      remove) cmd_worktree_remove "${3:-}" ;;
      *)      err "worktree subcommand must be add, list, sync, merge, or remove"; exit 1 ;;
    esac
    ;;
  reset)    shift; cmd_reset "$@" ;;
  selfcheck) cmd_selfcheck ;;
  models)   shift; cmd_models "$@" ;;
  complexity)
    case "${2:-}" in
      classify) shift 2; cmd_complexity_classify "$@" ;;
      *) err "complexity subcommand must be classify"; exit 1 ;;
    esac
    ;;
  issues)
    case "${2:-}" in
      list)   cmd_issues_list "${3:-}" "${4:-}" ;;
      start)  shift 2; cmd_issues_start "$@" ;;
      queue)  cmd_issues_queue ;;
      plan)   shift 2; cmd_issues_plan "$@" ;;
      finish) cmd_issues_finish "${3:-}" ;;
      *)      err "issues subcommand must be list, start, queue, plan, or finish"; exit 1 ;;
    esac
    ;;
  review)
    case "${2:-}" in
      init)    cmd_review_init "${3:-}" ;;
      add)     cmd_review_add "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" ;;
      list)    cmd_review_list "${3:-}" ;;
      resolve) cmd_review_resolve "${3:-}" "${4:-}" ;;
      pending) cmd_review_pending "${3:-}" ;;
      iterate) cmd_review_iterate "${3:-}" ;;
      *)       err "review subcommand must be init, add, list, resolve, pending, or iterate"; exit 1 ;;
    esac
    ;;
  figma)
    case "${2:-}" in
      setup)  cmd_figma_setup "${3:-}" ;;
      disable) cmd_figma_disable ;;
      status) cmd_figma_status ;;
      design)
        case "${3:-}" in
          set) cmd_figma_design_set "${4:-}" ;;
          *) err "figma design subcommand must be 'set'"; exit 1 ;;
        esac
        ;;
      *) err "figma subcommand must be setup, design set, disable, or status"; exit 1 ;;
    esac
    ;;
  "")       usage ;;
  *)        err "Unknown command: ${1}"; usage >&2; exit 2 ;;
esac
