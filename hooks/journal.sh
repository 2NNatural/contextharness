#!/usr/bin/env bash
# journal.sh — PostToolUse (Edit|Write|MultiEdit|NotebookEdit|Bash) and
# PostToolUseFailure (Bash) hook. Appends one short JSON line per event to a
# per-session journal that the stop-gate and session-state hooks read. It also
# notices an agent stuck in a loop: the same command failing three times in a row
# with no edit in between gets one injected "change strategy" instruction.
# Never blocks, never prints anything else, always exits 0.
H_HOOKDIR="${BASH_SOURCE[0]}"; case "${H_HOOKDIR}" in *//*|*/|*\\*|*$'\n'*) H_HOOKDIR="$(dirname "${H_HOOKDIR}")" ;; */*) H_HOOKDIR="${H_HOOKDIR%/*}"; H_HOOKDIR="${H_HOOKDIR:-/}" ;; *) H_HOOKDIR=. ;; esac
. "${H_HOOKDIR}/harness-lib.sh" 2>/dev/null || exit 0
{
  h_off && exit 0
  # One jq for the header and every field this hook may need (h_field falls back to h_get).
  h_read_payload_f '.tool_input.command' '(.tool_input.file_path // .tool_input.notebook_path)' '.tool_response.type' || exit 0
  [ -d "${H_STATE}" ] || mkdir -p "${H_STATE}" 2>/dev/null || exit 0
  J="${H_STATE}/journal.jsonl"
  # The clock: bash's own EPOCHSECONDS when it is the live one (it agrees with EPOCHREALTIME), else date.
  now="${EPOCHSECONDS:-}"; [[ ${now} =~ ^[1-9][0-9]{9}$ ]] && [ "${now}" = "${EPOCHREALTIME%%[.,]*}" ] || now="$(date +%s)"
  case "${H_TOOL}" in
    Bash)
      h_field 0 '.tool_input.command'; cmd="${HF}"; [ -n "${cmd}" ] || exit 0
      ok=true; [ "${H_EVENT}" = "PostToolUseFailure" ] && ok=false
      ev=false; h_is_evidence "${cmd}" && ev=true
      w=false; h_may_write "${cmd}" && w=true
      # g: this command can create commits (commit/am/cherry-pick/revert/rebase/merge).
      # Only then does the stop-gate count files changed by commits since session start
      # (someone else's commit or a pull is not this session's change). Full command.
      g=false; h_g_flag "${cmd}" && g=true
      # d: the directory the command ran in (payload cwd), so the stop-gate can tell which
      # worktree a command's evidence belongs to. Older records have no d.
      # The record is written by printf when jq -c would write the same bytes: jq keeps LF
      # (-b), every string is printable ASCII without "/" (h_jstr), t is a 10-digit epoch.
      if [ -n "${H_JQB}" ] && [[ ${now} =~ ^[1-9][0-9]{9}$ ]] && h_jstr "${H_AGENT}" && ja="${HJ}" \
         && h_jstr "${H_CWD:0:300}" && jd="${HJ}" && h_jstr "${cmd:0:300}" && jc="${HJ}"; then
        printf '{"t":%s,"k":"exec","ok":%s,"ev":%s,"w":%s,"g":%s,"a":%s,"d":%s,"c":%s}\n' "${now}" "${ok}" "${ev}" "${w}" "${g}" "${ja}" "${jd}" "${jc}" >>"${J}" 2>/dev/null
      else
        jq -cn --argjson t "${now}" --arg a "${H_AGENT}" --arg c "${cmd:0:300}" --arg d "${H_CWD:0:300}" --argjson ok "${ok}" --argjson ev "${ev}" --argjson w "${w}" --argjson g "${g}" \
          '{t:$t,k:"exec",ok:$ok,ev:$ev,w:$w,g:$g,a:$a,d:$d,c:$c}' >>"${J}" 2>/dev/null
      fi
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
      h_field 1 '(.tool_input.file_path // .tool_input.notebook_path)'; f="${HF}"
      if [ -n "${H_JQB}" ] && [[ ${now} =~ ^[1-9][0-9]{9}$ ]] && h_jstr "${H_AGENT}" && ja="${HJ}" && h_jstr "${f:0:300}" && jf="${HJ}"; then
        printf '{"t":%s,"k":"edit","a":%s,"f":%s}\n' "${now}" "${ja}" "${jf}" >>"${J}" 2>/dev/null
      else
        jq -cn --argjson t "${now}" --arg a "${H_AGENT}" --arg f "${f:0:300}" '{t:$t,k:"edit",a:$a,f:$f}' >>"${J}" 2>/dev/null
      fi
      # Created-file ledger for destructive-guard: a file this session CREATED with the
      # Write tool (tool_response.type == "create") may be deleted again while unchanged.
      # A later Write/Edit/MultiEdit of a ledgered file refreshes its hash. No field, no
      # record. Shell-created files are never ledgered.
      L="${H_STATE}/created.jsonl"; rt=""
      [ "${H_TOOL}" = Write ] && { h_field 2 '.tool_response.type'; rt="${HF}"; }
      case "${H_TOOL}" in Write|Edit|MultiEdit) ;; *) rt=skip ;; esac
      # Credential-named files are never ledgered, in any letter case (pattern read from
      # destructive-guard.sh, the only reader of the ledger; no guard, no ledger).
      sre="$(sed -n "s/^SECRET_RE='\(.*\)'\$/\1/p" "${H_HOOKDIR}/destructive-guard.sh" 2>/dev/null)"
      [ -n "${sre}" ] || rt=skip
      h_lc_az_v "${f//\\//}"; lf="${HLC%"${HLC##*[!$'\n']}"}"
      # (builtin regex match only for the pattern h_ere_str was checked against; grep for any other)
      if [ -n "${sre}" ] && [ "${sre}" = "${H_SECRET_RE}" ]; then
        if h_ere_str "${sre}" "${f//\\//}" || h_ere_str "${sre}" "${lf}"; then rt=skip; fi
      elif [ -n "${sre}" ] && { printf '%s' "${f//\\//}" | grep -Eq "${sre}" || printf '%s' "${lf}" | grep -Eq "${sre}"; }; then rt=skip; fi
      if [ "${rt}" != skip ] && [ -n "${f}" ] && h_canon "${f}" "${H_CWD}" && [ -f "${HC_FS}" ]; then
        if [ "${rt}" = create ] || { [ -s "${L}" ] && jq -eR --arg f "${HC_RES}" --arg s "${H_SID}" 'fromjson? | select(type == "object" and .f == $f and .sid == $s)' "${L}" >/dev/null 2>&1; }; then
          jq -cn --arg f "${HC_RES}" --arg h "$(h_filehash "${HC_FS}")" --arg s "${H_SID}" '{f:$f,h:$h,sid:$s}' >>"${L}" 2>/dev/null
        fi
      fi
      ;;
  esac
} 2>/dev/null
exit 0
