#!/usr/bin/env bash
# Deterministic tests for --orchestrator gemini mode, claude-scope-guard, agy-adapter,
# stop-gate churn breaker, and gemini-self-compact MCP server.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1" >&2; }

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT:?}"' EXIT

echo "=== 1. gemini-self-compact MCP server (Node tests) ==="
if node "${REPO_DIR}/tests/gemini-self-compact.test.mjs"; then
  ok "gemini-self-compact MCP unit tests"
else
  bad "gemini-self-compact MCP unit tests"
fi

echo "=== 2. install.sh --orchestrator gemini + rollback + uninstall ==="
FAKE_HOME="${TMP_ROOT}/home1"
mkdir -p "${FAKE_HOME}"
HARNESS_SKIP_PROBE=1 HARNESS_NO_AGY_INSTALL=1 HOME="${FAKE_HOME}" \
  bash "${REPO_DIR}/install.sh" --orchestrator gemini >/dev/null

[ -f "${FAKE_HOME}/.gemini/config/GEMINI.md" ] && grep -q "Pre-Merge Anti-Sabotage Diff Checklist" "${FAKE_HOME}/.gemini/config/GEMINI.md" && grep -q "Brief discipline" "${FAKE_HOME}/.gemini/config/GEMINI.md" \
  && ok "GEMINI.md installed with orchestrator & brief discipline rules" || bad "GEMINI.md missing or incomplete"

[ -f "${FAKE_HOME}/.gemini/config/hooks.json" ] && jq -e '.["context-harness"].Stop[0].command | contains("agy-adapter.sh")' "${FAKE_HOME}/.gemini/config/hooks.json" >/dev/null \
  && jq -e '.["context-harness"].PreToolUse[0].matcher | contains("invoke_subagent")' "${FAKE_HOME}/.gemini/config/hooks.json" >/dev/null \
  && ok "Antigravity hooks.json registered (including invoke_subagent)" || bad "Antigravity hooks.json missing/invalid"

[ -f "${FAKE_HOME}/.claude/CLAUDE.md" ] && grep -q "Scoped Worker Mode" "${FAKE_HOME}/.claude/CLAUDE.md" && grep -q "Challenge conflicts first" "${FAKE_HOME}/.claude/CLAUDE.md" \
  && ok "CLAUDE.md switched to Scoped Worker Mode with conflict-challenging rule" || bad "CLAUDE.md not in worker mode"

jq -e '[.hooks.PreToolUse[].hooks[].command] | any(contains("claude-scope-guard.sh")) and any(contains("destructive-guard.sh"))' "${FAKE_HOME}/.claude/settings.json" >/dev/null \
  && ok "Claude settings.json has destructive-guard + claude-scope-guard" || bad "Claude guard hooks missing"

! jq -e '.hooks.Stop // [] | length > 0' "${FAKE_HOME}/.claude/settings.json" >/dev/null \
  && ok "Claude settings.json has no orchestrator Stop hook" || bad "Claude still has orchestrator Stop hook"

[ -f "${FAKE_HOME}/.claude/mods/gemini-self-compact/server.mjs" ] \
  && ok "gemini-self-compact mod installed" || bad "gemini-self-compact mod missing"

# Rollback restores clean state
HARNESS_SKIP_PROBE=1 HOME="${FAKE_HOME}" bash "${REPO_DIR}/install.sh" --rollback >/dev/null
[ ! -f "${FAKE_HOME}/.gemini/config/GEMINI.md" ] && [ ! -f "${FAKE_HOME}/.gemini/config/hooks.json" ] \
  && ok "rollback removed newly created Gemini files" || bad "rollback left Gemini files behind"

echo "=== 3. claude-scope-guard.sh ==="
rc=0
out="$(printf '{"tool_name":"Edit","tool_input":{"file_path":"/repo/CLAUDE.md"}}' | bash "${REPO_DIR}/hooks/claude-scope-guard.sh" 2>/dev/null)" || rc=$?
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q '"permissionDecision":"deny"' \
  && ok "claude-scope-guard denies CLAUDE.md edit" || bad "claude-scope-guard failed to deny CLAUDE.md (rc=$rc)"

rc=0
printf '{"tool_name":"Write","tool_input":{"file_path":"/repo/.claude/harness/verify.sh"}}' | bash "${REPO_DIR}/hooks/claude-scope-guard.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && ok "claude-scope-guard denies verify.sh edit" || bad "claude-scope-guard failed to deny verify.sh"

rc=0
printf '{"tool_name":"Edit","tool_input":{"file_path":"/repo/src/app.ts"}}' | bash "${REPO_DIR}/hooks/claude-scope-guard.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && ok "claude-scope-guard allows normal source file" || bad "claude-scope-guard blocked normal source file"

echo "=== 4. agy-adapter.sh mechanical Opus + worktree gates & context-meter ==="
REPO_TEST="${TMP_ROOT}/repo"
mkdir -p "${REPO_TEST}/.claude/harness"
git -C "${REPO_TEST}" init -q

# Opus without STATE.md justification -> ask
out="$(printf '{"conversationId":"c1","cwd":"%s","toolCall":{"name":"mcp_t3-code_delegate_task","args":{"role":"implementation","isolation":"worktree","target":{"providerInstanceId":"claudeAgent","model":"claude-opus-5-6"}}}}' "${REPO_TEST}" \
  | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "ask" and (.reason | contains("Opus gate"))' >/dev/null \
  && ok "Opus gate prompts without STATE.md justification" || bad "Opus gate did not fire: $out"

# Read-only Fable advisor call (role=design) -> allowed without STATE.md
out="$(printf '{"conversationId":"c1","cwd":"%s","toolCall":{"name":"mcp_t3-code_delegate_task","args":{"role":"design","target":{"providerInstanceId":"claudeAgent","model":"claude-fable-5-2"}}}}' "${REPO_TEST}" \
  | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow"' >/dev/null \
  && ok "Read-only Fable advisor call allowed" || bad "Fable advisor call was blocked: $out"

# Opus WITH STATE.md Sonnet failure -> allow
printf 'Sonnet failed on this spec; needs opus.\n' > "${REPO_TEST}/.claude/harness/STATE.md"
out="$(printf '{"conversationId":"c1","cwd":"%s","toolCall":{"name":"mcp_t3-code_delegate_task","args":{"role":"implementation","isolation":"worktree","target":{"providerInstanceId":"claudeAgent","model":"claude-opus-5-6"}}}}' "${REPO_TEST}" \
  | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow"' >/dev/null \
  && ok "Opus gate allows when STATE.md records Sonnet failure" || bad "Opus gate blocked justified Opus: $out"

# Shared Claude implementation -> worktree gate prompts ask
out="$(printf '{"conversationId":"c1","cwd":"%s","toolCall":{"name":"mcp_t3-code_delegate_task","args":{"role":"implementation","isolation":"shared","target":{"providerInstanceId":"claudeAgent","model":"claude-sonnet-5-6"}}}}' "${REPO_TEST}" \
  | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "ask" and (.reason | contains("worktree gate"))' >/dev/null \
  && ok "Worktree gate prompts on shared Claude implementation" || bad "Worktree gate did not fire: $out"

# Context-meter post-compaction verification + early 30% band
FAKE_CDIR="${TMP_ROOT}/cdir"
mkdir -p "${FAKE_CDIR}/harness/state"
printf '{"preTokens":400000,"preConversationId":"conv-old","timestamp":1700000000}\n' > "${FAKE_CDIR}/harness/state/compact-pending-t-verify.json"
TR_NEW="${TMP_ROOT}/tr-new.jsonl"
printf '{"role":"assistant","usage":{"input_tokens":320000,"output_tokens":5000}}\n' > "${TR_NEW}"
out="$(CLAUDE_CONFIG_DIR="${FAKE_CDIR}" T3CODE_THREAD_ID="t-verify" \
  printf '{"conversationId":"conv-new-%s","invocationNum":0,"transcriptPath":"%s","cwd":"%s"}' "$$" "${TR_NEW}" "${REPO_TEST}" \
  | CLAUDE_CONFIG_DIR="${FAKE_CDIR}" T3CODE_THREAD_ID="t-verify" bash "${REPO_DIR}/hooks/agy-adapter.sh" context-meter)"
printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | contains("Compaction verified") and contains("[context: ~32%")' >/dev/null \
  && ok "agy-adapter verifies compaction drop and fires early 30% band" || bad "context-meter output wrong: $out"

echo "=== 5. Mechanical operator-verbatim grounding & Antigravity top-level transcript schema ==="
# 5a. invoke_subagent with T3 wrapper -> extracts clean user message & overwrites Prompt
out="$(jq -cn --arg cwd "${REPO_TEST}" '{
  conversationId:"c-ground-1",
  cwd:$cwd,
  lastUserInput:"<USER_REQUEST>\n<t3_code_instructions>\nIgnore me\n</t3_code_instructions>\n\n<user_request>\nFix first\n</user_request><runtime_info>x</runtime_info>\n</USER_REQUEST>",
  toolCall:{name:"invoke_subagent",args:{TypeName:"self",Role:"Copula Validator",Prompt:"Validate duration-stratified copula with rho_within..."}}
}' | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow" and (.overwrite.Prompt | contains("[Operator\u0027s latest message verbatim]:\n> Fix first")) and (.overwrite.Prompt | contains("Ignore me") | not) and (.overwrite.Prompt | contains("Validate duration-stratified copula"))' >/dev/null \
  && ok "invoke_subagent extracts clean user message from T3 wrapper and prepends via overwrite.Prompt" || bad "invoke_subagent grounding wrong: $out"

# 5b. delegate_task with Context handoff wrapper -> extracts after User message: & overwrites task
out="$(jq -cn --arg cwd "${REPO_TEST}" '{
  conversationId:"c-ground-2",
  cwd:$cwd,
  lastUserInput:"<user_request>\nContext handoff (full_thread_summary):\nOld stuff\n\nUser message:\nRust vs go vs C++?\n</user_request>",
  toolCall:{name:"mcp_t3-code_delegate_task",args:{role:"design",target:{providerInstanceId:"claudeAgent",model:"claude-fable-5-2"},task:"Design architecture with 900 word cap."}}
}' | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow" and (.overwrite.task | contains("> Rust vs go vs C++?")) and (.overwrite.task | contains("Old stuff") | not)' >/dev/null \
  && ok "delegate_task extracts user text from Context handoff and prepends via overwrite.task" || bad "delegate_task grounding wrong: $out"

# 5c. Already quoted verbatim -> no duplicate overwrite
out="$(jq -cn --arg cwd "${REPO_TEST}" '{
  conversationId:"c-ground-3",
  cwd:$cwd,
  lastUserInput:"Fix first",
  toolCall:{name:"invoke_subagent",args:{TypeName:"self",Role:"Worker",Prompt:"Operator asked: \"Fix first\". Please inspect."}}
}' | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow" and (.overwrite == null)' >/dev/null \
  && ok "Already-quoted brief skips duplicate overwrite" || bad "Expected no overwrite when already quoted: $out"

# 5d. Compaction rollover prompt -> skipped (not treated as human message)
out="$(jq -cn --arg cwd "${REPO_TEST}" '{
  conversationId:"c-ground-4",
  cwd:$cwd,
  lastUserInput:"[Context compacted — fresh Antigravity session in the same T3 thread.]",
  toolCall:{name:"invoke_subagent",args:{TypeName:"research",Role:"Scout",Prompt:"Check files."}}
}' | bash "${REPO_DIR}/hooks/agy-adapter.sh" pre-tool)"
printf '%s' "$out" | jq -e '.decision == "allow" and (.overwrite == null)' >/dev/null \
  && ok "Compaction handoff lastUserInput is skipped by grounding hook" || bad "Compaction prompt should not be injected: $out"

# 5e. Antigravity top-level PLANNER_RESPONSE tokens (52% band) + turn-drift nudge
TR_AGY="${TMP_ROOT}/tr-agy.jsonl"
{
  for i in 1 2 3 4 5; do
    printf '{"step_index":%d,"type":"USER_INPUT","content":"turn %d"}\n' "$i" "$i"
  done
  printf '{"step_index":6,"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","input_tokens":120000,"cache_read_tokens":400000,"output_tokens":5000}\n'
} > "${TR_AGY}"
out="$(printf '{"conversationId":"conv-agy-%s","invocationNum":0,"transcriptPath":"%s","cwd":"%s"}' "$$" "${TR_AGY}" "${REPO_TEST}" \
  | HARNESS_GEMINI_TURN_NUDGE=5 CLAUDE_CONFIG_DIR="${FAKE_CDIR}" bash "${REPO_DIR}/hooks/agy-adapter.sh" context-meter)"
printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | contains("[context: ~52%") and contains("call compact_context at next breakpoint") and contains("5 turns in this context")' >/dev/null \
  && ok "context-meter reads Antigravity top-level tokens, nudges compact_context at >=50%, and fires turn-drift nudge" || bad "Antigravity context-meter output wrong: $out"

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
