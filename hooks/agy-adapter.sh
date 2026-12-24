#!/usr/bin/env bash
# agy-adapter.sh — Antigravity lifecycle hook adapter for ContextHarness.
# Translates Antigravity camelCase hook JSON (stdin/stdout) to/from the existing
# ContextHarness bash hooks, plus enforces mechanical gates for Neon orchestration:
#   - pre-tool:      destructive-guard on run_command + mechanical Opus & worktree gate on delegate_task
#   - post-tool:     journal on run_command|edit_file|write_file
#   - session-state: SessionStart checkpoint + STATE.md pointer
#   - context-meter: PreInvocation (invocationNum==0) post-compaction token-drop verification + early 30/50/70/85% bands
#   - stop-gate:     Stop verification gate (translates block -> Antigravity continue)
#
# Usage (from ~/.gemini/config/hooks.json):
#   bash ~/.claude/hooks/agy-adapter.sh <session-state|pre-tool|post-tool|context-meter|stop-gate>
set -u
MODE="${1:-}"
HOOKDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
H_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/harness"

[ "${HARNESS_OFF:-}" = "1" ] || [ -e "${H_DIR}/off" ] && { printf '{}\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf '{}\n'; exit 0; }

IFS= read -r -d "" PAYLOAD || :
[ -n "${PAYLOAD}" ] || { printf '{}\n'; exit 0; }

emit_inject() {
  local msg="$1"
  [ -n "$msg" ] || { printf '{}\n'; return 0; }
  jq -cn --arg m "$msg" '{injectSteps:[{systemMessage:{systemMessage:$m}}]}'
}

case "${MODE}" in
  session-state)
    translated="$(printf '%s' "$PAYLOAD" | jq -c '{
      session_id: (.conversationId // "nosession"),
      cwd: (.cwd // (.workspacePaths[0] // "")),
      hook_event_name: "SessionStart",
      source: "startup"
    }' 2>/dev/null)" || { printf '{}\n'; exit 0; }
    out="$(printf '%s' "$translated" | bash "${HOOKDIR}/session-state.sh" 2>/dev/null || true)"
    emit_inject "$out"
    exit 0
    ;;

  pre-tool)
    tname="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.name // empty' 2>/dev/null | tr -d '\r')"
    cwd="$(printf '%s' "$PAYLOAD" | jq -r '.cwd // (.workspacePaths[0] // "")' 2>/dev/null | tr -d '\r')"

    if [ "$tname" = "run_command" ]; then
      translated="$(printf '%s' "$PAYLOAD" | jq -c '{
        tool_name: "PowerShell",
        cwd: (.cwd // (.workspacePaths[0] // "")),
        session_id: (.conversationId // "nosession"),
        tool_input: { command: (.toolCall.args.CommandLine // "") }
      }' 2>/dev/null)" || { printf '{"decision":"allow"}\n'; exit 0; }
      dg_out="$(printf '%s' "$translated" | bash "${HOOKDIR}/destructive-guard.sh" 2>/dev/null)"
      dg_rc=$?
      if [ "$dg_rc" -eq 2 ]; then
        reason="$(printf '%s' "$dg_out" | jq -r '.hookSpecificOutput.permissionDecisionReason // .systemMessage // "Blocked by destructive-guard"' 2>/dev/null | tr -d '\r')"
        jq -cn --arg r "$reason" '{decision:"deny",reason:$r}'
        exit 0
      fi
      if [ -n "$dg_out" ]; then
        dec="$(printf '%s' "$dg_out" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null | tr -d '\r')"
        reason="$(printf '%s' "$dg_out" | jq -r '.hookSpecificOutput.permissionDecisionReason // "Requires confirmation"' 2>/dev/null | tr -d '\r')"
        if [ "$dec" = "ask" ] || [ "$dec" = "deny" ]; then
          jq -cn --arg d "$dec" --arg r "$reason" '{decision:$d,reason:$r}'
          exit 0
        fi
      fi
      printf '{"decision":"allow"}\n'
      exit 0
    fi

    if [ "$tname" = "mcp_t3-code_delegate_task" ] || [ "$tname" = "delegate_task" ]; then
      prov="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.args.target.providerInstanceId // empty' 2>/dev/null | tr -d '\r')"
      model="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.args.target.model // empty' 2>/dev/null | tr -d '\r')"
      role="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.args.role // empty' 2>/dev/null | tr -d '\r')"
      iso="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.args.isolation // "shared"' 2>/dev/null | tr -d '\r')"
      root="$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null || printf '%s' "${cwd:-.}")"
      state_md="${root}/.claude/harness/STATE.md"

      # 1. Mechanical Opus / Fable escalation gate (implementation role; read-only advisor panel allowed)
      case "${model,,}" in
        *opus*|*fable*)
          if [ "${role}" = "implementation" ] || [ "${role}" = "general" ] || [ -z "${role}" ]; then
            if [ "${HARNESS_ALLOW_OPUS:-}" != "1" ]; then
              if ! { [ -f "$state_md" ] && grep -Eiq '(needs opus|sonnet.*fail|opus.*approv)' "$state_md" 2>/dev/null; }; then
                jq -cn --arg m "$model" '{decision:"ask",reason:("Harness Opus gate: delegating implementation to " + $m + " requires a recorded Sonnet failure in .claude/harness/STATE.md (or operator approval). Approve to proceed, downgrade to claude-sonnet-5-6, or use role:\"review\"/\"design\" for read-only advisor input.")}'
                exit 0
              fi
            fi
          fi
          ;;
      esac

      # 2. Mechanical worktree quarantine gate for Claude implementation tasks
      if [ "$prov" = "claudeAgent" ] && [ "$role" = "implementation" ] && [ "$iso" != "worktree" ] && [ "${HARNESS_ALLOW_SHARED_CLAUDE:-}" != "1" ]; then
        jq -cn '{decision:"ask",reason:"Harness worktree gate: Claude implementation delegates should use isolation:\"worktree\" so Gemini Neon can audit the diff before merging. Approve to run in shared checkout, or re-call with isolation:\"worktree\"."}'
        exit 0
      fi
    fi

    printf '{"decision":"allow"}\n'
    exit 0
    ;;

  post-tool)
    tname="$(printf '%s' "$PAYLOAD" | jq -r '.toolCall.name // empty' 2>/dev/null | tr -d '\r')"
    has_err="$(printf '%s' "$PAYLOAD" | jq -r 'if (.error // "") != "" then "1" else "0" end' 2>/dev/null | tr -d '\r')"
    ev="PostToolUse"
    mapped_tool=""
    case "$tname" in
      run_command)
        mapped_tool="Bash"
        [ "$has_err" = "1" ] && ev="PostToolUseFailure"
        translated="$(printf '%s' "$PAYLOAD" | jq -c --arg ev "$ev" '{
          session_id: (.conversationId // "nosession"),
          cwd: (.cwd // (.workspacePaths[0] // "")),
          hook_event_name: $ev,
          tool_name: "Bash",
          tool_input: { command: (.toolCall.args.CommandLine // "") }
        }' 2>/dev/null)" || { printf '{}\n'; exit 0; }
        ;;
      edit_file|write_file)
        mapped_tool="Edit"; [ "$tname" = "write_file" ] && mapped_tool="Write"
        translated="$(printf '%s' "$PAYLOAD" | jq -c --arg t "$mapped_tool" '{
          session_id: (.conversationId // "nosession"),
          cwd: (.cwd // (.workspacePaths[0] // "")),
          hook_event_name: "PostToolUse",
          tool_name: $t,
          tool_input: { file_path: (.toolCall.args.Path // "") }
        }' 2>/dev/null)" || { printf '{}\n'; exit 0; }
        ;;
      *)
        printf '{}\n'; exit 0
        ;;
    esac
    printf '%s' "$translated" | bash "${HOOKDIR}/journal.sh" >/dev/null 2>&1 || true
    printf '{}\n'
    exit 0
    ;;

  context-meter)
    inv="$(printf '%s' "$PAYLOAD" | jq -r '.invocationNum // 0' 2>/dev/null | tr -d '\r')"
    [ "${inv:-0}" = "0" ] || { printf '{}\n'; exit 0; }

    conv_id="$(printf '%s' "$PAYLOAD" | jq -r '.conversationId // "nosession"' 2>/dev/null | tr -d '\r')"
    tpath="$(printf '%s' "$PAYLOAD" | jq -r '.transcriptPath // empty' 2>/dev/null | tr -d '\r')"
    cwd="$(printf '%s' "$PAYLOAD" | jq -r '.cwd // (.workspacePaths[0] // "")' 2>/dev/null | tr -d '\r')"
    tid="${T3CODE_THREAD_ID:-}"
    notices=""

    # Read latest token usage from transcript.jsonl (handles both Antigravity and Claude schemas)
    used=""
    if [ -n "$tpath" ] && [ -f "$tpath" ]; then
      used="$(jq -rc '
        (.usage // .message.usage // .usageMetadata // .metadata.usage // .tokenUsage // empty)
        | select(type == "object")
        | ((.totalTokens // .total_tokens // 0) as $t
           | if $t > 0 then $t
             else ((.input_tokens // .inputTokens // .promptTokenCount // 0)
                   + (.cache_creation_input_tokens // .cacheCreationInputTokens // 0)
                   + (.cache_read_input_tokens // .cacheReadInputTokens // .cachedContentTokenCount // 0)
                   + (.output_tokens // .outputTokens // .candidatesTokenCount // 0))
             end)
        | select(. > 0)
      ' "$tpath" 2>/dev/null | tail -1 | tr -d '\r')"
    fi

    # 1. Verify actual token reduction after compact_context rollover
    if [ -n "$tid" ]; then
      safe_tid="$(printf '%s' "$tid" | tr -c 'A-Za-z0-9._-' '_')"
      pending="${H_DIR}/state/compact-pending-${safe_tid}.json"
      if [ -f "$pending" ]; then
        pre_conv="$(jq -r '.preConversationId // empty' "$pending" 2>/dev/null | tr -d '\r')"
        pre_tok="$(jq -r '.preTokens // empty' "$pending" 2>/dev/null | tr -d '\r')"
        if [ -n "$pre_conv" ] && [ "$pre_conv" != "$conv_id" ]; then
          rm -f "$pending" 2>/dev/null || true
          if [ -n "$pre_tok" ] && [ -n "$used" ] && [ "$pre_tok" -gt 0 ] 2>/dev/null; then
            drop_pct=$(( (pre_tok - used) * 100 / pre_tok ))
            notices="[harness] Compaction verified: ~$((pre_tok / 1000))k -> ~$((used / 1000))k tokens (${drop_pct}% reduction)."
          else
            notices="[harness] Compaction rollover active in fresh ACP session (${conv_id})."
          fi
        fi
      fi
    fi

    # 2. Passive banded context-meter reading (30/50/70/85% of 1M = 300k/500k/700k/850k)
    denom="${GEMINI_CONTEXT_WINDOW:-1000000}"
    if [ -n "$used" ] && [ "$denom" -gt 0 ] 2>/dev/null; then
      pct=$(( used * 100 / denom ))
      [ "$pct" -gt 99 ] && pct=99
      cur_band=0
      for b in ${HARNESS_GEMINI_CONTEXT_BANDS:-30 50 70 85}; do
        [ "$pct" -ge "$b" ] && cur_band="$b"
      done
      sdir="${TMPDIR:-/tmp}/agy-context-meter"
      mkdir -p "$sdir" 2>/dev/null || true
      scid="$(printf '%s' "$conv_id" | tr -c 'A-Za-z0-9._-' '_')"
      sfile="${sdir}/${scid}.band"
      prev_band=0
      [ -f "$sfile" ] && prev_band="$(tr -dc '0-9' < "$sfile" 2>/dev/null || echo 0)"
      [ -n "$prev_band" ] || prev_band=0
      if [ "$cur_band" -gt "$prev_band" ]; then
        printf '%s' "$cur_band" > "$sfile" 2>/dev/null || true
        line="[context: ~${pct}% (~$((used / 1000))k tok)]"
        notices="${notices:+${notices}$'\n'}${line}"
      elif [ "$cur_band" -lt "$prev_band" ]; then
        printf '%s' "$cur_band" > "$sfile" 2>/dev/null || true
      fi
    fi

    emit_inject "$notices"
    exit 0
    ;;

  stop-gate)
    cont="$(printf '%s' "$PAYLOAD" | jq -r '.continuationActive // false' 2>/dev/null | tr -d '\r')"
    term="$(printf '%s' "$PAYLOAD" | jq -r '.terminationReason // "NO_TOOL_CALL"' 2>/dev/null | tr -d '\r')"
    [ "$cont" = "true" ] && { printf '{}\n'; exit 0; }
    [ "$term" = "NO_TOOL_CALL" ] || { printf '{}\n'; exit 0; }

    translated="$(printf '%s' "$PAYLOAD" | jq -c '{
      session_id: (.conversationId // "nosession"),
      cwd: (.cwd // (.workspacePaths[0] // "")),
      hook_event_name: "Stop",
      prompt_id: ("turn-" + ((.executionNum // 0) | tostring))
    }' 2>/dev/null)" || { printf '{}\n'; exit 0; }

    sg_out="$(printf '%s' "$translated" | bash "${HOOKDIR}/stop-gate.sh" 2>/dev/null || true)"
    dec="$(printf '%s' "$sg_out" | jq -r '.decision // empty' 2>/dev/null | tr -d '\r')"
    if [ "$dec" = "block" ]; then
      reason="$(printf '%s' "$sg_out" | jq -r '.reason // "Verification required before stopping."' 2>/dev/null | tr -d '\r')"
      jq -cn --arg r "$reason" '{decision:"continue",reason:$r}'
      exit 0
    fi
    printf '{}\n'
    exit 0
    ;;

  *)
    printf '{}\n'
    exit 0
    ;;
esac
