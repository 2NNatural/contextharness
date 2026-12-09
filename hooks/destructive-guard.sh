#!/usr/bin/env bash
# destructive-guard.sh — PreToolUse hook (Bash, PowerShell): a small ACCIDENT TRIPWIRE, not a security boundary.
# It reads the command text the plain way: split on ; & && || | and newlines, quotes stripped, first word of
# each segment (after VAR=val / sudo / command / builtin / env / cmd /c). It does NOT catch disguised
# commands (r''m, $'\x72m', aliases, eval, bash -c / powershell -c strings, xargs, scripts, python os.remove).
# JUDGES  Bash: rm rmdir unlink shred; mv (only an existing destination that would be overwritten); git clean -f
#         (unless cwd is a scratch root); git rm (--cached is fine); find ... -delete / -exec rm.
#         PowerShell/cmd (case-insensitive): Remove-Item rm del erase ri rd rmdir; Move-Item move mv mi.
# A target is SAFE when it does not exist, is strictly below a scratch root (/tmp, $TMPDIR, $TMP, $TEMP,
# $HARNESS_SCRATCHPAD_DIR, this session's <temp>/claude/*/<session>/scratchpad), is git-ignored, is git-tracked
# and unmodified (a directory: nothing untracked/modified under it), or is in the session ledger (a file Claude
# created this session, unchanged since; written by journal.sh). Anything else, or a target that cannot be
# resolved (glob, $var, $(...), backticks), is flagged.
# CONTRACT stdin JSON .tool_name .cwd .session_id .agent_id .agent_type .tool_input.command. Allow: exit 0, no
# output. Flag: main thread -> stdout permissionDecision "ask"; subagent or HARNESS_GUARD_NO_ASK=1 -> "deny" JSON
# + systemMessage on stdout, same text on stderr, exit 2. An internal error is an ask (main) / deny (subagent).
# OVERRIDES (operator): HARNESS_ALLOW_DESTRUCTIVE=1 in the hook's environment, or as a leading assignment of one
# command (not honored for a subagent). HARNESS_GUARD_SCOPE=subagent: the main thread is not judged.
set -u
PFX="harness destructive-guard: "; NL=$'\n'; agent=""
HOOKDIR="${BASH_SOURCE[0]}"; case "$HOOKDIR" in */*) HOOKDIR="${HOOKDIR%/*}" ;; *) HOOKDIR=. ;; esac
IFS= read -r -d "" payload || :   # builtin: no fork
[ -n "$payload" ] || exit 0
[ "${HARNESS_ALLOW_DESTRUCTIVE:-}" = 1 ] && exit 0
re='"agent_(id|type)"[[:space:]]*:[[:space:]]*"[^"]'; [[ $payload =~ $re ]] && agent=guess
# verdict <text>: ask on the main thread, deny (exit 2) for a subagent or HARNESS_GUARD_NO_ASK=1.
verdict() {
  local r="${PFX}$1" j
  j="${r//\\/\\\\}"; j="${j//\"/\\\"}"; j="${j//[[:cntrl:]]/ }"
  if [ -z "$agent" ] && [ "${HARNESS_GUARD_NO_ASK:-}" != 1 ]; then
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' "$j"; exit 0
  fi
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"%s"}\n' "$j" "$j"
  printf '%s\n' "$r" >&2; exit 2
}
trap 'rc=$?; [ "$rc" = 0 ] || [ "$rc" = 2 ] || verdict "internal error (exit $rc): could not judge this command. Retry once; if it persists tell the operator."' EXIT
# Fast allow (no jq, no fork): the raw payload names no deleting/moving verb at all.
shopt -s nocasematch
pf="${payload//\\n/ }"; pf="${pf//\\t/ }"; pf="${pf//\\r/ }"
V='(^|[^[:alnum:]_.-])(rm|rmdir|unlink|shred|del|erase|ri|rd|mv|move|mi|remove-item|move-item)(\.exe)?([^[:alnum:]_-]|$)'
G='git[^;&|]*[[:space:]](clean|rm)([^[:alnum:]_-]|$)'
F='find[^;&|]*[[:space:]](-delete|-exec|-execdir|-ok|-okdir)([^[:alnum:]_-]|$)'
[[ $pf =~ $V ]] || [[ $pf =~ $G ]] || [[ $pf =~ $F ]] || exit 0
shopt -u nocasematch
vars="$(jq -j '([(.tool_name // ""), (.cwd // ""), (.session_id // ""),
          (((.agent_id // "") + (.agent_type // "")) | tostring)] | map(gsub("[\u001f\n\r]"; " ")) | join("\u001f")),
          "\n", (.tool_input.command // "" | tostring)' <<<"$payload" 2>/dev/null)" || verdict "internal error: unreadable payload, could not judge this command."
hdr="${vars%%$'\n'*}"; hdr="${hdr%$'\r'}"; cmd="${vars#*$'\n'}"; cmd="${cmd//$'\r'/}"
IFS=$'\x1f' read -r tool cwd sid agent <<<"$hdr"
case "$tool" in Bash|PowerShell) ;; *) exit 0 ;; esac
[ -n "$cmd" ] || exit 0
[ -n "$cwd" ] || cwd="$PWD"
[ "${HARNESS_GUARD_SCOPE:-all}" = subagent ] && [ -z "$agent" ] && exit 0
LCW=0; case "${OSTYPE:-}" in msys*|cygwin*|win32*) LCW=1 ;; esac
# norm <path> <cwd> -> NP: absolute, "/" separators, C:\x and /cygdrive/c/x as /c/x, "." and ".." folded,
# lower-cased on Windows. Pure bash (no fork). rc 1 for a variable / substitution.
norm() {
  local p="${1//\\//}" c="${2//\\//}" x; local -a out=()
  case "$p" in *'$'*|*'`'*) return 1 ;; esac
  [ "$p" = '~' ] || [ "${p:0:2}" = '~/' ] && p="${HOME//\\//}${p#\~}"
  if [ "$LCW" = 1 ]; then
    [[ $p == /cygdrive/* ]] && p="/${p#/cygdrive/}"
    [[ $p =~ ^([A-Za-z]):(/.*)?$ ]] && p="/${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    [[ $c =~ ^([A-Za-z]):(/.*)?$ ]] && c="/${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  fi
  [[ $p == /* ]] || p="$c/$p"
  local IFS=/; set -f
  for x in $p; do case "$x" in ''|.) ;; ..) [ "${#out[@]}" -gt 0 ] && unset "out[$((${#out[@]} - 1))]" ;; *) out+=("$x") ;; esac; done
  set +f; NP="/${out[*]:-}"; [ "$LCW" = 1 ] && NP="${NP,,}"
  return 0
}
norm "$cwd" / && cwd="$NP"
sidl="$sid"; [ "$LCW" = 1 ] && sidl="${sid,,}"; case "$sidl" in *[!A-Za-z0-9._-]*) sidl="" ;; esac
# Scratch roots (normalised); never "/", a bare drive or $HOME.
ROOTS=(); norm "${HOME:-/nonexistent}" / && homen="$NP" || homen=""
for b in /tmp /private/tmp /var/folders /private/var/folders "${TMPDIR:-}" "${TMP:-}" "${TEMP:-}" "${HARNESS_SCRATCHPAD_DIR:-}"; do
  [ -n "$b" ] && norm "$b" / || continue
  case "$NP" in /|/?) continue ;; esac
  [ "$NP" = "$homen" ] || ROOTS+=("$NP")
done
# is_scratch <normalised path>: strictly below a root. Below <root>/claude only this session's scratchpad counts.
is_scratch() {
  local r
  for r in "${ROOTS[@]}"; do
    [[ $1 == "$r"/?* ]] || continue
    if [[ $1 == "$r"/claude || $1 == "$r"/claude/* ]]; then
      [ -n "$sidl" ] && [[ $1 =~ ^"$r"/claude/[^/]+/"$sidl"/scratchpad/. ]] && return 0
      continue
    fi
    return 0
  done
  return 1
}
FLAGS=(); TP=(); TD=()
# add_t1 <verb> <word>: record a target (normalised path + display text), or flag it at once when unresolvable.
add_t1() {
  local g
  [ -n "$2" ] || return 0
  case "$2" in *'$'*|*'`'*|*'('*|*')'*) FLAGS+=("$1 $2 (cannot be resolved: variable or substitution)"); return 0 ;; esac
  if [[ $2 == *[*?[]* ]]; then   # a glob is judged by its literal directory: fine below a scratch root
    g="${2//\\//}"; g="${g%%[*?[]*}"
    case "$g" in */*) g="${g%/*}"; g="${g:-/}" ;; *) g="." ;; esac
    norm "$g" "$cwd" && is_scratch "$NP/_" && return 0
    FLAGS+=("$1 $2 (wildcard that cannot be resolved)"); return 0
  fi
  norm "$2" "$cwd" || { FLAGS+=("$1 $2 (cannot be resolved)"); return 0; }
  TP+=("$NP"); TD+=("$1 $2")
}
add_t() {   # PowerShell takes comma lists
  local p; local -a parts
  if [ "$tool" = PowerShell ] && [[ $2 == *,* ]]; then IFS=, read -ra parts <<<"$2"; for p in "${parts[@]}"; do add_t1 "$1" "$p"; done
  else add_t1 "$1" "$2"; fi
}
do_rm() {
  local x lx skip=0 end=0 cmdopt=0
  case "$v" in del|erase|rd|rmdir) cmdopt=1 ;; esac
  for x; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    lx="${x,,}"
    if [ "$end" = 0 ]; then
      case "$lx" in
        --) end=1; continue ;;
        -include|-exclude|-filter|-depth|-credential|-stream) skip=1; continue ;;
        -*) continue ;;
        /[a-z?]|/[a-z]:*) [ "$cmdopt" = 1 ] && continue ;;
      esac
    fi
    add_t "$v" "$x"
  done
}
do_mv() {
  local x lx skip=0 dst="" end=0 s; local -a w=()
  for x; do
    if [ "$skip" = 1 ]; then skip=0; dst="$x"; continue; fi
    lx="${x,,}"
    if [ "$end" = 0 ]; then
      case "$lx" in
        --) end=1; continue ;;
        -n|--no-clobber) return 0 ;;
        -t|-destination) skip=1; continue ;;
        --target-directory=*) dst="${x#*=}"; continue ;;
        -*) continue ;;
      esac
    fi
    w+=("$x")
  done
  if [ -z "$dst" ]; then
    [ "${#w[@]}" -ge 2 ] || return 0
    dst="${w[$((${#w[@]} - 1))]}"; unset "w[$((${#w[@]} - 1))]"
  fi
  [ "${#w[@]}" -ge 1 ] || return 0
  case "$dst" in *'$'*|*'`'*|*[*?[]*) add_t1 "$v" "$dst"; return 0 ;; esac
  norm "$dst" "$cwd" || return 0
  if [ -d "$NP" ]; then   # moving into a directory: each name may overwrite
    for s in "${w[@]}"; do
      case "$s" in *'$'*|*'`'*|*[*?[]*) add_t1 "$v" "$dst"; continue ;; esac
      s="${s//\\//}"; s="${s%/}"; add_t1 "$v" "${dst%/}/${s##*/}"
    done
  else add_t1 "$v" "$dst"; fi
}
do_git() {
  local x sub="" f=0 n=0 end=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -C) shift; norm "${1:-.}" "$cwd" && cwd="$NP" ;;
      -c|--git-dir|--work-tree|--namespace|--exec-path) shift ;;
      -*) ;;
      *) sub="$1"; shift; break ;;
    esac
    shift
  done
  case "$sub" in
    clean)
      for x; do case "$x" in --force) f=1 ;; --dry-run) n=1 ;; --*) ;; -*) [[ $x == *f* ]] && f=1; [[ $x == *n* ]] && n=1 ;; esac; done
      [ "$f" = 1 ] && [ "$n" = 0 ] && ! is_scratch "$cwd/_" && FLAGS+=("git clean -f (deletes untracked files for good)") ;;
    rm)
      for x; do
        if [ "$end" = 0 ]; then case "$x" in --) end=1; continue ;; --cached|-n|--dry-run) return 0 ;; -*) continue ;; esac; fi
        add_t "git rm" "$x"
      done ;;
  esac
  return 0
}
do_find() {
  local x x2 prev="" hit=0 inexpr=0; local -a paths=()
  for x; do
    if [ "$inexpr" = 0 ]; then
      case "$x" in -H|-L|-P) continue ;; -*|'('|'!') inexpr=1 ;; *) paths+=("$x"); continue ;; esac
    fi
    [ "$x" = -delete ] && hit=1
    case "$prev" in -exec|-execdir|-ok|-okdir) x2="${x,,}"; x2="${x2##*/}"; case "$x2" in rm|rmdir|unlink|shred) hit=1 ;; esac ;; esac
    prev="$x"
  done
  [ "$hit" = 1 ] || return 0
  [ "${#paths[@]}" -gt 0 ] || paths=(.)
  for x in "${paths[@]}"; do add_t1 find "$x"; done
}
# judge_seg: the words of one command segment are in seg[].
judge_seg() {
  local n=${#seg[@]} i=0 w lw wrap=0 c0="$cwd" x
  [ "$n" -gt 0 ] || return 0
  while [ "$i" -lt "$n" ]; do
    w="${seg[i]}"; w="${w#\(}"; lw="${w,,}"
    case "$lw" in
      harness_allow_destructive=1) [ -n "$agent" ] || return 0 ;;
      [a-z_]*=*) ;;
      sudo|command|builtin|env|cmd|cmd.exe|then|do|else|elif|if|while|time|nohup|exec|'!'|'{'|'') wrap=1 ;;
      /c|/k|/q|-*) [ "$wrap" = 1 ] || break ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$n" ] || return 0
  w="${seg[i]}"; w="${w#\(}"; v="${w,,}"; v="${v##*/}"; v="${v##*\\}"; v="${v%.exe}"
  set -- "${seg[@]:i+1}"
  case " ${*,,} " in *" -whatif "*) return 0 ;; esac
  case "$v" in
    rm|rmdir|unlink|shred|del|erase|ri|rd|remove-item) do_rm "$@" ;;
    mv|move|mi|move-item) do_mv "$@" ;;
    git) do_git "$@"; cwd="$c0" ;;
    find) do_find "$@" ;;
    cd|chdir|pushd|set-location|sl) for x; do case "$x" in -*) ;; *) norm "$x" "$cwd" && [ -d "$NP" ] && cwd="$NP"; break ;; esac; done ;;
  esac
  return 0
}
# Tokenise: words (quoted strings kept whole) and separators (; & | newline); quotes are stripped from words.
WRE="^[[:blank:]]*(${NL}|[;&|]+|([^[:space:];&|\"']|\"[^\"]*\"|'[^']*')+)"
seg=(); hd=""; hdnext=0; ntok=0; rest="$cmd"
while [ -n "$rest" ] && [ $((ntok += 1)) -le 600 ]; do
  if [[ $rest =~ $WRE ]]; then tok="${BASH_REMATCH[1]}"; rest="${rest:${#BASH_REMATCH[0]}}"
  else [[ $rest =~ ^[[:space:]]*$ ]] && break; rest="${rest#?}"; continue; fi
  case "$tok" in
    "$NL"|[\;\&\|]*)
      judge_seg; seg=()
      if [ -n "$hd" ] && [ "$tok" = "$NL" ]; then   # skip a here-document body
        body="$NL$rest"; hd="$NL$hd$NL"
        if [[ $body == *"$hd"* ]]; then rest="${body#*"$hd"}"; else rest=""; fi
        hd=""
      fi ;;
    '#'*) if [[ $rest == *"$NL"* ]]; then rest="$NL${rest#*"$NL"}"; else rest=""; fi ;;   # a comment runs to end of line
    *)
      tok="${tok//\"/}"; tok="${tok//\'/}"
      if [ "$hdnext" = 1 ]; then hd="$tok"; hdnext=0
      elif [[ $tok == '<<'* && $tok != '<<<'* ]]; then hd="${tok#<<}"; hd="${hd#-}"; [ -n "$hd" ] || hdnext=1
      else seg+=("$tok"); fi ;;
  esac
done
judge_seg
# in_ledger <normalised path>: a file this session created and has not changed since (journal.sh ledger).
in_ledger() {
  local want s="${sid:-nosession}" L
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  s="${s//[^A-Za-z0-9._-]/_}"; L="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/harness/state/$s/created.jsonl"
  [ -s "$L" ] || return 1   # no ledger: do not pay for harness-lib.sh
  . "$HOOKDIR/harness-lib.sh" 2>/dev/null && h_canon "$1" "" || return 1
  want="$(jq -rR --arg f "$HC_RES" --arg s "$s" 'fromjson? | select(type == "object" and .f == $f and .sid == $s) | .h' "$L" 2>/dev/null | tail -n 1)"
  want="${want%$'\r'}"
  [ -n "$want" ] && [ "$(h_filehash "$HC_FS" 2>/dev/null)" = "$want" ]
}
# Decide the recorded targets: nonexistent, scratch, ledger, then git (one `git status` per repository).
gopt=(--literal-pathspecs); [ "$LCW" = 1 ] && gopt=(--icase-pathspecs)
GRT=(); gi=(); done_roots=""
for i in "${!TP[@]}"; do
  p="${TP[i]}"
  [ -e "$p" ] || [ -L "$p" ] || continue
  is_scratch "$p" && continue
  case "${p##*/}" in .env.example|.env.sample|.env.template|.env.dist|.env.defaults) ;;   # credential-named files are never safe, even git-ignored
    .env*|id_*|*.pem|*.p12|.netrc|.npmrc|.pypirc|credentials*|secret*|service-account*)
      . "$HOOKDIR/harness-lib.sh" 2>/dev/null && h_ere_str "$H_SECRET_RE" "/${p##*/}" && { FLAGS+=("${TD[i]} (credential-named file)"); continue; } ;; esac
  if [[ $p == */.git || $p == */.git/* ]] || { [ -d "$p" ] && [ -e "$p/.git" ]; }; then FLAGS+=("${TD[i]} (git repository data)"); continue; fi
  d="$p"; [ -d "$d" ] || d="${d%/*}"; root=""
  while [ -n "$d" ]; do [ -e "$d/.git" ] && { root="$d"; break; }; d="${d%/*}"; done
  if [ -n "$root" ]; then GRT[i]="$root"; gi+=("$i")
  elif ! in_ledger "$p"; then FLAGS+=("${TD[i]} (not in a git repository: no history to restore from)"); fi
done
for i in "${gi[@]+"${gi[@]}"}"; do
  rt="${GRT[i]}"; case "$NL$done_roots" in *"$NL$rt$NL"*) continue ;; esac
  done_roots="$done_roots$rt$NL"; specs=(); idxs=()
  for j in "${gi[@]}"; do [ "${GRT[j]}" = "$rt" ] && { idxs+=("$j"); specs+=("${TP[j]#"$rt"/}"); }; done
  ents=(); while IFS= read -r -d '' line; do ents+=("$line"); done \
    < <(git "${gopt[@]}" -C "$rt" status --porcelain -z -unormal -- "${specs[@]}" 2>/dev/null || printf '!ERR\0')
  for j in "${idxs[@]}"; do
    t1="${TP[j]#"$rt"/}"; [ -d "${TP[j]}" ] && t1="$t1/"; why=""
    for line in "${ents[@]+"${ents[@]}"}"; do
      [ "$line" = '!ERR' ] && { why="could not ask git"; break; }
      e="${line:3}"; [ "$LCW" = 1 ] && e="${e,,}"
      if { [[ $e == */ ]] && [[ $t1 == "$e"* ]]; } || [ "$t1" = "$e" ] || { [[ $t1 == */ ]] && [[ $e == "$t1"* ]]; }; then
        case "$line" in '??'*) why="untracked: git cannot restore it" ;; *) why="has uncommitted changes" ;; esac
        break
      fi
    done
    [ -z "$why" ] && continue
    [ "${why:0:9}" = untracked ] && in_ledger "${TP[j]}" && continue
    FLAGS+=("${TD[j]} ($why)")
  done
done
[ "${#FLAGS[@]}" -gt 0 ] || exit 0
msg="${FLAGS[0]}"; [ "${#FLAGS[@]}" -le 1 ] || msg="$msg (+$((${#FLAGS[@]} - 1)) more)"
verdict "${msg:0:300}. Not provably disposable. If it is intended: the operator can Allow it or set HARNESS_ALLOW_DESTRUCTIVE=1; an agent must ask the operator and not retry in another form."
