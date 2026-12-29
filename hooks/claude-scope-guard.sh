#!/usr/bin/env bash
# claude-scope-guard.sh — PreToolUse hook (Edit|Write|MultiEdit|NotebookEdit) for Claude
# workers in Gemini-orchestrated mode. Mechanically blocks Claude from modifying harness,
# governance, CI, or verification files unless HARNESS_ALLOW_GOVERNANCE_EDIT=1 is set.
# Fail-open on unreadable payloads; hard-deny (exit 2 + JSON) on protected paths.
set -u
[ "${HARNESS_ALLOW_GOVERNANCE_EDIT:-}" = "1" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0
IFS= read -r -d "" payload || :
[ -n "$payload" ] || exit 0

tool="$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null | tr -d '\r')"
case "$tool" in Edit|Write|MultiEdit|NotebookEdit) ;; *) exit 0 ;; esac

fpath="$(printf '%s' "$payload" | jq -r '(.tool_input.file_path // .tool_input.notebook_path // "")' 2>/dev/null | tr -d '\r')"
[ -n "$fpath" ] || exit 0

# Normalize slashes and lowercase for cross-platform matching
norm="${fpath//\\//}"
norm_lc="$(printf '%s' "$norm" | tr 'A-Z' 'a-z')"

blocked=""
case "$norm_lc" in
  */claude.md|claude.md)                         blocked="CLAUDE.md (orchestrator/worker rules)" ;;
  */gemini.md|gemini.md)                         blocked="GEMINI.md (orchestrator rules)" ;;
  */agents.md|agents.md)                         blocked="AGENTS.md (agent rules)" ;;
  */.claude/settings.json|.claude/settings.json) blocked=".claude/settings.json (harness hooks)" ;;
  */.claude/harness/verify.sh|.claude/harness/verify.sh) blocked=".claude/harness/verify.sh (trusted verify recipe)" ;;
  */.agents/hooks.json|.agents/hooks.json)       blocked=".agents/hooks.json (Antigravity hooks)" ;;
  */.gemini/config/*)                            blocked=".gemini/config/* (Antigravity global config)" ;;
  */.github/workflows/*|.github/workflows/*)     blocked=".github/workflows/* (CI workflow)" ;;
esac

[ -z "$blocked" ] && exit 0

reason="harness claude-scope-guard: Claude workers may not modify protected governance/verification file (${blocked}). Report the needed change to Gemini Neon instead."
j="${reason//\\/\\\\}"; j="${j//\"/\\\"}"
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"%s"}\n' "$j" "$j"
printf '%s\n' "$reason" >&2
exit 2
