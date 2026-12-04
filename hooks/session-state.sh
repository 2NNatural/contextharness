#!/usr/bin/env bash
# session-state.sh — SessionStart hook. Makes interruptions survivable without the
# operator carrying context between sessions:
#   startup        record a baseline, the starting HEAD and a git checkpoint (an undo
#                  point that does not touch the working tree); if unfinished task state exists, say so
#                  in ONE line (the content is not loaded unless it is needed).
#   resume/compact re-inject the task state (STATE.md, capped) plus what the journal
#                  knows for certain: files edited, last verification result.
# stdout is added to the model's context. Always exits 0.
. "$(dirname "${BASH_SOURCE[0]}")/harness-lib.sh" 2>/dev/null || exit 0
{
  h_off && exit 0
  h_read_payload || exit 0
  mkdir -p "${H_STATE}" 2>/dev/null || exit 0
  src="$(h_get '.source')"
  root="$(h_root)"
  state_md="${root}/.claude/harness/STATE.md"

  if [ ! -f "${H_STATE}/baseline" ]; then
    h_dirty_hash "${root}" >"${H_STATE}/baseline" 2>/dev/null
    # Whether the verify recipe existed at session start: a trusted recipe that is
    # missing now is "changed" only if it was there then (not on a branch without it).
    if [ -f "${root}/.claude/harness/verify.sh" ]; then echo 1; else echo 0; fi >"${H_STATE}/recipe0"
    # HEAD at session start ("-" = no commit yet): the stop-gate also counts files
    # changed by commits made after it, so "edit, git commit, stop" is still gated.
    if git -C "${root}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      head="$(git -C "${root}" rev-parse -q --verify HEAD 2>/dev/null)"; printf '%s\n' "${head:--}" >"${H_STATE}/head"
      # The root this session started in, and what was already dirty then (<path> TAB
      # <git hash | gone>, capped at 2000): the stop-gate judges this root even if the
      # shell later moves into a linked worktree, and does not count unchanged old dirt.
      # Both files or neither: a failure leaves no dirty0, and the gate behaves as before.
      rm -f "${H_STATE}/root" "${H_STATE}/dirty0" 2>/dev/null
      d0_l="$(git -C "${root}" -c core.quotePath=false status --porcelain -uall 2>/dev/null | cut -c4- | sed -e 's/^.* -> //' -e 's/^"//' -e 's/"$//' | head -n 2000)"
      d0_h=""; d0_g=""
      while IFS= read -r d0_f; do
        [ -n "${d0_f}" ] || continue
        if [ -f "${root}/${d0_f}" ]; then d0_h="${d0_h}${d0_f}"$'\n'
        elif [ ! -e "${root}/${d0_f}" ] && [ ! -L "${root}/${d0_f}" ]; then d0_g="${d0_g}${d0_f}"$'\tgone\n'; fi
      done <<<"${d0_l}"
      d0_v=""; d0_ok=1
      if [ -n "${d0_h}" ]; then
        d0_v="$(printf '%s' "${d0_h}" | git -C "${root}" hash-object --no-filters --stdin-paths 2>/dev/null)"
        [ "$(printf '%s' "${d0_h}" | grep -c '')" = "$(printf '%s\n' "${d0_v}" | grep -c '')" ] || d0_ok=0
      fi
      if [ "${d0_ok}" = 1 ]; then
        { [ -z "${d0_h}" ] || paste -d$'\t' <(printf '%s' "${d0_h}") <(printf '%s\n' "${d0_v}"); printf '%s' "${d0_g}"; } >"${H_STATE}/dirty0.tmp" 2>/dev/null \
          && mv "${H_STATE}/dirty0.tmp" "${H_STATE}/dirty0" 2>/dev/null && printf '%s\n' "${root}" >"${H_STATE}/root"
      fi
    fi
    if git -C "${root}" rev-parse HEAD >/dev/null 2>&1; then
      cp_sha="$(git -C "${root}" stash create 2>/dev/null)"
      [ -n "${cp_sha}" ] || cp_sha="$(git -C "${root}" rev-parse HEAD 2>/dev/null)"
      if [ -n "${cp_sha}" ]; then
        git -C "${root}" update-ref "refs/harness/checkpoints/${H_SID}" "${cp_sha}" 2>/dev/null
        printf '%s\n' "${cp_sha}" >"${H_STATE}/checkpoint"
      fi
    fi
    # Old session state is disposable; keep the directory from growing forever.
    find "${H_DIR}/state" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null
  fi

  fresh=0
  if [ -s "${state_md}" ]; then
    m="$(h_mtime "${state_md}")"; now="$(date +%s)"
    case "${m}" in ''|*[!0-9]*) m=0 ;; esac
    [ $(( now - m )) -lt 604800 ] && fresh=1
  fi

  case "${src}" in
    resume|compact)
      echo "[harness] Session ${src}: restoring task state. Trust this over memory of the earlier conversation."
      if [ "${fresh}" -eq 1 ]; then
        echo "--- .claude/harness/STATE.md ---"; head -c 2000 "${state_md}"; echo; echo "---"
      fi
      J="${H_STATE}/journal.jsonl"
      if [ -s "${J}" ]; then
        files="$(h_jlines <"${J}" | jq -rs '[.[]|select(.k=="edit")|.f]|unique|.[-20:]|join(", ")' 2>/dev/null)"
        [ -n "${files}" ] && echo "Files edited this session: ${files}"
      fi
      [ -s "${H_STATE}/verify.last" ] && echo "Last verification: $(head -c 300 "${H_STATE}/verify.last")"
      ;;
    *)
      if [ "${fresh}" -eq 1 ]; then
        echo "[harness] Unfinished task state exists at .claude/harness/STATE.md (updated $(date -d "@${m}" '+%Y-%m-%d' 2>/dev/null || date -r "${m}" '+%Y-%m-%d' 2>/dev/null)). Read it only if this request continues that work."
      fi
      ;;
  esac
} 2>/dev/null
exit 0
