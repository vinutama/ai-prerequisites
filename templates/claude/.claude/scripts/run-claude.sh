#!/usr/bin/env bash
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPTS_DIR/../.." && pwd)"

if [ -f "$PROJECT_ROOT/.claude/figma.env" ]; then
  set -a
  # shellcheck source=/dev/null
  source "$PROJECT_ROOT/.claude/figma.env"
  set +a
fi

# Claude in Chrome for Researcher/Visual Reviewer: opt in with "browser": "chrome"
# in goal-config.json (set by /init-goal). A project cannot turn Chrome on, so the
# launcher passes the user-level --chrome flag. Pass --no-chrome to skip it once.
chrome_args=()
config="$PROJECT_ROOT/.claude/goal-config.json"
if [ -f "$config" ] && command -v jq >/dev/null 2>&1 \
  && [ "$(jq -r '.browser // empty' "$config" 2>/dev/null)" = chrome ]; then
  case " $* " in
    *" --chrome "*|*" --no-chrome "*) ;;
    *) chrome_args=(--chrome) ;;
  esac
fi

exec claude ${chrome_args[@]+"${chrome_args[@]}"} "$@"
