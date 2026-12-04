#!/usr/bin/env bash
# destructive-guard.sh — Claude Code PreToolUse hook for the Bash and PowerShell tools.
#
# WHAT THIS IS: a tripwire against ACCIDENTS. Motivation: an executor subagent on
# a read-only task deleted an untracked file in the user's repo. This blocks a
# Bash/PowerShell call when a destructive command (rm / rmdir / mv / shred / del /
# Remove-Item / git clean / git rm / …) is used and any target it can see is not
# provably disposable. Disposable means one of:
#   * strictly below a scratch/temp root (/tmp, /var/folders, $TMPDIR, $TMP, $TEMP,
#     $HARNESS_SCRATCHPAD_DIR, this session's <TEMP>/claude/*/<session>/scratchpad),
#     judged on canonical paths: Windows and POSIX spellings, letter case, 8.3 short
#     names, "..", trailing dots, symlinks and junctions are resolved first, and BOTH
#     the spelled path and the resolved path must be below a root. A root itself never
#     is, and nothing in <TEMP>/claude is except below THIS session's scratchpad;
#   * recoverable from git: a clean tracked file, or git-ignored output that is not
#     named like a credential (a directory must also hold no .git and no credential);
#   * a file this session created with the Write tool and has not changed since
#     (ledger written by journal.sh; untracked/ignored or outside git; not a credential).
#
# HOW COMMANDS ARE READ: a shell-word tokenizer (quotes, backslash escapes, line
# continuations, here-documents, $( ) and backticks) splits the Bash command into
# simple commands of whole words. Wrappers (sudo, env, time, nohup, command, exec,
# timeout, …) are looked through; strings run by bash -c, eval, trap, watch, su -c,
# cmd /c and powershell -c are read as commands too. A verb reached through xargs,
# parallel, find -exec, ssh/docker/wsl or a shell reading stdin cannot be followed: blocked.
#
# WHAT THIS IS NOT: a security boundary. Shell command strings cannot be parsed
# perfectly — aliases, functions, scripts and other interpreters defeat it.
# Do not rely on this against an adversary; rely on it against a slip.
#
# FAIL-OPEN by design ONLY when the guard cannot run: missing jq, empty stdin, an
# unparseable payload, or a missing harness-lib.sh => exit 0. Once a destructive verb
# is found, anything it cannot resolve is denied (fail closed).
#
# CONTRACT (RE-VERIFY LIVE with tests/live-hooks.sh after install):
#   stdin : JSON — .tool_name, .tool_input.command, .cwd, .session_id, .agent_id, .agent_type
#   allow : exit 0, no output
#   deny  : exit 2, a human message on stderr (fed back to Claude) AND the PreToolUse
#           deny object on stdout.
#
# ESCAPE HATCHES (deliberate OPERATOR action; an agent must ask, never use them itself):
#   1. HARNESS_ALLOW_DESTRUCTIVE=1 in the HOOK'S OWN environment (export before
#      launching claude, or settings.json "env"). Master off switch.
#   2. HARNESS_ALLOW_DESTRUCTIVE=1 as a leading assignment of ONE Bash simple command
#      (`HARNESS_ALLOW_DESTRUCTIVE=1 rm x`): that command is not judged. Honored ONLY
#      when the payload does not identify the caller as a subagent. Text anywhere else
#      (a comment, an argument, an export) does not count.
#
# SCOPE KNOB: HARNESS_GUARD_SCOPE=all (default) | subagent

set -u
. "$(dirname "${BASH_SOURCE[0]}")/harness-lib.sh" 2>/dev/null || exit 0
# Only 0 (allow) and 2 (deny) are answers. Anything else (an unexpected shell error) is
# turned into a deny, so a crash never reads as "allowed" (install.sh also registers the
# hook with "onFailure": "block").
DG_T0="${EPOCHREALTIME:-0}"
# A crash is reported as a crash (DG-INTERNAL), never as "blocked": same JSON shape as a deny
# on stdout (the model-visible channel) plus the same text first on stderr. Built with printf
# (the only variable part is the numeric exit code), so it works even when jq is the thing that broke.
dg_internal() {
  local rc="$1" r
  r="harness destructive-guard DG-INTERNAL: guard FAILED (internal error, exit ${rc}) — the guard crashed, so it could not judge this command. Instead: retry once; if it fails again, report it to the operator and do not work around it"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"harness destructive-guard DG-INTERNAL: guard FAILED (internal error)"}\n' "$r"
  printf '%s\n' "$r" >&2
  type h_guard_log >/dev/null 2>&1 && h_guard_log destructive-guard DG-INTERNAL internal-error "${sid:-}" "${cwd:-$PWD}" "${agent:-}" "${cmd:-}" "" "${DG_T0:-0}"
}
trap 'rc=$?; if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then dg_internal "$rc"; exit 2; fi' EXIT

# Credential-like file names. Keep IDENTICAL to H_SECRET_RE in hooks/harness-lib.sh.
SECRET_RE='(^|/)(\.env(\.[A-Za-z0-9_-]+)?|id_(rsa|dsa|ecdsa|ed25519)|[^/]*\.pem|[^/]*\.p12|\.netrc|\.npmrc|\.pypirc|credentials(\.json)?|secrets?\.(json|ya?ml|toml)|service-account[^/]*\.json)$'
SAFE_ENV_RE='\.env\.(example|sample|template|dist|defaults)$'
is_secret_name() { [[ $1 =~ $SECRET_RE ]] && ! [[ $1 =~ $SAFE_ENV_RE ]]; }   # in-process (no fork)

NL='
'
TAB='	'
GLOB_MAX=100
DIRSCAN_MAX=20000
# Any of these words (case-insensitive, also as name.exe) may delete or overwrite.
VERB_RE='(^|[^[:alnum:]_-])(rm|rmdir|unlink|shred|del|erase|rd|mv|move|ren|rename|ri|mi|rni|clc|remove-item|move-item|rename-item|clear-content|set-content|rimraf|del-cli|shx|trash|trash-put)(\.exe)?([^[:alnum:]_.-]|$)|--remove-files|--remove-source-files|-sdel|(^|[^[:alnum:]_-])g?sed[[:space:]].*e|(^|[^[:alnum:]_-])delete([^[:alnum:]_-]|$)|/(mov|move|mir|purge)([^[:alnum:]]|$)|(^|[^[:alnum:]_-])zip[[:space:]]([^;&|]*[[:space:]])?-[[:alnum:]]*m|(^|[^[:alnum:]_])clean([^[:alnum:]_]|$)|-delete|::[[:space:]]*(delete|move)|[.]delete[[:space:]]*[(]|submodule[[:space:]]+deinit|/[cCkK](del|erase|rd|rmdir|move|ren)([^[:alnum:]]|$)'
verb_present() {   # verb_present <text>: sets verb on a match
  local r=1
  shopt -s nocasematch
  if [[ $1 =~ $VERB_RE ]]; then verb="${BASH_REMATCH[2]:-${BASH_REMATCH[0]}}"; verb="${verb//[[:space:]]/}"; r=0; fi
  shopt -u nocasematch
  return $r
}

command -v jq >/dev/null 2>&1 || exit 0
payload="$(cat)" || exit 0
[ -n "$payload" ] || exit 0
# One jq call: four header fields, then the command (which may span lines).
# Header line (no newlines in it), then the command: split at the FIRST newline only
# (bash pattern operations are kept short-prefix: they are slow on large strings).
vars="$(printf '%s' "$payload" | jq -j '([(.tool_name // ""), (.cwd // ""), (.session_id // ""),
          (((.agent_id // "") + (.agent_type // "")) | tostring)] | map(gsub("[\u001f\n\r]"; " ")) | join("\u001f")),
          "\n", (.tool_input.command // "" | tostring)' 2>/dev/null)" || exit 0
hdr="${vars%%$'\n'*}"
cmd="${vars:$(( ${#hdr} + 1 ))}"
hdr="${hdr%$'\r'}"     # jq on Windows may end its lines with CRLF
IFS=$'\x1f' read -r tool cwd sid agent <<<"$hdr"
case "$tool" in Bash|PowerShell) ;; *) exit 0 ;; esac
[ -n "$cmd" ] || exit 0
[ -n "$cwd" ] || cwd="$PWD"
if shopt -q globasciiranges && ! shopt -q nocasematch && [[ ${sid:-nosession} != *[!A-Za-z0-9._-]* ]]; then SID_S="${sid:-nosession}"   # nothing for tr to change
else SID_S="$(printf '%s' "${sid:-nosession}" | tr -c 'A-Za-z0-9._-' '_')"; fi   # as journal.sh / h_read_payload

# Master off switch (hook's own environment).
[ "${HARNESS_ALLOW_DESTRUCTIVE:-}" = "1" ] && exit 0
if [ "${HARNESS_GUARD_SCOPE:-all}" = "subagent" ] && [ -z "$agent" ]; then exit 0; fi
# CRLF line ends: bash itself sees "\r" as part of a word, so a here-document terminator
# "EOF\r" still ends the body. Read the command the way bash will: as LF lines.
CR_RE=$'\r'; [[ $cmd =~ $CR_RE ]] && cmd="${cmd//$'\r\n'/$'\n'}"

# ------------------------------------------------------------------ fast allow (v3)
# The common case answered before the watchdog, the background child and the parse of the
# ~2,700-line analysis below: a command of at most 64 KB with nothing normalisation can change
# (no quote, backslash, caret, backtick or $), no glob/brace character, no -EncodedCommand and no
# delete verb. This is exactly the child's own "exit 0" test for that case (there NORM = cmd,
# ARMED = 0, and $' cannot occur without a $), so the verdict is identical, only cheaper. The
# test-only hang (HARNESS_GUARD_TESTING) still goes through the child.
if [ "${#cmd}" -le 65536 ] && [ -z "${HARNESS_GUARD_TEST_HANG:-}" ]; then
  FA_RE="[\"'\\\\^\`\$*?[{]"
  if ! [[ $cmd =~ $FA_RE ]] && ! verb_present "$cmd"; then
    FA_ENC='(^|[^[:alnum:]_-])(powershell|pwsh)(\.exe)?[[:space:]]([^;&|]*[[:space:]])?[-/](e|ec|en|enc|enco|encod|encode|encoded|encodedc|encodedco|encodedcom|encodedcomm|encodedcomma|encodedcomman|encodedcommand)([[:space:]:]|$)'
    FA_PSDYN='&[[:space:]]*\('
    shopt -s nocasematch; FA_HIT=0; [[ $cmd =~ $FA_ENC ]] && FA_HIT=1; shopt -u nocasematch
    if [ "$FA_HIT" = 0 ] && { [ "$tool" != PowerShell ] || ! [[ $cmd =~ $FA_PSDYN ]]; }; then exit 0; fi
  fi
  verb=""
fi

# ------------------------------------------------------------------ time limit (DG-TIMEOUT)
# Everything below (the analysis) runs in a background child, in its own process group; this
# parent `wait`s on it (bash `wait` is interrupted by a trapped signal). A watchdog sends ALRM
# after DG_TMO seconds (HARNESS_GUARD_TIMEOUT, whole seconds; default 45, before Claude Code's
# 60 s kill and its generic onFailure block; an invalid value means the default). The ALRM trap
# kills the child's whole process group (git, find, awk … included) and denies with DG-TIMEOUT.
# Fails CLOSED: a timeout is a deny, never an allow. The child writes into two private files
# that are relayed only after it finished normally, so stdout carries exactly one JSON object.
# (If the files cannot be created, the child writes directly: still timed, same verdicts.)
# The watchdog is one bash process with no sleep(1): `read -t` on a pipe whose only writer is
# this parent. When the parent ends (any way, even killed) the pipe closes and the watchdog
# exits at once, so it never outlives the hook and never needs killing.
DG_TMO="${HARNESS_GUARD_TIMEOUT:-45}"
[[ $DG_TMO =~ ^[1-9][0-9]{0,3}$ ]] || DG_TMO=45
DG_CPID=""; DG_OUT=""; DG_ERR=""
dg_reap() {   # kill the analysis child with its whole process group (its git, find, awk …)
  [ -n "$DG_CPID" ] || return 0
  kill -KILL -- "-$DG_CPID" 2>/dev/null; kill -KILL "$DG_CPID" 2>/dev/null
  wait "$DG_CPID" 2>/dev/null
  DG_CPID=""
}
dg_rmfiles() { [ -z "$DG_OUT" ] || rm -f -- "$DG_OUT" "$DG_ERR" 2>/dev/null; DG_OUT=""; }
# A timeout is reported as a timeout (DG-TIMEOUT), never as "blocked": the same JSON shape as a
# deny on stdout plus the same text first on stderr, exit 2 and one decision-log row. printf only
# (the variable part is the numeric limit), so it does not depend on what may be hanging.
dg_timeout() {
  trap '' ALRM TERM HUP INT
  dg_reap
  local r
  r="harness destructive-guard DG-TIMEOUT: guard TIMED OUT after ${DG_TMO} s — the guard could not finish judging this command in time, so it did not let it run. Instead: split it into smaller commands with literal paths (no wildcards over large trees) and retry; if it times out again, report it to the operator and do not work around it"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"harness destructive-guard DG-TIMEOUT: guard TIMED OUT"}\n' "$r"
  printf '%s\n' "$r" >&2
  h_guard_log destructive-guard DG-TIMEOUT timeout "$sid" "$cwd" "$agent" "$cmd" "" "$DG_T0"
  dg_rmfiles
  exit 2
}
DG_OUT="${TMPDIR:-/tmp}/dg-guard.$$.${RANDOM}${RANDOM}"; DG_ERR="${DG_OUT}.err"; DG_OUT="${DG_OUT}.out"
set -C   # fresh files only
if { : >"$DG_OUT"; } 2>/dev/null; then
  { : >"$DG_ERR"; } 2>/dev/null || { rm -f -- "$DG_OUT" 2>/dev/null; DG_OUT=""; }
else DG_OUT=""; fi
set +C
if [ -n "$DG_OUT" ]; then exec 3>"$DG_OUT" 4>"$DG_ERR"; else DG_ERR=""; exec 3>&1 4>&2; fi
# (parent only: the child below sets its own EXIT trap, without this clean-up)
trap 'rc=$?; dg_rmfiles; if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then dg_internal "$rc"; exit 2; fi' EXIT
trap dg_timeout ALRM
trap 'dg_reap; dg_rmfiles; exit 143' TERM HUP INT   # the parent is stopped: never leave the child behind
exec 5> >(exec >/dev/null 2>&1 3>&- 4>&-; read -r -t "$DG_TMO" _; [ "$?" -gt 128 ] && kill -ALRM "$$")
set -m   # the background job below gets its own process group (killed as a whole)
(
# ======================= the analysis child (runs to the end of this group) =======================
trap 'rc=$?; if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then dg_internal "$rc"; exit 2; fi' EXIT
# Test-only hang (tests/guard-msg-tests.sh): honoured only with HARNESS_GUARD_TESTING=1. Writes
# "<child pid> <grandchild pid>" to the named file and never finishes: only the watchdog ends it.
if [ "${HARNESS_GUARD_TESTING:-}" = 1 ] && [ -n "${HARNESS_GUARD_TEST_HANG:-}" ]; then
  sleep 3600 & printf '%s %s\n' "$BASHPID" "$!" >"$HARNESS_GUARD_TEST_HANG"; wait
fi

# ------------------------------------------------------------------ backstop
# NEVER LESS STRICT THAN MAIN ON UNACCOUNTED VERBS. The raw command is normalised
# (quotes, backslashes, carets, PowerShell backticks, line continuations, $IFS, ${…} and
# $NAME removed) and its delete verbs are counted (NRAW). The structured scan below adds
# to ACC every verb it accounted for: judged as a real command with resolved targets,
# or positively classified as inert data (argument of a known non-executing command,
# comment, here-document fed to a non-interpreter, redirection target, assignment value).
# If ACC < NRAW at the end, a verb was seen that nothing explained: deny.
# Counting set: main's verbs plus a few unambiguous ones (Bash); all verbs (PowerShell).
if [ "$tool" = PowerShell ]; then
  CNT_RE='(^|[^[:alnum:]_-])(rm|rmdir|unlink|shred|del|erase|rd|mv|move|ren|rename|ri|mi|rni|clc|remove-item|move-item|rename-item|clear-content|set-content)(\.exe)?([^[:alnum:]_.-]|$)|(^|[^[:alnum:]_-])git(\.exe)?[[:blank:]]+([^;&|[:space:]]+[[:blank:]]+)*(clean|rm|mv)([^[:alnum:]_-]|$)'
else
  CNT_RE='(^|[^[:alnum:]_-])(rm|rmdir|unlink|shred|del|erase|rd|mv|ri|remove-item)(\.exe)?([^[:alnum:]_.-]|$)|(^|[^[:alnum:]_-])git(\.exe)?[[:blank:]]+([^;&|[:space:]]+[[:blank:]]+)*clean([^[:alnum:]_-]|$)'
fi
vnorm() {   # vnorm <text> -> VN (short texts; long ones go through NC_AWK, same rules)
  local t="$1"
  t="${t//$'\r'/}"; t="${t//\\$'\n'/}"; t="${t//'${IFS}'/ }"; t="${t//'$IFS'/ }"
  case "$t" in *'$'*)
    t="${t//'$()'/}"                        # r$()m is rm
    # ${X:-word}: the word may be what runs (prefix becomes a space); other ${…} and $NAME go.
    while [[ $t =~ \$\{[A-Za-z_][A-Za-z0-9_]*:?[-=+?] ]]; do t="${t/"${BASH_REMATCH[0]}"/ }"; done
    while [[ $t =~ \$\{[^}]*\} ]]; do t="${t/"${BASH_REMATCH[0]}"/}"; done
    while [[ $t =~ \$[A-Za-z_][A-Za-z0-9_]* ]]; do t="${t/"${BASH_REMATCH[0]}"/}"; done ;;
  esac
  t="${t//[\"\'\\^\`]/}"
  VN="$t"
}
# The same normalisation and counting in one awk pass (linear; used for long texts).
# Env: RE = counting regex, ARM = arming regex, MODE = count | norm | first.
# Prints "<count> <armed>" (first: "<1 if any match> <armed>"); norm also prints the text.
NC_AWK='
# split + join instead of gsub: gsub with many matches is quadratic in some awks
function rep(t, re, r,   n, p, i, o) { n = split(t, p, re); o = p[1]; for (i = 2; i <= n; i++) o = o r p[i]; return o }
{ s = s $0 "\n" }
END {
  t = s; sub(/\n$/, "", t)
  t = rep(t, "\r", ""); t = rep(t, "\\\\\n", ""); t = rep(t, "[$][{]IFS[}]|[$]IFS", " "); t = rep(t, "[$][(][)]", "")
  t = rep(t, "[$][{][A-Za-z_][A-Za-z0-9_]*:?[-=+?]", " "); t = rep(t, "[$][{][^}]*[}]", ""); t = rep(t, "[$][A-Za-z_][A-Za-z0-9_]*", "")
  t = rep(t, "[\"\047\\\\^`]", "")
  t = tolower(t); re = ENVIRON["RE"]
  armed = (ENVIRON["ARM"] != "" && match(t, ENVIRON["ARM"])) ? 1 : 0
  if (ENVIRON["MODE"] == "first") { n = match(t, re) ? 1 : 0 }
  else { n = 0; u = t
    while (match(u, re)) { n++; m = substr(u, RSTART, RLENGTH); l = substr(m, RLENGTH, 1); u = ((l ~ /[[:alnum:]_.-]/) ? "" : l) substr(u, RSTART + RLENGTH) } }
  print n, armed
  if (ENVIRON["MODE"] != "count") print t
}'
vcount() {   # vcount <text> -> VC: delete verbs in the normalised text
  local t m
  VC=0
  case "$1" in '') return 0 ;; esac
  if [ "${#1}" -gt 1500 ]; then
    m="$(printf '%s' "$1" | RE="$CNT_RE" MODE=count awk "$NC_AWK" 2>/dev/null)"
    case "$m" in [0-9]*) VC="${m%% *}"; return 0 ;; esac
    VC=999999; return 0            # awk broken: nothing is accounted for
  fi
  vnorm "$1"; t="$VN"
  shopt -s nocasematch
  while [[ $t =~ $CNT_RE ]]; do
    VC=$((VC+1)); m="${BASH_REMATCH[0]}"
    # continue after the verb word (keep the trailing boundary for the next match)
    t="${t#*"$m"}"; case "${m: -1}" in [[:alnum:]_.-]) ;; *) t="${m: -1}${t}" ;; esac
  done
  shopt -u nocasematch
}
ACC=0; TAINT=""; EXPV=""; CMD_PYHD=""; PSW=""; PSIN=""
declare -A FN_P=() FN_R=(); BADFN=""   # functions: pending data verbs, names they call; names fed to interpreters
# Redirection targets that make written text code: scripts and shell start-up files.
SCRIPT_RE='[.](sh|bash|zsh|ksh|ps1|psm1|bat|cmd|py|pl|rb)([[:space:]]|$)|(^|[/[:space:]])[.](bashrc|bash_profile|bash_login|profile|zshrc|zprofile|zshenv|kshrc)([[:space:]]|$)'
acc() { vcount "$1"; ACC=$((ACC + VC)); }   # acc <text>: account for its verbs
# verb_counted <text>: a counted delete verb, or a delete program (rimraf, shx, trash …),
# in it. Prose words such as "delete" or "clean" alone (kubectl delete) do not count.
verb_counted() { vcount "$1"; [ "$VC" -gt 0 ] && { verb=rm; return 0; }; [[ " ${1,,} " =~ [[:space:]/](rimraf|del-cli|shx|trash|trash-put|rm-cli)[[:space:]] ]] && { verb="${BASH_REMATCH[1]}"; return 0; }; return 1; }

verb=""; NRAW=""; ARMED=0; AWK_BAD=0
# Normalise once (awk) when the command holds anything normalisation can change, or is large.
NORM="$cmd"
need_norm=0; NN_RE="[\"'\\\\^\`\$]"; [[ $cmd =~ $NN_RE ]] && need_norm=1   # regex: linear on big strings
LARGE=0; [ "${#cmd}" -gt 65536 ] && LARGE=1
if [ "$need_norm" = 1 ] || [ "$LARGE" = 1 ]; then
  if [ "$LARGE" = 1 ]; then NC_MODE=first; else NC_MODE=norm; fi
  out="$(printf '%s' "$cmd" | RE="$CNT_RE" ARM="$VERB_RE" MODE="$NC_MODE" awk "$NC_AWK" 2>/dev/null)"
  case "${out:0:40}" in
    [0-9]*' '[01]*) first="${out%%$'\n'*}"; read -r NRAW ARMED <<<"$first"; NORM="${out:$(( ${#first} + 1 ))}" ;;
    *) AWK_BAD=1; NRAW=""; [ "$LARGE" = 1 ] || { vnorm "$cmd"; NORM="$VN"; } ;;
  esac
fi
# -EncodedCommand (any unambiguous prefix: -e, -ec, -en…) hides the command: always denied.
ENC_RE='(^|[^[:alnum:]_-])(powershell|pwsh)(\.exe)?[[:space:]]([^;&|]*[[:space:]])?[-/](e|ec|en|enc|enco|encod|encode|encoded|encodedc|encodedco|encodedcom|encodedcomm|encodedcomma|encodedcomman|encodedcommand)([[:space:]:]|$)'
shopt -s nocasematch
if [[ $NORM =~ $ENC_RE ]]; then
  verb="powershell -EncodedCommand"; PRE_DENY="powershell -EncodedCommand …${TAB}unresolvable (encoded command)${NL}"
fi
shopt -u nocasematch
# Size cap: a command over 64 KB with any delete verb visible is not analysed: denied.
if [ "$LARGE" = 1 ]; then
  if [ "${NRAW:-1}" != 0 ] || [ "$ARMED" = 1 ] || verb_present "$cmd"; then
    verb="${verb:-delete}"; PRE_DENY="${PRE_DENY:-}command of ${#cmd} bytes${TAB}too-many-targets (larger than 64 KB with a delete verb)${NL}"
  elif [ -z "${PRE_DENY:-}" ]; then exit 0; fi
fi
# ($'…' ANSI-C strings can spell a verb in escapes: always tokenized.)
# (A glob or brace pattern may be a command word that names a verb: /bin/r?, r{m,}.)
ANSI_RE="[\$]'"; PAT_RE='[*?[{]'
if [ -z "${PRE_DENY:-}" ] && [ "$ARMED" != 1 ] && ! verb_present "$NORM" && ! verb_present "$cmd" && ! [[ $cmd =~ $ANSI_RE ]] && ! [[ $cmd =~ $PAT_RE ]]; then
  # PowerShell `& ("Remove" + "-Item") x` / `& "Remove-" + "Item" x`: a command name built
  # at run time can be anything, so it is never followed.
  ps_dyn_re='&[[:space:]]*\(|&[[:space:]]*("[^"]*"|'"'[^']*'"')[[:space:]]*\+'
  if [ "$tool" = PowerShell ] && [[ $cmd =~ $ps_dyn_re ]]; then
    verb="dynamic command"; PRE_DENY="& …${TAB}unresolvable (command name built at run time)${NL}"
  else
    exit 0
  fi
fi
[ "$AWK_BAD" = 1 ] && PRE_DENY="${PRE_DENY:-}${cmd:0:80}${TAB}unresolvable (awk unavailable: cannot analyse)${NL}"
[ -n "$NRAW" ] || { vcount "$cmd"; NRAW="$VC"; }
[ -n "$verb" ] || verb="delete"

# ------------------------------------------------------------------ judging targets
DENY="${PRE_DENY:-}"   # lines: <shown target><TAB><reason class>
deny_add() { local t="${1//$'\n'/ }"; t="${t//$'\t'/ }"; DENY="${DENY}${t}${TAB}${2}${NL}"; }
# Hard caps: a command with more than TMAX targets, or a scan running past TBUDGET
# seconds, is denied as too-many-targets (install.sh gives the hook a 60 s timeout).
TMAX=200; TBUDGET=20; JN=0; STOP=0; NCMD=0
over_budget() {
  [ "$STOP" = 1 ] && return 0
  if [ "$JN" -gt "$TMAX" ] || [ "$SECONDS" -ge "$TBUDGET" ]; then
    STOP=1; deny_add "(more than ${TMAX} targets or ${TBUDGET} s)" "too-many-targets"; return 0
  fi
  return 1
}

SCRATCH_LIST=""; SCRATCH_DONE=0; SESSION_PAD=""
add_root() {   # add_root <path>: its lexical and resolved forms, never a bare drive/fs root or HOME
  local r
  h_canon "$1" "" || return 0
  for r in "$HC_LEX" "$HC_RES"; do
    r="${r%/}"
    case "$r" in ''|/|[a-zA-Z]:|[a-zA-Z]:/) continue ;; esac
    [ "$r" = "$HOME_CMP" ] && continue
    case "${NL}${SCRATCH_LIST}" in *"${NL}${r}${NL}"*) ;; *) SCRATCH_LIST="${SCRATCH_LIST}${r}${NL}" ;; esac
  done
}
scratch_roots() {   # prints the canonical scratch roots, one per line
  [ "$SCRATCH_DONE" = 1 ] && { printf '%s' "$SCRATCH_LIST"; return; }
  SCRATCH_DONE=1
  local b m
  HOME_CMP=""; if h_canon "${HOME:-/nonexistent}" ""; then HOME_CMP="${HC_RES%/}"; fi
  for b in /tmp /var/folders "${TMPDIR:-}" "${TMP:-}" "${TEMP:-}" "${HARNESS_SCRATCHPAD_DIR:-}"; do
    [ -n "$b" ] && add_root "$b"
  done
  # This session's Claude Code scratchpad (only this session's).
  case "$sid" in ''|*[!A-Za-z0-9._-]*) ;; *)
    for b in "${TEMP:-}" "${TMP:-}" "${TMPDIR:-}" /tmp; do
      [ -n "$b" ] || continue; b="${b//\\//}"
      while IFS= read -r m; do
        [ -n "$m" ] || continue; add_root "$m"; [ -n "$SESSION_PAD" ] || SESSION_PAD="$m"
      done < <(compgen -G "${b%/}/claude/*/${sid}/scratchpad" 2>/dev/null)
    done ;;
  esac
  printf '%s' "$SCRATCH_LIST"
}
SID_CMP="$sid"; h_win && SID_CMP="${sid,,}"
under_root() {
  local p="$1" r rest proj s4 s5 more
  scratch_roots >/dev/null      # computed once, in this shell
  # <root>/claude/<project>/<session>/… holds every session's scratchpad and task output.
  # Only what is strictly below THIS session's scratchpad/ is scratch there.
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$p" in
      "$r"/claude) return 1 ;;
      "$r"/claude/*)
        rest="${p#"$r"/claude/}"
        IFS=/ read -r proj s4 s5 more <<<"$rest"
        if [ -n "$SID_CMP" ] && [ "$s4" = "$SID_CMP" ] && [ "$s5" = scratchpad ] && [ -n "$more" ]; then return 0; fi
        return 1 ;;
    esac
  done <<<"$SCRATCH_LIST"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$p" in "$r"/?*) return 0 ;; esac
  done <<<"$SCRATCH_LIST"
  return 1
}
# Strictly below a scratch root, both as spelled (lexical) and as resolved.
is_scratch() { under_root "$1" && under_root "$2"; }

# A directory target: never one that is, holds or is above a .git (repository history,
# unpushed commits, stashes), never one holding a credential-named file, and only when
# a bounded scan sees all of it. Dependency trees (node_modules, .venv, venv) are not
# looked inside, except for a cheap check for a repository directly in
# node_modules/<pkg> or node_modules/@scope/<pkg>. Sets DC_WHY (empty = fine).
dir_check() {
  local out line nm
  DC_WHY=""
  out="$(find "$1" \( -name node_modules -o -name .venv -o -name venv \) -prune -print -o -print 2>/dev/null \
    | head -n $((DIRSCAN_MAX + 1)) \
    | RE="$SECRET_RE" SRE="$SAFE_ENV_RE" M="$DIRSCAN_MAX" CI="$(h_win && echo 1)" awk '
        { b = $0; sub(/.*\//, "", b); l = (ENVIRON["CI"] == "1") ? tolower($0) : $0 }
        b == ".git" { g = 1; exit }
        NR > ENVIRON["M"] + 0 { inc = 1; exit }
        b == "node_modules" { print "NM\t" $0 }
        (l ~ ENVIRON["RE"]) && (l !~ ENVIRON["SRE"]) { s = 1 }
        END { if (g) print "R\tgit-internal (holds a repository)"; else if (inc) print "R\tunresolvable (too large to scan)"; else if (s) print "R\tcredential-named (inside)"; else print "R\tok" }')"
  case "${NL}${out}" in *"${NL}R${TAB}"*) ;; *) DC_WHY="unresolvable (directory scan failed)"; return ;; esac
  while IFS= read -r line; do
    case "$line" in
      "R${TAB}ok") ;;
      "R${TAB}"*) DC_WHY="${line#R"$TAB"}"; return ;;
      "NM${TAB}"*) nm="${line#NM"$TAB"}"
        if compgen -G "$nm/*/.git" >/dev/null 2>&1 || compgen -G "$nm/@*/*/.git" >/dev/null 2>&1; then
          DC_WHY="git-internal (a repository inside node_modules)"; return; fi ;;
    esac
  done <<<"$out"
}

# Credential-named, also in another letter case on Windows (.ENV is .env there).
is_secret_any() { is_secret_name "$1" && return 0; h_win && is_secret_name "${1,,}"; }

# --- git state, read once per repository per hook run (status + ls-files -v), then
# looked up per target. On Windows names are compared case-insensitively, so a target
# spelled in another letter case still finds its tracked/untracked entry.
GR_ROOTS=(); GR_ST=(); GR_LS=(); GR_OK=(); GR_STI=(); GR_LSI=()
git_root_of() {   # git_root_of <dir> -> GROOT (nearest ancestor holding .git)
  local d="$1"
  while :; do
    if [ -e "$d/.git" ]; then GROOT="$d"; return 0; fi
    case "$d" in /|[A-Za-z]:|[A-Za-z]:/|'') return 1 ;; esac
    d="${d%/*}"; [ -n "$d" ] || d=/
  done
}
git_cache() {   # git_cache <root> -> GCI (index into GR_*)
  local k key="$1" g=git   # GC_SAN=1 (S6 only): env-stripped git, separate cache slot
  [ "${GC_SAN:-0}" = 1 ] && { g=wt_git; key="S6|$1"; }
  for ((k=0; k<${#GR_ROOTS[@]}; k++)); do [ "${GR_ROOTS[$k]}" = "$key" ] && { GCI=$k; return; }; done
  GCI=${#GR_ROOTS[@]}
  GR_ROOTS+=("$key")
  if GR_ST+=("$($g -C "$1" -c core.quotePath=false status --porcelain --ignored 2>/dev/null)") \
     && [ "$($g -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" = true ]; then
    GR_OK+=(1); GR_LS+=("$($g -C "$1" -c core.quotePath=false ls-files -v 2>/dev/null)")
  else GR_OK+=(0); GR_LS+=(""); fi
  # Index for fork-free file lookups: "\n<path>\t<code>\n" (status) and "\n<path>\t<tag>\n"
  # (ls-files), quotes and rename arrows removed, lower-cased on Windows.
  local idx
  idx="$( { printf '%s\n' "${GR_ST[$GCI]}"; printf '\001\n'; printf '%s\n' "${GR_LS[$GCI]}"; } | CI="$(h_win && echo 1)" awk '
    function norm(s) { sub(/^"/, "", s); sub(/"$/, "", s); return (ENVIRON["CI"] == "1") ? tolower(s) : s }
    $0 == "\001" { sect = 2; next }
    sect != 2 && length($0) > 3 { p = substr($0, 4); n = index(p, " -> "); if (n) p = substr(p, n + 4); st = st "\n" norm(p) "\t" substr($0, 1, 2) }
    sect == 2 && length($0) > 2 { ls = ls "\n" norm(substr($0, 3)) "\t" substr($0, 1, 1) }
    END { print "OK"; print st "\n"; printf "%c\n", 1; print ls "\n" }' 2>/dev/null)"
  if [ "${idx:0:2}" = OK ]; then
    idx="${idx#OK$'\n'}"
    GR_STI+=("${idx%%$'\001'*}"); GR_LSI+=("${idx#*$'\001'}")
  else GR_STI+=(""); GR_LSI+=(""); GR_OK[$GCI]=0; fi
}
# Fork-free lookup of a FILE target in the index; same results as git_lookup.
git_lookup_file() {
  local r="$1" a st="${GR_STI[$GCI]}" ls="${GR_LSI[$GCI]}" code tmp
  GL_UNT=0; GL_MOD=0; GL_IGN=0; GL_TRK=0; GL_AU=0; GL_IGNP=""
  h_win && r="${r,,}"
  a="$r"
  while :; do
    # the file itself, then each collapsed ancestor directory entry ("dir/")
    if [ "$a" = "$r" ]; then tmp="$a"; else tmp="$a/"; fi
    if [[ $st == *"$NL$tmp$TAB"* ]]; then
      code="${st#*"$NL$tmp$TAB"}"; code="${code:0:2}"
      case "$code" in '!!') GL_IGN=1; GL_IGNP="${GL_IGNP}${tmp}${NL}" ;; '??') GL_UNT=1 ;; *) GL_MOD=1 ;; esac
    fi
    case "$a" in */*) a="${a%/*}" ;; *) break ;; esac
  done
  if [[ $ls == *"$NL$r$TAB"* ]]; then
    GL_TRK=1; tmp="${ls#*"$NL$r$TAB"}"; case "${tmp:0:1}" in [a-z]|S) GL_AU=1 ;; esac
  fi
  return 0
}
# git_lookup <fs path> <isdir> -> GL_UNT GL_MOD GL_IGN GL_TRK GL_AU, GL_IGNP (ignored paths)
git_lookup() {
  local p="$1" isdir="$2" rel out
  GL_UNT=0; GL_MOD=0; GL_IGN=0; GL_TRK=0; GL_AU=0; GL_IGNP=""
  rel="${p#"$GROOT"}"; rel="${rel#/}"
  if [ "$isdir" = 0 ] && [ -n "$rel" ]; then git_lookup_file "$rel"; return; fi
  out="$( { printf '%s\n' "${GR_ST[$GCI]}"; printf '\001\n'; printf '%s\n' "${GR_LS[$GCI]}"; } \
    | REL="$rel" ISDIR="$isdir" CI="$(h_win && echo 1)" awk '
      function norm(s) { sub(/^"/, "", s); sub(/"$/, "", s); return (ENVIRON["CI"] == "1") ? tolower(s) : s }
      function hit(path,   q) {
        q = norm(path)
        if (q == r || q == r "/") return 1                                   # the target
        if (q ~ /\/$/ && index(r "/", q) == 1) return 1                      # inside a collapsed dir entry
        if (ENVIRON["ISDIR"] == "1" && (r == "" || index(q, r "/") == 1)) return 1   # below a dir target
        return 0 }
      BEGIN { r = ENVIRON["REL"]; if (ENVIRON["CI"] == "1") r = tolower(r); sect = 1 }
      $0 == "\001" { sect = 2; next }
      sect == 1 && length($0) > 3 {
        code = substr($0, 1, 2); path = substr($0, 4); n = index(path, " -> "); if (n) path = substr(path, n + 4)
        if (!hit(path)) next
        if (code == "!!") { ign = 1; print "IGN\t" path } else if (code == "??") unt = 1; else mod = 1 }
      sect == 2 && length($0) > 2 {
        tag = substr($0, 1, 1); path = substr($0, 3)
        if (!hit(path)) next
        trk = 1; if (tag ~ /[a-z]/ || tag == "S") au = 1 }
      END { printf "RES\t%d %d %d %d %d\n", unt, mod, ign, trk, au }')"
  case "$out" in *"RES${TAB}"*) ;; *) return 1 ;; esac
  local line
  while IFS= read -r line; do
    case "$line" in
      "IGN${TAB}"*) GL_IGNP="${GL_IGNP}${line#IGN"$TAB"}${NL}" ;;
      "RES${TAB}"*) read -r GL_UNT GL_MOD GL_IGN GL_TRK GL_AU <<<"${line#RES"$TAB"}" ;;
    esac
  done <<<"$out"
}

# True if deleting/moving this (canonical, filesystem-form) path loses nothing git
# cannot give back: it does not exist (inside a work tree), it is a clean TRACKED file
# or directory, or it is git-ignored — except credential-named files.
# Sets R_WHY (reason class) when it returns 1.
is_restorable() {
  local p="$1" d isdir=0 ig
  R_WHY=""
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then
    d="${p%/*}"; [ -n "$d" ] || d=/
    case "/${d}/" in */.git/*) R_WHY=git-internal; return 1 ;; esac
    if [ -d "$d" ] && git_root_of "$d"; then git_cache "$GROOT"; [ "${GR_OK[$GCI]}" = 1 ] && return 0; fi
    R_WHY=not-in-git; return 1
  fi
  if [ -d "$p" ] && [ ! -L "$p" ]; then isdir=1; d="$p"; else d="${p%/*}"; [ -n "$d" ] || d=/; fi
  # <p> is already resolved (h_canon), so a path inside a .git directory shows here.
  case "/${p}/" in */.git/*) R_WHY=git-internal; return 1 ;; esac
  if [ "$isdir" = 0 ] && is_secret_any "$p"; then R_WHY=credential-named; return 1; fi
  git_root_of "$d" || { R_WHY=not-in-git; return 1; }
  git_cache "$GROOT"
  [ "${GR_OK[$GCI]}" = 1 ] || { R_WHY=not-in-git; return 1; }
  git_lookup "$p" "$isdir" || { R_WHY="unresolvable (git lookup failed)"; return 1; }
  if [ "$GL_UNT" = 1 ]; then R_WHY=untracked; return 1; fi
  if [ "$GL_MOD" = 1 ]; then R_WHY=modified; return 1; fi
  while IFS= read -r ig; do [ -n "$ig" ] && is_secret_any "$ig" && { R_WHY=credential-named; return 1; }; done <<<"$GL_IGNP"
  if [ "$isdir" = 1 ]; then dir_check "$p"; [ -z "$DC_WHY" ] || { R_WHY="$DC_WHY"; return 1; }; fi
  # assume-unchanged (lower-case tag) and skip-worktree (S) hide local changes from status.
  if [ "$GL_AU" = 1 ]; then R_WHY="modified (assume-unchanged/skip-worktree)"; return 1; fi
  [ "$GL_IGN" = 1 ] && return 0          # ignored output
  [ "$GL_TRK" = 1 ] && return 0          # clean tracked
  R_WHY=untracked; return 1              # git reports nothing and tracks nothing there
}

# A file this session created with the Write tool, unchanged since (journal ledger).
# Never a file git tracks (a ledgered file that was committed and then edited is
# tracked + modified: git is the authority then), never a credential-named file.
ledger_ok() {   # ledger_ok <cmp-form path> <fs path>
  local res="$1" fs="$2" L h d
  L="${H_DIR}/state/${SID_S}/created.jsonl"
  [ -s "$L" ] || return 1
  h="$(jq -rR --arg f "$res" --arg s "$SID_S" 'fromjson? | select(type == "object" and .f == $f and .sid == $s) | .h' "$L" 2>/dev/null | tail -n 1)"
  [ -n "$h" ] || return 1
  [ -f "$fs" ] && [ ! -L "$fs" ] || return 1
  is_secret_any "$fs" && { R_WHY=credential-named; return 1; }
  [ "$(h_filehash "$fs" 2>/dev/null)" = "$h" ] || return 1
  d="${fs%/*}"; [ -n "$d" ] || d=/
  if git_root_of "$d"; then
    git_cache "$GROOT"
    if [ "${GR_OK[$GCI]}" = 1 ]; then
      git_lookup "$fs" 0 || return 1
      [ "$GL_TRK" = 1 ] && return 1
      [ "$GL_MOD" = 1 ] && return 1
    fi
  fi
  return 0
}

# S6 (owner-approved loosening, main thread only): one UNTRACKED regular file strictly inside a
# REGISTERED linked worktree <root>/.claude/worktrees/<w>/, deleted by plain rm/unlink/Remove-Item
# (JUDGE_KIND=rmfile, set only by those branches; never mv, shred, git clean, recursion).
# <root> is the directory holding the worktree's git common dir (.git). Any doubt: not ok.
JUDGE_KIND=""; S6_NOWRAP=0; S6_HITS=""
declare -A WT_REG=()
wt_git() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE -u GIT_CEILING_DIRECTORIES git "$@"; }
wt_registered() {   # wt_registered <worktree fs path> <its cmp form>
  local wfs="$1" wc="$2" gcd root rc rest line
  if [ -n "${WT_REG[$wc]:-}" ]; then [ "${WT_REG[$wc]}" = 1 ]; return; fi
  WT_REG[$wc]=0
  gcd="$(wt_git -C "$wfs" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  gcd="${gcd%$'\r'}"; gcd="${gcd//\\//}"
  case "$gcd" in */.git) ;; *) return 1 ;; esac
  root="${gcd%/.git}"
  [ -n "$root" ] && [ -d "$root/.git" ] && [ ! -L "$root/.git" ] || return 1
  h_cmpform "$root" || return 1; rc="$HM"
  case "$wc" in "$rc"/.claude/worktrees/?*) ;; *) return 1 ;; esac
  rest="${wc#"$rc"/.claude/worktrees/}"
  case "$rest" in */*|.|..) return 1 ;; esac
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in "worktree "*)
      h_cmpform "${line#worktree }" || continue
      [ "$HM" = "$wc" ] && { WT_REG[$wc]=1; return 0; } ;;
    esac
  done <<<"$(wt_git -C "$root" worktree list --porcelain 2>/dev/null)"
  return 1
}
wt_untracked_ok() {   # on the current target (HC_LEX, HC_RES, HC_FS from h_canon)
  local d w wc
  [ "$JUDGE_KIND" = rmfile ] && [ -z "$agent" ] || return 1
  [ -n "$HC_RES" ] && [ -n "$HC_FS" ] && [ "$HC_LEX" = "$HC_RES" ] || return 1   # no link anywhere
  case "/${HC_RES,,}/" in */.git/*) return 1 ;; esac
  case "/${HC_FS,,}/" in */.git/*) return 1 ;; esac
  [ -f "$HC_FS" ] && [ ! -L "$HC_FS" ] || return 1
  is_secret_any "$HC_FS" && return 1
  d="${HC_FS%/*}"; [ -n "$d" ] || return 1
  git_root_of "$d" || return 1
  w="$GROOT"
  [ -f "$w/.git" ] && [ ! -L "$w/.git" ] || return 1     # a linked worktree has a .git FILE
  h_cmpform "$w" || return 1; wc="$HM"
  case "$HC_RES" in "$wc"/?*) ;; *) return 1 ;; esac
  wt_registered "$w" "$wc" || return 1
  GC_SAN=1; git_cache "$w"; GC_SAN=0; [ "${GR_OK[$GCI]}" = 1 ] || return 1
  git_lookup "$HC_FS" 0 || return 1
  [ "$GL_UNT" = 1 ] && [ "$GL_TRK" = 0 ] && [ "$GL_MOD" = 0 ] && [ "$GL_AU" = 0 ] || return 1
  S6_HITS="${S6_HITS}${HC_FS}${NL}"
  return 0
}

# judge <shown> <path> <cwd>: record a deny entry unless the target is disposable.
judge() {
  local shown="$1" p="$2" c="$3" nc=0
  # The PowerShell scan runs with nocasematch; git status / ls-files tags are case-sensitive.
  if shopt -q nocasematch; then nc=1; shopt -u nocasematch; fi
  judge_core "$shown" "$p" "$c"
  [ "$nc" = 1 ] && shopt -s nocasematch
  return 0
}
judge_core() {
  local shown="$1" p="$2" c="$3"
  JN=$((JN+1)); over_budget && return
  scratch_roots >/dev/null      # first: computing the roots reuses the HC_* globals
  if ! h_canon "$p" "$c"; then deny_add "$shown" unresolvable; return; fi
  is_scratch "$HC_LEX" "$HC_RES" && return
  # Outside scratch, a ".." in the spelled path is never proof of anything.
  case "/${p//\\//}/" in */../*) deny_add "$shown -> $HC_RES" "unresolvable (path contains ..)"; return ;; esac
  is_restorable "$HC_FS" && return
  ledger_ok "$HC_RES" "$HC_FS" && return
  wt_untracked_ok && return
  deny_add "$shown -> $HC_RES" "${R_WHY:-unresolvable}"
}
# judge_glob <shown> <pattern> <cwd> <ps:0|1>: every match must be disposable; no match = nothing removed.
judge_glob() {
  local shown="$1" pat="$2" c="$3" ps="$4" base m n=0 opts
  case "$pat" in *'$'*|*'`'*) deny_add "$shown" unresolvable; return ;; esac
  # Separators are normalised before globbing (C:\dir\*.txt).
  pat="${pat//\\//}"
  case "${pat#[A-Za-z]:}" in *:*) deny_add "$shown" "unresolvable (':' in path)"; return ;; esac
  case "$pat" in
    //*) deny_add "$shown" "unresolvable (UNC path)"; return ;;
    /*|[A-Za-z]:/*) base="" ;;
    [A-Za-z]:*) deny_add "$shown" "unresolvable (drive-relative path)"; return ;;
    '~/'*) pat="${HOME%/}/${pat#\~/}"; base="" ;;
    *) if ! h_canon "." "$c"; then deny_add "$shown" glob-unprovable; return; fi; base="${HC_FS%/}/" ;;
  esac
  opts="$(shopt -p nocaseglob dotglob 2>/dev/null)"
  h_win && shopt -s nocaseglob          # case-insensitive FS: judge a superset
  [ "$ps" = 1 ] && shopt -s dotglob      # PowerShell/cmd wildcards also match dot-files
  local matches; matches="$(compgen -G "${base}${pat}" 2>/dev/null)"
  eval "$opts"
  [ -n "$matches" ] || return 0
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    n=$((n+1)); [ "$n" -le "$GLOB_MAX" ] || { deny_add "$shown" "glob-unprovable (more than ${GLOB_MAX} matches)"; return; }
    judge "$shown => ${m#"$base"}" "$m" "$c"
  done <<<"$matches"
}
has_glob() { case "$1" in *'*'*|*'?'*|*'['*) return 0 ;; esac; return 1; }
is_abs() { case "$1" in /*|[A-Za-z]:*|\\*|'~'|'~/'*|'~\'*) return 0 ;; esac; return 1; }
# judge_in <shown> <path> <cwd list> <unknown 0|1> <glob 0|1> <ps 0|1>: a relative path
# must be disposable from every directory the command may be in.
judge_in() {
  local shown="$1" p="$2" cl="$3" unk="$4" gl="$5" ps="$6" c
  case "$p" in *"$NL"*|*'%'*) deny_add "$shown" unresolvable; return ;; esac
  if ! is_abs "$p" && [ "$unk" = 1 ]; then
    if [ "$gl" = 1 ]; then deny_add "$shown" glob-unprovable; else deny_add "$shown" "unresolvable (unknown directory)"; fi
    return
  fi
  is_abs "$p" && cl="${cl%%"$NL"*}"
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if [ "$gl" = 1 ]; then judge_glob "$shown" "$p" "$c" "$ps"; else judge "$shown" "$p" "$c"; fi
  done <<<"$cl"
}

# --------------------------------------------- git clean / git rm (both tools)
# git clean: only -n --dry-run -d -x -X -q -f/--force (once) -e <pat> and pathspecs.
# A dry run is allowed; otherwise the same clean is dry-run here and every path it
# would remove is judged like any other target.
gc_reset() { gc_n=0; gc_f=0; gc_bad=""; gc_flags=""; gc_excl=(); gc_paths=(); gc_dd=0; gc_want=""; }
gc_tok() {
  local t="$1" l i
  if [ "$gc_want" = e ]; then gc_excl+=("-e" "$t"); gc_want=""; return; fi
  if [ "$gc_dd" = 1 ]; then gc_paths+=("$t"); return; fi
  case "$t" in
    --) gc_dd=1 ;;
    -n|--dry-run) gc_n=1 ;;
    -f|--force) gc_f=$((gc_f+1)) ;;
    -q|--quiet) ;;
    -e) gc_want=e ;;
    --exclude=*) gc_excl+=("-e" "${t#--exclude=}") ;;
    -e?*) gc_excl+=("-e" "${t#-e}") ;;
    --*) gc_bad="${gc_bad} ${t}" ;;
    -*) l="${t#-}"
        for ((i=0; i<${#l}; i++)); do
          case "${l:$i:1}" in
            n) gc_n=1 ;; f) gc_f=$((gc_f+1)) ;; q) ;; d|x|X) gc_flags="${gc_flags}${l:$i:1}" ;;
            e) if [ $((i+1)) -eq ${#l} ]; then gc_want=e; else gc_excl+=("-e" "${l:$((i+1))}"); fi; break ;;
            *) gc_bad="${gc_bad} ${t}"; break ;;
          esac
        done ;;
    *) gc_paths+=("$t") ;;
  esac
}
# gc_nested <dir> <pathspec>: a pathspec that points into another repository or linked
# worktree (whose untracked/ignored files have no history here) is denied as nested-repo.
# The literal prefix up to the first * ? [ is resolved; a wildcard also denies when any other
# repository or linked worktree root lies at or under the prefix directory (registered
# worktrees, plus a bounded search for .git entries; an incomplete search denies).
gc_nested() {
  local d="$1" p="$2" pre dir rootc pc wt line out found="" w
  case "$p" in :*) deny_add "git clean: $p" "unresolvable (pathspec magic)"; return 1 ;; esac
  pre="${p%%[*?[]*}"
  case "$p" in *[*?[]*) w=1 ;; *) w=0 ;; esac
  if [ "$w" = 1 ]; then
    case "$pre" in */*) dir="${pre%/*}"; [ -n "$dir" ] || dir=/ ;; *) dir="." ;; esac
  else dir="$pre"; fi
  git_root_of "$d" || { deny_add "git clean: $p" "unresolvable (not in a git work tree)"; return 1; }
  h_cmpform "$GROOT" || { deny_add "git clean: $p" "unresolvable (repository root)"; return 1; }
  rootc="$HM"
  h_canon "$dir" "$d" || { deny_add "git clean: $p" "unresolvable (pathspec)"; return 1; }
  dir="$HC_FS"
  if git_root_of "$dir" && h_cmpform "$GROOT"; then
    [ "$HM" = "$rootc" ] || { deny_add "git clean: $p" "nested-repo (pathspec inside another repository or linked worktree)"; return 1; }
  else deny_add "git clean: $p" "unresolvable (pathspec repository)"; return 1; fi
  [ "$w" = 1 ] || return 0
  h_cmpform "$dir" || { deny_add "git clean: $p" "unresolvable (pathspec)"; return 1; }
  pc="${HM%/}"
  while IFS= read -r line; do
    case "$line" in "worktree "*) ;; *) continue ;; esac
    h_cmpform "${line#worktree }" || continue
    wt="${HM%/}"
    [ "$wt" = "$rootc" ] && continue
    case "$wt/" in "$pc"/*) found=1 ;; esac
  done <<<"$(git -C "$d" worktree list --porcelain 2>/dev/null)"
  if [ -z "$found" ] && [ -d "$dir" ]; then
    out="$(find "$dir" -name .git -prune -print -o -print 2>/dev/null | head -n $((DIRSCAN_MAX + 1)) \
      | M="$DIRSCAN_MAX" awk '{ if (NR > ENVIRON["M"] + 0) { print "BIG"; exit } b = $0; sub(/.*\//, "", b); if (b == ".git") print "G\t" $0 } END { print "END" }')"
    case "${NL}${out}" in *"${NL}END"*) ;; *) found=1 ;; esac
    case "${NL}${out}" in *"${NL}BIG"*) found=1 ;; esac
    if [ -z "$found" ]; then
      while IFS= read -r line; do
        case "$line" in "G${TAB}"*) ;; *) continue ;; esac
        line="${line#G"$TAB"}"; line="${line%/.git}"
        h_cmpform "$line" || { found=1; break; }
        [ "${HM%/}" = "$rootc" ] || { found=1; break; }
      done <<<"$out"
    fi
  fi
  [ -z "$found" ] && return 0
  deny_add "git clean: $p" "nested-repo (wildcard pathspec covers, or cannot rule out, another repository or linked worktree)"
  return 1
}
gc_eval() {   # gc_eval <dir list>
  local dl="$1" d out line x fl=() gp
  if [ -n "$gc_bad" ] || [ "$gc_f" -gt 1 ]; then
    deny_add "git clean${gc_bad}$([ "$gc_f" -gt 1 ] && echo ' -ff')" "unsupported-flag (only -n -d -x -X -q -f -e and literal paths)"; return
  fi
  [ "$gc_n" = 1 ] && return 0
  [ -n "$gc_flags" ] && fl=("-${gc_flags}")
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    if ! h_canon "." "$d"; then deny_add "git clean (in $d)" unresolvable; continue; fi
    d="$HC_FS"
    for gp in ${gc_paths[@]+"${gc_paths[@]}"}; do gc_nested "$d" "$gp" || continue 2; done
    if ! out="$(git -C "$d" -c core.quotePath=false clean -n ${fl[@]+"${fl[@]}"} ${gc_excl[@]+"${gc_excl[@]}"} -- ${gc_paths[@]+"${gc_paths[@]}"} 2>/dev/null)"; then
      deny_add "git clean (in $d)" "unresolvable (git clean -n failed: not a git work tree?)"; continue
    fi
    while IFS= read -r line; do
      case "$line" in "Would remove "*) x="${line#Would remove }"; x="${x#\"}"; x="${x%\"}"; judge "git clean: $x" "$x" "$d" ;; esac
    done <<<"$out"
  done <<<"$dl"
}
# git_eval <cwd list> <unknown 0|1> <ps 0|1>: the words after `git` are in GW (values)
# and GFL (flag strings: W<dyn><glob><brace><quoted><tilde>). Global options are parsed;
# an unknown one, --git-dir/--work-tree or a non-literal word before clean/rm blocks.
git_eval() {
  local cl="$1" unk="$2" ps="$3" k=0 n=${#GW[@]} gdir="" bad="" sub="" w f dl="" c galias="" gexec=""
  while [ "$k" -lt "$n" ]; do
    w="${GW[$k]}"; f="${GFL[$k]}"
    [ "${f:1:1}" = 1 ] && bad="${bad} ${w}"
    case "$w" in
      -C) k=$((k+1)); w="${GW[$k]:-}"; [ "${GFL[$k]:1:1}" = 1 ] && bad="${bad} -C ${w}"
          if [ -z "$gdir" ] || is_abs "$w"; then gdir="$w"; else gdir="${gdir%/}/${w}"; fi; k=$((k+1)) ;;
      -c|-c?*)
          if [ "$w" = -c ]; then k=$((k+1)); w="${GW[$k]:-}"; else w="${w#-c}"; fi
          # A config value can be run by git (alias.x=!…, core.pager, core.editor,
          # core.fsmonitor, core.sshCommand, diff.external, credential.helper …): a delete
          # verb (or a shell alias) in ANY -c value is never data.
          vcount "${w#*=}"
          case "$w" in [Aa][Ll][Ii][Aa][Ss].*)
            case "${w#*=}" in '!'*) galias="${galias} ${w}" ;; *) verb_present "${w#*=}" && galias="${galias} ${w}" ;; esac ;;
            *) [ "$VC" -gt 0 ] && gexec="${gexec} -c ${w}" ;;
          esac
          k=$((k+1)) ;;
      --config-env|--config-env=*) verb_visible && gexec="${gexec} ${w}"; [ "$w" = --config-env ] && k=$((k+1)); k=$((k+1)) ;;
      --exec-path|--namespace|--super-prefix|--list-cmds) k=$((k+2)) ;;
      --git-dir|--work-tree) bad="${bad} ${w}"; k=$((k+2)) ;;
      --git-dir=*|--work-tree=*) bad="${bad} ${w}"; k=$((k+1)) ;;
      --exec-path=*|--namespace=*|--super-prefix=*|--list-cmds=*) k=$((k+1)) ;;
      --no-pager|-P|-p|--paginate|--bare|--no-replace-objects|--literal-pathspecs|--glob-pathspecs|--noglob-pathspecs|--icase-pathspecs|--no-optional-locks|--no-advice|--no-lazy-fetch) k=$((k+1)) ;;
      -*) bad="${bad} ${w}"; k=$((k+1)) ;;
      *) sub="$w"; k=$((k+1)); break ;;
    esac
  done
  if [ -n "$galias" ] && [ -n "$sub" ]; then deny_add "git -c${galias} ${sub}" "unresolvable (alias defined on the command line)"; return; fi
  if [ -n "${gexec:-}" ]; then deny_add "git${gexec} ${sub}" "unresolvable (a git config value that runs a command holds a delete verb)"; return; fi
  # Options that make git run a program (grep -O, rebase -x/--exec, difftool --extcmd,
  # --upload-pack …): a delete verb anywhere then cannot be followed.
  local ow ov
  for ow in "${GW[@]:$k}"; do
    case "$ow" in
      -O*|--open-files-in-pager*|--exec*|--extcmd*|--tool*|--upload-pack*|--receive-pack*|--config*|-x)
        if [ "$ow" != -x ] || [ "$sub" = rebase ]; then
          # the program may be glued to the option (-O"rm f", --exec=rm)
          case "$ow" in -O*) ov="${ow#-O}" ;; *=*) ov="${ow#*=}" ;; *) ov="" ;; esac
          verb_present "$ov ${GW[*]:$k}" && { deny_add "git $sub $ow … $verb" "unresolvable (git option runs a program)"; return 0; }
        fi ;;
    esac
  done
  case "$sub" in
    clean|rm|mv) ;;
    # git config: a value holding a delete verb (alias.x '!rm …', core.editor 'rm …',
    # alias.zap clean) is run later by git: never data.
    config)
      local cw2 ck=0
      for cw2 in "${GW[@]:$k}"; do
        case "$cw2" in [Aa][Ll][Ii][Aa][Ss].*) ck=1; continue ;; -*) continue ;; esac
        case "$cw2" in '!'*) [ "$ck" = 1 ] && { deny_add "git config alias … $cw2" "unresolvable (defines a shell alias)"; return 0; } ;; esac
        if verb_present "$cw2"; then deny_add "git config … $cw2" "unresolvable (a git config value holds a delete verb)"; return 0; fi
      done
      return 0 ;;
    submodule)
      case " ${GW[*]:$k} " in *" deinit "*) deny_add "git submodule deinit" "unresolvable (removes submodule working trees)"; return 0 ;; esac
      verb_present "${GW[*]:$k}" && deny_add "git submodule … $verb" "unresolvable (git runs another command)"
      return 0 ;;
    # Subcommands that run other commands: a delete verb in their arguments cannot be followed.
    bisect|rebase|submodule|filter-branch|filter-repo|worktree|for-each-ref|difftool|mergetool)
      local rest="${GW[*]:$k}"
      if verb_present "$rest"; then deny_add "git $sub … $verb" "unresolvable (git runs another command)"; fi
      return 0 ;;
    *) return 0 ;;
  esac
  if [ -n "$bad" ]; then deny_add "git${bad} ${sub}" "unresolvable (unknown or non-literal git option)"; return; fi
  # The directories git runs in.
  if [ "$unk" = 1 ] && ! { [ -n "$gdir" ] && is_abs "$gdir"; }; then deny_add "git $sub" "unresolvable (unknown directory)"; return; fi
  if [ -n "$gdir" ] && is_abs "$gdir"; then dl="$gdir"
  else
    while IFS= read -r c; do [ -n "$c" ] || continue; if [ -n "$gdir" ]; then dl="${dl}${c%/}/${gdir}${NL}"; else dl="${dl}${c}${NL}"; fi; done <<<"$cl"
  fi
  if [ "$sub" = clean ]; then
    gc_reset
    while [ "$k" -lt "$n" ]; do
      w="${GW[$k]}"; f="${GFL[$k]}"
      if [ "${f:1:1}" = 1 ] || [ "${f:3:1}" = 1 ]; then gc_bad="${gc_bad} ${w}"; else gc_tok "$w"; fi
      k=$((k+1))
    done
    gc_eval "$dl"; return
  fi
  if [ "$sub" = mv ]; then
    # git mv: the sources leave their place; -f overwrites an existing destination.
    local dd=0 dry=0 mp=() mf=() j last d2 c2 bn p2
    while [ "$k" -lt "$n" ]; do
      w="${GW[$k]}"; f="${GFL[$k]}"; k=$((k+1))
      if [ "$dd" = 0 ]; then case "$w" in --) dd=1; continue ;; -n|--dry-run) dry=1; continue ;; -*) continue ;; esac; fi
      mp+=("$w"); mf+=("$f")
    done
    [ "$dry" = 1 ] && return 0
    [ "${#mp[@]}" -ge 1 ] || return 0
    last=$(( ${#mp[@]} - 1 ))
    for ((j=0; j<${#mp[@]}; j++)); do
      w="${mp[$j]}"; f="${mf[$j]}"
      if [ "${f:1:1}" = 1 ] || [ "${f:3:1}" = 1 ] || has_glob "$w"; then deny_add "git mv $w" unresolvable; continue; fi
      if [ "$j" -lt "$last" ] || [ "$last" = 0 ]; then judge_in "git mv $w" "$w" "$dl" 0 0 0; continue; fi
      # destination: an existing file (or dir/<source name>) would be overwritten
      while IFS= read -r c2; do
        [ -n "$c2" ] || continue
        h_canon "$w" "$c2" || { deny_add "git mv $w" unresolvable; continue; }
        if [ -d "$HC_FS" ]; then
          d2="$HC_FS"
          for ((i2=0; i2<last; i2++)); do bn="${mp[$i2]%/}"; bn="${bn##*/}"; p2="${d2%/}/${bn}"; [ -e "$p2" ] && judge "git mv → $w/$bn (overwritten)" "$p2" "$c2"; done
        elif [ -e "$HC_FS" ]; then judge "git mv → $w (overwritten)" "$w" "$c2"
        fi
      done <<<"$dl"
    done
    return 0
  fi
  # git rm: removes the working-tree file too. Judged like rm (modified/untracked -> deny).
  local dd=0 cached=0 dry=0 paths=() pf=()
  while [ "$k" -lt "$n" ]; do
    w="${GW[$k]}"; f="${GFL[$k]}"; k=$((k+1))
    if [ "$dd" = 0 ]; then
      case "$w" in
        --) dd=1; continue ;;
        -n|--dry-run) dry=1; continue ;;
        --cached) cached=1; continue ;;
        --pathspec-from-file*|--pathspec-file-nul) deny_add "git rm $w" "unresolvable (paths from a file)"; return ;;
        --*) continue ;;
        -*) case "$w" in *n*) dry=1 ;; esac; continue ;;
      esac
    fi
    paths+=("$w"); pf+=("$f")
  done
  [ "$dry" = 1 ] || [ "$cached" = 1 ] && return 0
  [ "${#paths[@]}" -gt 0 ] || return 0
  local j
  for ((j=0; j<${#paths[@]}; j++)); do
    w="${paths[$j]}"; f="${pf[$j]}"
    if [ "${f:1:1}" = 1 ] || [ "${f:3:1}" = 1 ]; then deny_add "git rm $w" unresolvable; continue; fi
    if has_glob "$w"; then
      # A pathspec glob is expanded by git (recursively), not by the shell.
      if [ "$ps" = 1 ] || [ "${f:4:1}" = 1 ] || [ "${f:2:1}" = 0 ]; then deny_add "git rm $w" glob-unprovable; continue; fi
      judge_in "git rm $w" "$w" "$dl" 0 1 0
    else
      judge_in "git rm $w" "$w" "$dl" 0 0 0
    fi
  done
}

# --------------------------------------------- cmd.exe command lines (both tools)
# cmd_scan <string> <cwd list> <unknown 0|1> [depth]: del/erase/rd/rmdir/move/ren inside a
# cmd /c string, read the way cmd.exe reads it: & && || | separate commands; space, tab,
# comma, semicolon and = separate words; ^ escapes the next character; quotes group and
# are removed (so d^el and d""el are del); a nested `cmd /c …` is read again. A cd/pushd
# inside the string makes later relative targets unresolvable; a del /s is judged as its
# whole directory; %VAR% and !VAR! are unresolvable. Accounts (backstop) for every
# command it read.
cmd_scan() {
  local s="$1" cl="$2" unk="$3" dep="${4:-0}" part w lw first rec cdseen=0 tw dir skipw j
  local -a CWS=()
  if [ "$dep" -gt 3 ]; then deny_add "cmd /c …" "unresolvable (nested cmd)"; return; fi
  while IFS= read -r part; do
    [ -n "$part" ] || continue
    CWS=()
    while IFS= read -r w; do CWS+=("$w"); done < <(printf '%s' "$part" | awk '{ s = s $0 " " } END { n = length(s); w = ""; has = 0; q = 0
        for (i = 1; i <= n; i++) { c = substr(s, i, 1)
          if (c == "\"") { q = !q; has = 1; continue }
          if (!q && c == "^") { i++; w = w substr(s, i, 1); has = 1; continue }
          if (!q && (c == " " || c == "\t" || c == "," || c == ";" || c == "=")) { if (has) print w; w = ""; has = 0; continue }
          w = w c; has = 1 }
        if (has) print w }')
    [ "${#CWS[@]}" -gt 0 ] || continue
    first="${CWS[0]#@}"; first="${first,,}"; first="${first##*\\}"; first="${first##*/}"; first="${first%.exe}"
    case "$first" in
      cmd)
        for ((j=1; j<${#CWS[@]}; j++)); do
          case "${CWS[$j],,}" in
            /c|/k) join_words "${CWS[@]:$((j+1))}"; cmd_scan "$JW" "$cl" "$unk" $((dep+1)); break ;;
            /c?*|/k?*) w="${CWS[$j]:2}"; join_words "$w" "${CWS[@]:$((j+1))}"; cmd_scan "$JW" "$cl" "$unk" $((dep+1)); break ;;
            /*) ;;
            *) break ;;
          esac
        done
        continue ;;
      cd|chdir|pushd|popd) cdseen=1; acc "$part"; continue ;;
      del|erase|rd|rmdir|move|ren|rename)
        acc "$part"
        # "" inside a quoted cmd argument is read differently by different cmd rules.
        case "$part" in *'""'*) deny_add "cmd: ${part}" "unresolvable (ambiguous cmd quoting)"; continue ;; esac ;;
      # cmd built-ins / tools that only print or search: their words are data
      echo|type|dir|findstr|find|more|where|ver|rem|title|cls|sort|whoami|hostname|tree) acc "$part"; continue ;;
      *) if verb_present "$(vnorm "$part"; printf '%s' "$VN")"; then deny_add "cmd: ${part}" "unresolvable (runs another command line)"; fi
         continue ;;
    esac
    rec=0; skipw=0
    for ((j=1; j<${#CWS[@]}; j++)); do
      w="${CWS[$j]}"
      [ -n "$w" ] || continue
      # Redirections (>nul, 2>&1, > out.txt) are not targets.
      if [ "$skipw" = 1 ]; then skipw=0; continue; fi
      case "$w" in
        [0-9]'>'*|'>'*|'<'*) case "$w" in *'>'|*'<') skipw=1 ;; esac; continue ;;
        *'>'*|*'<'*) w="${w%%[<>]*}"; [ -n "$w" ] || continue ;;
      esac
      lw="${w,,}"
      case "$lw" in /s) rec=1; continue ;; /?|/??|/?:*) continue ;; esac
      case "$w" in *'%'*|*'!'*) deny_add "$w" "unresolvable (cmd variable)"; continue ;; esac
      drive_fix "$w" "$cl"; tw="${DF//\\//}"
      if ! is_abs "$tw" && [ "$cdseen" = 1 ]; then deny_add "$w" "unresolvable (cd inside the cmd string)"; continue; fi
      if [ "$rec" = 1 ] && [ "$first" != rd ] && [ "$first" != rmdir ]; then
        # del /s pattern: every matching file in the whole tree below the pattern's directory.
        case "$tw" in */*) dir="${tw%/*}" ;; *) dir="." ;; esac
        [ -n "$dir" ] || dir=/
        judge_in "$w (del /s: whole ${dir})" "$dir" "$cl" "$unk" 0 1
      elif has_glob "$tw"; then judge_in "$w" "$tw" "$cl" "$unk" 1 1
      else judge_in "$w" "$tw" "$cl" "$unk" 0 1; fi
    done
  done < <(printf '%s' "$s" | awk '{ s = s $0 " " } END { n = length(s); q = 0; o = ""
      for (i = 1; i <= n; i++) { c = substr(s, i, 1)
        if (c == "\"") q = !q
        if (!q && c == "^") { o = o c substr(s, i + 1, 1); i++; continue }
        if (!q && (c == "&" || c == "|")) { print o; o = ""; continue }
        o = o c }
      print o }')
}
# drive_fix <path> <cwd> -> DF. For PowerShell and cmd on Windows a path starting with ONE
# / or \ is on the drive of the current location (/tmp is D:\tmp there, not MSYS's /tmp).
drive_fix() {
  DF="$1"
  h_win || return 0
  case "$1" in //*|\\\\*|/\\*|\\/*) return 0 ;; /*|\\*) ;; *) return 0 ;; esac
  if h_canon "." "${2%%"$NL"*}"; then DF="${HC_LEX:0:2}$1"; fi
}
# Words joined back into one command line (cmd /c …, powershell -c …). A single word is
# the whole command line as given (`cmd /c "del /q x"`); with several words, those
# containing spaces are re-quoted (`cmd /c del "my notes.txt"`).
join_words() {   # join_words <values...> -> JW
  local w out=""
  if [ "$#" -eq 1 ]; then JW="$1"; return; fi
  for w in "$@"; do case "$w" in *[[:space:]]*) w="\"${w}\"" ;; esac; out="${out}${out:+ }${w}"; done
  JW="$out"
}

# ------------------------------------------------------------------ deny output
# reason_of <reason class text> -> RULE (stable id), WHY (plain words), ALT (an allowed way forward).
# The class text comes from deny_add / PRE_DENY (first word = class, the rest is detail).
# Alternatives never suggest moving the command into a script file (that is the bypass this
# guard forbids): they name Edit/Write, if/then, or asking the operator.
ALT_ASK="report the paths to your caller or the operator and ask; do not retry in another form"
reason_of() {
  local c="$1"
  case "$c" in
    untracked*)         RULE=DG-UNTRACKED;  WHY="untracked: git cannot give this back"
                        ALT="use Edit/Write to change file contents; delete only files inside this session's scratchpad or temp dir, or $ALT_ASK" ;;
    modified*)          RULE=DG-MODIFIED;   WHY="has uncommitted changes git cannot give back"
                        ALT="commit or stash first, use Edit/Write to change file contents, or $ALT_ASK" ;;
    credential-named*)  RULE=DG-CREDENTIAL; WHY="credential-named file (keys / .env)"
                        ALT="leave credential files alone: $ALT_ASK" ;;
    not-in-git*)        RULE=DG-NOT-IN-GIT; WHY="not in a git repository, so there is no history to restore from"
                        ALT="delete only inside this session's scratchpad or temp dir, or $ALT_ASK" ;;
    git-internal*)      RULE=DG-GIT-INTERNAL; WHY="inside .git (repository history)"
                        ALT="use normal git commands (git worktree remove, git branch -d), or $ALT_ASK" ;;
    glob-unprovable*)   RULE=DG-GLOB;       WHY="a wildcard that could not be expanded safely"
                        ALT="name the exact files (no wildcard) so each can be judged, or $ALT_ASK" ;;
    too-many-targets*)  RULE=DG-TOO-MANY;   WHY="too many targets, or a command too large to analyse"
                        ALT="split it into smaller commands with literal paths, or $ALT_ASK" ;;
    nested-repo*)       RULE=DG-NESTED-REPO; WHY="git clean is pointed into another repository or linked worktree, whose untracked/ignored files have no history"
                        ALT="run git clean -n inside that worktree and report what it lists; or $ALT_ASK" ;;
    unsupported-flag*)  RULE=DG-FLAG;      WHY="a flag the guard cannot judge"
                        ALT="use git clean with only -n -d -x -X -q -f -e and literal paths, or $ALT_ASK" ;;
    pipe-interp*)       RULE=DG-PIPE-INTERP; WHY="text printed by a command or compound is piped into an interpreter that runs it as code"
                        ALT="give the interpreter its code in its own here-document or -c string so it can be judged; use Edit/Write to change files; or $ALT_ASK" ;;
    *'could not be parsed'*)
                        RULE=DG-PARSE;      WHY="a case statement (or its end) could not be parsed with certainty"
                        ALT="use if/then instead of case inside \$( ), backticks or <( ); or $ALT_ASK" ;;
    *'delete verb the guard could not follow'*)
                        RULE=DG-BACKSTOP;   WHY="a delete word (rm, mv, del ...) appears where the guard cannot tell whether it is data or a command"
                        ALT="use Edit/Write to change files; use if/then instead of case; keep delete words out of inline interpreter code (python/sed one-liners); or $ALT_ASK" ;;
    *'pattern in command position'*)
                        RULE=DG-PATTERN;    WHY="a wildcard pattern sits where a command name goes (it could expand to a delete command)"
                        ALT="use if/then instead of case, and quote patterns; or $ALT_ASK" ;;
    *'encoded command'*) RULE=DG-ENCODED;   WHY="an encoded command hides what runs"
                        ALT="pass the command as plain text; or $ALT_ASK" ;;
    *dynamic*|*indirect*|*variable*|*'string as code'*|*substitution*|*alias*|*'runs a command'*|*'runs another command'*|*'runs a program'*|*'git runs'*|*stdin*|*'env -S'*|*'call operator'*|*'built at run time'*|*'tokenizer unavailable'*|*'awk unavailable'*)
                        RULE=DG-DYNAMIC;    WHY="the command (or its target) is built or run indirectly, so it cannot be followed"
                        ALT="write the command out literally (no eval, variables as command names, aliases or stdin shells); or $ALT_ASK" ;;
    unresolvable*)      RULE=DG-UNRESOLVED; WHY="the path or command could not be resolved with certainty"
                        ALT="use a plain literal path inside the project (no .., ~user, UNC or drive-relative forms), or $ALT_ASK" ;;
    *)                  RULE=DG-UNRESOLVED; WHY="could not be judged safe"
                        ALT="$ALT_ASK" ;;
  esac
}

finish() {
  if [ -z "$DENY" ]; then
    # an allow that needed S6 is logged under its own rule id, with the files it let go
    if [ -n "$S6_HITS" ]; then h_guard_log destructive-guard DG-S6-WORKTREE allow "$sid" "$cwd" "$agent" "$cmd" "$S6_HITS" "$DG_T0"
    else h_guard_log destructive-guard allow allow "$sid" "$cwd" "$agent" "$cmd" "" "$DG_T0"; fi
    exit 0
  fi
  local who list line t r pad ded n=0 first_t="" first_r="" tgts="" R
  who="main thread"; [ -n "$agent" ] && who="subagent (${agent})"
  list=""
  ded="$(printf '%s' "$DENY" | awk '!seen[$0]++')"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    t="${line%%"${TAB}"*}"; r="${line#*"${TAB}"}"
    list="${list}    - ${t}  [${r}]${NL}"
    n=$((n+1)); [ "$n" -gt 1 ] || { first_t="$t"; first_r="$r"; }
    tgts="${tgts}${t}${NL}"
  done <<<"$ded"
  scratch_roots >/dev/null
  pad="${SESSION_PAD:-${HARNESS_SCRATCHPAD_DIR:-${TEMP:-${TMPDIR:-/tmp}}}}"
  reason_of "$first_r"
  # One reason string R (<= ~900 chars): shown to the model in stdout JSON and first on stderr.
  [ "${#first_t}" -le 160 ] || first_t="${first_t:0:157}..."
  R="harness destructive-guard ${RULE}: ${first_t} — ${WHY}"
  [ "$n" -le 1 ] || R="${R} (+$((n - 1)) more target(s) listed on stderr)"
  R="${R}. Instead: ${ALT}"
  [ "${#R}" -le 900 ] || R="${R:0:897}..."
  # Main thread: ask the operator (Allow/Deny prompt showing the command) instead of a hard deny.
  # Subagents, HARNESS_GUARD_NO_ASK=1, or no jq to build the JSON: hard deny below.
  if [ -z "$agent" ] && [ "${HARNESS_GUARD_NO_ASK:-}" != 1 ]; then
    local aj
    if aj="$(jq -cn --arg r "Operator approval needed (Allow runs the command, Deny blocks it). ${R}" \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}' 2>/dev/null)" && [ -n "$aj" ]; then
      printf '%s\n' "$aj"
      h_guard_log destructive-guard "$RULE" ask "$sid" "$cwd" "$agent" "$cmd" "$tgts" "$DG_T0"
      exit 0
    fi
  fi
  msg="harness destructive-guard ${RULE}: blocked a ${verb} (${tool}, ${who}); see the reason for the target and an allowed alternative"
  jq -cn --arg m "$msg" --arg r "$R" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r},systemMessage:$m}'
  printf '%s\n\n' "$R" >&2
  cat >&2 <<EOF
BLOCKED by the harness destructive-guard (PreToolUse hook).

  command : ${cmd}
  tool    : ${tool}
  verb    : ${verb}
  caller  : ${who}

Targets that are not provably disposable (reason in brackets):
${list}
Reasons: untracked / modified = work git cannot give back; credential-named = keys or
.env files; not-in-git = no git history to restore from; git-internal = repository
history (.git); unresolvable = the path or command could not be resolved with
certainty; glob-unprovable = a wildcard that could not be expanded safely.

What IS allowed without asking:
  * anything strictly inside this session's scratchpad or the temp directory
    (scratchpad: ${pad})
  * clean tracked files and git-ignored build output (git can restore/regenerate them)
  * files this session created with the Write tool and has not changed since
  * git clean -n / --dry-run, and git clean whose dry run removes only the above
  * git worktree remove (without --force)

Do not retry this in another form (another tool, a script, a different spelling).
Report these paths to your caller and let them decide.

Operator only — ask the operator before using: HARNESS_ALLOW_DESTRUCTIVE=1 set in
Claude Code's own environment disables this guard; ./install.sh --remove-destructive-guard
removes it. This is a tripwire against accidents, not a security boundary.
EOF
  h_guard_log destructive-guard "$RULE" deny "$sid" "$cwd" "$agent" "$cmd" "$tgts" "$DG_T0"
  exit 2
}

# ================================================================== PowerShell
# ps_scan <command> <cwd> <unknown 0|1>
ps_scan() {
  local pcmd="$1" ps_cwd="$2" ps_cwd_unknown="$3"
  local ps_verb_re='(^|[^[:alnum:]_-])(remove-item|ri|rm|rmdir|rd|del|erase|move-item|mi|move|mv|clear-content|clc)(\.exe)?([^[:alnum:]_-]|$)'
  local ps_io_re='\[(system\.)?io\.(file|directory)\][[:space:]]*::[[:space:]]*(delete|move)'
  local rest a toks line flags text dyn qd name pn pv
  local st=start after_pipe=0 call=0 vname="" vtargets=0 whatif=0 pipe_in=0 expect="" litp=0 plist="" lastskip=0 EXT_NAME="" ps_rk=0
  local -a PW=() PD=()
  local -a CW=() CD=()
  shopt -s nocasematch

  # [IO.File]::Delete('p') / [IO.Directory]::Delete('p', $true): only a literal first argument.
  rest="$pcmd"
  while [[ $rest =~ $ps_io_re[[:space:]]*\((.*)$ ]]; do
    a="${BASH_REMATCH[4]}"; rest="$a"
    if [[ $a =~ ^[[:space:]]*\'([^\']*)\'[[:space:]]*[,\)] ]] || [[ $a =~ ^[[:space:]]*\"([^\"\$\`]*)\"[[:space:]]*[,\)] ]]; then
      a="${BASH_REMATCH[1]}"; drive_fix "$a" "$ps_cwd"
      judge_in "$a" "$DF" "$ps_cwd" "$ps_cwd_unknown" 0 1
    else
      deny_add "[IO]::Delete(…)" unresolvable
    fi
  done
  # (Get-Item x).Delete(), $f.Delete(): a .NET object's own Delete method.
  [[ $pcmd =~ [.][[:space:]]*delete[[:space:]]*\( ]] && deny_add ".Delete() method call" "unresolvable (.NET delete)"
  # Script blocks and InvokeScript run a string as code.
  if [[ $pcmd =~ \[scriptblock\][[:space:]]*::[[:space:]]*create|invokescript|newscriptblock|[.]invoke[[:space:]]*\(|invoke-expression|(^|[^[:alnum:]_-])iex([^[:alnum:]_-]|$) ]] && verb_present "$pcmd"; then
    deny_add "script block / InvokeScript" "unresolvable (runs a string as code)"
  fi

  # Tokenise: W<dyn><quoted>\t<text> | S (statement end) | S( (paren) | P (pipe) | C (comma)
  toks="$(printf '%s' "$pcmd" | awk '
    function flush() { if (has) printf "W%d%d\t%s\n", dyn, q, tok; tok = ""; has = 0; dyn = 0; q = 0 }
    { src = src $0 "\n" }
    END {
      n = length(src); i = 1; tok = ""; has = 0; dyn = 0; q = 0
      while (i <= n) {
        ch = substr(src, i, 1); nx = substr(src, i + 1, 1)
        # here-strings @'"'"'…'"'"'@ / @"…"@: one string token
        if (ch == "@" && (nx == "\047" || nx == "\"") && (substr(src, i + 2, 1) == "\n" || substr(src, i + 2, 2) == "\r\n")) {
          term = "\n" nx "@"; rest = substr(src, i + 2); e = index(rest, term)
          if (e == 0) { body = rest; i = n + 1 } else { body = substr(rest, 1, e - 1); i = i + 2 + e - 1 + length(term) }
          if (nx == "\"" && index(body, "$")) dyn = 1
          gsub(/[\t\r\n]/, " ", body); tok = tok body; has = 1; q = 1; continue
        }
        if (ch == "\047") { j = i + 1; s = ""
          while (j <= n) { c = substr(src, j, 1)
            if (c == "\047") { if (substr(src, j + 1, 1) == "\047") { s = s c; j += 2; continue } break }
            s = s c; j++ }
          tok = tok s; has = 1; q = 1; i = j + 1; continue }
        if (ch == "\"") { j = i + 1; s = ""
          while (j <= n) { c = substr(src, j, 1)
            if (c == "`") { dyn = 1; s = s substr(src, j + 1, 1); j += 2; continue }
            if (c == "$") dyn = 1
            if (c == "\"") { if (substr(src, j + 1, 1) == "\"") { s = s c; j += 2; continue } break }
            s = s c; j++ }
          tok = tok s; has = 1; q = 1; i = j + 1; continue }
        if (ch == "`" && (nx == "\n" || nx == "\r")) { i += 2; continue }
        # A backtick outside quotes only escapes the next character (Re`move-Item is Remove-Item).
        if (ch == "`") { tok = tok nx; has = 1; i += 2; continue }
        if (ch == "#" && !has) { c = ""; while (i <= n && substr(src, i, 1) != "\n") { c = c substr(src, i, 1); i++ } gsub(/\t/, " ", c); print "K\t" c; continue }
        if (ch == "<" && nx == "#" && !has) { e = index(substr(src, i + 2), "#>"); if (e == 0) { c = substr(src, i + 2); i = n + 1 } else { c = substr(src, i + 2, e - 1); i = i + 2 + e + 1 } gsub(/[\t\n\r]/, " ", c); print "K\t" c; continue }
        if (ch == " " || ch == "\t" || ch == "\r") { flush(); i++; continue }
        if (ch == "\n" || ch == ";" || ch == "{" || ch == "}" || ch == ")") { flush(); print "S"; i++; continue }
        if (ch == "(") { if (has) dyn = 1; flush(); print "S("; i++; continue }
        if (ch == "|") { flush(); if (nx == "|") { print "S"; i += 2 } else { print "P"; i++ }; continue }
        if (ch == "&" && nx == "&") { flush(); print "S"; i += 2; continue }
        if (ch == "&") { flush(); print "W00\t&"; i++; continue }
        if (ch == ",") { flush(); print "C"; i++; continue }
        if (ch == "$" || ch == "@" && (nx == "(" || !has)) dyn = 1
        tok = tok ch; has = 1; i++
      }
      flush(); print "E"
    }')"
  case "${NL}${toks}" in *"${NL}E") ;; *) deny_add "PowerShell command" "unresolvable (tokenizer unavailable)"; shopt -u nocasematch; return ;; esac

  ps_target() {   # ps_target <text> <dyn> <literal>
    if [ "$2" = 1 ]; then deny_add "$1" unresolvable; vtargets=$((vtargets+1)); return; fi
    vtargets=$((vtargets+1))
    plist="${plist}${1}${TAB}${3}${NL}"
  }
  ps_end() {   # ps_end <separator>
    local line t lit j
    case "$st" in
      verb)
        if [ "$whatif" = 1 ]; then :
        elif [ "$1" = "S(" ]; then deny_add "${vname} (…)" unresolvable
        elif [ "$pipe_in" = 1 ]; then deny_add "${vname} <pipeline input>" unresolvable
        elif [ "$vtargets" -eq 0 ]; then deny_add "${vname} <no target>" unresolvable
        else
          JUDGE_KIND=""; [ "$ps_rk" = 1 ] && JUDGE_KIND=rmfile   # S6: plain Remove-Item of files
          while IFS= read -r line; do
            [ -n "$line" ] || continue
            t="${line%"${TAB}"*}"; lit="${line##*"${TAB}"}"
            # Env:, Function:, Alias:, Variable: drives hold no files (Remove-Item Env:FOO).
            case "${t,,}" in env:*|function:*|alias:*|variable:*) continue ;; esac
            drive_fix "$t" "$ps_cwd"
            if [ "$lit" = 0 ] && has_glob "$t"; then judge_in "$t" "$DF" "$ps_cwd" "$ps_cwd_unknown" 1 1
            else judge_in "$t" "$DF" "$ps_cwd" "$ps_cwd_unknown" 0 1; fi
          done <<<"$plist"
          JUDGE_KIND=""
        fi ;;
      cd) [ "$1" = "S(" ] && ps_cwd_unknown=1 ;;
      start) [ "$1" = "S(" ] && [ "$call" = 1 ] && verb_present "$pcmd" && deny_add "& (…)" "unresolvable (call operator)" ;;
      ext)
        # docker / npm … from PowerShell: the same judgement as from Bash.
        local -a SV=("$EXT_NAME") SF=("W00000") SC=("$EXT_NAME")
        for ((j=0; j<${#PW[@]}; j++)); do SV+=("${PW[$j]}"); SF+=("W${PD[$j]}0000"); SC+=("${PW[$j]}"); done
        local cwds="$ps_cwd" cwd_unknown="$ps_cwd_unknown" cmd_unknown=0
        CMD_INERT=0
        case "$EXT_NAME" in docker|podman|nerdctl) docker_eval 0 ;; *) pkg_eval 0 "$EXT_NAME" ;; esac
        ACC=$((ACC + CMD_INERT)) ;;
      git)
        [ "$1" = "S(" ] && { GW+=("(…)"); GFL+=("W10000"); }
        git_eval "$ps_cwd" "$ps_cwd_unknown" 1
        acc "git ${GW[*]}" ;;
      cmd)
        # a $variable anywhere in a cmd /c line: cannot be followed when a verb is visible
        for j in "${CD[@]}"; do [ "$j" = 1 ] && verb_present "$pcmd" && { deny_add "cmd /c $…" unresolvable; break; }; done
        j=0; while [ "$j" -lt "${#CW[@]}" ]; do
          [ "${CD[$j]}" = 1 ] && { deny_add "cmd ${CW[$j]}" unresolvable; break; }
          case "${CW[$j],,}" in
            /c|/k) j=$((j+1)); join_words "${CW[@]:$j}"; cmd_scan "$JW" "$ps_cwd" "$ps_cwd_unknown"; break ;;
            /c?*|/k?*) t="${CW[$j]:2}"; join_words "$t" "${CW[@]:$((j+1))}"; cmd_scan "$JW" "$ps_cwd" "$ps_cwd_unknown"; break ;;
          esac
          j=$((j+1))
        done ;;
    esac
    st=start; call=0; vtargets=0; whatif=0; pipe_in=0; expect=""; litp=0; plist=""; lastskip=0; CW=(); CD=(); ps_rk=0
    after_pipe=0; [ "$1" = P ] && after_pipe=1
  }
  is_ps_verb() { case "$1" in remove-item|ri|rm|rmdir|rd|del|erase|move-item|mi|move|mv|clear-content|clc|set-content|rename-item|rni|ren) return 0 ;; esac; return 1; }
  # Commands whose arguments are data (they print, search or describe; they run nothing).
  is_ps_inert() { case "$1" in select-string|sls|write-output|write|echo|write-host|get-help|help|man|get-command|gcm|get-alias|gal|out-null|write-verbose|write-warning|write-error|write-debug|write-information|out-host|test-path|get-date|format-table|ft|format-list|fl|where|which|findstr|get-childitem|gci|ls|dir|get-item|gi|get-content|gc|cat|type|resolve-path|rvpa|measure-object|measure|select-object|select|sort-object|sort|tldr) return 0 ;; esac; return 1; }
  while IFS= read -r line; do
    case "$line" in
      S|'S('|P) ps_end "$line"; continue ;;
      C) [ "$st" = verb ] && [ "$lastskip" = 1 ] && expect=skip; continue ;;
      "K${TAB}"*) acc "${line#K"$TAB"}"; continue ;;   # a comment is data
      ''|E) continue ;;
    esac
    flags="${line%%"${TAB}"*}"; text="${line#*"${TAB}"}"; dyn="${flags:1:1}"; qd="${flags:2:1}"
    case "$st" in verb|inert|cd) acc "$text" ;; esac
    case "$st" in
      start)
        if [ "$qd" = 0 ] && { [ "$text" = "&" ] || [ "$text" = "." ]; }; then call=1; continue; fi
        # `.Remove-Item` / `&Remove-Item`: the operator glued to the command name.
        if [ "$qd" = 0 ]; then case "$text" in .[A-Za-z]*) text="${text#.}" ;; esac; fi
        name="${text##*\\}"; name="${name##*/}"; name="${name,,}"; name="${name%.exe}"
        if [ "$dyn" = 1 ]; then
          if [ "$call" = 1 ]; then deny_add "& ${text}" "unresolvable (dynamic command)"; st=other
          # `$x = …`: an assignment; what follows `=` starts a new statement
          elif [[ $text =~ ^\$[A-Za-z_][A-Za-z0-9_:]*$ ]]; then st=asg
          else st=expr; fi   # an expression ($_.Name -like "*rm*"): its strings are data
          continue
        fi
        if is_ps_verb "$name"; then st=verb; vname="$text"; acc "$text"; [ "$after_pipe" = 1 ] && pipe_in=1
          # S6: only Remove-Item and its aliases, main thread; any switch but -Force/-Path/-LiteralPath ends it
          ps_rk=0; [ -z "$agent" ] && case "$name" in remove-item|ri|rm|del|erase) ps_rk=1 ;; esac
        elif [ "$qd" = 1 ] && [ "$call" = 0 ]; then st=inert; acc "$text"   # a string literal as an expression
        elif [ "$call" = 0 ] && is_ps_inert "$name"; then st=inert; acc "$text"
        elif [ "$call" = 1 ] && [ "$qd" = 1 ] && verb_present "$pcmd" && ! case "$name" in git|cmd|cd|sl|set-location) true ;; *) false ;; esac; then
          # & "Remove-" + "Item" …: a command name built at run time.
          deny_add "& ${text} …" "unresolvable (call operator)"; st=other
        else case "$name" in
          cd|chdir|sl|set-location|pushd|push-location) st=cd ;;
          popd|pop-location) ps_cwd_unknown=1; st=other ;;
          cmd) st=cmd ;;
          %|foreach-object|foreach) st=fe ;;
          git) st=git; GW=(); GFL=() ;;
          docker|podman|nerdctl|npm|yarn|pnpm|bun|npx|bunx|pnpx) st=ext; EXT_NAME="$name"; PW=(); PD=() ;;
          iex|invoke-expression|icm|invoke-command|start-process|saps|start|powershell|pwsh|bash|sh|wsl|start-job|sajb|invoke-item|ii|ssh)
            verb_present "$pcmd" && deny_add "${text} …" "unresolvable (runs another command line)"; st=other ;;
          *) st=other ;;
        esac; fi
        continue ;;
      verb)
        if [ "$qd" = 0 ] && [ "${text#-}" != "$text" ] && [ ${#text} -gt 1 ]; then
          pn="${text#-}"; pn="${pn,,}"; pv=""; case "$pn" in *:*) pv="${pn#*:}"; pn="${pn%%:*}" ;; esac
          lastskip=0
          case "$pn" in
            fo|for|forc|force) case "$pv" in ''|'$true') ;; *) ps_rk=0 ;; esac ;;
            p|pa|pat|path|lp|li|lit|lite|liter|litera|literal|literalp|literalpa|literalpat|literalpath) ;;
            *) ps_rk=0 ;;
          esac
          case "$pn" in
            wi|wh|wha|what|whati|whatif) case "$pv" in ''|'$true') whatif=1 ;; esac ;;
            lp|l|li|lit|lite|liter|litera|literal|literalp|literalpa|literalpat|literalpath|pspath|psp|psp*) litp=1
              if [ -n "$pv" ]; then ps_target "${text#*:}" "$dyn" 1; else expect=target; fi ;;
            p|pa|pat|path|d|de|des|dest|desti|destin|destina|destinat|destinati|destinatio|destination|value|nn|newname|newnam|newna|newn|new|ne|n)
              if [ -n "$pv" ]; then ps_target "${text#*:}" "$dyn" 0; else expect=target; litp=0; fi ;;
            ea|erroraction|wa|warningaction|infa|informationaction|ev|errorvariable|ov|outvariable|ob|outbuffer|pv|pipelinevariable|iv|informationvariable|filter|fi|fil|filt|filte|include|in|inc|incl|inclu|includ|exclude|ex|exc|excl|exclu|exclud|credential|cr|cred|stream|st|str|encoding|en)
              [ -n "$pv" ] || expect=skip ;;
            *) ;;   # a switch (-Recurse, -Force, -Confirm, …)
          esac
          continue
        fi
        if [ "$expect" = skip ]; then expect=""; lastskip=1; continue; fi
        lastskip=0
        ps_target "$text" "$dyn" "$([ "$expect" = target ] && echo "$litp" || echo 0)"
        [ "$expect" = target ] || litp=0
        expect=""
        continue ;;
      cd)
        if [ "$qd" = 0 ] && [ "${text#-}" != "$text" ]; then
          case "${text,,}" in -path|-literalpath|-lp|-p) ;; -) ps_cwd_unknown=1; st=other ;; *) ;; esac; continue
        fi
        drive_fix "$text" "$ps_cwd"
        if [ "$dyn" = 1 ]; then ps_cwd_unknown=1
        elif h_canon "$DF" "$ps_cwd"; then ps_cwd="$HC_FS"
        else ps_cwd_unknown=1; fi
        st=other; continue ;;
      cmd) CW+=("$text"); CD+=("$dyn"); continue ;;
      git) GW+=("$text"); GFL+=("W${dyn}000${qd}0"); continue ;;
      ext) PW+=("$text"); PD+=("$dyn"); continue ;;
      # gci | % Delete / ForEach-Object -MemberName Delete: calls each item's .Delete()
      fe) [[ ${text,,} == delete ]] && deny_add "ForEach-Object Delete" "unresolvable (.Delete() on piped items)"; continue ;;
      inert) continue ;;
      asg) case "$text" in '='|'+='|'-='|'*='|'/='|'??=') st=start; call=0; after_pipe=0 ;; *) st=expr ;; esac; continue ;;
      expr)
        if [ "$qd" = 1 ]; then acc "$text"
        else name="${text##*\\}"; name="${name##*/}"; name="${name,,}"; name="${name%.exe}"
          is_ps_verb "$name" && deny_add "$text" "unresolvable (verb used indirectly)"; fi
        continue ;;
      other)
        # A destructive verb word as an argument of something else (ForEach-Object
        # bodies are split at "{"), e.g. `Invoke-Command rm` — cannot be followed.
        if [ "$qd" = 0 ]; then name="${text##*\\}"; name="${name##*/}"; name="${name,,}"; name="${name%.exe}"
          is_ps_verb "$name" && deny_add "$text" "unresolvable (verb used indirectly)"; fi
        continue ;;
    esac
  done <<<"$toks"
  ps_end S
  shopt -u nocasematch
}

# ================================================================== Bash
# Shell-word tokenizer. One line per item:
#   W<dyn><glob><brace><quoted><tilde>\t<word>   a word after quote removal
#       dyn   : holds an unexpanded $…, $( ), ${ } or backtick (text kept as written)
#       glob  : an UNQUOTED * ? [          brace: an unquoted {…} ({a,b}, {1..3}, {})
#       (then \t<countable text> for the backstop)
#   S\t<op>   ; && || | & ( )  (a newline is ;)   ;; for ;; ;& ;;& (case arm ends)
#   R\t<op>   a redirection; the next W is its target (or here-document delimiter)
#   K\t<text> a comment          H\t<text> a here-document body          E  end marker
#       (then \t<1 if the body is literal text, else 0><the body, lines joined by \x1e>)
#   X\tcase-subst  a case statement inside a substitution whose end could not be found
#   P\t<ids>  the next W holds the process substitutions <( ) with these ids
#   Q\t<id>   right after S\t$(: this substitution is the process substitution <id>
# Command substitutions are emitted again, as statements of their own, after the
# statement that contains them, between S\t$( and S\t$) (their own parser context).
TOKZ_AWK='
# w = the word as bash passes it; wc = its countable text for the backstop (no $NAME,
# ${…}, $(…), backtick or $((…)) contents: those are counted where they run).
function flushw() {
  if (has) {
    if (hdwant) { hdn++; hdw[hdn] = w; hdtab[hdn] = hdt; hdq[hdn] = q; hdwant = 0 }
    gsub(/[\t\r\n]/, " ", w); gsub(/[\t\r\n]/, " ", wc)
    if (wps != "") print "P\t" wps
    printf "W%d%d%d%d%d\t%s\t%s\n", d, g, br, q, tl, w, wc
  }
  w = ""; wc = ""; has = 0; d = 0; g = 0; br = 0; q = 0; tl = 0; bo = 0; wps = ""
}
function add(x) { w = w x; wc = wc x; has = 1 }
function sep(k) { flushw(); print "S\t" k; if (k != "(") flushsubs() }
function flushsubs(   j, cnt, tmp, tp) {
  cnt = ns; for (j = 1; j <= cnt; j++) { tmp[j] = subs[j]; tp[j] = subp[j]; subp[j] = 0 } ns = 0
  for (j = 1; j <= cnt; j++) { print "S\t$("; if (tp[j]) print "Q\t" tp[j]; tokz(tmp[j]); flushw(); if (ns > 0) flushsubs(); print "S\t$)" }
}
function capture(s, i, n, opn, cls,   depth, c, qq, start) {
  depth = 1; qq = ""; start = i
  while (i <= n) {
    c = substr(s, i, 1)
    if (qq == "\047") { if (c == "\047") qq = ""; i++; continue }
    if (qq == "\"") { if (c == "\\") { i += 2; continue } if (c == "\"") qq = ""; i++; continue }
    if (c == "\\") { i += 2; continue }
    if (c == "\047" || c == "\"") { qq = c; i++; continue }
    if (c == opn) depth++
    else if (c == cls) { depth--; if (depth == 0) { CAP = substr(s, start, i - start); return i } }
    i++
  }
  CAP = substr(s, start); return n + 1
}
# capcmd: capture() for the command text of $( ), <( ), >( ), knowing case statements:
# a pattern ")" does not close the substitution. It tracks command position; an unquoted
# `case WORD in` there enters pattern state, where a leading "(" and the closing ")" leave
# the depth alone, "|" is alternation, and esac at a pattern start ends the case; ;; ;& ;;&
# return to pattern state. Nested $( ) <( ) >( ) are captured in their own context. If the
# structure is uncertain (no `in`, a here-document inside the case, end of input or the
# closing ")" while a case is open) it prints X\tcase-subst and falls back to capture().
function capcmd(s, i, n,   depth, c, nx, start, wd, wq, inw, cp, cn, cst, cdp, pst, j, rd, bad) {
  depth = 1; start = i; cn = 0; cp = 1; inw = 0; wd = ""; wq = 0; rd = 0; bad = 0; pst = 0
  while (1) {
    c = (i <= n) ? substr(s, i, 1) : ""; nx = substr(s, i + 1, 1)
    if (inw && c == "(" && !wq && wd ~ /[@!?*+]$/) { j = capture(s, i + 1, n, "(", ")"); wd = wd "()"; i = j + 1; continue }
    if (inw && c == "(" && wd ~ /=$/) { j = capture(s, i + 1, n, "(", ")"); wd = wd "()"; i = j + 1; continue }
    if (inw && (c == "" || c == " " || c == "\t" || c == "\r" || c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">")) {
      inw = 0
      if (rd) rd = 0
      else if (cn > 0 && cst[cn] == "H1") cst[cn] = "H2"
      else if (cn > 0 && cst[cn] == "H2") { if (!wq && wd == "in") { cst[cn] = "P"; pst = 1 } else bad = 1 }
      else if (cn > 0 && cst[cn] == "P") { if (pst == 1 && !wq && wd == "esac") { cn--; cp = 0 } else pst = 0 }
      else if (cp) {
        if (!wq && wd == "case") { cst[++cn] = "H1"; cdp[cn] = depth; cp = 0 }
        else if (!wq && wd == "esac" && cn > 0 && cdp[cn] == depth) { cn--; cp = 0 }
        else if (!wq && wd ~ /^(then|do|else|elif|if|while|until|!|\{|\}|time|coproc)$/) cp = 1
        else if (wd ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=/) cp = 1
        else cp = 0
      }
      wd = ""; wq = 0
      if (bad) break
    }
    if (c == "") { if (cn > 0) bad = 1; break }
    if (c == "\047") { j = i + 1; while (j <= n && substr(s, j, 1) != "\047") j++; inw = 1; wq = 1; i = j + 1; continue }
    if (c == "\"") { j = i + 1; while (j <= n) { if (substr(s, j, 1) == "\\") { j += 2; continue } if (substr(s, j, 1) == "\"") break; j++ } inw = 1; wq = 1; i = j + 1; continue }
    if (c == "\\") { if (nx != "\n") { inw = 1; wq = 1 } i += 2; continue }
    if (c == "`") { j = i + 1; while (j <= n && substr(s, j, 1) != "`") { if (substr(s, j, 1) == "\\") j++; j++ } inw = 1; wq = 1; i = j + 1; continue }
    if (c == "$" && nx == "(") {
      if (substr(s, i + 2, 1) == "(") { j = capture(s, i + 3, n, "(", ")"); i = j + 2 }
      else { j = capcmd(s, i + 2, n); i = j + 1 }
      inw = 1; wq = 1; continue }
    if (c == "$" && nx == "{") { j = capture(s, i + 2, n, "{", "}"); inw = 1; wq = 1; i = j + 1; continue }
    if (c == "#" && !inw && cn > 0) { while (i <= n && substr(s, i, 1) != "\n") i++; continue }
    if (c == " " || c == "\t" || c == "\r") { i++; continue }
    if (c == "\n") { if (cn > 0 && cst[cn] == "H1") { bad = 1; break } if (!(cn > 0 && (cst[cn] == "H2" || cst[cn] == "P"))) cp = 1; i++; continue }
    if (c == "<" || c == ">") {
      if (nx == "(") { j = capcmd(s, i + 2, n); inw = 1; wq = 1; i = j + 1; continue }
      if (cn > 0 && cst[cn] != "B") { bad = 1; break }
      if (c == "<" && nx == "<" && substr(s, i + 2, 1) != "<" && cn > 0) { bad = 1; break }
      i++; while (i <= n && substr(s, i, 1) ~ /[<>&|-]/) i++
      rd = 1; continue }
    if (c == ";" || c == "&" || c == "|") {
      if (cn > 0 && cst[cn] == "P" && c == "|" && nx != "|") { pst = 1; i++; continue }
      if (cn > 0 && cst[cn] != "B") { bad = 1; break }
      if (c == ";" && (nx == ";" || nx == "&")) {
        i += 2; if (nx == ";" && substr(s, i, 1) == "&") i++
        if (cn > 0 && cdp[cn] == depth) { cst[cn] = "P"; pst = 1; continue }
        if (cn > 0) { bad = 1; break }
        cp = 1; continue }
      if (nx == c || (c == "|" && nx == "&") || (c == "&" && nx == ">")) i++
      if (c == "&" && substr(s, i, 1) == ">") { i++; rd = 1; continue }
      cp = 1; i++; continue }
    if (c == "(") {
      if (cn > 0 && cst[cn] == "P") { if (pst == 1) { pst = 0; i++; continue } bad = 1; break }
      if (cn > 0 && cst[cn] != "B") { bad = 1; break }
      depth++; cp = 1; i++; continue }
    if (c == ")") {
      if (cn > 0 && cst[cn] == "P") { cst[cn] = "B"; cp = 1; i++; continue }
      if (cn > 0 && (cst[cn] != "B" || cdp[cn] == depth)) { bad = 1; break }
      depth--; cp = 1
      if (depth == 0) { CAP = substr(s, start, i - start); return i }
      i++; continue }
    if (!inw) { inw = 1; wd = "" }
    wd = wd c; i++
  }
  if (!bad) { CAP = substr(s, start); return n + 1 }
  print "X\tcase-subst"
  return capture(s, start, n, "(", ")")
}
function btick(s, i, n,   j, t) {
  j = i + 1; t = ""
  while (j <= n && substr(s, j, 1) != "`") { if (substr(s, j, 1) == "\\") { t = t substr(s, j + 1, 1); j += 2; continue } t = t substr(s, j, 1); j++ }
  subs[++ns] = t; w = w "`" t "`"; has = 1; d = 1
  return j + 1
}
function hexv(h,   k, v, c) { v = 0; h = tolower(h); for (k = 1; k <= length(h); k++) { c = index("0123456789abcdef", substr(h, k, 1)) - 1; if (c < 0) return -1; v = v * 16 + c } return v }
function dollar(s, i, n,   nx, j, c, v, k, e, raw) {
  nx = substr(s, i + 1, 1); has = 1
  if (nx == "(") {
    if (substr(s, i + 2, 1) == "(") { j = capture(s, i + 3, n, "(", ")"); w = w "$((" CAP ")"; d = 1; hdsubs(CAP); return j + 2 }
    j = capcmd(s, i + 2, n); subs[++ns] = CAP; w = w "$(" CAP ")"; d = 1; return j + 1
  }
  if (nx == "{") { j = capture(s, i + 2, n, "{", "}"); w = w "${" CAP "}"; d = 1; hdsubs(CAP)
    # ${X:-word}: count the word, as the backstop normaliser does
    if (match(CAP, /^[A-Za-z_][A-Za-z0-9_]*:?[-=+?]/)) wc = wc " " substr(CAP, RLENGTH + 1) " "
    return j + 1 }
  if (nx == "\047") {
    # $'"'"'…'"'"': ANSI-C quoting, decoded (\n \t \xHH \NNN \uHHHH for ASCII); anything else is unresolvable.
    j = i + 2; raw = ""
    while (j <= n) { c = substr(s, j, 1)
      if (c == "\047") break
      if (c == "\\") { c = substr(s, j + 1, 1); raw = raw c
        if (c == "n") { w = w "\n"; j += 2; continue }
        if (c == "t") { w = w "\t"; j += 2; continue }
        if (c == "x" || c == "u") { e = (c == "x") ? 2 : 4; k = 0; while (k < e && substr(s, j + 2 + k, 1) ~ /[0-9A-Fa-f]/) k++
          v = hexv(substr(s, j + 2, k)); raw = raw substr(s, j + 2, k)
          if (k == 0 || v < 32 || v > 126) d = 1; else w = w sprintf("%c", v)
          j += 2 + k; continue }
        if (c ~ /[0-7]/) { k = 0; v = 0; while (k < 3 && substr(s, j + 1 + k, 1) ~ /[0-7]/) { v = v * 8 + substr(s, j + 1 + k, 1); k++ }
          raw = raw substr(s, j + 2, k - 1)
          if (v < 32 || v > 126) d = 1; else w = w sprintf("%c", v)
          j += 1 + k; continue }
        if (c == "\\" || c == "\047" || c == "\"" || c == "?") { w = w c; j += 2; continue }
        d = 1; w = w c; j += 2; continue }
      w = w c; raw = raw c; j++ }
    wc = wc "$" raw; q = 1; return j + 1
  }
  if (nx == "\"") return dq(s, i + 2, n)
  if (nx ~ /[@*#?$!0-9-]/) { w = w "$" nx; d = 1; return i + 2 }
  if (nx ~ /[A-Za-z_]/) { j = i + 1; while (j <= n && substr(s, j, 1) ~ /[A-Za-z0-9_]/) j++; w = w substr(s, i, j - i); d = 1; return j }
  add("$"); return i + 1
}
function dq(s, i, n,   c, nx) {
  q = 1; has = 1
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (c == "\"") return i + 1
    if (c == "\\") { if (nx == "\n") { i += 2; continue } if (nx == "$" || nx == "`" || nx == "\"" || nx == "\\") { add(nx); i += 2; continue } add(c); i++; continue }
    if (c == "$") { i = dollar(s, i, n); continue }
    if (c == "`") { i = btick(s, i, n); continue }
    add(c); i++
  }
  return i
}
# $( ) and backticks inside an unquoted here-document body (or $(( )) / ${ }) run;
# HC = the text without them (what the backstop may count as data).
function hdsubs(s,   j, m, c, e) {
  m = length(s); j = 1; HC = ""
  while (j <= m) {
    c = substr(s, j, 1)
    if (c == "\\") { HC = HC substr(s, j, 2); j += 2; continue }
    if (c == "$" && substr(s, j + 1, 1) == "(" && substr(s, j + 2, 1) != "(") { e = capcmd(s, j + 2, m); subs[++ns] = CAP; j = e + 1; continue }
    if (c == "`") { e = index(substr(s, j + 1), "`"); if (e == 0) { subs[++ns] = substr(s, j + 1); break } subs[++ns] = substr(s, j + 1, e - 1); j = j + e + 1; continue }
    HC = HC c; j++
  }
}
function heredocs(s, i, n,   k, line, e, t, body, raw, lit, nl) {
  for (k = hdc + 1; k <= hdn; k++) {
    body = ""; raw = ""; lit = 1; nl = 0
    while (i <= n) {
      e = i; while (e <= n && substr(s, e, 1) != "\n") e++
      line = substr(s, i, e - i); i = e + 1
      t = line; if (hdtab[k]) sub(/^\t+/, "", t)
      if (t == hdw[k]) break
      # An unquoted delimiter: the body is expanded, so its $( ) and backticks run.
      if (!hdq[k]) { hdsubs(line); body = body " " HC } else body = body " " line
      # the literal text (for interpreters that tokenise it): only when nothing is expanded
      if ((!hdq[k] && t ~ /[$`\\]/) || t ~ /[\036\037]/) lit = 0
      raw = raw (nl++ ? "\036" : "") t
    }
    gsub(/[\t\r]/, " ", body); gsub(/\r/, "", raw); gsub(/\t/, " ", raw); print "H\t" body "\t" lit raw
  }
  hdc = hdn
  if (ns > 0) flushsubs()
  return i
}
function tokz(s,   i, n, c, nx, j, op, cm) {
  n = length(s); i = 1
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (c == "\\") {
      if (nx == "\n") { i += 2; continue }
      if (i < n) { add(nx); q = 1 }
      i += 2; continue
    }
    if (c == "\047") { j = i + 1; while (j <= n && substr(s, j, 1) != "\047") j++
      has = 1; q = 1; add(substr(s, i + 1, j - i - 1)); i = j + 1; continue }
    if (c == "\"") { i = dq(s, i + 1, n); continue }
    if (c == "$") { i = dollar(s, i, n); continue }
    if (c == "`") { i = btick(s, i, n); continue }
    if (c == "#" && !has) { cm = ""; while (i <= n && substr(s, i, 1) != "\n") { cm = cm substr(s, i, 1); i++ } gsub(/\t/, " ", cm); print "K\t" cm; continue }
    if (c == " " || c == "\t" || c == "\r") { flushw(); i++; continue }
    if (c == "\n") { sep(";"); i++; i = heredocs(s, i, n); continue }
    if (c == ";") {
      if (nx == ";" || nx == "&") { i += 2; if (nx == ";" && substr(s, i, 1) == "&") i++; sep(";;"); continue }
      sep(";"); i++; continue }
    if (c == "&") {
      if (nx == "&") { sep("&&"); i += 2; continue }
      if (nx == ">") { flushw(); op = "&>"; i += 2; if (substr(s, i, 1) == ">") { op = "&>>"; i++ } print "R\t" op; continue }
      sep("&"); i++; continue
    }
    if (c == "|") { if (nx == "|") { sep("||"); i += 2; continue } if (nx == "&") i++; sep("|"); i++; continue }
    if (c == "(") {
      if (has && w ~ /=$/) { j = capture(s, i + 1, n, "(", ")"); add("(" CAP ")"); d = 1; i = j + 1; continue }
      # extglob @(…) !(…) ?(…) *(…) +(…): a pattern that cannot be judged
      if (has && !q && w ~ /[@!?*+]$/) { j = capture(s, i + 1, n, "(", ")"); add("(" CAP ")"); br = 1; i = j + 1; continue }
      sep("("); i++; continue
    }
    if (c == ")") { sep(")"); i++; continue }
    if (c == "<" || c == ">") {
      if (nx == "(") { j = capcmd(s, i + 2, n); subs[++ns] = CAP; w = w c "(" CAP ")"; has = 1; d = 1; i = j + 1
        if (c == "<") { psg++; subp[ns] = psg; wps = wps " " psg }
        continue }
      if (has && !q && w ~ /^[0-9]+$/) { w = ""; wc = ""; has = 0 }
      flushw(); op = c; i++
      if (c == "<" && substr(s, i, 2) == "<<") { op = "<<<"; i += 2 }
      else if (c == "<" && substr(s, i, 1) == "<") { op = "<<"; i++; if (substr(s, i, 1) == "-") { op = "<<-"; i++ } hdwant = 1; hdt = (op == "<<-") }
      else if (substr(s, i, 1) == ">" || substr(s, i, 1) == "&" || substr(s, i, 1) == "|") { op = op substr(s, i, 1); i++ }
      print "R\t" op; continue
    }
    if (c == "{") {
      if (!has && (nx == " " || nx == "\t" || nx == "\n" || nx == "")) { add("{"); flushw(); i++; continue }
      bo++; add(c); i++; continue
    }
    if (c == "}") { if (bo > 0) { br = 1; bo-- } add(c); i++; continue }
    if (c == "," && bo > 0) br = 1
    if (c == "." && nx == "." && bo > 0) br = 1
    if (c == "*" || c == "?" || c == "[") g = 1
    if (c == "~" && !has) tl = 1
    add(c); i++
  }
}
{ src = src $0 "\n" }
END { tokz(src); flushw(); flushsubs(); print "E" }'

# Variables assigned in the command: only a single literal assignment is trusted.
# Assigned twice, appended (+=), unset, read, a loop variable or assigned from anything
# non-literal => the variable is unresolvable.
ASN=(); ASV=()
BADV=$'\x02'
asg_put() {
  local k
  for ((k=0; k<${#ASN[@]}; k++)); do
    if [ "${ASN[$k]}" = "$1" ]; then ASV[$k]="$BADV"; return; fi   # a second assignment
  done
  # Past 200 names nothing more is recorded: those variables are unresolvable anyway,
  # so ASN_FULL makes every later $NAME expansion fail.
  if [ "${#ASN[@]}" -ge 200 ]; then ASN_FULL=1; return 0; fi
  ASN+=("$1"); ASV+=("$2")
}
asg_word() {   # asg_word <value> <flags>: returns 1 if the word is not an assignment
  local w="$1" f="$2" nm
  [[ $w =~ ^([A-Za-z_][A-Za-z0-9_]*)(\+?=)(.*)$ ]] || return 1
  nm="${BASH_REMATCH[1]}"
  if [ "${BASH_REMATCH[2]}" = "+=" ] || [ "${f:1:1}" = 1 ] || [ "${f:2:1}" = 1 ] || [ "${f:3:1}" = 1 ]; then asg_put "$nm" "$BADV"; asg_put "$nm" "$BADV"
  else asg_put "$nm" "${BASH_REMATCH[3]}"; fi
  case "$nm" in CDPATH) [ -n "${BASH_REMATCH[3]}" ] && cdpath=1 ;; esac
  return 0
}
asg_bad() { asg_put "$1" "$BADV"; asg_put "$1" "$BADV"; }
# expand_var <word>: $NAME, ${NAME}, optionally followed by /literal, from a trusted
# assignment -> EV. Anything else with a $ or backtick fails.
expand_var() {
  local w="$1" nm rest k
  if [[ $w =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\}(/.*)?$ ]] || [[ $w =~ ^\$([A-Za-z_][A-Za-z0-9_]*)(/.*)?$ ]]; then
    nm="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
    case "$rest" in *'$'*|*'`'*) return 1 ;; esac
    for ((k=0; k<${#ASN[@]}; k++)); do
      if [ "${ASN[$k]}" = "$nm" ]; then [ "${ASV[$k]}" = "$BADV" ] && return 1; EV="${ASV[$k]}${rest}"; return 0; fi
    done
  fi
  return 1
}
# Command word -> NAME: basename, without .exe, lower-case on Windows.
norm_cmd() {
  local w="$1"
  w="${w##*/}"; w="${w##*\\}"
  if h_win; then w="${w,,}"; fi
  case "$w" in *.exe|*.EXE) w="${w%.???}" ;; esac
  NAME="$w"
}
is_del_verb() { case "$1" in rm|rmdir|unlink|shred|del|erase|rd|Remove-Item|remove-item|ri) return 0 ;; esac; return 1; }
# A word that starts a command we follow (never swallowed as a wrapper's option value).
is_cmd_word() {
  norm_cmd "$1"
  is_del_verb "$NAME" && return 0
  case "$NAME" in mv|move|git|cmd|bash|sh|zsh|dash|ksh|ash|mksh|yash|fish|eval|powershell|pwsh|xargs|parallel|find|env|sudo|doas) return 0 ;; esac
  return 1
}
# Programs that execute what they are given (stdin, a here-document, arguments).
is_interp() { case "$1" in bash|sh|zsh|dash|ksh|ash|mksh|yash|fish|powershell|pwsh|cmd|python|python2|python3|py|pypy|node|nodejs|deno|bun|perl|ruby|php|lua|tclsh|osascript|rscript|at|batch|xargs|parallel|ssh|source|.|eval|su|runuser|sudo|doas|env|busybox|wsl|docker|podman|kubectl|script|expect|make|gmake|crontab) return 0 ;; esac; return 1; }
# Commands whose arguments are data: they print, search or describe; they run nothing.
is_inert() { case "$1" in echo|printf|tldr|findstr|ripgrep|fdfind|grep|egrep|fgrep|rg|ag|ack|man|which|type|whatis|apropos|help|info|cat|head|tail|less|more|wc|ls|dir|test|'['|'[['|true|false|:|jq|yq|diff|cmp|sort|uniq|cut|tr|basename|dirname|realpath|readlink|stat|file|tee|touch|mkdir|column|fmt|nl|od|hexdump|xxd|base64|md5sum|sha1sum|sha256sum|date|pwd|whoami|hostname|uname|id|du|df|tree|curl|wget|gh|code|notepad|explorer|clip|pbcopy|bat|exa|eza|fd|ripgrep|history|wait|sleep|kill|ps|top|lsof|netstat|ping|nslookup|dig|ssh-keygen) return 0 ;; esac; return 1; }

# tgt <index>: judge word SV[index] as a delete/overwrite target from the current dirs.
tgt() {
  local v="${SV[$1]}" f="${SF[$1]}" gl=0
  [ -n "$v" ] || return 0
  if [ "${f:1:1}" = 1 ]; then
    if expand_var "$v"; then v="$EV"; else deny_add "$v" unresolvable; return; fi
  fi
  if [ "${f:3:1}" = 1 ]; then deny_add "$v" "unresolvable (brace expansion or {} placeholder)"; return; fi
  if [ "${f:5:1}" = 1 ]; then case "$v" in '~'|'~/'*) ;; *) deny_add "$v" "unresolvable (~user)"; return ;; esac
  else case "$v" in '~'*) v="./$v" ;; esac; fi
  if [ "${f:2:1}" = 1 ]; then
    case "$v" in *\\*) deny_add "$v" "glob-unprovable (escaped characters)"; return ;; esac
    gl=1
  fi
  judge_in "$v" "$v" "$cwds" "$(( cwd_unknown | cmd_unknown ))" "$gl" 0
}
# S6: s6_rm_kind <index of the verb> -> JUDGE_KIND=rmfile only for a plain `rm`/`unlink` of
# files: reached directly or through a known wrapper (never via an unknown command), every
# option is -f/-v/--force/--verbose (no -r/-R/-d/--recursive/--dir, quoted or not), and no
# operand is dynamic, a brace pattern, or a glob that could expand to an option. Else empty.
s6_rm_kind() {
  local k w dd=0
  JUDGE_KIND=""
  [ "${S6_NOWRAP:-0}" = 0 ] && [ -z "$agent" ] || return 0
  case "$c0" in rm|unlink) ;; *) return 0 ;; esac
  for ((k=$1+1; k<n; k++)); do
    w="${SV[$k]}"
    [ "${SF[$k]:1:1}" = 0 ] && [ "${SF[$k]:3:1}" = 0 ] || return 0
    if [ "$dd" = 0 ]; then
      case "$w" in
        --) [ "${SF[$k]:4:1}" = 0 ] || return 0; dd=1; continue ;;
        -f|-v|-fv|-vf|--force|--verbose) continue ;;
        -*) return 0 ;;
      esac
      [ "${SF[$k]:2:1}" = 1 ] && case "$w" in [*?[]*) return 0 ;; esac
    fi
  done
  JUDGE_KIND=rmfile
}
# Backstop accounting for words a..b of the current simple command (SC = countable
# text), counted as one text so that `git … clean` across words is seen as in the raw.
acc_words() { local k t=""; for ((k=$1; k<=$2 && k<${#SC[@]}; k++)); do t="${t} ${SC[$k]}"; done; acc "$t"; }     # judged / followed
inert_words() { local k t=""; for ((k=$1; k<=$2 && k<${#SC[@]}; k++)); do t="${t} ${SC[$k]}"; done; vcount "$t"; CMD_INERT=$((CMD_INERT + VC)); }   # data
# A string run as Bash (bash -c, eval, trap, watch, su -c): scanned as a command of its
# own; the enclosing command's bookkeeping is kept.
nested_scan() { local s_i="$CMD_INTERP" s_n="$CMD_INERT" s_w="$CMD_WORD" s_d="$CMD_DYN" s_p="$CMD_PYHD"; bash_scan "$1" 1; CMD_INTERP="$s_i"; CMD_INERT="$s_n"; CMD_WORD="$s_w"; CMD_DYN="$s_d"; CMD_PYHD="$s_p"; }
verb_visible() { [ "${NRAW:-0}" -gt 0 ]; }

# --- Python here-documents (S3 R2, AM1) ---------------------------------------------------
# py_stdin <i> <name>: python SV[i] reads its program from stdin: only flags that take no
# value, then nothing or "-" (no -c, -m, -W, -X, no script operand).
py_stdin() {
  local i="$1" k w
  for ((k=i+1; k<${#SV[@]}; k++)); do
    w="${SV[$k]}"
    [ "${SF[$k]:1:1}" = 0 ] && [ "${SF[$k]:2:1}" = 0 ] && [ "${SF[$k]:3:1}" = 0 ] || return 1
    case "$w" in
      -) return 0 ;;
      -[A-Za-z]*) [[ $w =~ ^-[bBdEhiIOPqsSuvVx]+$ ]] || return 1 ;;
      -[0-9]*) [ "$2" = py ] && [[ $w =~ ^-[0-9][0-9.]*(-32|-64)?$ ]] || return 1 ;;
      *) return 1 ;;
    esac
  done
  return 0
}
# PYTOK_AWK: tokenises a Python program; prints K<text> with only the inert tokens blanked
# (a comment: "#" outside any string, to the end of the line; the del keyword at the start
# of a statement), or U when the text cannot be tokenised with certainty (unterminated
# string or bracket, a backslash outside a string, an f-string field holding a quote, "#"
# or backslash, a string prefix that is not one). String contents always stay counted.
PYTOK_AWK='
{ s = s $0 "\n" }
END {
  n = length(s); i = 1; o = ""; depth = 0; st = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "\n") { o = o c; i++; if (depth == 0) st = 1; continue }
    if (c == " " || c == "\t" || c == "\f") { o = o c; i++; continue }
    if (c == "\\") { if (substr(s, i + 1, 1) != "\n") { print "U"; exit } o = o "\\\n"; i += 2; continue }
    if (c == "#") { while (i <= n && substr(s, i, 1) != "\n") { o = o " "; i++ } continue }
    if (c == ";") { if (depth == 0) st = 1; o = o c; i++; continue }
    if (c == "(" || c == "[" || c == "{") { depth++; st = 0; o = o c; i++; continue }
    if (c == ")" || c == "]" || c == "}") { depth--; if (depth < 0) { print "U"; exit } st = 0; o = o c; i++; continue }
    p = ""; j = i
    if (c ~ /[A-Za-z_]/) {
      while (j <= n && substr(s, j, 1) ~ /[A-Za-z0-9_]/) j++
      id = substr(s, i, j - i)
      if (substr(s, j, 1) != "\"" && substr(s, j, 1) != "\047") {
        o = o ((st && id == "del") ? "   " : id); st = 0; i = j; continue }
      p = tolower(id)
      if (p !~ /^(r|u|f|b|t|br|rb|fr|rf|tr|rt)$/) { print "U"; exit }
    } else if (c ~ /[0-9]/) {
      while (j <= n && substr(s, j, 1) ~ /[A-Za-z0-9_.]/) j++
      o = o substr(s, i, j - i); st = 0; i = j; continue
    } else if (c != "\"" && c != "\047") { o = o c; st = 0; i++; continue }
    # a string literal at j (prefix p): its end must be found with certainty
    q = substr(s, j, 1); tq = (substr(s, j, 3) == q q q); k = j + (tq ? 3 : 1); fs = (p ~ /[ft]/); e = 0
    while (k <= n) {
      ch = substr(s, k, 1)
      if (ch == "\\") { k += 2; continue }
      if (tq) { if (substr(s, k, 3) == q q q) { e = k + 3; break } }
      else { if (ch == "\n") break; if (ch == q) { e = k + 1; break } }
      if (fs && ch == "{") {
        if (substr(s, k + 1, 1) == "{") { k += 2; continue }
        m = k + 1; bd = 1
        while (m <= n && bd > 0) { ch = substr(s, m, 1)
          if (ch ~ /["\047#\\]/ || (ch == "\n" && !tq)) { print "U"; exit }
          if (ch == "{") bd++; else if (ch == "}") bd--
          m++ }
        if (bd > 0) { print "U"; exit }
        k = m; continue
      }
      k++
    }
    if (!e) { print "U"; exit }
    o = o substr(s, i, e - i); st = 0; i = e
  }
  if (depth != 0) { print "U"; exit }
  printf "K%s", o
}'
# py_hd <1|0><body>: a here-document that python reads as its program: the verbs of its inert
# tokens (comments, the del keyword) are accounted; everything else stays counted (backstop).
py_hd() {
  local r="${1:1}" out a
  [ "${1:0:1}" = 1 ] || return 0
  r="${r//$'\x1e'/$'\n'}"
  out="$(printf '%s' "$r" | awk "$PYTOK_AWK" 2>/dev/null)"
  case "$out" in K*) ;; *) return 0 ;; esac
  vcount "$r"; a="$VC"; vcount "${out#K}"
  [ "$a" -gt "$VC" ] && ACC=$((ACC + a - VC))
  return 0
}

# --- tight "inert" classification (round 4) -------------------------------------------
# inert_cmd_ok <name> <from> <to>: the command SV[from] with operands SV[from+1..to] runs
# nothing it is given: it is on the allowlist and this instance has no exec-capable
# option (rg --pre, fd -x/-X/--exec, man -P/-H, sort --compress-program, gh alias …).
inert_cmd_ok() {
  local c="$1" a="$2" b="$3" k w
  is_inert "$c" || return 1
  for ((k=a+1; k<=b && k<${#SV[@]}; k++)); do
    w="${SV[$k]}"
    case "$c" in
      rg|ripgrep) case "$w" in --pre|--pre=*) return 1 ;; esac ;;
      fd|fdfind) case "$w" in -x|-X|--exec|--exec=*|--exec-batch|--exec-batch=*) return 1 ;; --*) ;; -*[xX]*) return 1 ;; esac ;;
      man) case "$w" in -P*|--pager*|-H*|--html*) return 1 ;; esac ;;
      sort) case "$w" in --compress-program*) return 1 ;; esac ;;
      gh) case "$w" in alias|extension) return 1 ;; esac ;;
    esac
  done
  return 0
}
# sed: a program holding a delete verb is data only in the plain forms /re/p and
# s/a/b/flags (no e command or flag possible); awk: no system(), pipe or getline.
sed_ok() {
  local a="$1" b="$2" k w nexte=0 progs=() seen=0 p lex=0 nolex=0
  for ((k=a+1; k<=b && k<${#SV[@]}; k++)); do
    w="${SV[$k]}"
    if [ "$nexte" = 1 ]; then progs+=("$w"); nexte=0; seen=1; continue; fi
    case "$w" in
      -e|--expression) nexte=1 ;;
      --expression=*) progs+=("${w#*=}"); seen=1 ;;
      -f|--file) k=$((k+1)); nolex=1 ;;
      --file=*|-[!-]*f*) nolex=1 ;;    # a program file (not seen): no lexer verdict
      -*) ;;
      *) [ "$seen" = 0 ] && { progs+=("$w"); seen=1; } ;;
    esac
  done
  for p in ${progs[@]+"${progs[@]}"}; do
    vcount "$p"; [ "$VC" -gt 0 ] || continue
    [[ $p =~ ^[[:space:]]*/[^/]*/[[:space:]]*[pd!]*[[:space:]]*$ ]] && continue
    [[ $p =~ ^[[:space:]]*s/[^/]*/[^/]*/[gpI0-9]*[[:space:]]*$ ]] && continue
    lex=1
  done
  [ "$lex" = 1 ] || return 0
  # S3 R2-SED: other forms are data when the lexer reads EVERY program of the command as
  # data-only commands (no e, w, r, a/i/c, no program file, nothing it cannot parse).
  [ "$nolex" = 0 ] || return 1
  for p in ${progs[@]+"${progs[@]}"}; do sed_lex "$p" || return 1; done
  return 0
}
# sed_lex <program>: 0 when the sed program consists only of addresses (N, $, /re/, \cREc,
# first~step, ranges, !) and the commands s (flags g p i I m M digits), y, { }, d D p P n N
# g G h H x l = z F q Q, b t T : and comments; anything else (e, the e or w flag, w W r R a i c
# v, an unterminated regex, a raw newline inside one) returns 1: it may execute or write.
sed_lex() {
  local p="$1" n=${#1} k=0 c d depth=0 part
  sl_sp() { while [ "$k" -lt "$n" ]; do case "${p:k:1}" in ' '|$'\t') k=$((k+1)) ;; *) break ;; esac; done; }
  sl_re() {   # sl_re <delimiter>: k is after the opening delimiter; stops after the closing one
    local ch
    while [ "$k" -lt "$n" ]; do
      ch="${p:k:1}"
      if [ "$ch" = '\' ]; then k=$((k+2)); continue; fi
      [ "$ch" = $'\n' ] && return 1
      k=$((k+1)); [ "$ch" = "$1" ] && return 0
    done
    return 1
  }
  sl_addr() {   # one address, if any; 1 on a malformed one
    c="${p:k:1}"
    case "$c" in
      [0-9]) while [[ ${p:k:1} == [0-9] ]]; do k=$((k+1)); done
             if [ "${p:k:1}" = '~' ]; then k=$((k+1)); [[ ${p:k:1} == [0-9] ]] || return 1; while [[ ${p:k:1} == [0-9] ]]; do k=$((k+1)); done; fi ;;
      '$') k=$((k+1)) ;;
      /|'\') if [ "$c" = '\' ]; then d="${p:k+1:1}"; case "$d" in ''|$'\n'|'\') return 1 ;; esac; k=$((k+2)); else d=/; k=$((k+1)); fi
             sl_re "$d" || return 1
             while [[ ${p:k:1} == [IM] ]]; do k=$((k+1)); done ;;
    esac
    return 0
  }
  while :; do
    while [ "$k" -lt "$n" ]; do case "${p:k:1}" in ' '|$'\t'|$'\n'|';') k=$((k+1)) ;; *) break ;; esac; done
    [ "$k" -lt "$n" ] || break
    c="${p:k:1}"
    if [ "$c" = '#' ]; then while [ "$k" -lt "$n" ] && [ "${p:k:1}" != $'\n' ]; do k=$((k+1)); done; continue; fi
    if [ "$c" = '}' ]; then depth=$((depth-1)); [ "$depth" -ge 0 ] || return 1; k=$((k+1)); continue; fi
    sl_addr || return 1
    if [ "${p:k:1}" = , ]; then
      k=$((k+1))
      case "${p:k:1}" in
        +|'~') k=$((k+1)); [[ ${p:k:1} == [0-9] ]] || return 1; while [[ ${p:k:1} == [0-9] ]]; do k=$((k+1)); done ;;
        [0-9]|'$'|/|'\') sl_addr || return 1 ;;
        *) return 1 ;;
      esac
    fi
    sl_sp; while [ "${p:k:1}" = '!' ]; do k=$((k+1)); sl_sp; done
    c="${p:k:1}"; k=$((k+1))
    case "$c" in
      '{') depth=$((depth+1)); continue ;;
      s|y)
        d="${p:k:1}"; case "$d" in ''|$'\n'|'\') return 1 ;; esac; k=$((k+1))
        for part in 1 2; do sl_re "$d" || return 1; done
        if [ "$c" = s ]; then while [[ ${p:k:1} == [gpiImM0-9] ]]; do k=$((k+1)); done; fi ;;
      d|D|p|P|n|N|g|G|h|H|x|=|z|F) ;;
      l|q|Q) sl_sp; while [[ ${p:k:1} == [0-9] ]]; do k=$((k+1)); done ;;
      b|t|T|:)
        sl_sp; part=""
        while [ "$k" -lt "$n" ]; do case "${p:k:1}" in ';'|$'\n'|' '|$'\t') break ;; *) part="${part}${p:k:1}"; k=$((k+1)) ;; esac; done
        case "$part" in *'}'*) return 1 ;; esac
        [ "$c" != : ] || [ -n "$part" ] || return 1 ;;
      *) return 1 ;;
    esac
    # a command ends at a blank, ; newline } # or the end
    sl_sp
    case "${p:k:1}" in ''|';'|$'\n'|'}'|'#') ;; *) return 1 ;; esac
  done
  [ "$depth" = 0 ]
}
awk_ok() {
  local a="$1" b="$2" k w
  for ((k=a+1; k<=b && k<${#SV[@]}; k++)); do
    w="${SV[$k]}"
    vcount "$w"
    if [ "$VC" -gt 0 ] && [[ $w =~ system|getline|\| ]]; then return 1; fi
  done
  return 0
}
# docker / podman: `rm`, `rmi`, `container rm`, `compose rm` … remove containers and
# images, not files; `run` / `exec` run a command elsewhere.
docker_eval() {
  local i="$1" n=${#SV[@]} j w sub="" sub2=""
  for ((j=i+1; j<n; j++)); do
    w="${SV[$j]}"
    case "$w" in -H|--host|--context|-c|--config|-l|--log-level|--tlscacert|--tlscert|--tlskey) j=$((j+1)); continue ;; -*) continue ;; esac
    sub="$w"; break
  done
  case "$sub" in
    compose|container|stack|service)
      for ((j=j+1; j<n; j++)); do
        w="${SV[$j]}"
        case "$w" in -f|--file|-p|--project-name|--env-file|--profile|--project-directory) j=$((j+1)); continue ;; -*) continue ;; esac
        sub2="$w"; break
      done ;;
  esac
  case "$sub:$sub2" in
    run:*|exec:*|*:run|*:exec)
      CMD_INTERP=1
      verb_counted "${SV[*]:$((j+1))}" && deny_add "${SV[$i]} ${sub} … ${verb}" "unresolvable (runs a command elsewhere)"
      return 0 ;;
  esac
  inert_words "$i" $((n-1))
}
# npm / yarn / pnpm / bun and npx / bunx / pnpx: package-name subcommands are data;
# runners (exec, x, dlx, run, start, npx …) holding a delete program word are denied.
PKG_DEL_RE='^(rm|rmdir|unlink|del|erase|shred|rimraf|del-cli|shx|trash|trash-cli|rm-cli|remove|delete|clean-dir|fs-extra)(@.*)?$'
pkg_eval() {
  local i="$1" c0="$2" n=${#SV[@]} j w sub="" run=0
  case "$c0" in npx|bunx|pnpx) run=1 ;; esac
  if [ "$run" = 0 ]; then
    for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) sub="${SV[$j]}"; break ;; esac; done
    case "$sub" in
      ''|install|i|add|remove|rm|uninstall|un|r|update|up|upgrade|ls|list|ll|la|outdated|view|v|info|why|explain|audit|test|t|tst|ci|pack|link|ln|init|config|whoami|login|logout|version|help|prune|dedupe|cache|publish) ;;
      *) run=1 ;;   # exec, x, dlx, run, run-script, start, create, or a yarn/bun script name
    esac
  fi
  if [ "$run" = 1 ]; then
    for ((j=i+1; j<n; j++)); do
      w="${SV[$j]##*/}"; w="${w,,}"
      if [[ $w =~ $PKG_DEL_RE ]]; then deny_add "${c0} … ${SV[$j]}" "unresolvable (package runner with a delete program)"; return 0; fi
    done
  fi
  inert_words "$i" $((n-1))
}
# Commands that remove their SOURCE files after archiving/copying/moving them (tar
# --remove-files, zip -m, 7z -sdel, rsync --remove-source-files, robocopy /MOV /MIR
# /PURGE, trash): their source (or purged destination) operands are judged like rm.
movedel_eval() {
  local i="$1" c0="$2" n=${#SV[@]} j w on=0 skip=0 ops=() lw
  case "$c0" in
    trash|trash-put|gio)
      [ "$c0" = gio ] && { [ "${SV[$((i+1))]:-}" = trash ] || return 1; i=$((i+1)); }
      on=1
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) ops+=("$j") ;; esac; done ;;
    tar|bsdtar|gtar)
      for ((j=i+1; j<n; j++)); do [ "${SV[$j]}" = --remove-files ] && on=1; done
      [ "$on" = 1 ] || return 1
      for ((j=i+1; j<n; j++)); do
        w="${SV[$j]}"
        if [ "$skip" = 1 ]; then skip=0; continue; fi
        case "$w" in
          -f|--file|-C|--directory|-T|--files-from|-X|--exclude-from|-I|--use-compress-program|--transform) skip=1; [ "$w" = -C ] || [ "$w" = --directory ] && cmd_unknown=1 ;;
          --file=*|--directory=*|--*) ;;
          -*) case "$w" in *f) skip=1 ;; esac ;;
          *) if [ "$j" = $((i+1)) ]; then case "$w" in *f*) skip=1 ;; esac; continue; fi   # old style: tar czf a.tgz …
             ops+=("$j") ;;
        esac
      done ;;
    zip)
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in --move) on=1 ;; --*) ;; -*m*) on=1 ;; esac; done
      [ "$on" = 1 ] || return 1
      local zf=0
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) if [ "$zf" = 0 ]; then zf=1; else ops+=("$j"); fi ;; esac; done ;;
    7z|7za|7zr)
      for ((j=i+1; j<n; j++)); do [ "${SV[$j],,}" = -sdel ] && on=1; done
      [ "$on" = 1 ] || return 1
      local pos=0
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) pos=$((pos+1)); [ "$pos" -ge 3 ] && ops+=("$j") ;; esac; done ;;
    rsync)
      for ((j=i+1; j<n; j++)); do [ "${SV[$j]}" = --remove-source-files ] && on=1; done
      [ "$on" = 1 ] || return 1
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -e|--rsh|--exclude|--include|--filter|-f) j=$((j+1)) ;; -*) ;; *) ops+=("$j") ;; esac; done
      [ "${#ops[@]}" -gt 0 ] && unset "ops[$((${#ops[@]}-1))]" ;;   # the destination stays
    robocopy)
      local src="" dst="" mv=0 purge=0
      for ((j=i+1; j<n; j++)); do
        lw="${SV[$j],,}"
        case "$lw" in /mov|/move) mv=1 ;; /mir|/purge) purge=1 ;; /*) ;; *) if [ -z "$src" ]; then src="$j"; elif [ -z "$dst" ]; then dst="$j"; fi ;; esac
      done
      [ "$mv" = 1 ] || [ "$purge" = 1 ] || return 1
      on=1; [ "$mv" = 1 ] && [ -n "$src" ] && ops+=("$src"); [ "$purge" = 1 ] && [ -n "$dst" ] && ops+=("$dst") ;;
    *) return 1 ;;
  esac
  verb="$c0"
  [ "${#ops[@]}" -gt 0 ] || { deny_add "${c0} <no inspectable source>" unresolvable; return 0; }
  for j in "${ops[@]}"; do tgt "$j"; done
  return 0
}
# aws s3 / gsutil: rm, mv and rsync act on remote URLs (s3://, gs://), which are not
# local files; a local operand is judged like any other target.
cloud_eval() {
  local i="$1" c0="$2" n=${#SV[@]} j w act=0
  for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in rm|mv|rsync|sync|move) act=1 ;; esac; done
  if [ "$act" = 1 ] && [ "$c0" != az ]; then
    for ((j=i+1; j<n; j++)); do
      w="${SV[$j]}"
      case "$w" in
        --profile|--region|--endpoint-url|--include|--exclude|--storage-class|--acl|--sse|--cache-control|--content-type|-p|-h|-o) j=$((j+1)) ;;
        -*|*://*|s3|rm|mv|rsync|sync|move|cp|storage|blob|delete) ;;
        *:*) ;;    # host:path / account:container
        *) tgt "$j" ;;
      esac
    done
  fi
  inert_words "$i" $((n-1))
}
# A command word with glob or brace characters ({r,}m, /bin/r?, [r]m): if it can name a
# command we judge, it cannot be followed.
CMD_PAT_LIST="rm rmdir unlink shred del erase rd mv git cmd bash sh zsh dash ksh powershell pwsh eval xargs find source trash tar zip rsync robocopy"
pattern_cmd_word() {
  local w="${1##*/}" v cands=() c out pre mid post a k
  cands=("$w")
  # brace expansion, innermost group first, at most 64 results
  for ((k=0; k<6; k++)); do
    out=()
    for c in "${cands[@]}"; do
      if [[ $c =~ ^(.*)\{([^{}]*,[^{}]*)\}(.*)$ ]]; then
        pre="${BASH_REMATCH[1]}"; mid="${BASH_REMATCH[2]}"; post="${BASH_REMATCH[3]}"
        local IFS=,; for a in $mid; do out+=("${pre}${a}${post}"); done; unset IFS
        case "$mid" in *,) out+=("${pre}${post}") ;; esac
      else out+=("$c"); fi
    done
    cands=("${out[@]}"); [ "${#cands[@]}" -le 64 ] || break
  done
  shopt -s nocasematch
  for c in "${cands[@]}"; do
    c="${c%.exe}"
    for v in $CMD_PAT_LIST; do
      # shellcheck disable=SC2053
      if [[ $v == $c ]]; then shopt -u nocasematch; return 0; fi
    done
  done
  shopt -u nocasematch
  return 1
}
# Simple-command processing. Works on SV (values) / SF (flags) / SC (countable) of one
# simple command; uses the scan state of the enclosing bash_scan. Sets CMD_INTERP (it
# executes its input) and CMD_INERT (verbs it holds as data, for the backstop).
sc_process() {
  local n=${#SV[@]} i=0 w f allow=0
  CMD_INTERP=0; CMD_INERT=0; cmd_unknown=0; CMD_WORD=""; CMD_DYN=0; CMD_PYHD=""
  [ "$n" -gt 0 ] || return 0
  # ${X:=v} / ${X=v} anywhere assigns X: no longer a single literal assignment.
  for w in "${SV[@]}"; do
    while [[ $w =~ \$\{([A-Za-z_][A-Za-z0-9_]*):?= ]]; do asg_bad "${BASH_REMATCH[1]}"; w="${w/"${BASH_REMATCH[0]}"/}"; done
  done
  # A reference to a variable whose value holds a delete verb (x="rm f"; … $x …).
  if [ -n "$TAINT" ]; then
    local tv
    for w in "${SV[@]}"; do
      case "$w" in *'$'*)
        for tv in $TAINT; do
          if [[ $w =~ \$\{?${tv}([^A-Za-z0-9_]|$) ]]; then deny_add "\$$tv" "unresolvable (a variable holding a delete verb is used)"; break; fi
        done ;;
      esac
    done
  fi
  # Leading keywords and assignments (an assignment value is data).
  local pverb="" pnames=""
  while [ "$i" -lt "$n" ]; do
    w="${SV[$i]}"; f="${SF[$i]}"
    if [ "${f:4:1}" = 0 ]; then
      case "$w" in '{'|'}'|'!'|then|do|else|if|elif|while|until|fi|done|esac|in|function|coproc|'[['|']]') i=$((i+1)); continue ;; esac
    fi
    if asg_word "$w" "$f"; then
      [ "$w" = "HARNESS_ALLOW_DESTRUCTIVE=1" ] && [ "${f:1:1}" = 0 ] && [ -z "$agent" ] && allow=1
      vcount "${SC[$i]}"
      if [ "$VC" -gt 0 ]; then pverb="${pverb} ${w%%=*}"; pnames="${pnames} ${w%%[+=]*}"; fi
      inert_words "$i" "$i"; i=$((i+1)); continue
    fi
    break
  done
  if [ "$i" -ge "$n" ]; then
    # A standalone assignment: data, as long as the variable is never used later.
    TAINT="${TAINT}${pnames}"; return 0
  fi
  # An environment assignment that prefixes a command can be run by it (GIT_EDITOR=,
  # PAGER=, LESSOPEN=, any name): a delete verb in its value is never data.
  [ -n "$pverb" ] && deny_add "${pverb# }=…" "unresolvable (delete verb in an environment assignment)"
  [ -n "$EXPV" ] && deny_add "${EXPV# }=…" "unresolvable (an exported variable holding a delete verb is in this command's environment)"
  # Operator's inline override: this one command is not judged.
  if [ "$allow" = 1 ]; then acc_words "$i" $((n-1)); return 0; fi
  sc_dispatch "$i"
  firstcmd=0
}
sc_dispatch() {
  local i="$1" n=${#SV[@]} w f j k s
  # Look through wrappers. An option value is never a command word we follow
  # (`time -p rm f`, `nice -n rm f`): such a word ends the wrapper's options.
  skipval() { if [ $((i+1)) -lt "$n" ] && is_cmd_word "${SV[$((i+1))]}"; then i=$((i+1)); else i=$((i+2)); fi; }
  while [ "$i" -lt "$n" ]; do
    w="${SV[$i]}"; f="${SF[$i]}"
    [ "${f:1:1}" = 1 ] && break
    norm_cmd "$w"
    case "$NAME" in
      sudo|doas)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -u|-g|-h|-p|-C|-D|-r|-t|-U|-T|--user|--group|--host|--prompt|--chdir) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      env)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${SV[$i]}" in
            -C|--chdir) cmd_unknown=1; skipval ;;
            -C*|--chdir=*) cmd_unknown=1; i=$((i+1)) ;;
            -S|--split-string|-S*|--split-string=*) verb_visible && deny_add "env -S …" "unresolvable (env -S string)"; return 0 ;;
            -u|--unset) skipval ;;
            -*) i=$((i+1)) ;;
            *=*) asg_word "${SV[$i]}" "${SF[$i]}"; inert_words "$i" "$i"; i=$((i+1)) ;;
            *) break ;;
          esac
        done ;;
      command|builtin)
        case "${SV[$((i+1))]:-}" in -v|-V) inert_words "$i" $((n-1)); return 0 ;; esac
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      nohup|setsid|chronic|unbuffer|catchsegv|busybox|nocache)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      time)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -f|-o|--format|--output) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      exec)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -a) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      nice)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -n|--adjustment) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      ionice)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -c|-n|-p|-P|-u|--class|--classdata|--pid) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      stdbuf)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -i|-o|-e) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      caffeinate)
        i=$((i+1)); while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -t|-w) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done ;;
      timeout|gtimeout)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do case "${SV[$i]}" in -k|-s|--kill-after|--signal) skipval ;; -*) i=$((i+1)) ;; *) break ;; esac; done
        if [ "$i" -lt "$n" ] && ! is_cmd_word "${SV[$i]}"; then i=$((i+1)); fi ;;   # the duration
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 0
  w="${SV[$i]}"; f="${SF[$i]}"
  # A command word that is not a literal ($x, "$x", ${x}, $(…), `…`, $COMSPEC): if any
  # delete verb is visible anywhere in the command, it may be that verb.
  if [ "${f:1:1}" = 1 ]; then
    CMD_INTERP=1; CMD_DYN=1
    verb_visible && deny_add "$w …" "unresolvable (dynamic command word)"
    return 0
  fi
  # A glob or brace pattern as the command word that could name a command we judge.
  if [ "${f:2:1}" = 1 ] || [ "${f:3:1}" = 1 ]; then
    CMD_INTERP=1; CMD_DYN=1
    if pattern_cmd_word "$w"; then deny_add "$w …" "unresolvable (pattern in command position)"; return 0; fi
  fi
  norm_cmd "$w"
  local c0="$NAME"
  CMD_WORD="$w"; [ "$c0" = eval ] && CMD_DYN=1   # AM5a.2: the command word, for function calls
  is_interp "$c0" && CMD_INTERP=1
  [ "$CMD_INTERP" = 1 ] && [ -n "${PSW}${PSIN}" ] && ps_code "$i" "$c0"
  case "$c0" in python|python2|python3|py|pypy) py_stdin "$i" "$c0" && CMD_PYHD=p ;; esac
  if is_del_verb "$c0"; then
    verb="$c0"
    local dd=0 cnt=0 help=0
    s6_rm_kind "$i"
    for ((j=i+1; j<n; j++)); do
      if [ "$dd" = 0 ] && [ "${SF[$j]:4:1}" = 0 ]; then case "${SV[$j]}" in --) dd=1; continue ;; --help|--version) help=1; continue ;; -?*) continue ;; esac; fi
      cnt=$((cnt+1)); tgt "$j"
    done
    JUDGE_KIND=""
    acc_words "$i" $((n-1))
    [ "$cnt" -gt 0 ] || [ "$help" = 1 ] || deny_add "${c0} <no inspectable target>" unresolvable
    return 0
  fi
  case "$c0" in
    mv|move)
      case " ${SV[*]:$((i+1))} " in *" --help "*|*" --version "*) acc_words "$i" $((n-1)); return 0 ;; esac
      verb=mv; mv_eval "$i"; acc_words "$i" $((n-1)); return 0 ;;
    docker|podman|nerdctl) docker_eval "$i"; return 0 ;;
    npm|yarn|pnpm|bun|npx|bunx|pnpx) pkg_eval "$i" "$c0"; return 0 ;;
    aws|gsutil|gcloud|az|azcopy) cloud_eval "$i" "$c0"; return 0 ;;
    trash|trash-put|gio|tar|bsdtar|gtar|zip|7z|7za|7zr|rsync|robocopy)
      if movedel_eval "$i" "$c0"; then return 0; fi ;;
    git)
      GW=(); GFL=(); for ((j=i+1; j<n; j++)); do GW+=("${SV[$j]}"); GFL+=("${SF[$j]}"); done
      git_eval "$cwds" "$(( cwd_unknown | cmd_unknown ))" 0
      acc_words "$i" $((n-1)); return 0 ;;
    cmd)
      CMD_INTERP=1
      for ((j=i+1; j<n; j++)); do
        case "${SV[$j],,}" in
          /c|//c|/k|//k) join_words "${SV[@]:$((j+1))}"
            for ((k=j+1; k<n; k++)); do [ "${SF[$k]:1:1}" = 1 ] && verb_visible && { deny_add "cmd ${SV[$k]}" unresolvable; return 0; }; done
            cmd_scan "$JW" "$cwds" "$(( cwd_unknown | cmd_unknown ))"; return 0 ;;
          /c?*|//c?*|/k?*|//k?*)   # cmd /cdel x: the command follows /c directly
            s="${SV[$j]#/}"; s="${s#/}"; s="${s:1}"
            join_words "$s" "${SV[@]:$((j+1))}"
            cmd_scan "$JW" "$cwds" "$(( cwd_unknown | cmd_unknown ))"; return 0 ;;
          /*|//*) ;;
          *) break ;;
        esac
      done
      # cmd without /c reads its commands from stdin
      verb_visible && deny_add "cmd <commands from stdin>" "unresolvable (cmd reads commands from stdin)"
      return 0 ;;
    bash|sh|zsh|dash|ksh|ash|mksh|yash|fish)
      # -c: the first operand is the command string; -s, /dev/stdin, /dev/fd/N, - or a
      # process substitution: commands come from stdin; otherwise a script file (not seen).
      local cflag=0 sflag=0 dd=0 pos=""
      for ((j=i+1; j<n; j++)); do
        w="${SV[$j]}"
        if [ "$dd" = 0 ]; then
          case "$w" in
            --) dd=1; continue ;;
            -o|+o|-O|+O|--rcfile|--init-file) j=$((j+1)); continue ;;
            --*) continue ;;
            -|+) ;;
            -*|+*) case "$w" in *c*) cflag=1 ;; esac; case "$w" in *s*) sflag=1 ;; esac; continue ;;
          esac
        fi
        pos="$j"; break
      done
      if [ "$cflag" = 1 ]; then
        if [ -n "$pos" ]; then nested_scan "${SV[$pos]}"; else verb_visible && deny_add "${c0} -c <missing>" unresolvable; fi
        return 0
      fi
      if [ "$sflag" = 1 ] || [ -z "$pos" ]; then
        verb_visible && deny_add "${c0} <commands from stdin>" "unresolvable (shell reads commands from stdin)"; return 0
      fi
      case "${SV[$pos]}" in
        /dev/stdin|/dev/fd/*|-|/proc/self/fd/*) verb_visible && deny_add "${c0} ${SV[$pos]}" "unresolvable (shell reads commands from stdin)"; return 0 ;;
      esac
      if [ "${SF[$pos]:1:1}" = 1 ]; then verb_visible && deny_add "${c0} ${SV[$pos]}" "unresolvable (script from a substitution)"; fi
      return 0 ;;   # a script file: cannot be followed (documented)
    source|.)
      CMD_INTERP=1
      # A sourced file can set any variable: none of the earlier assignments is trusted.
      for ((k=0; k<${#ASN[@]}; k++)); do ASV[$k]="$BADV"; done
      case "${SV[$((i+1))]:-}" in /dev/stdin|/dev/fd/*|-|/proc/self/fd/*|'') verb_visible && deny_add "${c0} <stdin>" "unresolvable (sourced from stdin)"; return 0 ;; esac
      [ "${SF[$((i+1))]:1:1}" = 1 ] && verb_visible && deny_add "${c0} ${SV[$((i+1))]}" "unresolvable (sourced from a substitution)"
      return 0 ;;
    eval) [ "$((i+1))" -lt "$n" ] && nested_scan "${SV[*]:$((i+1))}"; return 0 ;;
    trap) s="${SV[$((i+1))]:-}"; case "$s" in -*) inert_words "$i" $((n-1)); return 0 ;; esac; [ -n "$s" ] && nested_scan "$s"; return 0 ;;
    watch)
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -n|-d|--interval) j=$((j+1)) ;; -*) ;; *) nested_scan "${SV[*]:$j}"; return 0 ;; esac; done; return 0 ;;
    su|runuser)
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -c|--command) nested_scan "${SV[$((j+1))]:-}"; return 0 ;; --command=*) nested_scan "${SV[$j]#--command=}"; return 0 ;; esac; done
      verb_visible && deny_add "${c0} <commands from stdin>" "unresolvable (a shell reads commands from stdin)"; return 0 ;;
    xargs|parallel)
      # The command they run: an inert one (grep, echo …) keeps its operands data.
      local cw=""
      for ((j=i+1; j<n; j++)); do
        w="${SV[$j]}"
        case "$c0:$w" in
          *:--) j=$((j+1)); break ;;
          xargs:-I|xargs:-n|xargs:-L|xargs:-P|xargs:-d|xargs:-E|xargs:-s|xargs:-a|xargs:--arg-file|xargs:--delimiter|xargs:--max-args|xargs:--max-lines|xargs:--max-procs|xargs:--eof|parallel:-j|parallel:--jobs|parallel:-a|parallel:--arg-file|parallel:-S|parallel:--sshlogin|parallel:--joblog|parallel:-d|parallel:--delimiter) j=$((j+1)) ;;
          parallel::::*|parallel::::) break ;;
          *:-*) ;;
          *) break ;;
        esac
      done
      if [ "$j" -ge "$n" ]; then inert_words "$i" $((n-1)); return 0; fi   # default: echo
      norm_cmd "${SV[$j]}"; cw="$NAME"
      if [ "${SF[$j]:1:1}" = 0 ] && inert_cmd_ok "$cw" "$j" $((n-1)); then CMD_INTERP=0; inert_words "$i" $((n-1)); return 0; fi
      CMD_INTERP=1
      verb_counted "${SV[*]:$((i+1))}" && deny_add "${c0} … ${verb}" "unresolvable (targets come from input; no inspectable target)"; return 0 ;;
    find)
      for ((j=i+1; j<n; j++)); do
        case "${SV[$j]}" in
          -delete) deny_add "find … -delete" "unresolvable (no inspectable target)"; return 0 ;;
          -exec|-execdir|-ok|-okdir)
            # the command up to ; or +: inert (grep -l rm {} +) keeps its operands data
            local e=$((j+1)) ee
            for ((ee=e; ee<n; ee++)); do case "${SV[$ee]}" in ';'|'+') break ;; esac; done
            norm_cmd "${SV[$e]:-}"
            if [ "${SF[$e]:1:1}" = 0 ] && inert_cmd_ok "$NAME" "$e" $((ee-1)); then j="$ee"; continue; fi
            verb_counted "${SV[*]:$e:$((ee-e))}" && { deny_add "find … ${SV[$j]} ${verb}" "unresolvable (no inspectable target)"; return 0; }
            j="$ee" ;;
        esac
      done
      inert_words "$i" $((n-1)); return 0 ;;
    ssh|kubectl|oc|wsl|adb|vagrant|lxc|nsenter|chroot|systemd-run|script|machinectl|distrobox|toolbox|flock|unshare|firejail|bwrap|proot|schroot|limactl|multipass|at|batch|runas|strace|ltrace|gdb|valgrind|perf|psexec|schtasks)
      CMD_INTERP=1
      verb_counted "${SV[*]:$((i+1))}" && deny_add "${c0} … ${verb}" "unresolvable (runs a command elsewhere)"; return 0 ;;
    powershell|pwsh)
      CMD_INTERP=1
      local pstr="" c first=1 asave
      for ((j=i+1; j<n; j++)); do
        case "${SV[$j],,}" in
          -c|-com|-comm|-comma|-comman|-command|/c|/command)
            if [ $((j+1)) -ge "$n" ] || [ "${SV[$((j+1))]}" = - ]; then verb_visible && deny_add "${c0} -Command -" "unresolvable (commands from stdin)"; return 0; fi
            join_words "${SV[@]:$((j+1))}"; pstr="$JW"; break ;;
          -e|-ec|-en|-enc|-enco|-encod|-encode|-encoded|-encodedc*|-encodedcommand)
            deny_add "${c0} ${SV[$j]} …" "unresolvable (encoded command)"; return 0 ;;
          -f|-fi|-fil|-file) return 0 ;;    # a script file: not seen (documented)
          -) verb_visible && deny_add "${c0} -" "unresolvable (commands from stdin)"; return 0 ;;
          -*|/*) case "${SV[$j],,}" in -executionpolicy|-ep|-ex|-exe*|-workingdirectory|-wd|-configurationname|-settingsfile|-outputformat|-of|-inputformat|-if|-windowstyle|-w*) j=$((j+1)) ;; esac ;;
          *) join_words "${SV[@]:$j}"; pstr="$JW"; break ;;
        esac
      done
      if [ -z "$pstr" ]; then verb_visible && deny_add "${c0} <stdin>" "unresolvable (commands from stdin)"; return 0; fi
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        # Account once: the same string judged from another directory adds no new verbs.
        asave="$ACC"; ps_scan "$pstr" "$c" "$(( cwd_unknown | cmd_unknown ))"; [ "$first" = 1 ] || ACC="$asave"; first=0
      done <<<"$cwds"
      return 0 ;;
    cd|pushd) cd_eval "$i"; acc_words "$i" $((n-1)); return 0 ;;
    popd) cwd_unknown=1; return 0 ;;
    export|declare|typeset|local|readonly)
      for ((j=i+1; j<n; j++)); do
        case "${SV[$j]}" in -*) ;; *)
          asg_word "${SV[$j]}" "${SF[$j]}" || asg_bad "${SV[$j]}"
          # an exported value reaches every LATER command's environment (GIT_EDITOR, PAGER …):
          # denied as soon as another command runs; never usable as $NAME either.
          vcount "${SC[$j]}"
          if [ "$VC" -gt 0 ]; then
            TAINT="${TAINT} ${SV[$j]%%=*}"
            if [ "$c0" = export ] || [[ " ${SV[*]:$((i+1))} " == *" -x "* ]]; then EXPV="${EXPV} ${SV[$j]%%=*}"; fi
          fi ;;
        esac
      done
      inert_words "$i" $((n-1)); return 0 ;;
    unset) for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) asg_bad "${SV[$j]}" ;; esac; done; inert_words "$i" $((n-1)); return 0 ;;
    hash|alias)
      # hash -p /bin/rm z / alias z=rm: a new name for a delete command
      for ((j=i+1; j<n; j++)); do
        w="${SV[$j]#*=}"; norm_cmd "${w%% *}"
        if is_del_verb "$NAME" || [ "$NAME" = mv ]; then deny_add "${c0} … ${SV[$j]}" "unresolvable (defines another name for a delete command)"; return 0; fi
      done
      inert_words "$i" $((n-1)); return 0 ;;
    let) for ((j=i+1; j<n; j++)); do [[ ${SV[$j]} =~ ^([A-Za-z_][A-Za-z0-9_]*) ]] && asg_bad "${BASH_REMATCH[1]}"; done; inert_words "$i" $((n-1)); return 0 ;;
    for|select) [ "$((i+1))" -lt "$n" ] && asg_bad "${SV[$((i+1))]}"; inert_words "$i" $((n-1)); return 0 ;;
    read|mapfile|readarray|getopts)
      for ((j=i+1; j<n; j++)); do case "${SV[$j]}" in -*) ;; *) asg_bad "${SV[$j]}" ;; esac; done; inert_words "$i" $((n-1)); return 0 ;;
    printf)
      [ "${SV[$((i+1))]:-}" = -v ] && asg_bad "${SV[$((i+2))]:-}"; inert_words "$i" $((n-1)); return 0 ;;
  esac
  if inert_cmd_ok "$c0" "$i" $((n-1)); then inert_words "$i" $((n-1)); return 0; fi
  # An allow-listed tool used with an option that runs a program (rg --pre, fd -x, man -P,
  # sort --compress-program): a delete verb anywhere in it is denied, not followed.
  if is_inert "$c0"; then
    CMD_INTERP=1
    verb_counted "${SV[*]:$((i+1))}" && deny_add "${c0} … ${verb}" "unresolvable (an option of ${c0} runs a program)"
    return 0
  fi
  # sed / awk programs are data unless they can run a command (sed e, awk system / pipes).
  case "$c0" in
    sed|gsed)
      # the e command / flag runs text (a file's content) as shell commands: never followed
      for ((j=i+1; j<n; j++)); do
        w="${SV[$j]}"
        case "$w" in -*) [[ $w == --expression=* ]] && w="${w#*=}" || continue ;; esac
        if [[ $w =~ (^|[\;{}[:space:]0-9\$/])e([[:space:]\;}]|$) ]] || [[ $w =~ ^[[:space:]]*s(.).*/[gpIiMm0-9w]*e[gpIiMm0-9]*[[:space:]\;}]*$ ]]; then
          CMD_INTERP=1; deny_add "sed … ${w}" "unresolvable (sed e runs text as commands)"; return 0
        fi
      done
      if sed_ok "$i" $((n-1)); then inert_words "$i" $((n-1)); return 0; fi ;;
    awk|gawk|mawk|nawk) if awk_ok "$i" $((n-1)); then inert_words "$i" $((n-1)); return 0; fi ;;
  esac
  # Unknown command: a later unquoted delete verb is treated as the command it wraps.
  for ((j=i+1; j<n; j++)); do
    [ "${SF[$j]:1:1}" = 0 ] && [ "${SF[$j]:4:1}" = 0 ] || continue
    norm_cmd "${SV[$j]}"
    if is_del_verb "$NAME" || [ "$NAME" = mv ]; then S6_NOWRAP=1; sc_dispatch "$j"; S6_NOWRAP=0; return 0; fi
  done
  # Anything else in its arguments is not accounted: a visible verb there is denied by
  # the backstop (`strace "rm" f`, `runas /user:x "rm f"`).
  return 0
}
# mv: every source is removed from where it is; an existing destination is overwritten.
mv_eval() {
  local i="$1" n=${#SV[@]} j dd=0 tdir="" tflag="" srcs=() sf=() k dest df bn
  for ((j=i+1; j<n; j++)); do
    if [ "$dd" = 0 ] && [ "${SF[$j]:4:1}" = 0 ]; then
      case "${SV[$j]}" in
        --) dd=1; continue ;;
        # GNU accepts any unambiguous prefix of a long option (--target-dir, --t).
        --t=*|--ta=*|--tar=*|--targ=*|--targe=*|--target=*|--target-*=*) tdir="${SV[$j]#*=}"; tflag="${SF[$j]}"; continue ;;
        -t|--t|--ta|--tar|--targ|--targe|--target|--target-*) j=$((j+1)); tdir="${SV[$j]:-}"; tflag="${SF[$j]:-W00000}"; continue ;;
        -S|--suffix) j=$((j+1)); continue ;;
        --*) continue ;;
        -t?*) tdir="${SV[$j]#-t}"; tflag="${SF[$j]}"; continue ;;
        -?*) case "${SV[$j]}" in *t) j=$((j+1)); tdir="${SV[$j]:-}"; tflag="${SF[$j]:-W00000}" ;; esac; continue ;;
      esac
    fi
    srcs+=("$j")
  done
  if [ -z "$tdir" ] && [ "${#srcs[@]}" -ge 2 ]; then dest="${srcs[$((${#srcs[@]}-1))]}"; unset "srcs[$((${#srcs[@]}-1))]"
  else dest=""; fi
  [ "${#srcs[@]}" -gt 0 ] || { deny_add "mv <no inspectable target>" unresolvable; return; }
  for k in "${srcs[@]}"; do tgt "$k"; done
  # Destination: only an existing file that would be overwritten matters.
  local dv
  if [ -n "$tdir" ]; then dv="$tdir"; df="$tflag"; else [ -n "$dest" ] || return 0; dv="${SV[$dest]}"; df="${SF[$dest]}"; fi
  if [ "${df:1:1}" = 1 ]; then expand_var "$dv" && dv="$EV" || { deny_add "$dv" unresolvable; return; }; fi
  if [ "${df:2:1}" = 1 ] || [ "${df:3:1}" = 1 ]; then deny_add "$dv" unresolvable; return; fi
  local c p
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if ! h_canon "$dv" "$c"; then deny_add "$dv" unresolvable; continue; fi
    if [ -d "$HC_FS" ]; then
      local dfs="$HC_FS"
      for k in "${srcs[@]}"; do
        bn="${SV[$k]%/}"; bn="${bn##*/}"; bn="${bn##*\\}"
        p="${dfs%/}/${bn}"
        [ -e "$p" ] && judge "$dv/$bn (overwritten)" "$p" "$c"
      done
    elif [ -e "$HC_FS" ]; then judge "$dv (overwritten)" "$dv" "$c"
    fi
  done <<<"$( if is_abs "$dv"; then printf '%s' "$cwd"; else printf '%s' "$cwds"; fi )"
}
# cd/pushd: followed when the target is literal. `cd x && …` runs the rest in x only;
# after `;`, `||`, `|` or `&` the rest may run in either directory.
cd_eval() {
  local i="$1" n=${#SV[@]} j=$((i+1)) t f c top newd=""
  while [ "$j" -lt "$n" ]; do case "${SV[$j]}" in -L|-P|-e|-@) j=$((j+1)) ;; --) j=$((j+1)); break ;; *) break ;; esac; done
  if [ "$j" -ge "$n" ]; then t="$HOME"; f="W00000"; else t="${SV[$j]}"; f="${SF[$j]}"; fi
  [ "$t" = - ] && { cwd_unknown=1; return; }
  [ "$cwd_unknown" = 1 ] && return     # already unknown: stays unknown (no tracking cost)
  if [ "$nested" = 1 ]; then cwd_unknown=1; return; fi       # cd inside bash -c / eval: not followed
  if [ "${f:1:1}" = 1 ]; then
    if [ "$firstcmd" = 1 ] && [ "$t" = '$(git rev-parse --show-toplevel)' ]; then
      top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)"
      [ -n "$top" ] || { cwd_unknown=1; return; }
      t="$top"
    elif expand_var "$t"; then t="$EV"
    else cwd_unknown=1; return; fi
  elif [ "${f:2:1}" = 1 ] || [ "${f:3:1}" = 1 ]; then cwd_unknown=1; return
  fi
  if [ "${f:5:1}" = 1 ]; then case "$t" in '~') t="$HOME" ;; '~/'*) t="${HOME%/}/${t#\~/}" ;; *) cwd_unknown=1; return ;; esac; fi
  if is_abs "$t"; then newd="$t"
  else
    [ "$cdpath" = 1 ] && { cwd_unknown=1; return; }
    while IFS= read -r c; do [ -n "$c" ] && newd="${newd}${newd:+$NL}${c%/}/${t}"; done <<<"$cwds"
  fi
  pend="$newd"; pend_set=1
}
# ---- compound commands and case statements (S3 R1, AM2, AM3, AM5 H2) ---------------------
# bash_scan keeps one frame stack (its locals FK FS FPN FFN FNM FSV). FK = { ( if loop case sub;
# FS = case state: W after `case WORD` (a newline, then `in`), P at a pattern-list start (esac
# closes), A after a leading "(", B in an arm body; FPN = data verbs printed inside the frame:
# they reach the compound's stdout, so they are PENDING until it closes and are then charged
# to the statement holding the closer (`}` fi done esac; the next statement for ")"), which
# goes through the normal pipeline accounting; FFN = command words called inside the frame;
# FNM = the function a body frame defines (its pending goes to FN_P, not to the closer);
# FSV = the pipeline state a substitution frame saved. Case patterns and the case word are
# data (counted at once, never pending); substitutions in them run in their own frame (AM2).
# Anything malformed sets case_bad: denied at the end if a verb is visible (fail closed).
cs_push() { FK+=("$1"); FS+=("${2:-}"); FPN+=(0); FFN+=(""); FNM+=("${3:-}"); FSV+=("${4:-}"); }
cs_top() { CT=$(( ${#FK[@]} - 1 )); }
cs_drop() { cs_top; unset "FK[$CT]" "FS[$CT]" "FPN[$CT]" "FFN[$CT]" "FNM[$CT]" "FSV[$CT]"; }
cs_pop() {
  cs_top
  local f="${FNM[$CT]}"
  if [ -n "$f" ]; then FN_P[$f]=$(( ${FN_P[$f]:-0} + FPN[CT] )); FN_R[$f]="${FN_R[$f]:-} ${FFN[$CT]}"
  else carry=$(( carry + FPN[CT] )); carryfn="${carryfn} ${FFN[$CT]}"; fi
  cs_drop
}
cs_open() { cs_push "$1" "" "$fn_next"; fn_next=""; }
cs_close() {   # cs_close <kind>: a closer in command position pops only a matching frame
  cs_top
  if [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = "$1" ]; then cs_pop; return 0; fi
  if [ "$1" = case ] || { [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = case ]; }; then case_bad=1; fi
  return 1
}
cs_kw() { [ "${SF[$1]:4:1}" = 0 ] && [ "${SF[$1]:1:1}" = 0 ]; }   # word <i> is unquoted and literal
# acc_to <verbs> <names>: data of a finished statement or pipeline: pending in the innermost
# compound, else (no compound, or a substitution: its output is a word) accounted. A
# substitution frame's FPN counts the data verbs of its output (AM5b).
acc_to() {
  cs_top
  if [ "$CT" -ge 0 ]; then FFN[CT]="${FFN[$CT]} $2"; FPN[CT]=$(( FPN[CT] + $1 )); [ "${FK[$CT]}" = sub ] || return 0; fi
  ACC=$((ACC + $1))
}
# sub_out <verbs>: data verbs that reach the output of the innermost substitution (AM5b).
sub_out() {
  local k
  for ((k=${#FK[@]}-1; k>=0; k--)); do [ "${FK[$k]}" = sub ] && { FPN[k]=$(( FPN[k] + $1 )); return 0; }; done
  return 0
}
# ps_code <i> <name>: SV[i] is an interpreter; the process substitutions it reads as its
# program (AM5b: an operand, or stdin when no script file is named) are marked in PSC, so
# their output is judged when they close. Shells, source, cmd, powershell, eval: denied on any
# visible verb already; xargs / parallel: their input is arguments of a judged command.
ps_code() {
  local i="$1" c="$2" e g k
  case "$c" in bash|sh|zsh|dash|ksh|ash|mksh|yash|fish|source|.|cmd|powershell|pwsh|eval|xargs|parallel) return 0 ;; esac
  for e in $PSW; do   # <word index>:<id>
    k="${e%%:*}"; [ "$k" -gt "$i" ] && PSC[${e#*:}]="$c"
  done
  [ -n "$PSIN" ] || return 0
  case "$c" in
    python|python2|python3|py|pypy|node|nodejs|deno|bun|perl|ruby|php|lua|tclsh|osascript|rscript)
      # a literal script file named first: stdin is that script's input
      k=$((i+1))
      if [ "$k" -lt "${#SV[@]}" ] && [ "${SF[$k]:1:3}" = 000 ] && [[ ${SV[$k]} != -* ]] && [[ " $PSW " != *" $k:"* ]]; then return 0; fi ;;
  esac
  for g in $PSIN; do PSC[$g]="$c"; done
}
cs_words() {   # cs_words <from> <to>: the case word and patterns: data
  local k w t=""
  for ((k=$1; k<=$2 && k<${#SV[@]}; k++)); do
    w="${SV[$k]}"
    while [[ $w =~ \$\{([A-Za-z_][A-Za-z0-9_]*):?= ]]; do asg_bad "${BASH_REMATCH[1]}"; w="${w/"${BASH_REMATCH[0]}"/}"; done
    if [ "${SF[$k]:2:1}" = 1 ] || [ "${SF[$k]:3:1}" = 1 ]; then pattern_cmd_word "${SV[$k]}" && case_glob=1; fi
    t="${t} ${SC[$k]}"
  done
  vcount "$t"; ACC=$((ACC + VC))
}
cs_psep() {   # cs_psep <1 if pattern words came before it>: the separator in a pattern list
  cs_top
  case "$kind" in
    ')') if [ "$1" = 1 ]; then FS[CT]=B; else case_bad=1; fi ;;
    '|') if [ "$1" = 1 ]; then FS[CT]=P; else case_bad=1; fi ;;
    '(') if [ "$1" = 0 ] && [ "${FS[$CT]}" = P ]; then FS[CT]=A; else case_bad=1; fi ;;
    ';') [ "$1" = 0 ] || case_bad=1 ;;
    *) case_bad=1 ;;
  esac
}
cs_header() {   # cs_header <index of case>: returns 0 when the statement was a case header
  local k="$1" n=${#SV[@]}
  if [ $((k+2)) -lt "$n" ] && [ "${SV[$((k+2))]}" = in ] && cs_kw $((k+2)); then
    cs_push case P; cs_words $((k+1)) $((n-1)); cs_psep $(( n > k+3 )); return 0
  fi
  if [ $((k+2)) -eq "$n" ] && [ "$kind" = ";" ]; then cs_push case W; cs_words $((k+1)) $((k+1)); return 0; fi
  case_bad=1; return 1
}
cs_pattern() {   # the top frame is a case in state W, P or A: returns 0 when consumed as patterns
  local n=${#SV[@]}
  if [ "${FS[$CT]}" = W ]; then
    if [ "$n" = 0 ]; then [ "$kind" = ";" ] || case_bad=1; return 0; fi
    if [ "${SV[0]}" = in ] && cs_kw 0; then FS[CT]=P; cs_words 1 $((n-1)); cs_psep $(( n > 1 )); return 0; fi
    case_bad=1; FS[CT]=B; return 1
  fi
  if [ "${FS[$CT]}" = P ] && [ "$n" -gt 0 ] && [ "${SV[0]}" = esac ] && cs_kw 0; then cs_pop; return 1; fi
  cs_words 0 $((n-1)); cs_psep $(( n > 0 )); return 0
}
cs_lead() {   # leading reserved words of a statement: open/close frames; returns 0 for a case header
  local k=0 n=${#SV[@]} w
  [ "$n" -gt 0 ] || return 1
  fn_next="$fn_hdr"; fn_hdr=""
  while [ "$k" -lt "$n" ]; do
    cs_kw "$k" || break
    w="${SV[$k]}"
    case "$w" in
      '{') cs_open '{' ;;
      'if') cs_open if ;;
      'while'|'until') cs_open loop ;;
      'for'|'select') cs_open loop; fn_next=""; return 1 ;;
      '}') cs_close '{' ;;
      'fi') cs_close if ;;
      'done') cs_close loop ;;
      'esac') cs_close case ;;
      'then'|'do'|'else'|'elif'|'!'|'coproc') ;;
      'case') fn_next=""; cs_header "$k"; return $? ;;
      'function')
        fnhead=1
        if [ $((k+2)) -lt "$n" ] && [ "${SV[$((k+2))]}" = '{' ] && cs_kw $((k+2)); then fn_next="${SV[$((k+1))]}"; k=$((k+2)); continue; fi
        if [ $((k+2)) -eq "$n" ]; then
          if [ "$kind" = "(" ]; then fn_paren="${SV[$((k+1))]}"; elif [ "$kind" = ";" ]; then fn_hdr="${SV[$((k+1))]}"; fi
        fi
        fn_next=""; return 1 ;;
      *) break ;;
    esac
    fn_next=""; k=$((k+1))
  done
  fn_next=""
  # name(): a function definition; its "(" opens no subshell
  if [ "$kind" = "(" ] && [ -z "$fn_paren" ] && [ $((k+1)) -eq "$n" ] && cs_kw "$k" && [ "${SV[$k]}" != '[[' ]; then fn_paren="${SV[$k]}"; fnhead=1; fi
  return 1
}
cs_sub_open() {
  cs_push sub "" "" "${in_pipe}${US}${pid}${US}${pipe_acc}${US}${pipe_bad}${US}${pipe_cons}${US}${pipe_fn}${US}${carry}${US}${carryfn}"
  in_pipe=0; pipe_acc=0; pipe_bad=0; pipe_cons=""; pipe_fn=""; carry=0; carryfn=""
}
cs_sub_close() {   # frames left open inside the substitution are dropped (fail closed)
  local names out g
  cs_top
  while [ "$CT" -ge 0 ] && [ "${FK[$CT]}" != sub ]; do [ "${FK[$CT]}" = case ] && case_bad=1; cs_drop; cs_top; done
  fn_paren=""; fn_hdr=""
  [ "$CT" -ge 0 ] || { case_bad=1; return 0; }
  ACC=$((ACC + carry)); names="${FFN[$CT]} ${carryfn}"; out=$(( FPN[CT] + carry )); g="${FS[$CT]}"
  IFS="$US" read -r in_pipe pid pipe_acc pipe_bad pipe_cons pipe_fn carry carryfn <<<"${FSV[$CT]}"
  cs_drop
  # AM5b: a process substitution an interpreter reads as its program: its output is code.
  if [ -n "$g" ] && [ -n "${PSC[$g]:-}" ]; then
    [ "$out" -gt 0 ] && deny_add "${PSC[$g]} <(…) in: ${src:0:100}" "pipe-interp (output of a process substitution is run by an interpreter)"
    BADFN="${BADFN} ${names}"
  fi
  # what it printed becomes part of the enclosing substitution's output (fail closed)
  [ "$out" -gt 0 ] && sub_out "$out"
  # names called inside it feed the pipeline the containing command is a stage of
  if [ "$in_pipe" = 1 ]; then pipe_fn="${pipe_fn} ${names}"; else acc_to 0 "$names"; fi
}
# fn_settle (after the whole command): a function's pending data is charged only to a pipeline
# into an interpreter whose producer stage calls it (directly, inside a compound or
# substitution of that stage, or through another function); a dynamic command word in such a
# stage while any function holds data denies. Everything else is released to ACC.
fn_settle() {
  local -a todo=() more=(); local n seen=" " any=0 i=0
  for n in "${!FN_P[@]}"; do [ "${FN_P[$n]}" -gt 0 ] && any=1; done
  if [ "$any" = 1 ]; then
    read -ra todo <<<"$BADFN"
    while [ "$i" -lt "${#todo[@]}" ]; do
      n="${todo[$i]}"; i=$((i+1))
      case "$seen" in *" $n "*) continue ;; esac; seen="${seen}${n} "
      if [ "$n" = '$' ]; then deny_add "<dynamic command> | <interpreter>" "pipe-interp (a command word that cannot be resolved feeds an interpreter while a function holds code)"; continue; fi
      [ "${FN_P[$n]:-0}" -gt 0 ] && deny_add "$n | <interpreter>" "pipe-interp (output of function $n is piped into an interpreter that runs it)"
      if [ -n "${FN_R[$n]:-}" ]; then read -ra more <<<"${FN_R[$n]}"; todo+=("${more[@]}"); fi
    done
  fi
  for n in "${!FN_P[@]}"; do ACC=$((ACC + FN_P[$n])); done
}
# bash_scan <command> <nested 0|1>
bash_scan() {
  local src="$1" nested="$2" toks line kind rmode="" pend="" pend_set=0 tok_ok=0
  local -a SV=() SF=() SC=() cstack=() HQ=() FK=() FS=() FPN=() FFN=() FNM=() FSV=()
  local hs="" cmd_hd=0 in_pipe=0 pid=0 pidn=0 pipe_acc=0 pipe_bad=0 pipe_cons="" pipe_fn="" pbad=" " ent body rest redir="" v
  local CT=-1 carry=0 carryfn="" fn_hdr="" fn_paren="" fn_next="" fnhead=0 case_bad=0 case_glob=0 consumed nosep subend US=$'\x1f' CMD_FN
  local PSW="" PSIN="" pnext="" hraw; local -A PSC=()   # process substitutions (AM5b)
  [ "$nested" = 1 ] && firstcmd=0
  toks="$(printf '%s' "$src" | awk "$TOKZ_AWK" 2>/dev/null)"
  while IFS= read -r line; do
    case "$line" in
      W*)
        rest="${line#*"$TAB"}"
        if [ -n "$pnext" ]; then   # the word holds process substitutions: operand or stdin
          case "$rmode" in
            '') for v in $pnext; do PSW="${PSW} ${#SV[@]}:${v}"; done ;;
            '<'|'<>') PSIN="${PSIN} ${pnext}" ;;
          esac
          pnext=""
        fi
        case "$rmode" in
          '') SF+=("${line%%"$TAB"*}"); SV+=("${rest%"$TAB"*}"); SC+=("${rest##*"$TAB"}") ;;
          '<<<') hs="${hs} ${rest##*"$TAB"}" ;;      # here-string: data for this command's stdin
          *) acc "${rest##*"$TAB"}"                 # a redirection target / here-doc delimiter
             case "$rmode" in *">"*) v="${rest%"$TAB"*}"; redir="${redir} ${v}" ;; esac ;;
        esac
        rmode="" ;;
      P*) pnext="${line#*"$TAB"}" ;;
      Q*) cs_top; [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = sub ] && FS[CT]="${line#*"$TAB"}" ;;
      R*) rmode="${line#*"$TAB"}"; case "$rmode" in '<<'|'<<-') cmd_hd=$((cmd_hd+1)) ;; esac ;;
      K*) acc "${line#*"$TAB"}" ;;                   # a comment
      H*) body="${line#*"$TAB"}"; hraw="${body#*"$TAB"}"; body="${body%%"$TAB"*}"
          ent="${HQ[0]:-0:0}"; HQ=("${HQ[@]:1}")
          # A here-document is data unless an interpreter reads it (or a pipeline feeds one);
          # python reading it as its program: only its inert tokens are data (AM1).
          case "$ent" in
            1p:*) py_hd "$hraw" ;;
            1:*) ;;
            *) case "$pbad" in *" ${ent#*:} "*) ;; *) acc "$body"; [ "$VC" -gt 0 ] && sub_out "$VC" ;; esac ;;
          esac ;;
      E) tok_ok=1 ;;
      X*) verb_visible && deny_add "${src:0:80}" "unresolvable (case inside a substitution could not be parsed)" ;;
      S*) kind="${line#*"$TAB"}"; rmode=""
          # Hard caps: too many simple commands, or out of time: deny, stop analysing.
          NCMD=$((NCMD+1))
          if [ "$NCMD" -gt 1000 ]; then
            [ "$STOP" = 1 ] || deny_add "(more than 1000 commands)" "too-many-targets"; STOP=1; break
          fi
          if [ "$SECONDS" -ge "$TBUDGET" ]; then over_budget; break; fi
          # A substitution's statements come between S $( and S $): their own context (AM2).
          subend=0; nosep=0; fnhead=0
          case "$kind" in
            '$(') if [ "${#SV[@]}" = 0 ]; then cs_sub_open; continue; fi; kind=";"; subend=2 ;;
            '$)') kind=";"; subend=1 ;;
          esac
          # `name()`: the ")" right after the name closes nothing; anything else after
          # "name(" means that "(" opened a subshell after all.
          if [ -n "$fn_paren" ]; then
            if [ "$kind" = ")" ] && [ "${#SV[@]}" = 0 ]; then fn_hdr="$fn_paren"; nosep=1; else cs_push '('; fi
            fn_paren=""
          fi
          cs_top
          if [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = case ] && [ "${FS[$CT]}" != B ]; then
            if cs_pattern; then consumed=1; else consumed=0; fi
          elif cs_lead; then consumed=1; else consumed=0; fi
          if [ "$consumed" = 1 ]; then
            # case word / patterns: data, already counted; no pipeline (| is alternation)
            redir=""; hs=""
            while [ "$cmd_hd" -gt 0 ]; do HQ+=("1:0"); cmd_hd=$((cmd_hd-1)); case_bad=1; done
          else
          sc_process
          CMD_INERT=$((CMD_INERT + carry)); CMD_FN="$carryfn"; carry=0; carryfn=""
          [ "$CMD_DYN" = 1 ] && CMD_FN="${CMD_FN} \$"
          [ -n "$CMD_WORD" ] && [ "$fnhead" = 0 ] && CMD_FN="${CMD_FN} ${CMD_WORD}"
          # Output written into a script or a shell start-up file is code, not data.
          if [ -n "$redir" ] && [[ $redir =~ $SCRIPT_RE ]]; then CMD_INERT=0; fi; redir=""
          if [ -n "$hs" ] && [ "$CMD_INTERP" = 0 ]; then vcount "$hs"; CMD_INERT=$((CMD_INERT + VC)); fi
          hs=""
          # Pipelines: what a command holds as data counts only if nothing later in the
          # pipeline executes its input (`echo "rm f" | sh`).
          if [ "$kind" = "|" ] || [ "$in_pipe" = 1 ]; then
            if [ "$in_pipe" = 0 ]; then pidn=$((pidn+1)); pid="$pidn"; pipe_acc=0; pipe_bad=0; pipe_cons=""; pipe_fn=""
            elif [ "$CMD_INTERP" = 1 ]; then pipe_bad=1; pipe_cons="${CMD_WORD:-$pipe_cons}"; fi
            pipe_acc=$((pipe_acc + CMD_INERT)); pipe_fn="${pipe_fn} ${CMD_FN}"
            while [ "$cmd_hd" -gt 0 ]; do HQ+=("${CMD_INTERP}${CMD_PYHD}:${pid}"); cmd_hd=$((cmd_hd-1)); done
            if [ "$kind" = "|" ]; then in_pipe=1
            else
              if [ "$pipe_bad" = 0 ]; then acc_to "$pipe_acc" "$pipe_fn"
              else
                pbad="${pbad}${pid} "; BADFN="${BADFN} ${pipe_fn}"
                [ "$pipe_acc" -gt 0 ] && deny_add "${pipe_cons:-interpreter} <- ${src:0:100}" "pipe-interp (output piped into an interpreter that runs it)"
              fi
              in_pipe=0
            fi
          else
            acc_to "$CMD_INERT" "$CMD_FN"
            while [ "$cmd_hd" -gt 0 ]; do HQ+=("${CMD_INTERP}${CMD_PYHD}:0"); cmd_hd=$((cmd_hd-1)); done
          fi
          if [ "$pend_set" = 1 ]; then
            if [ "$kind" = "&&" ]; then cwds="$pend"; else cwds="${cwds}${NL}${pend}"; fi
            pend=""; pend_set=0
          fi
          # Frames opened / closed by the separator.
          if [ "$nosep" = 0 ]; then
            case "$kind" in
              "(") if [ -z "$fn_paren" ]; then fn_next="$fn_hdr"; fn_hdr=""; [ "${#SV[@]}" = 0 ] || fn_next=""; cs_open '('; fi ;;
              ")") cs_top
                   if [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = '(' ]; then cs_pop
                   elif [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = case ]; then case_bad=1; fi ;;
              ";;") cs_top
                   if [ "$CT" -ge 0 ] && [ "${FK[$CT]}" = case ] && [ "${FS[$CT]}" = B ]; then FS[CT]=P; else case_bad=1; fi ;;
            esac
          fi
          case "$kind" in
            "(") cstack+=("$cwds") ;;
            ")") if [ "${#cstack[@]}" -gt 0 ]; then cwds="${cwds}${NL}${cstack[$((${#cstack[@]}-1))]}"; unset "cstack[$((${#cstack[@]}-1))]"; fi ;;
          esac
          fi
          # Too many possible directories (cd x; cd y; … repeated): stop following.
          [ "${#cwds}" -gt 2000 ] && { cwd_unknown=1; cwds="$cwd"; }
          SV=(); SF=(); SC=(); PSW=""; PSIN=""
          case "$subend" in 1) cs_sub_close ;; 2) cs_sub_open ;; esac ;;
    esac
  done <<<"$toks"
  sc_process; ACC=$((ACC + CMD_INERT + carry))
  if [ "$pend_set" = 1 ]; then cwds="${cwds}${NL}${pend}"; fi
  # Frames still open at the end: their pending data is dropped (the backstop denies it).
  cs_top
  while [ "$CT" -ge 0 ]; do [ "${FK[$CT]}" = case ] && case_bad=1; cs_drop; cs_top; done
  if [ "$case_bad" = 1 ] && { verb_visible || [ "$case_glob" = 1 ]; }; then
    deny_add "case: ${src:0:100}" "unresolvable (case statement could not be parsed)"
  fi
  # No end marker: awk is missing or broke. Fail closed.
  [ "$tok_ok" = 1 ] || deny_add "${src:0:80}" "unresolvable (command tokenizer unavailable)"
}

# ================================================================== main
# Too large, or no awk: already denied above; nothing more to analyse.
if [ "$LARGE" = 1 ] || [ "$AWK_BAD" = 1 ]; then finish; fi
if [ "$tool" = "PowerShell" ]; then
  ps_scan "$cmd" "$cwd" 0
else
  cwds="$cwd"; cwd_unknown=0; cmd_unknown=0; cdpath=0; firstcmd=1
  GW=(); GFL=()
  bash_scan "$cmd" 0
  fn_settle
fi
# Backstop: a delete verb the scan neither followed nor recognised as data.
if [ "$ACC" -lt "$NRAW" ]; then
  deny_add "$((NRAW - ACC)) delete verb(s) in: ${cmd:0:120}" "unresolvable (a delete verb the guard could not follow)"
fi
finish
# ======================= end of the analysis child =======================
) </dev/null >&3 2>&4 3>&- 4>&- 5>&- &
DG_CPID=$!
set +m
exec 3>&- 4>&-
wait "$DG_CPID"; DG_RC=$?
trap '' ALRM          # finished in time: a late ALRM must not add a second answer
DG_CPID=""
exec 5>&-             # end of the watchdog's pipe: it exits now
trap 'dg_rmfiles; exit 143' TERM HUP INT
if [ -n "$DG_OUT" ]; then
  # Relay the child's answer (read builtins: no fork). The child's exit code is the verdict.
  DG_X=""; IFS= read -r -d '' DG_X <"$DG_OUT"; [ -z "$DG_X" ] || printf '%s' "$DG_X"
  DG_X=""; IFS= read -r -d '' DG_X <"$DG_ERR"; [ -z "$DG_X" ] || printf '%s' "$DG_X" >&2
  dg_rmfiles
fi
exit "$DG_RC"
