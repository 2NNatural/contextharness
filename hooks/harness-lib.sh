#!/usr/bin/env bash
# harness-lib.sh — shared helpers for the workflow hooks (journal, stop-gate,
# session-state). Sourced, never executed. Every hook FAILS OPEN:
# missing jq, empty stdin or an unparseable payload must never wedge a session.

H_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/harness"

# Kill switch: one file or one env var turns every workflow hook into a no-op.
h_off() { [ "${HARNESS_OFF:-}" = "1" ] || [ -e "${H_DIR}/off" ]; }

# Windows jq writes CRLF: every "jq -r" value then ends in a carriage return that
# $(...) does not strip, and a file path or command reaches the journal as "x.md\r"
# (which no "\.md$" test matches). -b (jq >= 1.7) keeps LF; older jq lacks the flag.
# H_JQB holds the flag for hot paths that call `command jq ${H_JQB}` directly (one probe per process).
H_JQB=""
if command jq -b -n 1 >/dev/null 2>&1; then jq() { command jq -b "$@"; }; H_JQB=-b; fi

h_hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-16; else shasum -a 256 | cut -c1-16; fi; }
h_filehash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
h_mtime() { stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null; }

# --- Fork-free helpers (process starts cost 50-150 ms each on Windows). Each one is exact on a
# stated domain and falls back to the original tool outside it.
# h_ascii <s>: every character is printable ASCII, tab or newline (no CR, no control byte, nothing
# non-ASCII). Ranges compare code points only with globasciiranges; nocasematch would fold case.
h_ascii() { shopt -q globasciiranges 2>/dev/null && ! shopt -q nocasematch && [[ $1 != *[!\ -~$'\t\n']* ]]; }
# h_sid_v <s> -> HSV = $(printf '%s' <s> | tr -c 'A-Za-z0-9._-' '_'); no tr when nothing needs replacing
# (the set is spelled out: no range, so no locale collation).
h_sid_v() {
  if ! shopt -q nocasematch && [[ $1 != *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]* ]]; then HSV="$1"
  else HSV="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"; fi
}
h_sid_clean() { h_sid_v "$1"; printf '%s' "${HSV}"; }
# h_lc_az_v <s> -> HLC = exactly what `printf '%s' <s> | tr 'A-Z' 'a-z'` prints (byte ranges in any locale).
h_lc_az_v() {
  if h_ascii "$1"; then h_az_v "$1"; return 0; fi
  HLC="$(printf '%s' "$1" | tr 'A-Z' 'a-z'; printf x)"; HLC="${HLC%x}"
}
h_lc_az() { h_lc_az_v "$1"; printf '%s' "${HLC}"; }
h_az_v() {   # ASCII only (callers check h_ascii, which also rules out nocasematch)
  HLC="$1"; HLC="${HLC//A/a}"; HLC="${HLC//B/b}"; HLC="${HLC//C/c}"; HLC="${HLC//D/d}"; HLC="${HLC//E/e}"; HLC="${HLC//F/f}"
  HLC="${HLC//G/g}"; HLC="${HLC//H/h}"; HLC="${HLC//I/i}"; HLC="${HLC//J/j}"; HLC="${HLC//K/k}"; HLC="${HLC//L/l}"; HLC="${HLC//M/m}"
  HLC="${HLC//N/n}"; HLC="${HLC//O/o}"; HLC="${HLC//P/p}"; HLC="${HLC//Q/q}"; HLC="${HLC//R/r}"; HLC="${HLC//S/s}"; HLC="${HLC//T/t}"
  HLC="${HLC//U/u}"; HLC="${HLC//V/v}"; HLC="${HLC//W/w}"; HLC="${HLC//X/x}"; HLC="${HLC//Y/y}"; HLC="${HLC//Z/z}"
}
# h_ere_str <ERE> <s>: same answer as `printf '%s' <s> | grep -Eq <ERE>` (no line at all for ""; one
# line per newline-separated part otherwise). Builtin =~ in the C locale for one ASCII line; grep for
# anything else. Only for plain POSIX EREs (no GNU extensions such as \w or \b).
h_ere_str() {
  if [[ $2 != *$'\n'* ]] && h_ascii "$2"; then [ -n "$2" ] || return 1; local LC_ALL=C; [[ $2 =~ $1 ]]; return; fi
  printf '%s' "$2" | grep -Eq "$1"
}
# h_ere_any <ERE> <text>: same answer as `printf '%s\n' <text> | grep -Eq <ERE>` (any line matches).
h_ere_any() {
  if h_ascii "$2"; then
    local LC_ALL=C s="$2" l
    while :; do
      l="${s%%$'\n'*}"; [[ ${l} =~ $1 ]] && return 0
      [[ ${s} == *$'\n'* ]] || return 1
      s="${s#*$'\n'}"
    done
  fi
  printf '%s\n' "$2" | grep -Eq "$1"
}
# Credential file names (the copy in destructive-guard.sh is the reference; journal compares
# against it).
H_SECRET_RE='(^|/)(\.env(\.[A-Za-z0-9_-]+)?|id_(rsa|dsa|ecdsa|ed25519)|[^/]*\.pem|[^/]*\.p12|\.netrc|\.npmrc|\.pypirc|credentials(\.json)?|secrets?\.(json|ya?ml|toml)|service-account[^/]*\.json)$'
# journal's g flag: this command can create commits (commit/am/cherry-pick/revert/rebase/merge).
H_G_RE='(^|[^A-Za-z0-9_./-])git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+|[[:space:]]+--?[A-Za-z-]+(=[^[:space:]]*)?)*[[:space:]]+(commit|am|cherry-pick|revert|rebase|merge)([[:space:]]|$)'
h_g_flag() { [[ $1 == *git* ]] || return 1; h_ere_any "${H_G_RE}" "$1"; }
# h_jstr <s> -> HJ = the JSON string jq -c writes for `--arg x <s>`, for printable ASCII without "/"
# (an argument with a "/" can be rewritten by MSYS path conversion on its way to a native jq);
# returns 1 outside that domain (callers then use jq).
h_jstr() {
  shopt -q globasciiranges 2>/dev/null && ! shopt -q nocasematch || return 1
  [[ $1 != *[!\ -~]* && $1 != */* ]] || return 1
  local q='"'
  HJ="${1//"${H_BSLASH}"/"${H_BSLASH}${H_BSLASH}"}"; HJ="${HJ//"${q}"/"${H_BSLASH}${q}"}"; HJ="${q}${HJ}${q}"
}

# Reads the hook payload once and sets: H_SID H_CWD H_EVENT H_TOOL H_AGENT H_MODE H_PROMPT
H_HDR_JQ='[
      (.session_id // "nosession"), (.cwd // ""), (.hook_event_name // ""), (.tool_name // ""),
      ((.agent_id // "") + (.agent_type // "")), (.permission_mode // ""), (.prompt_id // "noprompt")
    ] | map(gsub("[\u001f\n]"; " ")) | join("\u001f")'
h_read_payload() {
  command -v jq >/dev/null 2>&1 || return 1
  H_PAYLOAD="$(cat)" || return 1
  [ -n "${H_PAYLOAD}" ] || return 1
  h_payload_vars
}
h_payload_vars() {   # the header fields from H_PAYLOAD (one jq)
  local vars
  vars="$(printf '%s' "${H_PAYLOAD}" | jq -r "${H_HDR_JQ}" 2>/dev/null | tr -d '\r')" || return 1
  h_payload_set "${vars}"
}
h_payload_set() {   # <header line: 7 fields separated by \x1f>
  # Unit-separator, not tab: whitespace IFS characters collapse empty fields.
  IFS=$'\x1f' read -r H_SID H_CWD H_EVENT H_TOOL H_AGENT H_MODE H_PROMPT <<<"$1"
  h_sid_v "${H_SID}"; H_SID="${HSV}"
  h_sid_v "${H_PROMPT}"; H_PROMPT="${HSV}"
  [ -n "${H_CWD}" ] || H_CWD="${PWD}"
  H_STATE="${H_DIR}/state/${H_SID}"
  return 0
}
h_get() { printf '%s' "${H_PAYLOAD}" | jq -r "$1 // empty" 2>/dev/null | tr -d '\r'; }
# h_read_payload_v <payload> [jq expr]...: h_read_payload for a payload already in a variable, plus
# the value of each expr exactly as "$(h_get <expr>)" would give it, all from ONE jq run. Field i:
# H_FOK[i]=1 and the value in H_FV[i]; H_FOK[i] unset means "not exact here: call h_get" (a value that
# is not a string or null/false/absent, contains \u0000 or \u001f, or a jq error). The whole payload
# falls back to the original calls when jq fails, it is not exactly one JSON value, or the header
# contains \u0000 (bash's "ignored null byte" handling stays the original one).
h_read_payload_v() {
  command -v jq >/dev/null 2>&1 || return 1
  H_PAYLOAD="$1"; shift
  [ -n "${H_PAYLOAD}" ] || return 1
  H_FV=(); H_FOK=()
  local prog e out h i=0 t v
  prog='[inputs] | if length != 1 then "M" else .[0] | (try ('"${H_HDR_JQ}"') catch "") as $h
    | (if any($h | explode[]; . == 0) then "X" else "S" + $h end) + "\n"'
  for e in "$@"; do
    prog="${prog}"' + ((try ['"${e}"' // empty] catch null)
      | if . == [] then "N"
        elif type == "array" and length == 1 and (.[0] | type) == "string" and ([.[0] | explode[] | select(. == 0 or . == 31)] == []) then "S" + .[0]
        else "X" end) + "\u001f"'
  done
  prog="${prog}"' + "E" end'
  out="$(command jq ${H_JQB} -nj "${prog}" <<<"${H_PAYLOAD}" 2>/dev/null)" || { h_payload_vars; return; }
  # A CR anywhere is dropped (tr -d '\r' did that to every value; it also undoes a CRLF-writing jq).
  out="${out//$'\r'/}"
  case "${out}" in [SX]*$'\n'*E) ;; *) h_payload_vars; return ;; esac
  h="${out%%$'\n'*}"; out="${out#*$'\n'}"
  for e in "$@"; do
    case "${out}" in *$'\x1f'*) ;; *) h_payload_vars; H_FV=(); H_FOK=(); return ;; esac
    v="${out%%$'\x1f'*}"; out="${out#*$'\x1f'}"; t="${v:0:1}"; v="${v:1}"
    case "${t}" in S|N) H_FV[i]="${v%"${v##*[!$'\n']}"}"; H_FOK[i]=1 ;; esac
    i=$((i+1))
  done
  [ "${out}" = E ] || { h_payload_vars; H_FV=(); H_FOK=(); return; }
  if [ "${h:0:1}" = S ]; then h_payload_set "${h:1}"; else h_payload_vars; fi
}
# h_read_payload_f [jq expr]...: h_read_payload_v on stdin (one cat, as h_read_payload).
h_read_payload_f() {
  command -v jq >/dev/null 2>&1 || return 1
  local p; p="$(cat)" || return 1
  h_read_payload_v "${p}" "$@"
}
# h_field <i> <jq expr> -> HF: field i of h_read_payload_v, or "$(h_get <expr>)" when it was not exact.
h_field() { if [ "${H_FOK[$1]:-}" = 1 ]; then HF="${H_FV[$1]}"; else HF="$(h_get "$2")"; fi; }

# Project root = git toplevel when there is one, else the session cwd.
h_root() { git -C "${H_CWD}" rev-parse --show-toplevel 2>/dev/null || printf '%s' "${H_CWD}"; }
# Stable identity shared by every worktree of a repository.
h_project_key() {
  local r c
  r="$(h_root)"
  c="$(cd "${r}" 2>/dev/null && git rev-parse --git-common-dir 2>/dev/null)" || c=""
  if [ -n "${c}" ]; then (cd "${r}" && cd "${c}" 2>/dev/null && pwd -P); else (cd "${r}" 2>/dev/null && pwd -P); fi
}

# Files changed by commits made since <start> (the HEAD recorded at session start;
# "-" = no commit existed yet). Empty when HEAD has not moved, or when <start> is no
# longer in the object store (then only working-tree changes count, as before).
h_committed_files() {
  local root="$1" start="$2" head base
  head="$(git -C "${root}" rev-parse -q --verify HEAD 2>/dev/null)" || return 0
  [ -n "${head}" ] && [ "${head}" != "${start}" ] || return 0
  if [ "${start}" = "-" ]; then base="$(git -C "${root}" hash-object -t tree --stdin </dev/null 2>/dev/null)" || return 0
  else git -C "${root}" cat-file -e "${start}^{commit}" 2>/dev/null || return 0; base="${start}"; fi
  git -C "${root}" -c core.quotePath=false diff --name-only --no-renames "${base}" "${head}" 2>/dev/null
}
# Changed CODE files (tracked-modified + untracked, not ignored), one per line; with
# <start>, also the files changed by commits made since then (edit, commit, stop is
# still a change). Docs and the harness's own state are not code: editing them never
# needs verification. core.quotePath=false: non-ASCII names come out as real paths.
h_changed_files() {
  local root="$1" start="${2:-}"
  git -C "${root}" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  { git -C "${root}" -c core.quotePath=false status --porcelain -uall 2>/dev/null | cut -c4- | sed -e 's/^.* -> //'
    [ -z "${start}" ] || h_committed_files "${root}" "${start}"
  } | sed -e 's/^"//' -e 's/"$//' | awk '!seen[$0]++' \
    | grep -Ev '(\.(md|mdx|txt|rst|adoc)$|^\.claude/harness/|(^|/)(LICENSE|CHANGELOG|NOTICE)[^/]*$)' | head -2000
  return 0
}
# Fingerprint of the code changes: names + git content hash for files up to 5 MB (one
# git process), names + size + mtime for larger ones, "gone" if missing. Content-based,
# so it is stable once nothing changes (also after the changes are committed).
h_dirty_hash() {
  local root="$1" start="${2:-}" lines hs
  lines="$(h_changed_files "${root}" "${start}" | while IFS= read -r f; do
      s="$(stat -c '%s.%Y' "${root}/${f}" 2>/dev/null || stat -f '%z.%m' "${root}/${f}" 2>/dev/null)"
      if [ -z "${s}" ]; then printf 'M\t%s gone\n' "${f}"
      elif [ -f "${root}/${f}" ] && [ "${s%%.*}" -le 5242880 ]; then printf 'H\t%s\n' "${f}"
      else printf 'M\t%s %s\n' "${f}" "${s}"; fi; done)"
  hs="$(printf '%s\n' "${lines}" | awk -F'\t' '$1=="H"{print $2}')"
  { printf '%s\n' "${lines}" | awk -F'\t' '$1=="M"{print $2}'
    [ -z "${hs}" ] || paste -d' ' <(printf '%s\n' "${hs}") <(printf '%s\n' "${hs}" | git -C "${root}" hash-object --no-filters --stdin-paths 2>/dev/null)
  } | h_hash
}
# h_last_change <root> [start] [time of the latest edit / may-write record]: newest
# mtime of the changed files. A changed file that no longer exists (deleted) has no
# mtime: it counts as changed at the third argument's time, so evidence from before
# the deletion does not cover it.
h_last_change() {
  local root="$1" start="${2:-}" gone="${3:-0}" f m max=0
  case "${gone}" in ''|*[!0-9]*) gone=0 ;; esac
  while IFS= read -r f; do
    m="$(h_mtime "${root}/${f}")"
    [ -z "${m}" ] && [ ! -e "${root}/${f}" ] && [ ! -L "${root}/${f}" ] && m="${gone}"
    case "${m}" in ''|*[!0-9]*) continue ;; esac
    [ "${m}" -gt "${max}" ] && max="${m}"
  done < <(h_changed_files "${root}" "${start}")
  printf '%s' "${max}"
}
# Outside git: content of the (non-doc) files the edit journal knows about, one
# "<path> <sha256|gone>" line each (first 200 files). Lets a fingerprint see writes
# that no tool event recorded, e.g. a verify recipe that rewrites app.py.
h_journal_content() {
  local root="$1" f p
  jq -r 'select(.k=="edit") | .f' 2>/dev/null | awk '!seen[$0]++' | head -200 | while IFS= read -r f; do
    p="${f//"${H_BSLASH}"//}"; case "${p}" in /*|[A-Za-z]:*) ;; *) p="${root%/}/${p}" ;; esac
    if [ -f "${p}" ]; then printf '%s %s\n' "${f}" "$(h_filehash "${p}" 2>/dev/null)"; else printf '%s gone\n' "${f}"; fi
  done
}

# Drop here-document bodies: they are data (file contents, scripts), not commands,
# and their words must never be read as command names or as targets.
h_strip_heredocs() {
  # no "<<" (ASCII, no CR): awk would print every line unchanged
  if h_ascii "$1" && [[ $1 != *'<<'* ]]; then printf '%s\n' "$1"; return 0; fi
  printf '%s\n' "$1" | awk 'hd != "" { if ($0 == hd) hd = ""; next }
    { print; if (match($0, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
        t = substr($0, RSTART, RLENGTH); gsub(/<<-?[ \t]*|["\047]/, "", t); hd = t } }'
}
# One command segment per line (split on && || ; | &). awk, not sed: BSD sed
# writes a literal "n" for "\n" in a replacement.
h_segments() {
  # ASCII without CR: one awk (both stages fused) when there is a "<<", only the split when there is
  # a separator, none when there is neither. Anything else: the original two awks.
  if h_ascii "$1"; then
    case "$1" in
      *'<<'*) printf '%s\n' "$1" | awk 'hd != "" { if ($0 == hd) hd = ""; next }
                { s = $0; gsub(/&&|\|\||[;|&]/, "\n", s); print s
                  if (match($0, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
                    t = substr($0, RSTART, RLENGTH); gsub(/<<-?[ \t]*|["\047]/, "", t); hd = t } }'; return 0 ;;
      *[';&|']*) printf '%s\n' "$1" | awk '{ gsub(/&&|\|\||[;|&]/, "\n"); print }'; return 0 ;;
      *) printf '%s\n' "$1"; return 0 ;;
    esac
  fi
  h_strip_heredocs "$1" | awk '{ gsub(/&&|\|\||[;|&]/, "\n"); print }'
}
# h_segments_v <cmd> -> HSEG = "$(h_segments <cmd>)" (no fork when nothing needs splitting)
h_segments_v() {
  if h_ascii "$1"; then case "$1" in *'<<'*|*[';&|']*) ;; *) HSEG="${1%"${1##*[!$'\n']}"}"; return 0 ;; esac; fi
  HSEG="$(h_segments "$1")"
}
# Quote characters and a backslash, for stripping "ls", 'cat' and \ls down to the
# command name (as patterns; literal quotes inside ${...//} do not parse portably).
H_QUOTES="\"'"; H_BSLASH='\'

# The string arguments of `bash -c '…'` / `sh -lc "…"` / `bash --norc -c $'…'`, one per
# line: they are commands too. Literal single-line strings only; nested or escaped
# quotes are not parsed.
h_inline_scripts() {
  # the regex needs "sh" followed by a blank: without one (ASCII, no CR) awk prints nothing
  if h_ascii "$1" && [[ $1 != *sh[$' \t']* ]]; then return 0; fi
  printf '%s\n' "$1" | awk '{ s = $0
    while (match(s, /(^|[^A-Za-z0-9_.-])(ba|z|da)?sh[ \t]+(--?[A-Za-z-]+[ \t]+)*-[A-Za-z]*c[ \t]*\$?["\047]/)) {
      q = substr(s, RSTART + RLENGTH - 1, 1); s = substr(s, RSTART + RLENGTH)
      e = index(s, q); if (e == 0) { print s; break }
      print substr(s, 1, e - 1); s = substr(s, e + 1) } }'
}
# h_inline_scripts_v <cmd> -> HIS = "$(h_inline_scripts <cmd>)" (no fork when the gate holds)
h_inline_scripts_v() {
  if h_ascii "$1" && [[ $1 != *sh[$' \t']* ]]; then HIS=""; else HIS="$(h_inline_scripts "$1")"; fi
}

# Leading words of one command segment (passed as "$@") that only wrap the real
# command: VAR=value, env/sudo/nice/timeout/time/nohup/command/exec/npx/xargs … WITH
# their option operands (`nice -n 5`, `env -u FOO`, `sudo -u d`, `timeout -k 5 60`,
# `xargs -n 1`), numbers, and keywords that start a command ({ ! then do else). Sets
# H_PN = words to shift, H_XA = 1 when xargs was one of them, and H_ENVD = 1 when the
# segment is a bare `env` that prints the environment (`env -i` alone prints nothing
# inherited, so it is not; `( env )` is).
h_prefix_skip() {
  local w wrap="" envi=0
  H_PN=0; H_ENVD=0; H_XA=0
  while [ $# -gt 0 ]; do
    w="${1//[${H_QUOTES}]/}"; w="${w#"${H_BSLASH}"}"; w="${w#\(}"; w="${w%\)}"
    case "${w}" in
      -*) case "${wrap}:${w}" in
            env:-i|env:--ignore-environment|env:-) envi=1 ;;
            env:-u|env:-C|env:-S|sudo:-[ugCDhprtU]|doas:-u|nice:-n|timeout:-[ks]|time:-[fo]|exec:-a|stdbuf:-[ioe]|ionice:-[cnp]|npx:-p|npx:--package|xargs:-[nLPIdsaE])
              [ $# -ge 2 ] && { shift; H_PN=$((H_PN+1)); } ;;
          esac ;;
      [A-Za-z_]*=*|[0-9]*|''|'{'|'!'|then|do|else|if|elif|while|until) ;;
      *) case "${w##*/}" in
           env) wrap=env; H_ENVD=1 ;;
           timeout|gtimeout) wrap=timeout ;;
           npx|bunx|pnpx) wrap=npx ;;
           xargs) wrap=xargs; H_XA=1 ;;
           sudo|doas|nice|time|nohup|command|exec|stdbuf|ionice|setsid) wrap="${w##*/}" ;;
           *) break ;;
         esac ;;
    esac
    shift; H_PN=$((H_PN+1))
  done
  if [ $# -eq 0 ] && [ "${H_ENVD}" = 1 ] && [ "${envi}" = 0 ]; then H_ENVD=1; else H_ENVD=0; fi
}

# Is this command worth counting as "the change was exercised"? Listing, reading,
# moving files and plain git bookkeeping are not. Anything that runs code is.
h_is_evidence() {
  local cmd="$1" seg w ev=1
  h_segments_v "${cmd}"
  set -f
  while IFS= read -r seg; do
    # shellcheck disable=SC2086
    set -- ${seg}
    h_prefix_skip "$@"; shift "${H_PN}"
    [ $# -gt 0 ] || continue
    w="${1//[${H_QUOTES}]/}"; w="${w#"${H_BSLASH}"}"; w="${w#\(}"; w="${w%\)}"; w="${w##*/}"
    case "${w}" in
      # Words that close or open a compound command run nothing by themselves.
      fi|done|esac|for|case|select|'}'|')'|ls|cat|head|tail|grep|rg|find|echo|printf|pwd|cd|wc|sed|awk|mkdir|cp|mv|rm|rmdir|touch|chmod|chown|true|false|which|file|stat|jq|sort|uniq|tree|diff|cut|tr|tee|ln|basename|dirname|date|sleep|export|set|unset|test|'['|'[['|read|kill|pkill|ps|du|df|xargs|less|more) ;;
      git) case "${2:-}" in bisect) ev=0 ;; esac ;;
      '#'*|'') ;;
      *) ev=0 ;;
    esac
  done <<<"${HSEG}"
  set +f
  return "${ev}"
}

# Blank quoted text (data: search patterns, messages, jq/awk programs); the first
# opened quote wins, so "it's" stays one string.
h_unquote() { awk '{ o = ""; q = ""; for (i = 1; i <= length($0); i++) { ch = substr($0, i, 1)
  if (q == "") { if (ch == "\047" || ch == "\"") { q = ch; o = o " " } else o = o ch } else if (ch == q) q = "" }
  print o }'; }
# Could this command have written files? Deliberately liberal: a false "yes" only
# lets the stop-gate's git check run. Quoted strings are data, except the strings of
# `bash -c '…'`, which are appended (unquoted) as commands.
H_MW_SED=(-E -e 's/[0-9]*>&[0-9-]+//g' -e 's#[0-9]*>>?[[:space:]]*/dev/(null|stdout|stderr|tty)##g' -e 's/git[[:space:]]+stash[[:space:]]+(list|show)//g')
# A writer anywhere at a word boundary (after `for … do`, `find -exec`, `(`, `env X=1`,
# inside `bash -c '…'`), not only at the start of a segment.
H_WRITE_RE="(^|[[:space:];&|({!\`])(sudo[[:space:]]+)?(cp|mv|rm|rmdir|touch|tee|ln|patch|install|rsync|unzip|tar|dd|truncate|xargs|chmod|(sed|perl|awk|gawk)[[:space:]][^;&|]*(-[A-Za-z]*i|--in-place)|git[[:space:]]+(checkout|restore|apply|stash|reset|merge|pull|rebase|cherry-pick|am|revert|switch|mv|rm|clean))([.=[:space:]]|\$)"
h_may_write() {
  local c
  # = "$(h_strip_heredocs "$1")" newline "$(h_inline_scripts "$1")"
  if h_ascii "$1" && [[ $1 != *'<<'* ]]; then c="${1%"${1##*[!$'\n']}"}"; else c="$(h_strip_heredocs "$1")"; fi
  h_inline_scripts_v "$1"; c="${c}"$'\n'"${HIS}"
  # = "$(printf '%s\n' "${c}" | h_unquote | sed …)": for ASCII without CR, h_unquote changes
  # nothing without a quote and the sed nothing without ">" or "stash" (blanking quoted text never
  # creates either: each blanked string leaves a space behind).
  if h_ascii "${c}"; then
    case "${c}" in
      *[\"\']*) case "${c}" in *'>'*|*stash*) c="$(printf '%s\n' "${c}" | h_unquote | sed "${H_MW_SED[@]}")" ;;
                  *) c="$(printf '%s\n' "${c}" | h_unquote)" ;; esac ;;
      *'>'*|*stash*) c="$(printf '%s\n' "${c}" | sed "${H_MW_SED[@]}")" ;;
      *) c="${c%"${c##*[!$'\n']}"}" ;;
    esac
  else
    c="$(printf '%s\n' "${c}" | h_unquote | sed "${H_MW_SED[@]}")"
  fi
  case "${c}" in *'>'*) return 0 ;; esac
  h_ere_any "${H_WRITE_RE}" "${c}"
}

# --- Path canonicalisation (destructive-guard, journal's created-file ledger) ---------
# True on Git Bash / MSYS / Cygwin, where paths come in Windows and POSIX spellings.
h_win() { case "${OSTYPE:-}" in msys*|cygwin*|win32*) return 0 ;; esac; return 1; }
# h_lexnorm <absolute path> -> HL: "." and ".." resolved lexically, duplicate and trailing
# slashes dropped. Keeps a leading "X:" drive. No filesystem access.
h_lexnorm() {
  local p="$1" pre="" c n=0 i=0 out nf=0 IFS=/
  local -a a=()
  case "$p" in [A-Za-z]:/*) pre="${p%%/*}"; p="${p#*/}" ;; /*) p="${p#/}" ;; esac
  case $- in *f*) nf=1 ;; esac; set -f
  for c in $p; do
    case "$c" in
      ''|.) ;;
      ..) if [ "$n" -gt 0 ]; then n=$((n-1)); unset "a[$n]"; fi ;;
      *) a[$n]="$c"; n=$((n+1)) ;;
    esac
  done
  [ "$nf" = 1 ] || set +f
  out="$pre"; while [ "$i" -lt "$n" ]; do out="${out}/${a[$i]}"; i=$((i+1)); done
  [ "$n" -gt 0 ] || out="${pre}/"
  HL="$out"
}
# H_TMPMIX: the Windows form of MSYS's /tmp mount. %TEMP%/%TMP% usually IS that
# directory (checked with cd -P, no fork); otherwise ask cygpath once.
h_tmpmix() {
  local here="$PWD" t
  for t in "${TEMP:-}" "${TMP:-}"; do
    t="${t//\\//}"
    case "$t" in *'~'*) continue ;; [A-Za-z]:/*) ;; *) continue ;; esac
    if builtin cd -P -- "$t" 2>/dev/null && [ "$PWD" = /tmp ]; then builtin cd -- "$here"; H_TMPMIX="${t%/}"; return 0; fi
    builtin cd -- "$here" 2>/dev/null
  done
  command -v cygpath >/dev/null 2>&1 || return 1
  H_TMPMIX="$(cygpath -m /tmp 2>/dev/null)"; [ -n "${H_TMPMIX}" ]
}
# h_cmpform <absolute path> -> HM: the comparison form. MSYS/Cygwin: Windows "mixed"
# form (c:/users/...), lower-cased (NTFS is case-insensitive). macOS: /private dropped.
# Returns 1 when the form cannot be computed (no cygpath for an MSYS-internal path).
h_cmpform() {
  local p="$1" d
  HM=""
  if h_win; then
    case "$p" in
      [A-Za-z]:/*) ;;
      /cygdrive/[A-Za-z]|/cygdrive/[A-Za-z]/*) p="${p#/cygdrive}"; d="${p:1:1}"; p="${d}:/${p:3}" ;;
      /[A-Za-z]|/[A-Za-z]/*) d="${p:1:1}"; p="${d}:/${p:3}" ;;
      /tmp|/tmp/*)
        if [ -z "${H_TMPMIX:-}" ]; then h_tmpmix || return 1; fi
        p="${H_TMPMIX%/}${p#/tmp}" ;;
      /*) command -v cygpath >/dev/null 2>&1 || return 1; p="$(cygpath -m -- "$p" 2>/dev/null)"; [ -n "$p" ] || return 1 ;;
      *) return 1 ;;
    esac
    p="${p%/}"; case "$p" in [A-Za-z]:) p="${p}/" ;; esac
    HM="${p,,}"
  else
    case "$p" in /private/var/*|/private/tmp|/private/tmp/*|/private/etc/*) p="${p#/private}" ;; esac
    HM="$p"
  fi
}
# h_physdir <existing absolute dir> -> HP: physical path, every symlink/junction component
# resolved (changes the shell's directory; callers restore it).
h_physdir() {
  local p="$1" c first nf=0 IFS=/
  case "$p" in [A-Za-z]:/*) first="${p:0:3}"; p="${p:3}" ;; /*) first=/; p="${p#/}" ;; *) return 1 ;; esac
  builtin cd -P -- "$first" 2>/dev/null || return 1
  case $- in *f*) nf=1 ;; esac; set -f
  for c in $p; do
    [ -n "$c" ] || continue
    builtin cd -P -- "$c" 2>/dev/null || { [ "$nf" = 1 ] || set +f; return 1; }
  done
  [ "$nf" = 1 ] || set +f
  HP="$PWD"
}
# h_trimdots <path> -> HT: trailing dots/spaces removed from each component; a
# component of three or more dots only, or one that becomes empty, fails.
h_trimdots() {
  local p="$1" c out="" lead="" nf=0 IFS=/
  case "$p" in /*) lead=/ ;; esac
  case $- in *f*) nf=1 ;; esac; set -f
  for c in $p; do
    case "$c" in
      ''|.|..) ;;
      *[!.]*) while :; do case "$c" in *.|*' ') c="${c%?}" ;; *) break ;; esac; done
              [ -n "$c" ] || { [ "$nf" = 1 ] || set +f; return 1; } ;;
      *) [ "$nf" = 1 ] || set +f; return 1 ;;
    esac
    out="${out}${out:+/}${c}"
  done
  [ "$nf" = 1 ] || set +f
  HT="${lead}${out}"
}
# h_canon <path> <cwd> -> sets HC_LEX (lexical, comparison form), HC_RES (resolved through
# the deepest existing ancestor with `cd -P`: links, junctions and 8.3 short names are
# followed; comparison form) and HC_FS (the resolved path as the filesystem and git want
# it, original letter case). Returns 1 ("unresolvable") for: $ or backticks, \\?\ and
# UNC prefixes, drive-relative C: / C:foo, any other ':' (ADS, PS drives), ~user, a short
# name (~N) that does not exist, a Windows-form path where there is no cygpath. Relative
# paths are joined onto <cwd> (the PAYLOAD cwd), never onto the hook's own directory.
h_canon() {
  local p="$1" c="${2:-}" anc rest r here
  HC_LEX=""; HC_RES=""; HC_FS=""
  case "$p" in ''|*'$'*|*'`'*) return 1 ;; esac
  p="${p//\\//}"
  case "$p" in
    //*) return 1 ;;
    [A-Za-z]:/*) h_win || return 1 ;;
    [A-Za-z]:*) return 1 ;;
    '~') p="${HOME}" ;;
    '~/'*) p="${HOME%/}/${p#\~/}" ;;
    '~'*) return 1 ;;
    /*) ;;
    *) c="${c//\\//}"
       case "$c" in //*) return 1 ;; [A-Za-z]:/*) h_win || return 1 ;; /*) ;; *) return 1 ;; esac
       p="${c%/}/${p}" ;;
  esac
  case "$p" in [A-Za-z]:/*) r="${p:2}" ;; *) r="$p" ;; esac
  case "$r" in *:*) return 1 ;; esac
  # Win32 drops trailing dots and spaces of every name ("x.txt." is x.txt).
  if h_win; then h_trimdots "$p" || return 1; p="$HT"; fi
  h_lexnorm "$p"; h_cmpform "${HL}" || return 1; HC_LEX="${HM}"
  # Deepest existing directory on the RAW path (kernel/Cygwin semantics for "..").
  anc="$p"; while [ "${#anc}" -gt 1 ] && [ "${anc%/}" != "${anc}" ]; do anc="${anc%/}"; done
  case "$anc" in [A-Za-z]:) anc="${anc}/" ;; esac
  rest=""
  while [ ! -d "${anc}" ]; do
    case "$anc" in /|[A-Za-z]:/) return 1 ;; */*) ;; *) return 1 ;; esac
    rest="/${anc##*/}${rest}"; anc="${anc%/*}"
    [ -n "$anc" ] || anc=/
    case "$anc" in [A-Za-z]:) anc="${anc}/" ;; esac
  done
  # One component at a time: on MSYS/Cygwin `cd -P a/junction/b` leaves a junction in
  # the MIDDLE of a path unresolved; stepping into each component resolves every one.
  here="$PWD"
  h_physdir "$anc" || { builtin cd -- "$here" 2>/dev/null; return 1; }
  r="$HP"; builtin cd -- "$here" 2>/dev/null
  if h_win; then case "${rest}/" in *'~'[0-9]*) return 1 ;; esac; fi
  h_lexnorm "${r%/}${rest}"; HC_FS="${HL}"
  h_cmpform "${HC_FS}" || return 1; HC_RES="${HM}"
  return 0
}

# Journal reader that survives a torn or garbled line: it becomes {"k":"corrupt"}
# instead of making the whole slurp fail. Reads JSONL on stdin, one object per line.
h_jlines() { jq -cR 'select(length>0) | (try fromjson catch {k:"corrupt"})' 2>/dev/null; }

# "pid ppid" for every process, from one snapshot (no pkill/pgrep: Git Bash ships
# neither). `ps -A -o pid= -o ppid=` on Linux/macOS/BSD; MSYS/Cygwin ps has no -o, so
# its `ps -al` (numeric PID PPID first, no user-name column to shift) is next; `ps -ef`
# (UID PID PPID) is the last resort.
h_pidtable() {
  local t
  t="$(ps -A -o pid= -o ppid= 2>/dev/null)"
  [ -n "${t}" ] || t="$(ps -al 2>/dev/null | awk 'NR == 1 { ok = ($1 == "PID" && $2 == "PPID"); next } ok { print $1, $2 }')"
  [ -n "${t}" ] || t="$(ps -ef 2>/dev/null | awk 'NR > 1 { print $2, $3 }')"
  printf '%s\n' "${t}"
}
# Every descendant of a process.
h_descendants() { h_pidtable | awk -v r="$1" 'NF >= 2 { pp[$1] = $2 } END { n = 1; q[1] = r; for (i = 1; i <= n; i++) for (c in pp) if (pp[c] == q[i]) { q[++n] = c; print c } }'; }
# h_run_bounded <secs> cmd...  -> rc of cmd, or 124 on timeout (GNU timeout semantics).
# Uses timeout/gtimeout when present (with `-k 5`: KILL five seconds after TERM, when
# that timeout supports it — probed once per process); otherwise a shell watchdog that
# stops the command and its process tree (TERM, then KILL two seconds later).
# HARNESS_FORCE_WATCHDOG=1 forces the watchdog (tests).
h_run_bounded() {
  local secs="$1" t t0 rc; shift
  if [ -z "${HARNESS_FORCE_WATCHDOG:-}" ]; then
    for t in timeout gtimeout; do
      command -v "${t}" >/dev/null 2>&1 || continue
      if [ -z "${H_TO_K:-}" ]; then if "${t}" -k 1 1 true >/dev/null 2>&1; then H_TO_K=yes; else H_TO_K=no; fi; fi
      if [ "${H_TO_K}" = no ]; then "${t}" "${secs}" "$@"; return $?; fi
      t0="$(date +%s)"; "${t}" -k 5 "${secs}" "$@"; rc=$?
      # 137 = the KILL stage fired (TERM was ignored): still a timeout, not a crash.
      [ "${rc}" -eq 137 ] && [ $(( $(date +%s) - t0 )) -ge "${secs}" ] && rc=124
      return "${rc}"
    done
  fi
  # The mark must be writable or a timeout is misreported as a crash: TMPDIR, else /tmp,
  # else the harness's own directory.
  local mark pid wd; mark="$(mktemp 2>/dev/null || mktemp /tmp/h_wd.XXXXXX 2>/dev/null)" || mark="${H_DIR}/h_wd.$$"; rm -f "${mark}"
  "$@" <&0 &        # explicit <&0: async jobs otherwise get /dev/null stdin
  pid=$!
  ( sp=""; trap 'kill "${sp:-}" 2>/dev/null; exit 0' TERM
    sleep "${secs}" & sp=$!; wait "${sp}"
    # The mark (holding the tree's pids) says "timed out" before anything is signalled.
    tree="$(h_descendants "${pid}")"; printf '%s\n' ${tree} >"${mark}.t"; mv -f "${mark}.t" "${mark}"
    # shellcheck disable=SC2086
    kill -TERM ${tree} "${pid}" 2>/dev/null
    # KILL two seconds later, unless every process of the tree is already gone.
    for i in 1 2; do
      sleep 1 & sp=$!; wait "${sp}"; alive=""
      for p in ${tree} "${pid}"; do kill -0 "${p}" 2>/dev/null && alive=1; done
      [ -n "${alive}" ] || exit 0
    done
    # shellcheck disable=SC2086
    kill -KILL ${tree} "${pid}" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
  wd=$!; wait "${pid}"; rc=$?
  if [ -e "${mark}" ]; then
    # Timed out. If a descendant outlived the TERM, let the watchdog finish its KILL
    # stage (it must not be cancelled just because the top process exited).
    local p alive=""
    for p in $(cat "${mark}" 2>/dev/null); do kill -0 "${p}" 2>/dev/null && alive=1; done
    [ -n "${alive}" ] || kill -TERM "${wd}" 2>/dev/null
    wait "${wd}" 2>/dev/null; rm -f "${mark}"; return 124
  fi
  kill -TERM "${wd}" 2>/dev/null; wait "${wd}" 2>/dev/null; return "${rc}"
}

# A real Python 3 interpreter name (python3, else python). The version check also
# rejects the Windows Store "python3" stub.
h_python() { local p; for p in python3 python; do command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; sys.exit(0 if sys.version_info[0]>=3 else 1)' >/dev/null 2>&1 && { printf '%s' "$p"; return 0; }; done; return 1; }

# Trusted verify recipe: <project>/.claude/harness/verify.sh whose content hash was
# registered (outside the project) by `harness trust-verify`. A recipe that arrives
# with a cloned repo, or that changed after it was trusted, is never auto-run. A
# trusted recipe that was DELETED during the session is "changed" too (deleting the
# exam must not drop the project to weak mode); `harness untrust-verify` is the
# operator's way out. A recipe that was already absent when the session started (a
# branch that never had it) is "none".
h_trust_file() { printf '%s/trust' "${H_DIR}"; }
h_recipe_status() {   # h_recipe_status <root> [recipe present at session start: 1|0; default 1]
  # echoes: none | trusted | untrusted | changed
  local root="$1" recipe key hash line
  recipe="${root}/.claude/harness/verify.sh"
  if [ ! -f "${recipe}" ]; then
    key="$(h_project_key)"
    if [ "${2:-1}" != 0 ] && [ -n "${key}" ] && grep -qF "	${key}	" "$(h_trust_file)" 2>/dev/null; then echo changed; else echo none; fi
    return
  fi
  key="$(h_project_key)"; hash="$(h_filehash "${recipe}")"
  line="$(grep -F "	${key}	" "$(h_trust_file)" 2>/dev/null | tail -1)"
  if [ -z "${line}" ]; then echo untrusted
  elif [ "${line%%	*}" = "${hash}" ]; then echo trusted
  else echo changed; fi
}

# ---------------------------------------------------------------------------------------
# Guard decision log (S2). One JSONL line per armed-path verdict of destructive-guard in
# ${H_DIR}/log/guard-decisions.jsonl (operator data: not a managed path, kept
# by --uninstall). It can NEVER change a hook's exit code, stdout or stderr:
# the body runs in a subshell with every stream silenced and `set +u`, and the function
# always returns 0 (unwritable or missing dir, full disk, missing tools: all swallowed).
# Process forks are slow on Windows (~0.1-0.3 s each), so the body keeps them to a handful
# (subshell, sed, sha256, wc, jq): everything else is bash builtins.
GUARD_LOG_MAX="${GUARD_LOG_MAX:-1048576}"   # rotate at 1 MiB (one generation: .1)
h_now_ms() {
  if [ -n "${EPOCHREALTIME:-}" ]; then local t="${EPOCHREALTIME/[.,]/}"; printf '%s' "$((t / 1000))"; else printf '%s000' "$(date +%s)"; fi
}
# h_redact_re: sets HR_CI to the case-insensitive secret-name alternation (no forks; cached).
h_redact_re() {
  [ -z "${HR_CI:-}" ] || return 0
  local names='(pass|pwd|secret|token|api[_-]?key|auth|bearer|cookie|private[_-]?key)' i c
  HR_CI=""
  for ((i=0; i<${#names}; i++)); do c="${names:i:1}"
    case "$c" in [a-z]) HR_CI="${HR_CI}[${c}${c^^}]" ;; *) HR_CI="${HR_CI}${c}" ;; esac
  done
}
# h_redact <text> [paths]: secret-looking material becomes *** (run BEFORE truncating).
# "paths" skips the long-token rule (file names are not secrets).
h_redact() {
  h_redact_re
  local lt="s#[A-Za-z0-9+/_=-]{32,}#***#g"; [ "${2:-}" = paths ] && lt="y/a/a/"
  printf '%s' "$1" | sed -E \
    -e "s#://[^/@[:space:]:]+:[^/@[:space:]]+@#://***:***@#g" \
    -e "s#([A-Za-z0-9_.-]*${HR_CI}[A-Za-z0-9_.-]*)=(\"[^\"]*\"|'[^']*'|[^[:space:]]*)#\1=***#g" \
    -e "s#([Bb][Ee][Aa][Rr][Ee][Rr])[[:space:]]+[^[:space:]]+#\1 ***#g" \
    -e "s#AKIA[0-9A-Z]{16}#***#g" \
    -e "${lt}"
}
# h_guard_log <guard> <rule> <verdict> <sid> <cwd> <agent> <cmd> <targets (newline list)> <start>
# <start> is the hook's EPOCHREALTIME at start (or any number: then the duration is 0).
h_guard_log() {
  (
    set +u
    local guard="$1" rule="$2" verdict="$3" sid="$4" cwd="$5" agent="$6" cmd="$7" targets="$8" t0="$9"
    local dir="${H_DIR}/log" f c200 sha tg d root ts size lock ms=0 t1 t n
    f="${dir}/guard-decisions.jsonl"
    [ -d "${dir}" ] || mkdir -p "${dir}" || exit 0
    # project root basename: nearest ancestor of cwd holding .git (pure bash, no fork)
    d="${cwd//"${H_BSLASH}"//}"; root="${d%/}"
    # (a path with no "/" left, such as "C:" or "x", would never shrink: stop when it does not)
    while [ -n "${d}" ] && [ ! -e "${d}/.git" ]; do [[ "${d}" == */* ]] || { d=""; break; }; d="${d%/*}"; done
    [ -z "${d}" ] || root="${d}"
    root="${root##*/}"
    # one sed for the command, one for the (up to 3) targets
    c200="$(h_redact "${cmd:0:2000}")"; c200="${c200:0:200}"
    tg=""; n=0
    while IFS= read -r t; do [ -n "${t}" ] || continue; tg="${tg}${t:0:300}"$'\n'; n=$((n+1)); [ "${n}" -lt 3 ] || break; done <<<"${targets}"
    tg="$(h_redact "${tg}" paths)"
    read -r sha _ < <(printf '%s' "${cmd}" | { sha256sum 2>/dev/null || shasum -a 256; })
    if [ -n "${EPOCHREALTIME:-}" ] && [[ "${t0}" == *[.,]* ]]; then
      t1="${EPOCHREALTIME/[.,]/}"; ms=$(( (t1 - ${t0/[.,]/}) / 1000 ))
    fi
    TZ=UTC printf -v ts '%(%Y-%m-%dT%H:%M:%SZ)T' -1
    # rotate (non-waiting lock: a busy lock just skips rotation)
    size=0; [ -f "${f}" ] && size="$(wc -c <"${f}")"
    if [ "${size//[[:space:]]/}" -ge "${GUARD_LOG_MAX}" ] 2>/dev/null; then
      lock="${f}.lock"
      if mkdir "${lock}" 2>/dev/null; then
        mv -f "${f}" "${f}.1" 2>/dev/null
        rmdir "${lock}" 2>/dev/null
      elif [ -n "$(find "${lock}" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rmdir "${lock}" 2>/dev/null   # stale lock from a crash
      fi
    fi
    jq -cn --arg ts "${ts}" --arg root "${root}" --arg cwd "${cwd}" --arg sid "${sid}" --arg who "${agent:-main}" \
      --arg guard "${guard}" --arg rule "${rule}" --arg verdict "${verdict}" --arg sha "${sha}" --arg cmd "${c200}" \
      --arg tg "${tg}" --argjson ms "${ms}" \
      '{ts:$ts,root:$root,cwd:$cwd,sid:$sid,who:$who,guard:$guard,rule:$rule,verdict:$verdict,cmd_sha256:$sha,cmd:$cmd,
        targets:($tg | split("\n") | map(select(. != "")) | .[0:3]),ms:$ms}' >>"${f}"
  ) >/dev/null 2>&1 </dev/null || true
  return 0
}
