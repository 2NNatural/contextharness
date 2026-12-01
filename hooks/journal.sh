#!/usr/bin/env bash
# journal.sh — PostToolUse (Edit|Write|MultiEdit|NotebookEdit|Bash) and
# PostToolUseFailure (Bash) hook. Appends one short JSON line per event to a
# per-session journal that the stop-gate and session-state hooks read. It also
# notices an agent stuck in a loop: the same command failing three times in a row
# with no edit in between gets one injected "change strategy" instruction.
# Never blocks, never prints anything else, always exits 0.
. "$(dirname "${BASH_SOURCE[0]}")/harness-lib.sh" 2>/dev/null || exit 0
{
  h_off && exit 0
  h_read_payload || exit 0
  mkdir -p "${H_STATE}" 2>/dev/null || exit 0
  J="${H_STATE}/journal.jsonl"
  now="$(date +%s)"
  case "${H_TOOL}" in
    Bash)
      cmd="$(h_get '.tool_input.command')"; [ -n "${cmd}" ] || exit 0
      ok=true; [ "${H_EVENT}" = "PostToolUseFailure" ] && ok=false
      ev=false; h_is_evidence "${cmd}" && ev=true
      w=false; h_may_write "${cmd}" && w=true
      # g: this command can create commits (commit/am/cherry-pick/revert/rebase/merge).
      # Only then does the stop-gate count files changed by commits since session start
      # (someone else's commit or a pull is not this session's change). Full command.
      g=false; printf '%s\n' "${cmd}" | grep -Eq '(^|[^A-Za-z0-9_./-])git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+|[[:space:]]+--?[A-Za-z-]+(=[^[:space:]]*)?)*[[:space:]]+(commit|am|cherry-pick|revert|rebase|merge)([[:space:]]|$)' && g=true
      jq -cn --argjson t "${now}" --arg a "${H_AGENT}" --arg c "${cmd:0:300}" --argjson ok "${ok}" --argjson ev "${ev}" --argjson w "${w}" --argjson g "${g}" \
        '{t:$t,k:"exec",ok:$ok,ev:$ev,w:$w,g:$g,a:$a,c:$c}' >>"${J}" 2>/dev/null
      if [ "${ok}" = false ]; then
        n="$(tail -n 60 "${J}" | h_jlines | jq -rs --arg a "${H_AGENT}" --arg c "${cmd:0:300}" '
              reduce .[] as $e (0;
                if $e.k=="edit" then 0
                elif $e.k=="exec" and $e.a==$a and $e.c==$c and ($e.ok|not) then .+1
                elif $e.k=="exec" and $e.a==$a and $e.c==$c then 0
                else . end)' 2>/dev/null)"
        if [ "${n:-0}" = 3 ]; then
          jq -cn '{hookSpecificOutput:{hookEventName:"PostToolUseFailure",additionalContext:
            "[harness] This exact command has now failed 3 times in a row with no code change in between. Repeating it will not help. Stop, state the actual error, form a different hypothesis, and change approach (read the failing code, reduce the case, or escalate to architect). If it is an environment problem outside your control, say so plainly instead of retrying."}}'
        fi
      fi
      ;;
    Edit|Write|MultiEdit|NotebookEdit)
      [ "${H_EVENT}" = "PostToolUse" ] || exit 0
      f="$(h_get '(.tool_input.file_path // .tool_input.notebook_path)')"
      jq -cn --argjson t "${now}" --arg a "${H_AGENT}" --arg f "${f:0:300}" '{t:$t,k:"edit",a:$a,f:$f}' >>"${J}" 2>/dev/null
      # Created-file ledger for destructive-guard: a file this session CREATED with the
      # Write tool (tool_response.type == "create") may be deleted again while unchanged.
      # A later Write/Edit/MultiEdit of a ledgered file refreshes its hash. No field, no
      # record. Shell-created files are never ledgered.
      L="${H_STATE}/created.jsonl"; rt=""
      [ "${H_TOOL}" = Write ] && rt="$(h_get '.tool_response.type')"
      case "${H_TOOL}" in Write|Edit|MultiEdit) ;; *) rt=skip ;; esac
      # Credential-named files are never ledgered, in any letter case (pattern read from
      # destructive-guard.sh, the only reader of the ledger; no guard, no ledger).
      sre="$(sed -n "s/^SECRET_RE='\(.*\)'\$/\1/p" "$(dirname "${BASH_SOURCE[0]}")/destructive-guard.sh" 2>/dev/null)"
      [ -n "${sre}" ] || rt=skip
      lf="$(printf '%s' "${f//\\//}" | tr 'A-Z' 'a-z')"
      if [ -n "${sre}" ] && { printf '%s' "${f//\\//}" | grep -Eq "${sre}" || printf '%s' "${lf}" | grep -Eq "${sre}"; }; then rt=skip; fi
      if [ "${rt}" != skip ] && [ -n "${f}" ] && h_canon "${f}" "${H_CWD}" && [ -f "${HC_FS}" ]; then
        if [ "${rt}" = create ] || { [ -s "${L}" ] && jq -eR --arg f "${HC_RES}" --arg s "${H_SID}" 'fromjson? | select(type == "object" and .f == $f and .sid == $s)' "${L}" >/dev/null 2>&1; }; then
          jq -cn --arg f "${HC_RES}" --arg h "$(h_filehash "${HC_FS}")" --arg s "${H_SID}" '{f:$f,h:$h,sid:$s}' >>"${L}" 2>/dev/null
        fi
      fi
      ;;
  esac
} 2>/dev/null
exit 0
