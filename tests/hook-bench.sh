#!/usr/bin/env bash
# hook-bench.sh — old-vs-new benchmark of the hook scripts, interleaved, plus spawn/fork counts and an
# adversarial regex lane. Read-only with respect to the repo; everything lives in this script's mktemp
# dir (and a throwaway git project under tests-output/, removed on exit).
#
#   tests/hook-bench.sh [--old-ref REF] [--old-dir DIR] [--new-hooks DIR] [-n N] [--no-spawn] [--no-adv]
#                       [--only LIST] [--keep]
#     --old-ref REF    old hooks from `git show REF:hooks/*` (default HEAD)
#     --old-dir DIR    old hooks from a directory (wins over --old-ref)
#     --new-hooks DIR  new hooks (default <repo>/hooks)
#     -n N             timed repetitions per payload and side (default 15)
#     --only LIST      comma list of payload names to run (default: all)
#     --no-spawn       skip the untimed spawn/fork counting pass;  --spawn-only: run only that pass
#     --no-adv         skip the adversarial lane
#
# Timed pass: for every payload the old chain and the new chain run alternately (ABAB, the starting side
# flips every repetition), each hook executed by path with `bash <dir>/<hook>.sh`, stdin from a payload
# file, wall time from EPOCHREALTIME (ms). Each side has its own config dir. A "tool call" is the chain the
# harness runs for it: Bash = destructive-guard + journal, Edit/Write = journal,
# PostToolUse = journal, Stop = stop-gate, UserPromptSubmit = context-meter. Reported
# per hook and per call: median and p90 in ms, with the plan's quiet-machine target for the call.
# Spawn pass (untimed): (i) programs started - PATH shim wrappers for jq awk sed grep tr cat date mkdir git
# dirname rm head tail sha256sum wc cut log their name, then exec the real binary; (ii) forks that start no
# program - distinct $BASHPID values in an xtrace (PS4='+$BASHPID ', BASH_XTRACEFD=7), minus the main shell.
# Adversarial lane: 8 KB strings built to stress VERB_RE (`sed `, `zip `, near-miss verbs), ENC_RE, PAT_RE and
# ANSI_RE (the regexes are read from the NEW hooks' destructive-guard.sh and evaluated with bash's =~);
# reports the worst-case ms of the builtin check (the cost a bash-only fast path would add to every command).

HB_SELF="${BASH_SOURCE[0]}"
. "$(dirname "$HB_SELF")/perf-lib.sh"

HB_PROGS="jq awk sed grep tr cat date mkdir git dirname rm head tail sha256sum wc cut"

hb_ms() {   # hb_ms <cfg> <hooks> <script> <payload>  -> BB_MS
  local t0 t1
  t0="${EPOCHREALTIME/[.,]/}"
  CLAUDE_CONFIG_DIR="$1" bash "$2/$3.sh" <"$4" >/dev/null 2>&1
  t1="${EPOCHREALTIME/[.,]/}"
  BB_MS=$(( (t1 - t0) / 1000 ))
}

hb_payloads() {   # builds payload files under $HB_W/pl and the table HB_SPEC (name|tool|hooks)
  local d="$HB_W/pl" cwd c big i f="$HB_P" nl=$'\n'
  mkdir -p "$d"; cwd="$(gt_native "$HB_P")"
  pre() { jq -cn --arg e "$1" --arg t "$2" --arg c "$3" --arg d "$cwd" '{hook_event_name:$e,tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:"benchsid",permission_mode:"default",prompt_id:"p1"}' | tr -d '\r'; }
  fileload() { jq -cn --arg e "$1" --arg t "$2" --arg f "$3" --rawfile c "$4" --arg d "$cwd" '{hook_event_name:$e,tool_name:$t,tool_input:{file_path:$f,content:$c},tool_response:{type:"update"},cwd:$d,session_id:"benchsid",permission_mode:"default",prompt_id:"p1"}' | tr -d '\r'; }
  pre PreToolUse Bash 'ls -la' > "$d/bash-plain.pre";                 pre PostToolUse Bash 'ls -la' > "$d/bash-plain.post"
  pre PreToolUse Bash 'grep -n "foo bar" README.md | head -5' > "$d/bash-quoted.pre"; pre PostToolUse Bash 'grep -n "foo bar" README.md | head -5' > "$d/bash-quoted.post"
  pre PreToolUse Bash 'rm -rf build/*.o' > "$d/bash-glob.pre";        pre PostToolUse Bash 'rm -rf build/*.o' > "$d/bash-glob.post"
  pre PreToolUse Bash "cat > notes.txt <<EOF${nl}hello${nl}EOF${nl}ls" > "$d/bash-heredoc.pre"; pre PostToolUse Bash "cat > notes.txt <<EOF${nl}hello${nl}EOF${nl}ls" > "$d/bash-heredoc.post"
  pre PreToolUse Bash 'npm test 2>&1 | tail -5' > "$d/bash-2to1.pre"; pre PostToolUse Bash 'npm test 2>&1 | tail -5' > "$d/bash-2to1.post"
  big="$HB_W/w5k.txt"; head -c 5000 /dev/zero | tr '\0' 'x' > "$big"
  fileload PreToolUse Edit "$(gt_mixed "$HB_P")/src/a.py" /dev/null > "$d/edit.pre"; fileload PostToolUse Edit "$(gt_mixed "$HB_P")/src/a.py" /dev/null > "$d/edit.post"
  fileload PreToolUse Write "$(gt_mixed "$HB_P")/src/w5.py" "$big" > "$d/write5k.pre"; fileload PostToolUse Write "$(gt_mixed "$HB_P")/src/w5.py" "$big" > "$d/write5k.post"
  big="$HB_W/w150k.txt"; head -c 150000 /dev/zero | tr '\0' 'x' > "$big"
  fileload PreToolUse Write "$(gt_mixed "$HB_P")/src/w150.py" "$big" > "$d/write150k.pre"; fileload PostToolUse Write "$(gt_mixed "$HB_P")/src/w150.py" "$big" > "$d/write150k.post"
  pre PostToolUse Bash 'python3 app.py' > "$d/post-ok.post"
  pre PostToolUseFailure Bash 'python3 app.py' > "$d/post-fail.post"
  for ((i=1; i<=HB_N+2; i++)); do
    jq -cn --arg d "$cwd" --arg p "p$i" '{hook_event_name:"Stop",session_id:"benchsid",cwd:$d,permission_mode:"default",prompt_id:$p,stop_hook_active:false,last_assistant_message:"All done."}' | tr -d '\r' > "$d/stop.$i.pre"
  done
  printf '%s\n' '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":750000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0}}}' > "$HB_W/transcript.jsonl"
  jq -cn --arg t "$(gt_native "$HB_W/transcript.jsonl")" '{hook_event_name:"UserPromptSubmit",session_id:"benchsid",transcript_path:$t,prompt:"hi"}' | tr -d '\r' > "$d/ctx.pre"
  # name|tool-call|hook:payload-file ...  (payload file with %i = repetition number)
  HB_SPEC=(
    "bash-plain|Bash|destructive-guard:bash-plain.pre journal:bash-plain.post"
    "bash-quoted|Bash|destructive-guard:bash-quoted.pre journal:bash-quoted.post"
    "bash-glob|Bash|destructive-guard:bash-glob.pre journal:bash-glob.post"
    "bash-heredoc|Bash|destructive-guard:bash-heredoc.pre journal:bash-heredoc.post"
    "bash-2to1|Bash|destructive-guard:bash-2to1.pre journal:bash-2to1.post"
    "edit|Edit/Write|journal:edit.post"
    "write5k|Edit/Write|journal:write5k.post"
    "write150k|Edit/Write|journal:write150k.post"
    "post-ok|PostToolUse|journal:post-ok.post"
    "post-fail|PostToolUse|journal:post-fail.post"
    "stop|Stop|stop-gate:stop.%i.pre"
    "ctx|UserPromptSubmit|context-meter:ctx.pre"
  )
}

hb_target() {   # tool-call -> target ms (plan, quiet machine)
  case "$1" in Bash) echo 750 ;; Edit/Write) echo 400 ;; *) echo - ;; esac
}

hb_setup() {   # per-side config dirs + a project with an uncommitted change and a journal for the Stop hook
  local side cwd nat
  mkdir -p "$GT_REPO/tests-output"
  HB_P="$GT_REPO/tests-output/.bench-proj-$$"; rm -rf "$HB_P"; mkdir -p "$HB_P/src"
  ( export HOME="$HB_W/home" GIT_CONFIG_NOSYSTEM=1; mkdir -p "$HOME"
    cd "$HB_P" && git init -q && git config user.email t@t && git config user.name t && git config core.autocrlf false \
      && printf 'print("hi")\n' > app.py && printf 'x = 1\n' > src/a.py && printf '# readme\n' > README.md && git add -A && git commit -qm init ) >/dev/null 2>&1
  export HOME="$HB_W/home" GIT_CONFIG_NOSYSTEM=1 TEMP="$(gt_native "$HB_W/tmp")" TMP="$(gt_native "$HB_W/tmp")" TMPDIR="$HB_W/tmp"
  mkdir -p "$HB_W/tmp"
  unset HARNESS_ALLOW_DESTRUCTIVE HARNESS_GUARD_SCOPE HARNESS_SCRATCHPAD_DIR CLAUDE_PROJECT_DIR HARNESS_OFF CLAUDE_CONTEXT_WINDOW
  hb_payloads
  for side in old new; do mkdir -p "$HB_W/cfg-$side"; done
  # session start, then an edit of a code file recorded in each side's own journal (so Stop has work to judge)
  printf 'print("changed")\n' >> "$HB_P/app.py"
  nat="$(gt_native "$HB_P")"
  jq -cn --arg d "$nat" '{hook_event_name:"SessionStart",session_id:"benchsid",cwd:$d,source:"startup"}' | tr -d '\r' > "$HB_W/pl/start.json"
  jq -cn --arg d "$nat" --arg f "$nat\\app.py" '{hook_event_name:"PostToolUse",session_id:"benchsid",cwd:$d,tool_name:"Edit",tool_input:{file_path:$f}}' | tr -d '\r' > "$HB_W/pl/jedit.json"
  git -C "$HB_P" stash create >/dev/null 2>&1   # (no-op for the timing; keeps the working tree dirty)
}

hb_prime() {   # untimed: session-state + journal edit for each side (the working tree already has the change)
  local side hk
  for side in old new; do
    hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"
    CLAUDE_CONFIG_DIR="$HB_W/cfg-$side" bash "$hk/session-state.sh" <"$HB_W/pl/start.json" >/dev/null 2>&1
    CLAUDE_CONFIG_DIR="$HB_W/cfg-$side" bash "$hk/journal.sh" <"$HB_W/pl/jedit.json" >/dev/null 2>&1
  done
}

hb_timed() {
  local spec name tool hooks i h hs pf side first sum n
  mkdir -p "$HB_W/t"
  for spec in "${HB_SPEC[@]}"; do
    IFS='|' read -r name tool hooks <<<"$spec"
    [ -z "$HB_ONLY" ] || case ",$HB_ONLY," in *",$name,"*) ;; *) continue ;; esac
    for side in old new; do for h in $hooks; do : > "$HB_W/t/$name.$side.${h%%:*}"; done; : > "$HB_W/t/$name.$side.CALL"; done
    for ((i=1; i<=HB_N; i++)); do
      first=old; [ $((i % 2)) -eq 0 ] && first=new
      for side in $first $([ "$first" = old ] && echo new || echo old); do
        hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"
        sum=0
        for h in $hooks; do
          hs="${h%%:*}"; pf="$HB_W/pl/${h#*:}"; pf="${pf//%i/$i}"
          hb_ms "$HB_W/cfg-$side" "$hk" "$hs" "$pf"
          printf '%s\n' "$BB_MS" >> "$HB_W/t/$name.$side.$hs"; sum=$((sum + BB_MS))
        done
        printf '%s\n' "$sum" >> "$HB_W/t/$name.$side.CALL"
      done
    done
  done
}

hb_report() {
  local spec name tool hooks side h hs line st tgt
  printf '\n%-13s %-4s %-17s' payload side call; printf ' %s' "dg med/p90" "journal med/p90" "other med/p90"; printf '   target(call)\n'
  for spec in "${HB_SPEC[@]}"; do
    IFS='|' read -r name tool hooks <<<"$spec"
    [ -z "$HB_ONLY" ] || case ",$HB_ONLY," in *",$name,"*) ;; *) continue ;; esac
    tgt="$(hb_target "$tool")"
    for side in old new; do
      st="$(pl_stats < "$HB_W/t/$name.$side.CALL")"; set -- $st
      line="$(printf '%-13s %-4s %-17s' "$name" "$side" "$tool: $1/$2")"
      local d="-" j="-" x="-"
      for h in $hooks; do
        hs="${h%%:*}"; st="$(pl_stats < "$HB_W/t/$name.$side.$hs")"; set -- $st
        case "$hs" in destructive-guard) d="$1/$2" ;; journal) j="$1/$2" ;; *) x="$hs $1/$2" ;; esac
      done
      printf '%s %-12s %-15s %-14s   %s\n' "$line" "$d" "$j" "$x" "$tgt"
    done
  done
  echo "(ms; median/p90 over n=$HB_N interleaved repetitions per side; call = sum of the hooks the harness runs for that tool call)"
}

# ---- spawn pass ---------------------------------------------------------------------------------------------
hb_spawn_shims() {
  local p real d="$HB_W/spawn-shim"
  mkdir -p "$d"
  for p in $HB_PROGS; do
    real="$(command -v "$p" 2>/dev/null)" || continue
    printf '#!/bin/bash\nprintf "%%s\\n" %s >> "$SPAWN_LOG"\nexec "%s" "$@"\n' "$p" "$real" > "$d/$p"; chmod +x "$d/$p"
  done
}
hb_spawn() {
  local spec name tool hooks side h hs pf hk log tr nprog nfork brk tot i=1
  hb_spawn_shims
  printf '\n%-13s %-4s %-17s %6s %6s  %s\n' payload side hook progs forks "programs started (by name)"
  for spec in "${HB_SPEC[@]}"; do
    IFS='|' read -r name tool hooks <<<"$spec"
    [ -z "$HB_ONLY" ] || case ",$HB_ONLY," in *",$name,"*) ;; *) continue ;; esac
    for h in $hooks; do
      hs="${h%%:*}"; pf="$HB_W/pl/${h#*:}"; pf="${pf//%i/$HB_N}"
      for side in old new; do
        hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"
        log="$HB_W/spawn.log"; : > "$log"
        SPAWN_LOG="$log" PATH="$HB_W/spawn-shim:$PATH" CLAUDE_CONFIG_DIR="$HB_W/cfg-$side" bash "$hk/$hs.sh" <"$pf" >/dev/null 2>&1
        nprog="$(wc -l < "$log" | tr -d ' ')"
        brk="$(sort "$log" | uniq -c | awk '{ printf "%s=%s ", $2, $1 }')"
        tr="$HB_W/xtrace.log"; : > "$tr"
        CLAUDE_CONFIG_DIR="$HB_W/cfg-$side" bash -c 'exec 7>"$1"; BASH_XTRACEFD=7; PS4="+\$BASHPID "; set -x; . "$2"' x "$tr" "$hk/$hs.sh" <"$pf" >/dev/null 2>&1
        nfork="$(grep -ao '^+*[0-9]\+' "$tr" | tr -d '+' | sort -u | wc -l | tr -d ' ')"   # nesting adds extra leading +; nfork=$((nfork > 0 ? nfork - 1 : 0))
        printf '%-13s %-4s %-17s %6s %6s  %s\n' "$name" "$side" "$hs" "$nprog" "$nfork" "$brk"
      done
    done
  done
  echo "(progs = external programs from the shim list started by one run; forks = distinct \$BASHPID values in an xtrace minus the main shell, i.e. subshells/pipeline stages that run shell code)"
}

# ---- adversarial lane ---------------------------------------------------------------------------------------
hb_adv() {
  local dg="$PL_NEW/destructive-guard.sh" f="$HB_W/adv.sh" out
  cat > "$f" <<'ADV'
#!/usr/bin/env bash
# usage: adv.sh <destructive-guard.sh>; evaluates the guard's cheap-check regexes on 8 KB adversarial strings
dg="$1"
for v in VERB_RE ENC_RE ANSI_RE; do   # whole-line assignments in the guard (the ANSI_RE line also sets PAT_RE)
  l="$(grep -m1 "^$v=" "$dg")" || { echo "adv: $v not found in $dg"; exit 1; }
  eval "$l"
done
rep() { local s="" i; for ((i=0;i<$2;i++)); do s+="$1"; done; printf '%s' "${s:0:8192}"; }
declare -a NAMES=() STRS=()
add() { NAMES+=("$1"); STRS+=("$2"); }
add "sed-x2048"      "$(rep 'sed ' 2048)"
add "zip-x2048"      "$(rep 'zip ' 2048)"
add "rmx-near-miss"  "$(rep 'rmx ' 2048)"
add "rm-no-space"    "$(rep 'rm' 4096)"
add "a-b-chain"      "$(rep 'a-b ' 2048)"
add "verb-last"      "$(rep 'echo hello world ' 450) rm"
add "powershell-x"   "$(rep 'powershell ' 744)"
add "pwsh-flags"     "$(rep 'pwsh -c ' 1024)"
add "enc-near"       "powershell $(rep '-enc' 2000) x"
add "pct41-x2048"    "$(rep 'a%41' 1638)"
add "spaces"         "$(rep ' ' 8192)"
add "x8192"          "$(rep 'x' 8192)"
add "nested-quotes"  "$(rep "'\"" 4096)"
add "brackets"       "$(rep '[{' 4096)"
add "dollar-quote"   "$(rep '$' 8192)"
worst=0; worstname=""
for i in "${!STRS[@]}"; do
  s="${STRS[$i]}"
  t0="${EPOCHREALTIME/[.,]/}"
  [[ $s =~ $VERB_RE ]]; [[ $s =~ $ENC_RE ]]; [[ $s == *[\$\'\"]* && $s =~ $ANSI_RE ]]; [[ $s =~ $PAT_RE ]]
  t1="${EPOCHREALTIME/[.,]/}"; ms=$(( (t1 - t0) / 1000 ))
  printf '  %-16s %5s bytes  %5s ms\n' "${NAMES[$i]}" "${#s}" "$ms"
  [ "$ms" -gt "$worst" ] && { worst="$ms"; worstname="${NAMES[$i]}"; }
done
echo "ADV_WORST_MS=$worst ($worstname)"
ADV
  echo
  echo "adversarial lane (bash =~ on 8 KB strings, regexes read from $dg):"
  out="$(bash "$f" "$dg" 2>&1)"; printf '%s\n' "$out"
}

hb_main() {
  HB_N=15; HB_ONLY=""; local spawn=1 adv=1 keep=0 timed=1
  while [ $# -gt 0 ]; do
    if pl_opt "$@"; then shift "$PL_SHIFT"; continue; fi
    case "$1" in
      -n) HB_N="${2:?}"; shift ;; --only) HB_ONLY="${2:?}"; shift ;; --no-spawn) spawn=0 ;; --no-adv) adv=0 ;; --spawn-only) timed=0; adv=0 ;; --keep) keep=1 ;;
      -h|--help) sed -n 2,32p "$HB_SELF"; return 0 ;;
      *) echo "unknown arg $1" >&2; return 64 ;;
    esac; shift
  done
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "hook-bench: needs jq and git" >&2; return 77; }
  HB_W="$(mktemp -d)" || return 1; HB_KEEP="$keep"
  trap hb_cleanup EXIT; trap 'exit 130' INT TERM
  pl_resolve "$HB_W" || return 1
  hb_setup; hb_prime
  echo "bench: n=$HB_N per payload and side, interleaved ABAB; project: $HB_P"
  [ "$timed" = 1 ] && { hb_timed; hb_report; }
  [ "$spawn" = 1 ] && hb_spawn
  [ "$adv" = 1 ] && hb_adv
  return 0
}

hb_cleanup() {
  # only paths this script created: its mktemp dir and its throwaway project
  if [ "${HB_KEEP:-0}" != 1 ]; then
    [ -n "${HB_P:-}" ] && [ -d "$HB_P" ] && rm -rf "${HB_P:?}"
    [ -n "${HB_W:-}" ] && [ -d "$HB_W" ] && rm -rf "${HB_W:?}"
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then hb_main "$@"; exit $?; fi
