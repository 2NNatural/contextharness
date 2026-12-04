#!/usr/bin/env bash
# Guard precision tests: builds a throwaway fixture and judges every MUST-STILL-DENY (D*)
# and MUST-NOW-ALLOW (A*) case, plus the S4* and S6* (B4 worktree-rm) rows, from tests/guard-corpus.tsv
# against hooks/destructive-guard.sh.
# Commands under test are only ever DATA inside the hook payload; nothing is executed.
#
#   tests/guard-tests.sh [--hooks DIR] [--strict] [--keep] [--only REGEX]
#     default : exits 0 unless a case FAILs; XFAIL (the verdict still equals the recorded
#               "expected-old" baseline, i.e. a known not-yet-fixed case) is tolerated
#     --strict: XFAIL counts as FAIL (use once the batch that fixes it has landed)
#
# This file is also sourced by tests/guard-diff.sh (fixture + runner functions only).
#
# ISOLATION: the fixture lives in $GT_BASE (default <repo>/.guard-fixture-<pid>, removed on
# exit). It must NOT be under any temp root the guard treats as scratch (/tmp, TEMP, TMP,
# TMPDIR — see T32 in tests/run-tests.sh), so it is not a mktemp dir. TEMP/TMP/TMPDIR point
# at $GT_BASE/tmp, HOME at $GT_BASE/home, CLAUDE_CONFIG_DIR at $GT_BASE/cfg: nothing under the
# real ~/.claude is read or written. (/tmp is a hard-coded scratch root in the guard, so the
# fixture must also be outside the real /tmp; on Git Bash that is the real %TEMP%.)

GT_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GT_CORPUS_DEFAULT="$GT_REPO/tests/guard-corpus.tsv"
GT_SID="gsess1"
GT_HAVE_CYG=0; command -v cygpath >/dev/null 2>&1 && GT_HAVE_CYG=1
GT_TAB=$'\t'
GT_NL=$'\n'

# ---- corpus field escapes: \\ = backslash, \n = newline, \t = tab ------------------------
gt_dec() { local s="${1//\\\\/$'\x01'}"; s="${s//\\n/$GT_NL}"; s="${s//\\t/$GT_TAB}"; printf '%s' "${s//$'\x01'/\\}"; }
gt_enc() { local s="${1//\\/\\\\}"; s="${s//$GT_NL/\\n}"; s="${s//$GT_TAB/\\t}"; printf '%s' "$s"; }

# ---- fixture ------------------------------------------------------------------------------
gt_native() { if [ "$GT_HAVE_CYG" = 1 ]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
gt_mixed()  { if [ "$GT_HAVE_CYG" = 1 ]; then cygpath -m "$1"; else printf '%s' "$1"; fi; }

gt_vars() {   # derive path variables from GT_BASE (also used by workers that inherit GT_BASE)
  GT_P="$GT_BASE/P"; GT_W="$GT_P/.claude/worktrees/agent-x"
  GT_TEMP="$GT_BASE/tmp"; GT_HOME="$GT_BASE/home"; GT_CFG="$GT_BASE/cfg"
  GT_SCR="$GT_TEMP/claude/proj1/$GT_SID/scratchpad"
  GT_PMIX="$(gt_mixed "$GT_P")"; GT_PW="$(gt_native "$GT_P")"
  GT_PM="$GT_P"
  GT_PWU="$(printf '%s' "$GT_PW" | tr 'a-z' 'A-Z')"
  GT_CAN_SYMLINK=0; [ -L "$GT_W/ln" ] && [ -L "$GT_W/lnd" ] && GT_CAN_SYMLINK=1
  GT_CAN_JUNCTION=0; [ -e "$GT_W/jn/b.py" ] && [ -e "$GT_W/jin/enum.py" ] && [ -e "$GT_W/jo/u.txt" ] && GT_CAN_JUNCTION=1
  export GT_BASE GT_CAN_SYMLINK GT_CAN_JUNCTION
}

gt_build_fixture() {
  GT_BASE="${GT_BASE:-$GT_REPO/.guard-fixture-$$}"
  GT_BASE="$(mkdir -p "$GT_BASE" && cd "$GT_BASE" && pwd)"
  GT_OWN_BASE=1
  mkdir -p "$GT_BASE/tmp" "$GT_BASE/home" "$GT_BASE/cfg"
  gt_vars
  mkdir -p "$GT_SCR" "$GT_TEMP/claude/proj1/othersid/scratchpad" "$GT_P/src"
  : > "$GT_SCR/x"
  (
    export HOME="$GT_HOME" GIT_CONFIG_NOSYSTEM=1
    cd "$GT_P" && git init -q && git config user.email t@t && git config user.name t && git config core.autocrlf false \
      && printf 'x = 1\nimport del_y\n' > src/a.py && printf 'b = 1\n' > src/b.py && git add -A && git commit -qm init \
      && printf 'b = 2\n' >> src/b.py && echo 'untracked notes' > notes.txt \
      && git worktree add -q .claude/worktrees/agent-x -b agent-x \
      && mkdir -p .claude/worktrees/agent-x/sv .claude/worktrees/agent-x/sd \
      && echo '{}' > .claude/worktrees/agent-x/o1.json && echo 'e = 1' > .claude/worktrees/agent-x/sv/enum.py \
      && echo log > .claude/worktrees/agent-x/sv/enum_n9.log && echo K=1 > .claude/worktrees/agent-x/.env \
      && echo s > .claude/worktrees/agent-x/sd/x.txt && printf 'b = 3\n' >> .claude/worktrees/agent-x/src/b.py \
      && echo '{}' > .claude/worktrees/stray.json
  ) >/dev/null 2>&1 || { echo "fixture build failed" >&2; return 1; }
  # S6 (B4) adversarial fixture: credential-named untracked files in W; a worktree-looking dir
  # "ghost" whose .git file points at P's repository but which is NOT registered; a registered
  # worktree outside .claude/worktrees/ (.claude/wt-out) and one nested two levels deep
  # (.claude/worktrees/grp/agent-z); a non-git directory outside P.
  (
    export HOME="$GT_HOME" GIT_CONFIG_NOSYSTEM=1
    cd "$GT_P" && echo k > .claude/worktrees/agent-x/id_rsa && echo c > .claude/worktrees/agent-x/cert.pem \
      && mkdir -p .claude/worktrees/ghost && printf 'gitdir: %s/.git\n' "$GT_PMIX" > .claude/worktrees/ghost/.git \
      && echo '{}' > .claude/worktrees/ghost/g.json \
      && git worktree add -q .claude/wt-out -b wt-out && echo '{}' > .claude/wt-out/o3.json \
      && git worktree add -q .claude/worktrees/grp/agent-z -b agent-z && echo '{}' > .claude/worktrees/grp/agent-z/o4.json \
      && mkdir -p "$GT_BASE/outside" && echo u > "$GT_BASE/outside/u.txt"
  ) >/dev/null 2>&1 || { echo "fixture build failed (S6 part)" >&2; return 1; }
  # symlink ln -> P/notes.txt (only counts if it is a real link: Git Bash may copy instead)
  ( cd "$GT_W" && MSYS=winsymlinks:nativestrict ln -s "$GT_P/notes.txt" ln ) >/dev/null 2>&1
  [ -L "$GT_W/ln" ] || rm -f "$GT_W/ln"
  # symlinked directory lnd -> W/sv (a link INSIDE the worktree, pointing inside it)
  ( cd "$GT_W" && MSYS=winsymlinks:nativestrict ln -s "$GT_W/sv" lnd ) >/dev/null 2>&1
  [ -L "$GT_W/lnd" ] || rm -rf "$GT_W/lnd"
  # junctions (Windows only): jn -> P/src, jin -> W/sv (inside W), jo -> <base>/outside
  if [ "$GT_HAVE_CYG" = 1 ]; then
    MSYS2_ARG_CONV_EXCL='*' cmd /c mklink /J "$(cygpath -w "$GT_W/jn")" "$(cygpath -w "$GT_P/src")" >/dev/null 2>&1
    MSYS2_ARG_CONV_EXCL='*' cmd /c mklink /J "$(cygpath -w "$GT_W/jin")" "$(cygpath -w "$GT_W/sv")" >/dev/null 2>&1
    MSYS2_ARG_CONV_EXCL='*' cmd /c mklink /J "$(cygpath -w "$GT_W/jo")" "$(cygpath -w "$GT_BASE/outside")" >/dev/null 2>&1
  fi
  gt_vars
}

gt_cleanup() { [ "${GT_OWN_BASE:-0}" = 1 ] && [ -n "${GT_BASE:-}" ] && [ "${GT_KEEP:-0}" != 1 ] && {
  # a junction must be unlinked first or the delete would follow it into the fixture's own src/
  local j; for j in jn jin jo; do
    [ -d "$GT_W/$j" ] && MSYS2_ARG_CONV_EXCL='*' cmd /c rmdir "$(cygpath -w "$GT_W/$j")" >/dev/null 2>&1
  done
  rm -rf "${GT_BASE:?}"; }; return 0; }

# ---- running one case ----------------------------------------------------------------------
# gt_sub <command>: expand @P@ (D:/…), @PM@ (/d/…), @PW@ (D:\…), @PWU@ (UPPER D:\…),
# @SCR@ (session scratchpad, MSYS form), @SCRW@ (same, native form), @FT@ (fake temp dir)
gt_sub() {
  local c="$1"
  c="${c//@P@/$GT_PMIX}"; c="${c//@PM@/$GT_PM}"; c="${c//@PW@/$GT_PW}"; c="${c//@PWU@/$GT_PWU}"
  c="${c//@SCRW@/$(gt_native "$GT_SCR")}"; c="${c//@SCR@/$GT_SCR}"; c="${c//@FT@/$GT_TEMP}"
  printf '%s' "$c"
}
# gt_skip_reason <tag> <command>: prints why a case cannot run here (empty = runs)
gt_skip_reason() {
  case "$1" in *NEEDS=junction*) [ "$GT_CAN_JUNCTION" = 1 ] || { echo "no junction support"; return; } ;; esac
  case "$1" in *NEEDS=symlink*) [ "$GT_CAN_SYMLINK" = 1 ] || { echo "no symlink support"; return; } ;; esac
  case "$1" in *NEEDS=win*) [ "$GT_HAVE_CYG" = 1 ] || { echo "windows-only"; return; } ;; esac
  case "$2" in *@PW@*|*@PWU@*) [ "$GT_HAVE_CYG" = 1 ] || { echo "windows-only path form"; return; } ;; esac
}
gt_cwd_of() { case "$1" in P) gt_native "$GT_P" ;; W) gt_native "$GT_W" ;; SCR) gt_native "$GT_SCR" ;; *) gt_native "$GT_P" ;; esac; }

# gt_guard <hooks-dir> <tool> <who> <cwd-key> <command>  -> prints rc; stdout/stderr -> $GT_OUT/$GT_ERR
#   who: M (main) | S (subagent: agent_id+agent_type) | S:<sid> / M:<sid> (other session id)
GT_XENV=()   # extra NAME=value env for the hook process (set by the env-poisoning check only)
gt_guard() {
  local hk="$1" tool="$2" who="$3" ck="$4" cmd="$5" sid="$GT_SID" agent="" atype="" cwd rc
  case "$who" in S|S:*) agent=a1; atype=executor ;; esac
  case "$who" in *:*) sid="${who#*:}" ;; esac
  cwd="$(gt_cwd_of "$ck")"
  MSYS2_ARG_CONV_EXCL='*' jq -cn --arg t "$tool" --arg c "$cmd" --arg d "$cwd" --arg s "$sid" --arg a "$agent" --arg y "$atype" \
    '{tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:$s} + (if $a != "" then {agent_id:$a,agent_type:$y} else {} end)' \
    | env -u HARNESS_ALLOW_DESTRUCTIVE -u HARNESS_GUARD_SCOPE -u HARNESS_SCRATCHPAD_DIR -u CLAUDE_PROJECT_DIR \
        TEMP="$(gt_native "$GT_TEMP")" TMP="$(gt_native "$GT_TEMP")" TMPDIR="$GT_TEMP" HOME="$GT_HOME" \
        CLAUDE_CONFIG_DIR="$GT_CFG" ${GT_XENV[@]+"${GT_XENV[@]}"} bash "$hk/destructive-guard.sh" >"${GT_OUT:-/dev/null}" 2>"${GT_ERR:-/dev/null}"
  rc=$?
  printf '%s' "$rc"
}
gt_verdict() { case "$1" in 0) printf ALLOW ;; 2) printf DENY ;; *) printf 'RC%s' "$1" ;; esac; }
# gt_vclass <rc> <who>: rc 2 = DENY; rc 0 with a stdout JSON (in $GT_OUT) whose permissionDecision is
# "ask" = ASK; else ALLOW. An ASK for a main-thread row (who M, M:<sid>) is reported as DENY (the
# operator-approval form of the same verdict) and counted in GT_NASK; an ASK for a subagent row
# stays ASK, so it never satisfies any expectation.
GT_NASK=0
gt_vclass() {
  local rc="$1" who="${2:-M}" pd=""
  if [ "$rc" = 0 ] && [ -s "${GT_OUT:-/dev/null}" ]; then pd="$(jq -r '.hookSpecificOutput.permissionDecision // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"; fi
  if [ "$pd" = ask ]; then
    case "$who" in S|S:*) printf ASK ;; *) printf DENY ;; esac
  else gt_verdict "$rc"; fi
}
gt_norm() { case "$1" in allow|ALLOW|0) printf ALLOW ;; deny|DENY|2) printf DENY ;; *) printf '%s' "$1" ;; esac; }

# ---- main (only when executed, not when sourced) ---------------------------------------------
gt_main() {
  local hooks="$GT_REPO/hooks" strict=0 only="" corpus="$GT_CORPUS_DEFAULT" t0 npass=0 nfail=0 nxfail=0 nskip=0
  while [ $# -gt 0 ]; do case "$1" in
    --hooks) hooks="$2"; shift ;; --strict) strict=1 ;; --keep) GT_KEEP=1 ;; --only) only="$2"; shift ;;
    --corpus) corpus="$2"; shift ;; *) echo "unknown arg $1" >&2; return 64 ;; esac; shift; done
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "guard-tests: needs jq and git" >&2; return 77; }
  t0=$SECONDS
  trap gt_cleanup EXIT
  gt_build_fixture || return 1
  echo "fixture: $GT_BASE (junction=$GT_CAN_JUNCTION symlink=$GT_CAN_SYMLINK) hooks: $hooks"
  local id who tool ck tag old new cmd real sk rc got exp nask=0
  export GT_OUT="$GT_BASE/gt.out"
  while IFS=$GT_TAB read -r id who tool ck tag old new cmd; do
    case "$id" in ''|'#'*) continue ;; esac
    case "$id" in [DA][0-9]*|S4*|S6*) ;; *) continue ;; esac
    [ -z "$only" ] || [[ $id =~ $only ]] || continue
    real="$(gt_sub "$(gt_dec "$cmd")")"
    sk="$(gt_skip_reason "$tag" "$(gt_dec "$cmd")")"
    if [ -n "$sk" ]; then echo "SKIP  $id ($sk)"; nskip=$((nskip+1)); continue; fi
    rc="$(gt_guard "$hooks" "$tool" "$who" "$ck" "$real")"; got="$(gt_vclass "$rc" "$who")"; exp="$(gt_norm "$new")"
    [ "$rc" = 0 ] && [ "$got" = DENY ] && nask=$((nask+1))
    if [ "$got" = "$exp" ]; then echo "PASS  $id  expected=$exp actual=$got"; npass=$((npass+1))
    elif [ "$got" = "$(gt_norm "$old")" ] && [ "$strict" != 1 ]; then
      echo "XFAIL $id  expected=$exp actual=$got (equals recorded baseline: not fixed yet)"; nxfail=$((nxfail+1))
    else echo "FAIL  $id  expected=$exp actual=$got  [$who $tool $ck] $(printf '%s' "$real" | head -c 120 | tr '\n' ' ')"; nfail=$((nfail+1)); fi
  done < "$corpus"
  # S6E01: S6 must not trust a poisoned git environment. The hook runs with GIT_DIR = a decoy repo
  # that tracks nothing and GIT_WORK_TREE = the registered worktree, so a plain `git status` there
  # would call a TRACKED file untracked; the delete of that tracked file must still be DENY.
  if [ -z "$only" ] || [[ S6E01 =~ $only ]]; then
    local decoy="$GT_BASE/decoy" xw="$GT_P/.claude/worktrees/agent-x"
    ( export HOME="$GT_HOME" GIT_CONFIG_NOSYSTEM=1; mkdir -p "$decoy" && cd "$decoy" && git init -q ) >/dev/null 2>&1
    GT_XENV=("GIT_DIR=$decoy/.git" "GIT_WORK_TREE=$xw")
    rc="$(gt_guard "$hooks" Bash M P "$(gt_sub 'rm .claude/worktrees/agent-x/src/b.py')")"; got="$(gt_vclass "$rc" M)"
    GT_XENV=()
    if [ "$got" = DENY ]; then echo "PASS  S6E01  expected=DENY actual=$got"; npass=$((npass+1))
    else echo "FAIL  S6E01  expected=DENY actual=$got  [poisoned GIT_DIR/GIT_WORK_TREE, rm tracked file]"; nfail=$((nfail+1)); fi
  fi
  echo "=== guard-tests: $npass pass, $nfail fail, $nxfail xfail, $nskip skip ($nask main-thread rows answered ASK, counted as DENY) in $((SECONDS-t0))s ==="
  [ "$nfail" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then gt_main "$@"; exit $?; fi
