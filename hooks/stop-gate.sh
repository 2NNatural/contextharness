#!/usr/bin/env bash
# stop-gate.sh — Stop hook. Verification-first, enforced rather than requested.
#
# When the agent tries to end its turn and CODE has changed since the last
# successful verification, the gate does one of two things:
#   recipe mode  the project has a TRUSTED .claude/harness/verify.sh -> run it
#                (bounded by a timeout). Pass = done. Fail = the turn is blocked
#                and the failing output is handed back to the agent.
#   weak mode    no trusted recipe -> block once if nothing that runs code was
#                executed after the last change ("you edited X and ran nothing").
#
# What it deliberately does NOT do:
#   * It never blocks when nothing changed, when only docs changed, in plan
#     mode, or when the agent's last message is a question to the operator.
#   * It never loops: at most HARNESS_GATE_MAX_BLOCKS (default 2) blocks per
#     operator request. After that it lets go and tells the operator, in plain
#     words, that the work is UNVERIFIED.
#   * It is not proof of correctness. Weak mode only catches "edited and declared
#     done without running anything"; recipe mode is as good as the recipe.
#
# Contract: exit 0 = allow. Block = JSON {"decision":"block","reason":...} on
# stdout, exit 0. Fail-open on any internal error.
. "$(dirname "${BASH_SOURCE[0]}")/harness-lib.sh" 2>/dev/null || exit 0

MAX_BLOCKS="${HARNESS_GATE_MAX_BLOCKS:-2}"
VERIFY_TIMEOUT="${HARNESS_VERIFY_TIMEOUT:-180}"
case "${MAX_BLOCKS}" in ''|*[!0-9]*) MAX_BLOCKS=2 ;; esac
case "${VERIFY_TIMEOUT}" in ''|*[!0-9]*|0) VERIFY_TIMEOUT=180 ;; esac   # seconds, digits only ("5m" is not)

h_off && exit 0
h_read_payload 2>/dev/null || exit 0
[ "${H_MODE}" = "plan" ] && exit 0
[ -n "${H_AGENT}" ] && exit 0                      # subagents report to the orchestrator; gate the orchestrator
mkdir -p "${H_STATE}" 2>/dev/null || exit 0

# "I haven't checked X" hands the operator work the agent can do. Send it back once per
# request, changed files or not; after that the answer stands.
if [ ! -e "${H_STATE}/unchecked.${H_PROMPT}" ]; then
  un="$(h_get '.last_assistant_message // "" | gsub("\"[^\"\n]*\"|“[^”\n]*”|`[^`\n]*`"; "") | [match("(haven.t|have not|hasn.t|has not|didn.t|did not|not yet)( yet| actually| been){0,2} (check|verif|investigat|confirm|inspect|look(ed)? (at|into)|dug|dig into)[^.\n]*"; "i").string][0]')"
  if [ -n "${un}" ]; then
    : >"${H_STATE}/unchecked.${H_PROMPT}"
    jq -cn --arg r "[harness stop-gate] You reported something unchecked: \"${un:0:200}\". If it bears on the operator's decision and you can check it, check it now and report the answer. If you cannot (approval, cost, access) or it does not matter, say which in one line." '{decision:"block",reason:$r}'
    exit 0
  fi
fi
J="${H_STATE}/journal.jsonl"
root="$(h_root)"

# Recorded root and starting dirt (session-state.sh). Absent or unusable: sg_on=0 and the
# gate behaves exactly as it did before they existed.
# sg_rd <file>: SG_RD = file content exactly as "$(cat file 2>/dev/null)" gives it (all trailing
# LFs dropped; CR kept). A NUL in the file (read stops there, returns 0) falls back to cat.
sg_rd() {
  SG_RD=""
  IFS= read -r -d '' SG_RD 2>/dev/null <"$1"
  # NUL (rc 0) or CR (MSYS pipes turn CRLF into LF, a file read does not): legacy cat
  if [ $? -eq 0 ] || [[ ${SG_RD} == *$'\r'* ]]; then SG_RD="$(cat "$1" 2>/dev/null)"; else SG_RD="${SG_RD%"${SG_RD##*[!$'\n']}"}"; fi
}
# sg_now: SG_NOW = date '+%Y-%m-%d %H:%M'
sg_now() { printf -v SG_NOW '%(%Y-%m-%d %H:%M)T' -1 2>/dev/null || SG_NOW="$(date '+%Y-%m-%d %H:%M')"; }
# h_changed_files memo (git facts, one invocation): h_changed_files is ~8 programs and is called
# 3-4 times with the same arguments with nothing writing in between. sg_cf_prime (main shell,
# where the first call used to be) runs the lib function once and stores output + status; the
# wrapper then replays it. It is dropped (sg_cf_k unset) before the recipe runs, so everything
# after the recipe is computed live as before. Falls back to the lib function untouched when
# it cannot be copied.
if declare -F h_changed_files >/dev/null 2>&1; then
  sg_cf_body="$(declare -f h_changed_files)"
  eval "sg_cf_orig${sg_cf_body#h_changed_files}"
  h_changed_files() {
    if [ "${sg_cf_k+x}" = x ] && [ "${sg_cf_a}" = "${1-}" ] && [ "${sg_cf_b}" = "${2-}" ]; then
      [ -z "${sg_cf_v}" ] || printf '%s\n' "${sg_cf_v}"
      return "${sg_cf_rc}"
    fi
    sg_cf_orig "$@"
  }
  sg_cf_prime() { sg_cf_v="$(sg_cf_orig "$1" "$2")"; sg_cf_rc=$?; sg_cf_a="$1"; sg_cf_b="$2"; sg_cf_k=1; }
else
  sg_cf_prime() { :; }
fi
sg_on=0; sg_d0use=0
# head -n 1 | tr -d '\r': first line, CRs removed (a NUL anywhere takes the legacy path)
if IFS= read -r -d '' sg_rec 2>/dev/null <"${H_STATE}/root"; then sg_rec="$(head -n 1 "${H_STATE}/root" 2>/dev/null | tr -d '\r')"
else sg_rec="${sg_rec%%$'\n'*}"; sg_rec="${sg_rec//$'\r'/}"; fi
sg_norm='def norm: gsub("\r";"")|gsub("\\\\";"/")|sub("^/(?<d>[a-zA-Z])/";"\(.d):/")|ascii_downcase|sub("/+$";""); '
if [ -n "${sg_rec}" ] && [ -d "${sg_rec}" ] && [ -e "${H_STATE}/dirty0" ]; then
  sg_on=1
  # The shell drifted into a linked worktree of the recorded project: judge the recorded
  # root, unless the main thread edited files INSIDE that worktree (then the worktree is
  # where the work is, and it is judged as before).
  case "${root}" in
    "${sg_rec}/.claude/worktrees/"*)
      if ! h_jlines <"${J}" 2>/dev/null | jq -se --arg w "${root}/" "${sg_norm}"'any(.[]; .k=="edit" and ((.a // "")=="") and ((.f // "")|norm|startswith(($w|norm)+"/")))' >/dev/null 2>&1; then
        root="${sg_rec}"
      fi ;;
  esac
  [ "${root}" = "${sg_rec}" ] && [ -s "${H_STATE}/dirty0" ] && sg_d0use=1
fi
# sg_changed: filters a changed-file list (stdin). Drops a path (i) that was already dirty
# at session start and still has the same content, (ii) inside .claude/worktrees/<w>/ when
# the main thread never edited in <w> nor ran a command there (journal d). Fails toward
# keeping paths: anything it cannot decide stays in the list.
sg_changed() {
  local in cand cur same p w pre
  in="$(cat)"; [ -n "${in}" ] || return 0
  if [ "${sg_on}" = 1 ]; then
    if [ "${sg_d0use}" = 1 ]; then
      cand="$(printf '%s\n' "${in}" | awk -F'\t' 'NR==FNR{d[$1];next} ($0 in d)' "${H_STATE}/dirty0" - 2>/dev/null)"
      if [ -n "${cand}" ]; then
        cur="$(printf '%s\n' "${cand}" | while IFS= read -r p; do
            if [ -f "${root}/${p}" ]; then printf '%s\t%s\n' "${p}" "$(git -C "${root}" hash-object --no-filters -- "${p}" 2>/dev/null)"
            elif [ ! -e "${root}/${p}" ] && [ ! -L "${root}/${p}" ]; then printf '%s\tgone\n' "${p}"; fi; done)"
        same="$(printf '%s\n' "${cur}" | awk -F'\t' 'NR==FNR{d[$0];next} ($0 in d){print $1}' "${H_STATE}/dirty0" - 2>/dev/null)"
        [ -z "${same}" ] || in="$(printf '%s\n' "${in}" | awk 'NR==FNR{s[$0];next} !($0 in s)' <(printf '%s\n' "${same}") - 2>/dev/null)"
      fi
    fi
    if printf '%s\n' "${in}" | grep -q '^\.claude/worktrees/'; then
      [ -n "${sg_wt_n+x}" ] || sg_wt_n="$(printf '%s' "${root}" | jq -Rr "${sg_norm}norm" 2>/dev/null)"
      [ -n "${sg_recs+x}" ] || sg_recs="$(h_jlines <"${J}" | jq -r "${sg_norm}"'select((.a // "")=="") | if .k=="edit" then .f elif .k=="exec" then (.d // "") else empty end | select(length>0) | norm' 2>/dev/null && printf x)"
      if [ -n "${sg_wt_n}" ] && [ "${sg_recs: -1}" = x ]; then   # journal read cleanly; else keep everything
        in="$(printf '%s\n' "${in}" | while IFS= read -r p; do
            case "${p}" in
              .claude/worktrees/*)
                w="${p#.claude/worktrees/}"; w="${w%%/*}"
                pre="${sg_wt_n}/.claude/worktrees/$(printf '%s' "${w}" | tr 'A-Z' 'a-z')"
                printf '%s' "${sg_recs%x}" | awk -v pre="${pre}" 'index($0, pre "/")==1 || $0==pre {f=1} END{exit !f}' && printf '%s\n' "${p}" ;;
              *) printf '%s\n' "${p}" ;;
            esac; done)"
      fi
    fi
  fi
  [ -z "${in}" ] || printf '%s\n' "${in}"
  return 0
}
# h_last_change over the filtered list (h_last_change itself reads the unfiltered one).
sg_last_change() {
  local f m max=0 gone="${3:-0}"
  case "${gone}" in ''|*[!0-9]*) gone=0 ;; esac
  while IFS= read -r f; do
    m="$(h_mtime "${1}/${f}")"
    [ -z "${m}" ] && [ ! -e "${1}/${f}" ] && [ ! -L "${1}/${f}" ] && m="${gone}"
    case "${m}" in ''|*[!0-9]*) continue ;; esac
    [ "${m}" -gt "${max}" ] && max="${m}"
  done < <(h_changed_files "${1}" "${2:-}" | sg_changed)
  printf '%s' "${max}"
}

# Did this session change anything at all? (A repo that was already dirty when the
# session began is the operator's business, not ours.)
# A shell command that may have written files counts too (sed -i, >, cp ...), and so
# does an unreadable (torn) journal record: when unsure, let the git check decide.
[ -s "${J}" ] || exit 0
did="$(h_jlines <"${J}" | jq -rs '[.[]|select(.k=="edit" or .k=="corrupt" or (.k=="exec" and (.ev or .w)))]|length' 2>/dev/null)"; did="${did%$'\r'}"   # jq without -b (Windows) ends lines in CR LF
[ "${did:-0}" -gt 0 ] || exit 0

# Nothing to verify. But a trusted recipe that was modified or removed (it is excluded
# from the code-change check) must not pass unnoticed: say so once per request.
allow() {
  local nf="${H_STATE}/recipe-note.${H_PROMPT}"
  if [ ! -e "${nf}" ] && [ "$(h_recipe_status "${root}" "${r0}")" = changed ]; then
    : >"${nf}"
    jq -cn --arg m "Harness: the project verify recipe (.claude/harness/verify.sh) was modified or removed after it was trusted. It is not run until the operator reviews it and runs 'harness trust-verify' (or 'harness untrust-verify' if it was removed on purpose)." '{systemMessage:$m}'
  fi
  exit 0
}

sg_rd "${H_STATE}/recipe0"; r0="${SG_RD}"   # recipe present at session start (absent file: assume yes)
# Journal edit records, as jq: paths are compared in one spelling (C:\x, c:/x and /c/x
# are the same place; case ignored; a stray CR from older journals dropped), and only
# edits inside the project root count as code of THIS project (a scratch file under
# %TEMP% or a file in another directory is not). Docs never need verification.
nj_defs='def norm: gsub("\r";"")|gsub("\\\\";"/")|sub("^/(?<d>[a-zA-Z])/";"\(.d):/")|ascii_downcase|sub("/+$";"");
  def doc: (.f|sub("\r$";"")|test("\\.(md|mdx|txt|rst|adoc)$"));
  def inroot: (.f|sub("\r$";"")) as $n | ($outs|index($n)|not);
  def codeedit: .k=="edit" and (doc|not) and inroot; '
ingit=0; git -C "${root}" rev-parse --is-inside-work-tree >/dev/null 2>&1 && ingit=1
# The Stop payload's cwd need not be inside the project (the shell may have moved, or
# the session started elsewhere). Then the project is where this session's code edits
# landed: the git repository of the newest edited file that has one.
if [ "${ingit}" = 0 ]; then
  while IFS= read -r f; do
    d="${f%[/\\]*}"; [ -n "${d}" ] && [ "${d}" != "${f}" ] && [ -d "${d}" ] || continue
    top="$(git -C "${d}" rev-parse --show-toplevel 2>/dev/null)" || continue
    [ -n "${top}" ] && { root="${top}"; ingit=1; break; }
  done < <(h_jlines <"${J}" | jq -r 'select(.k=="edit" and (.f|sub("\r$";"")|test("\\.(md|mdx|txt|rst|adoc)$")|not))|.f' 2>/dev/null \
             | awk '{ a[NR] = $0 } END { for (i = NR; i > 0; i--) if (!s[a[i]]++) print a[i] }' | head -50)
fi
# HEAD at session start, if recorded — used only when this session ran a git command
# that creates commits (journal flag g). Otherwise a pull, a branch switch or the
# operator's own commit would count as this session's change.
start=""
[ "${ingit}" = 1 ] && h_jlines <"${J}" | jq -se 'any(.[]; .k=="exec" and .g==true)' >/dev/null 2>&1 \
  && { if IFS= read -r -d '' start 2>/dev/null <"${H_STATE}/head" || [[ ${start} == *$'\r'* ]]; then start="$(head -n 1 "${H_STATE}/head" 2>/dev/null)"; else start="${start%%$'\n'*}"; fi; }
# Outside git: the journal's code edits and unreadable records (a torn line may have
# swallowed an edit, so it counts as a change rather than failing open).
# Which journal edit paths are POSITIVELY outside the project root? Fail-safe: a path is
# ignored only when it resolves (h_canon: \ and / spellings, /cygdrive/c, /c/, case, "..",
# links, 8.3 names; \?\ and \.\ prefixes stripped here) to a real place that is not under
# the root. Anything unresolvable or relative stays "in the project", so the gate stays armed.
path_outside() {
  local p="${1%$'\r'}"
  p="${p//\\//}"
  case "${p}" in //\?/UNC/*|//./UNC/*) return 1 ;; //\?/*|//./*) p="${p:4}" ;; /\?/*|/./*) p="${p:3}" ;; esac
  case "${p}" in /cygdrive/[A-Za-z]|/cygdrive/[A-Za-z]/*) p="${p:10:1}:/${p:12}" ;; esac
  case "${p}" in [A-Za-z]:/*|/*) ;; *) return 1 ;; esac
  h_canon "${p}" "${root}" || {
    [ -e "${p}" ] && command -v cygpath >/dev/null 2>&1 || return 1
    p="$(cygpath -l -m -- "${p}" 2>/dev/null)"; [ -n "${p}" ] && h_canon "${p}" "${root}" || return 1
  }
  local res="${HC_RES}"
  h_canon "${root}" "${root}" || return 1
  [ "${res}" = "${HC_RES}" ] && return 1
  case "${res}" in "${HC_RES%/}"/*) return 1 ;; esac
  return 0
}
outs_list=""
while IFS= read -r f; do
  f="${f%$'\r'}"; [ -n "${f}" ] || continue
  path_outside "${f}" && outs_list="${outs_list}${f}"$'\n'
done < <(h_jlines <"${J}" | jq -r 'select(.k=="edit")|.f' 2>/dev/null | tr -d '\r' | awk '!s[$0]++' | head -300)
outs="$(printf '%s' "${outs_list}" | jq -Rs 'split("\n")|map(select(length>0))' 2>/dev/null)"; [ -n "${outs}" ] || outs='[]'
nj_filter='select(.k=="corrupt" or codeedit)'
# Fingerprint of the code changes. In git: working tree plus files changed by commits
# made since the session started. Outside git: the journal's code-edit records plus
# the current content of those files (so writes no tool event recorded still show).
fingerprint() {
  if [ "${ingit}" = 1 ]; then h_dirty_hash "${root}" "${start}"
  else { h_jlines <"${J}" | jq -c --argjson outs "${outs}" "${nj_defs}${nj_filter}|[.t,.f,.k]" 2>/dev/null
         h_jlines <"${J}" | jq -c --argjson outs "${outs}" "${nj_defs}${nj_filter}" 2>/dev/null | h_journal_content "${root}"; } | h_hash; fi
}
if [ "${ingit}" = 1 ]; then
  sg_cf_prime "${root}" "${start}"
  [ -n "$(h_changed_files "${root}" "${start}" | sg_changed)" ] || allow  # no code changes on disk or in new commits
  # A deleted file has no mtime: it counts as changed at the latest edit / may-write record.
  lw="$(h_jlines <"${J}" | jq -rs '[.[]|select(.k=="edit" or (.k=="exec" and .w))|.t]|max // 0' 2>/dev/null)"; lw="${lw%$'\r'}"
  last_change="$(sg_last_change "${root}" "${start}" "${lw}")"
else
  last_change="$(h_jlines <"${J}" | jq -rs --argjson outs "${outs}" "${nj_defs}[.[]|${nj_filter}|if .k==\"corrupt\" then 1 else .t end]|max // 0" 2>/dev/null)"; last_change="${last_change%$'\r'}"
  [ "${last_change:-0}" -gt 0 ] || allow
fi
cur="$(fingerprint)"
sg_rd "${H_STATE}/baseline"; [ "${cur}" = "${SG_RD}" ] && allow
sg_rd "${H_STATE}/verified"; [ "${cur}" = "${SG_RD}" ] && allow

# A question to the operator is not a claim of completion.
last_msg="$(h_get '.last_assistant_message')"
case "$(printf '%s' "${last_msg}" | tail -c 240 | tr -d ' \n*_`')" in *\?) exit 0 ;; esac

blocks_file="${H_STATE}/blocks.${H_PROMPT}"
sg_rd "${blocks_file}"; blocks="${SG_RD}"; case "${blocks}" in ''|*[!0-9]*) blocks=0 ;; esac

release() {   # give up blocking, but never silently
  sg_now; printf 'UNVERIFIED at %s: %s\n' "${SG_NOW}" "$1" >"${H_STATE}/verify.last"
  jq -cn --arg m "Harness: this work is UNVERIFIED — $1 Treat the result as untested until it has been checked." '{systemMessage:$m}'
  exit 0
}
block() {
  printf '%s' "$((blocks+1))" >"${blocks_file}"
  jq -cn --arg r "$1" '{decision:"block",reason:$r}'
  exit 0
}

status="$(h_recipe_status "${root}" "${r0}")"
# A recipe changed (or deleted) after it was trusted is neither run nor replaced by
# weak-mode evidence: otherwise editing the exam would silently downgrade it to "ran anything".
if [ "${status}" = "changed" ]; then
  [ "${blocks}" -ge 1 ] && release "the project verify recipe (.claude/harness/verify.sh) was modified or removed after it was trusted, so it was not run and nothing else counts as verification. Review the change and run 'harness trust-verify' yourself if it is intended (or 'harness untrust-verify' if the recipe was removed on purpose)."
  block "[harness stop-gate] .claude/harness/verify.sh was modified or removed after it was trusted, so it was NOT run and nothing you ran counts as verification. If YOU modified it this session, restore your earlier version. If you did not, do not touch it: stop and tell the operator the recipe changed and needs their review. Do not re-trust it yourself."
fi
if [ "${status}" = "trusted" ]; then
  out_file="${H_STATE}/verify.out"
  # Marker first: if the hook itself is killed mid-run, no stale PASSED survives.
  sg_now; printf 'RUNNING since %s\n' "${SG_NOW}" >"${H_STATE}/verify.last"
  unset sg_cf_k   # the recipe may write files: drop the memoised changed-file list
  ( cd "${root}" && h_run_bounded "${VERIFY_TIMEOUT}" bash .claude/harness/verify.sh ) >"${out_file}" 2>&1 </dev/null
  rc=$?
  if [ "${rc}" -eq 0 ]; then
    rm -f "${H_STATE}/last-fail-sig" "${H_STATE}/last-fail-count" 2>/dev/null || true
    # Record the PRE-run fingerprint: anything written while the recipe ran is
    # not certified by it, and makes the next stop run the recipe again.
    post="$(fingerprint)"
    printf '%s' "${cur}" >"${H_STATE}/verified"
    sg_now
    if [ "${post}" = "${cur}" ]; then printf 'PASSED at %s (project verify recipe)\n' "${SG_NOW}" >"${H_STATE}/verify.last"
    else printf 'PASSED at %s (project verify recipe) — but code files changed while it ran; it will run again at the next stop\n' "${SG_NOW}" >"${H_STATE}/verify.last"; fi
    exit 0
  fi
  why="exit code ${rc}"; [ "${rc}" -eq 124 ] && why="timed out after ${VERIFY_TIMEOUT}s (not a pass)"
  sg_now; printf 'FAILED at %s (%s)\n' "${SG_NOW}" "${why}" >"${H_STATE}/verify.last"
  # Same-error churn breaker: if the exact same verify.sh failure repeats twice in a row
  # (even across separate user prompts), stop blocking and surface the blocker to the operator.
  fail_sig="$(printf '%s\n%s' "${why}" "$(tail -n 20 "${out_file}" 2>/dev/null)" | h_hash)"
  sg_rd "${H_STATE}/last-fail-sig"; prev_sig="${SG_RD}"
  sg_rd "${H_STATE}/last-fail-count"; prev_cnt="${SG_RD}"; case "${prev_cnt}" in ''|*[!0-9]*) prev_cnt=0 ;; esac
  if [ "${fail_sig}" = "${prev_sig}" ]; then fail_cnt=$((prev_cnt + 1)); else fail_cnt=1; fi
  printf '%s' "${fail_sig}" >"${H_STATE}/last-fail-sig"
  printf '%s' "${fail_cnt}" >"${H_STATE}/last-fail-count"
  if [ "${fail_cnt}" -ge 2 ]; then
    release "the project verify recipe failed with the exact same error ${fail_cnt} times in a row (${why}); stopping retry churn so the operator can inspect it."
  fi
  [ "${blocks}" -ge "${MAX_BLOCKS}" ] && release "the project verify recipe still fails (${why}) after ${blocks} fix attempts."
  block "[harness stop-gate] The project's verification recipe FAILED (${why}), so this is not done.

Last lines of output:
$(tail -n 30 "${out_file}" | cut -c1-300)

Fix the cause and finish again. Do NOT edit .claude/harness/verify.sh to make it pass — a changed recipe loses its trust and the work is reported to the operator as unverified. If the failure is unrelated to your change or cannot be fixed, stop and tell the operator exactly that, with the output above."
fi

# Weak mode. Was anything that runs code executed successfully after the last change?
# "After" means both later in the journal than the last recorded edit or unreadable
# record (ordering is exact) and not older than the newest changed file (catches edits
# made via shell).
ran="$(h_jlines <"${J}" | jq -rs --argjson outs "${outs}" --argjson since "${last_change:-0}" "${nj_defs}"'
    (to_entries | map(select(.value | .k=="corrupt" or codeedit)) | (last // {key:-1}) | .key) as $i
    | [to_entries[] | select(.key > $i) | .value | select(.k=="exec" and .ev and .ok and .t >= $since)] | length' 2>/dev/null)"; ran="${ran%$'\r'}"
if [ "${ran:-0}" -gt 0 ]; then
  printf '%s' "${cur}" >"${H_STATE}/verified"
  sg_now; printf 'EXERCISED at %s (commands were run after the last change; no project verify recipe)\n' "${SG_NOW}" >"${H_STATE}/verify.last"
  exit 0
fi
note=""
[ "${status}" = "untrusted" ] && note=" (A verify recipe exists but has not been trusted, so it was not run.)"
if [ "${status}" = "none" ] && [ ! -e "${H_STATE}/verify-nudge.done" ]; then
  : >"${H_STATE}/verify-nudge.done"
  note=" (No trusted .claude/harness/verify.sh exists for this repo yet — consider running /verify once so future checks run automatically.)"
fi
# No edit-tool event on a code file: the change came from a shell command that may
# write files, or from outside this session. Say exactly that rather than "You changed code".
edits="$(h_jlines <"${J}" | jq -rs --argjson outs "${outs}" "${nj_defs}[.[]|${nj_filter}]|length" 2>/dev/null)"; edits="${edits%$'\r'}"
# Never block without naming a file. In git the list is the changed files; outside git it
# is the code files the journal recorded inside the project. Only an unreadable journal
# record has no name — say that instead of printing an empty list.
if [ "${ingit}" = 1 ]; then clist="$(h_changed_files "${root}" "${start}" 2>/dev/null | sg_changed | head -8 | tr '\n' ' ')"
else clist="$(h_jlines <"${J}" | jq -r --argjson outs "${outs}" "${nj_defs}select(codeedit)|.f" 2>/dev/null | awk '!s[$0]++' | head -8 | tr '\n' ' ')"; fi
if [ -z "${clist// /}" ]; then
  [ "${edits:-0}" -gt 0 ] || allow
  clist="(an unreadable journal record; the changed file cannot be named)"
fi
if [ "${edits:-0}" -gt 0 ]; then
  what="code was changed but nothing was run afterwards to check it."
  head_line="You changed code and ran nothing afterwards, so there is no evidence it works."
else
  what="code changed on disk during this session (no edit tool was used) and nothing was run afterwards to check it."
  head_line="Code files changed on disk since this session started and you ran nothing afterwards, so there is no evidence they work. No edit tool was used: the change came from a shell command that writes files, or from outside this session — if it is not yours, say so instead of verifying it."
fi
[ "${blocks}" -ge 1 ] && release "${what}${note}"
block "[harness stop-gate] ${head_line}${note}

Changed: ${clist}

Before finishing: exercise the change for real (run the tests, run the script on a representative input, hit the endpoint, load the page) and report what you observed. A build or type-check alone is not evidence of behaviour. If it genuinely cannot be run here, say so explicitly and label the work UNVERIFIED in your report."
