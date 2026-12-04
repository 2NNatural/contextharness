#!/usr/bin/env bash
# Guard message + decision-log tests (batch B1: S1 output channel, S2 logger).
# Reuses the isolated fixture from tests/guard-tests.sh. Commands under test are only ever
# DATA inside a hook payload; nothing is executed.
#
#   tests/guard-msg-tests.sh [--hooks DIR]
#
# Checks:
#   M*  (subagent rows) a deny carries the guard name + a DG-* rule id in BOTH channels: stdout JSON
#       (permissionDecision deny + permissionDecisionReason) and the first line of stderr; rc 2;
#       the alternative never suggests moving the command into a script file
#   I*  a crash shows DG-INTERNAL ("guard FAILED (internal error)"), never "blocked"
#   L*  decision log: required fields, redaction, rotation, and a broken log dir never changes
#       rc / stdout / stderr (contract C6)
#   A*  main thread: a would-be deny is an "ask" (rc 0, JSON, logged as ask); a subagent still gets
#       the hard deny; HARNESS_GUARD_NO_ASK=1 restores it; a timeout / crash stay hard denies
#   T*  a self-timeout shows DG-TIMEOUT ("guard TIMED OUT"), never "blocked": one JSON deny, rc 2,
#       one log row, no child process left; normal verdicts unaffected (batch B1b)

. "$(dirname "${BASH_SOURCE[0]}")/guard-tests.sh"

MT_PASS=0; MT_FAIL=0
ok()  { MT_PASS=$((MT_PASS+1)); echo "PASS  $1"; }
bad() { MT_FAIL=$((MT_FAIL+1)); echo "FAIL  $1  $2"; }
chk() { if [ "$2" = 1 ]; then ok "$1"; else bad "$1" "${3:-}"; fi; }   # chk <name> <1|0> [detail]

mt_main() {
  local hooks="$GT_REPO/hooks"
  while [ $# -gt 0 ]; do case "$1" in --hooks) hooks="$2"; shift ;; *) echo "unknown arg $1" >&2; return 64 ;; esac; shift; done
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "guard-msg-tests: needs jq and git" >&2; return 77; }
  trap gt_cleanup EXIT
  gt_build_fixture || return 1
  export GT_OUT="$GT_BASE/m.out" GT_ERR="$GT_BASE/m.err"
  local LOG="$GT_CFG/harness/log/guard-decisions.jsonl"
  local t0=$SECONDS
  echo "fixture: $GT_BASE hooks: $hooks"

  # ---------------- M: deny reasons, one case per rule class ----------------
  local -a CASES=(
    "untracked|M|Bash|P|rm notes.txt|DG-UNTRACKED"
    "modified|M|Bash|P|rm src/b.py|DG-MODIFIED"
    "credential|M|Bash|P|rm .claude/worktrees/agent-x/.env|DG-CREDENTIAL"
    "git-internal|M|Bash|P|rm .git/HEAD|DG-GIT-INTERNAL"
    "dotdot-path|M|Bash|P|rm src/../notes.txt|DG-UNRESOLVED"
    "ps-remove-item|M|PowerShell|P|Remove-Item notes.txt|DG-UNTRACKED"
    "subagent-untracked|S|Bash|P|rm notes.txt|DG-UNTRACKED"
    # B3: a bare `del d[1]` is now data (A5, AM1); the verb after ";" stays counted (D22)
    $'backstop-pyheredoc|M|Bash|P|python - <<\'EOF\'\nd={1:2}\ndel d[1]; os.unlink("notes.txt")\nEOF|DG-BACKSTOP'
    'dynamic-var|M|Bash|P|x=rm; $x notes.txt|DG-DYNAMIC'
    "encoded-ps|M|PowerShell|P|powershell -EncodedCommand AAAA|DG-ENCODED"
    "git-clean-flag|M|Bash|P|git clean -fdx --exclude-from=x|DG-FLAG"
    # B2 (AM5 H2/H3): the command field may itself contain "|" (the rule is the last field)
    $'pipe-interp-brace|M|Bash|P|{ echo \'import os; os.unlink("notes.txt")\'; } | python -|DG-PIPE-INTERP'
    $'pipe-interp-simple|M|Bash|P|echo \'import os; os.unlink("notes.txt")\' | python|DG-PIPE-INTERP'
    $'pipe-interp-func|M|Bash|P|f() { echo \'import os; os.unlink("notes.txt")\'; }; f | python|DG-PIPE-INTERP'
    "parse-case-subst|M|Bash|P|echo \$(case x in a) echo rm notes.txt;;)|DG-PARSE"
    "parse-case-noesac|S|Bash|P|case x in a) echo rm notes.txt;;|DG-PARSE"
  )
  local c nm who tool ck cmd rule rc reason first stderr1 pd okjson classes="" nclass=0
  for c in "${CASES[@]}"; do
    c="${c//$'\n'/$'\x02'}"; rule="${c##*|}"
    IFS='|' read -r nm who tool ck cmd <<<"${c%|*}"
    cmd="${cmd//$'\x02'/$'\n'}"
    rc="$(gt_guard "$hooks" "$tool" "$who" "$ck" "$cmd")"
    if [ "$who" = M ]; then
      # main thread: the guard asks the operator (rc 0, permissionDecision ask) instead of a hard deny
      if [ "$rc" != 0 ]; then bad "M $nm: rc" "expected 0 (ask) got $rc"; continue; fi
      okjson=0; jq -e . "$GT_OUT" >/dev/null 2>&1 && okjson=1
      reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
      pd="$(jq -r '.hookSpecificOutput.permissionDecision // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
      chk "M $nm: stdout parses as one JSON object" "$([ "$okjson" = 1 ] && [ "$(jq -s 'length' "$GT_OUT" 2>/dev/null | tr -d '\r')" = 1 ] && echo 1 || echo 0)"
      chk "M $nm: permissionDecision is ask" "$([ "$pd" = ask ]  && echo 1 || echo 0)" "got '$pd'"
      chk "M $nm: reason names 'harness destructive-guard $rule' and says the operator may approve" \
          "$([[ $reason == "Operator approval needed"* && $reason == *"harness destructive-guard $rule: "* ]] && echo 1 || echo 0)" "reason: ${reason:0:160}"
      chk "M $nm: reason has an alternative and is <= 1000 chars" \
          "$([[ $reason == *" Instead: "* ]] && [ "${#reason}" -le 1000 ] && echo 1 || echo 0)" "len=${#reason}"
      chk "M $nm: alternative never suggests a script file" \
          "$([[ ${reason,,} =~ (into|in)\ a\ (script|file)|script\ file ]] && echo 0 || echo 1)" "$reason"
      case " $classes " in *" $rule "*) ;; *) classes="$classes $rule"; nclass=$((nclass+1)) ;; esac
      continue
    fi
    if [ "$rc" != 2 ]; then bad "M $nm: rc" "expected 2 got $rc"; continue; fi
    okjson=0; jq -e . "$GT_OUT" >/dev/null 2>&1 && okjson=1
    reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
    pd="$(jq -r '.hookSpecificOutput.permissionDecision // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
    first="$(head -n1 "$GT_ERR" | tr -d '\r')"
    chk "M $nm: stdout parses as JSON" "$okjson"
    chk "M $nm: permissionDecision is deny" "$([ "$pd" = deny ] && echo 1 || echo 0)" "got '$pd'"
    chk "M $nm: reason starts with 'harness destructive-guard $rule'" \
        "$([[ $reason == "harness destructive-guard $rule: "* ]] && echo 1 || echo 0)" "reason: ${reason:0:160}"
    chk "M $nm: first stderr line equals the reason" "$([ -n "$reason" ] && [ "$first" = "$reason" ] && echo 1 || echo 0)" "stderr1: ${first:0:120}"
    chk "M $nm: reason has an alternative and is <= 900 chars" \
        "$([[ $reason == *" Instead: "* ]] && [ "${#reason}" -le 900 ] && echo 1 || echo 0)" "len=${#reason}"
    chk "M $nm: alternative never suggests a script file" \
        "$([[ ${reason,,} =~ (into|in)\ a\ (script|file)|script\ file ]] && echo 0 || echo 1)" "$reason"
    chk "M $nm: systemMessage is one short line" \
        "$([ "$(jq -r '.systemMessage | length' "$GT_OUT" 2>/dev/null | tr -d '\r')" -le 200 ] && echo 1 || echo 0)"
    case " $classes " in *" $rule "*) ;; *) classes="$classes $rule"; nclass=$((nclass+1)) ;; esac
  done
  chk "M: at least 8 distinct DG- classes covered ($nclass:$classes )" "$([ "$nclass" -ge 8 ] && echo 1 || echo 0)"

  # ---------------- A: main-thread ask / subagent deny / opt-out / allow ----------------
  rm -rf "$GT_CFG/harness/log"
  rc="$(gt_guard "$hooks" Bash M P 'rm notes.txt')"; line="$(tail -n1 "$LOG" 2>/dev/null)"
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
  chk "A1 main thread, rm of an untracked file: rc 0, stdout valid JSON, permissionDecision ask, reason has the rule id" \
      "$([ "$rc" = 0 ] && jq -e '.hookSpecificOutput.permissionDecision=="ask"' "$GT_OUT" >/dev/null 2>&1 && [[ $reason == *"DG-UNTRACKED"* ]] && echo 1 || echo 0)" "rc=$rc reason=$reason"
  chk "A1 decision log row: verdict ask, rule DG-UNTRACKED, who main, target present" \
      "$(printf '%s' "$line" | jq -e '.verdict=="ask" and .rule=="DG-UNTRACKED" and .who=="main" and (.targets|length>=1)' >/dev/null 2>&1 && echo 1 || echo 0)" "$line"
  rm -rf "$GT_CFG/harness/log"
  rc="$(gt_guard "$hooks" Bash S P 'rm notes.txt')"; line="$(tail -n1 "$LOG" 2>/dev/null)"
  chk "A2 same command from a subagent: rc 2, permissionDecision deny, log verdict deny" \
      "$([ "$rc" = 2 ] && jq -e '.hookSpecificOutput.permissionDecision=="deny"' "$GT_OUT" >/dev/null 2>&1 && printf '%s' "$line" | jq -e '.verdict=="deny"' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc $line"
  GT_XENV=(HARNESS_GUARD_NO_ASK=1)
  rc="$(gt_guard "$hooks" Bash M P 'rm notes.txt')"
  chk "A3 HARNESS_GUARD_NO_ASK=1 on the main thread: rc 2, permissionDecision deny" \
      "$([ "$rc" = 2 ] && jq -e '.hookSpecificOutput.permissionDecision=="deny"' "$GT_OUT" >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc"
  GT_XENV=()
  rc="$(gt_guard "$hooks" Bash M P 'rm src/a.py')"
  chk "A5 an allowed command (clean tracked file) prints no JSON: rc 0, empty stdout" "$([ "$rc" = 0 ] && [ ! -s "$GT_OUT" ] && echo 1 || echo 0)" "rc=$rc"
  rc="$(gt_guard "$hooks" Bash M P 'echo hello')"
  chk "A5 a command with no delete verb prints no JSON: rc 0, empty stdout" "$([ "$rc" = 0 ] && [ ! -s "$GT_OUT" ] && echo 1 || echo 0)" "rc=$rc"

  # ---------------- I: crash -> DG-INTERNAL ----------------
  # Broken dependency, not an edit of the production logic: a copy of the hooks whose
  # harness-lib.sh additionally redefines jq so that building the deny JSON crashes with exit 77.
  mkdir -p "$GT_BASE/hooks-broken" && cp "$hooks"/*.sh "$GT_BASE/hooks-broken/" \
    && printf '\njq() { if [ "${1:-}" = -cn ]; then exit 77; fi; command jq -b "$@"; }\n' >>"$GT_BASE/hooks-broken/harness-lib.sh"
  rc="$(gt_guard "$GT_BASE/hooks-broken" Bash M P 'rm notes.txt')"
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
  first="$(head -n1 "$GT_ERR" | tr -d '\r')"
  chk "I crash: rc 2" "$([ "$rc" = 2 ] && echo 1 || echo 0)" "rc=$rc"
  chk "I crash: stdout JSON deny with DG-INTERNAL reason" \
      "$([[ $reason == "harness destructive-guard DG-INTERNAL: guard FAILED (internal error"* ]] && [ "$(jq -r .hookSpecificOutput.permissionDecision "$GT_OUT" | tr -d '\r')" = deny ] && echo 1 || echo 0)" "reason: $reason"
  chk "I crash: first stderr line equals the reason" "$([ -n "$reason" ] && [ "$first" = "$reason" ] && echo 1 || echo 0)"
  chk "I crash: never says 'blocked' (reason, systemMessage, stderr)" \
      "$([[ ${reason,,} == *blocked* ]] || [[ "$(jq -r .systemMessage "$GT_OUT" | tr -d '\r')" == *[Bb]locked* ]] || grep -qi blocked "$GT_ERR" && echo 0 || echo 1)"

  # ---------------- L: decision log ----------------
  # (the log, redaction, rotation and byte-identity checks below are about the deny path and its
  # exact output: they run with the main-thread ask switched off)
  GT_XENV=(HARNESS_GUARD_NO_ASK=1)
  rm -rf "$GT_CFG/harness/log"
  rc="$(gt_guard "$hooks" Bash M P 'API_TOKEN=sekrit-value-1 DB_PASSWORD="hunter two" rm notes.txt AKIAABCDEFGHIJKLMNOP aaaaaaaaaabbbbbbbbbbccccccccccdddddddddd https://bob:pw9@h.example/x')"
  local line; line="$(tail -n1 "$LOG" 2>/dev/null)"
  chk "L1 deny wrote a JSONL line" "$([ -n "$line" ] && printf '%s' "$line" | jq -e . >/dev/null 2>&1 && echo 1 || echo 0)" "line: $line"
  chk "L1 required fields present" \
      "$(printf '%s' "$line" | jq -e 'has("ts") and has("root") and has("cwd") and has("sid") and has("who") and .guard=="destructive-guard" and (.rule|startswith("DG-")) and .verdict=="deny" and (.cmd_sha256|length==64) and has("cmd") and (.targets|length>=1 and length<=3) and (.ms|type=="number")' >/dev/null 2>&1 && echo 1 || echo 0)" "$line"
  chk "L1 who=main and project root basename is the repo dir" "$(printf '%s' "$line" | jq -e '.who=="main" and .root=="P" and .sid=="gsess1"' >/dev/null 2>&1 && echo 1 || echo 0)" "$line"
  chk "L2 secrets redacted (token, password, AKIA, long token, url creds)" \
      "$([[ $line == *sekrit* || $line == *hunter* || $line == *AKIAABC* || $line == *aaaaaaaaaabbbbbbbbbb* || $line == *pw9* ]] && echo 0 || echo 1)" "$line"
  chk "L2 redaction left the command readable (rm still visible, *** marker present)" "$([[ $line == *'rm notes.txt'* && $line == *'***'* ]] && echo 1 || echo 0)" "$line"
  chk "L2 sha256 is of the ORIGINAL command" \
      "$([ "$(printf '%s' "$line" | jq -r .cmd_sha256)" = "$(printf '%s' 'API_TOKEN=sekrit-value-1 DB_PASSWORD="hunter two" rm notes.txt AKIAABCDEFGHIJKLMNOP aaaaaaaaaabbbbbbbbbbccccccccccdddddddddd https://bob:pw9@h.example/x' | sha256sum | cut -d' ' -f1)" ] && echo 1 || echo 0)"
  local sub; rc="$(gt_guard "$hooks" Bash S P 'rm notes.txt')"; line="$(tail -n1 "$LOG")"
  chk "L3 subagent row has who=<agent id>" "$(printf '%s' "$line" | jq -e '.who|startswith("a1")' >/dev/null 2>&1 && echo 1 || echo 0)" "$line"
  rc="$(gt_guard "$hooks" Bash M P 'rm src/a.py')"; line="$(tail -n1 "$LOG")"
  chk "L3 allow decided by git is logged (verdict allow, rc 0)" "$([ "$rc" = 0 ] && printf '%s' "$line" | jq -e '.verdict=="allow"' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc $line"
  local before after; before="$(wc -l < "$LOG")"
  rc="$(gt_guard "$hooks" Bash M P 'echo hello')"; after="$(wc -l < "$LOG")"
  chk "L3 fast-path exit (no delete verb) writes no row" "$([ "$rc" = 0 ] && [ "$before" = "$after" ] && echo 1 || echo 0)" "rows $before -> $after"
  # L7 (B4, S6): a main-thread rm of an untracked file in a registered .claude/worktrees/<w> is
  # allowed silently and logged under its own rule id with the file; the same rm from a subagent
  # is denied (DG-UNTRACKED); an allow decided by git alone keeps rule "allow".
  rc="$(gt_guard "$hooks" Bash M P 'rm .claude/worktrees/agent-x/o1.json')"; line="$(tail -n1 "$LOG")"
  chk "L7 S6 main-thread allow: rc 0, no stdout, no stderr" "$([ "$rc" = 0 ] && [ ! -s "$GT_OUT" ] && [ ! -s "$GT_ERR" ] && echo 1 || echo 0)" "rc=$rc"
  chk "L7 S6 allow logged: rule DG-S6-WORKTREE, verdict allow, who main, target is the worktree file" \
      "$(printf '%s' "$line" | jq -e '.rule=="DG-S6-WORKTREE" and .verdict=="allow" and .who=="main" and (.targets|length==1) and (.targets[0]|ascii_downcase|endswith(".claude/worktrees/agent-x/o1.json"))' >/dev/null 2>&1 && echo 1 || echo 0)" "$line"
  rc="$(gt_guard "$hooks" Bash S P 'rm .claude/worktrees/agent-x/o1.json')"; line="$(tail -n1 "$LOG")"
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
  chk "L7 same rm from a subagent: rc 2, DG-UNTRACKED reason, logged as a deny by the agent" \
      "$([ "$rc" = 2 ] && [[ $reason == "harness destructive-guard DG-UNTRACKED: "* ]] && printf '%s' "$line" | jq -e '.rule=="DG-UNTRACKED" and .verdict=="deny" and (.who|startswith("a1"))' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc $line"
  rc="$(gt_guard "$hooks" Bash M P 'rm -r .claude/worktrees/agent-x/o1.json')"; line="$(tail -n1 "$LOG")"
  chk "L7 recursive rm of the same file (main): rc 2, DG-UNTRACKED" "$([ "$rc" = 2 ] && printf '%s' "$line" | jq -e '.rule=="DG-UNTRACKED"' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc $line"
  rc="$(gt_guard "$hooks" Bash M P 'rm src/a.py')"; line="$(tail -n1 "$LOG")"
  chk "L7 an allow decided by git alone keeps rule 'allow' (no S6 tag)" "$([ "$rc" = 0 ] && printf '%s' "$line" | jq -e '.rule=="allow"' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$rc $line"

  # rotation at the cap (GUARD_LOG_MAX honoured by the lib; real default is 1 MiB)
  rm -rf "$GT_CFG/harness/log"; mkdir -p "$GT_CFG/harness/log"
  head -c 600 /dev/zero | tr '\0' 'x' > "$LOG"; echo >> "$LOG"
  GUARD_LOG_MAX=300 gt_guard "$hooks" Bash M P 'rm notes.txt' >/dev/null
  chk "L4 rotated to .1 at the cap" "$([ -f "$LOG.1" ] && [ "$(head -c 3 "$LOG.1")" = xxx ] && echo 1 || echo 0)"
  chk "L4 fresh log holds only the new row" "$([ "$(wc -l < "$LOG")" = 1 ] && jq -e . "$LOG" >/dev/null 2>&1 && echo 1 || echo 0)"
  chk "L4 no rotation lock left behind" "$([ ! -e "$LOG.lock" ] && echo 1 || echo 0)"
  mkdir "$LOG.lock"; head -c 600 /dev/zero | tr '\0' 'y' > "$LOG"; echo >> "$LOG"; rm -f "$LOG.1"
  GUARD_LOG_MAX=300 gt_guard "$hooks" Bash M P 'rm notes.txt' >/dev/null
  chk "L4 busy lock: rotation skipped, nothing waits, row still appended" "$([ ! -f "$LOG.1" ] && [ "$(tail -n1 "$LOG" | jq -r .verdict 2>/dev/null)" = deny ] && echo 1 || echo 0)"
  rmdir "$LOG.lock" 2>/dev/null

  # C6: a broken log dir changes nothing (rc, stdout, stderr byte-identical)
  local cmdv='rm notes.txt' rc1 rc2 rc3
  rm -rf "$GT_CFG/harness/log"
  rc1="$(gt_guard "$hooks" Bash M P "$cmdv")"; cp "$GT_OUT" "$GT_BASE/c1.out"; cp "$GT_ERR" "$GT_BASE/c1.err"
  rm -rf "$GT_CFG/harness/log"; echo "i am a file, not a directory" > "$GT_CFG/harness/log"     # mkdir -p fails
  rc2="$(gt_guard "$hooks" Bash M P "$cmdv")"; cp "$GT_OUT" "$GT_BASE/c2.out"; cp "$GT_ERR" "$GT_BASE/c2.err"
  chk "L5 unwritable log dir: rc identical (deny)" "$([ "$rc1" = 2 ] && [ "$rc2" = 2 ] && echo 1 || echo 0)" "rc $rc1 / $rc2"
  chk "L5 unwritable log dir: stdout byte-identical" "$(cmp -s "$GT_BASE/c1.out" "$GT_BASE/c2.out" && echo 1 || echo 0)"
  chk "L5 unwritable log dir: stderr byte-identical" "$(cmp -s "$GT_BASE/c1.err" "$GT_BASE/c2.err" && echo 1 || echo 0)"
  chk "L5 the broken path was really not logged to" "$([ -f "$GT_CFG/harness/log" ] && [ "$(head -c 6 "$GT_CFG/harness/log")" = "i am a" ] && echo 1 || echo 0)"
  # allow verdict also unchanged
  rm -rf "$GT_CFG/harness/log"; rc1="$(gt_guard "$hooks" Bash M P 'rm src/a.py')"; cp "$GT_OUT" "$GT_BASE/c1.out"; cp "$GT_ERR" "$GT_BASE/c1.err"
  rm -rf "$GT_CFG/harness/log"; echo f > "$GT_CFG/harness/log"; rc3="$(gt_guard "$hooks" Bash M P 'rm src/a.py')"
  chk "L5 unwritable log dir: allow stays allow, no output" "$([ "$rc1" = 0 ] && [ "$rc3" = 0 ] && cmp -s "$GT_BASE/c1.out" "$GT_OUT" && cmp -s "$GT_BASE/c1.err" "$GT_ERR" && echo 1 || echo 0)"

  # L6 regression: a cwd with no "/" left to strip (a bare drive "C:", a relative "x") once made the
  # logger's project-root walk loop forever (the hook hung). It must terminate and still log.
  local cw hang_rc hang_log
  for cw in 'C:' 'x' 'Z:\no\such\dir'; do
    rm -rf "$GT_CFG/harness/log"
    jq -cn --arg d "$cw" --arg s "$GT_SID" '{tool_name:"Bash",tool_input:{command:"rm notes.txt"},cwd:$d,session_id:$s}' \
      | timeout 120 env HOME="$GT_HOME" TEMP="$(gt_native "$GT_TEMP")" TMP="$(gt_native "$GT_TEMP")" TMPDIR="$GT_TEMP" CLAUDE_CONFIG_DIR="$GT_CFG" \
          bash "$hooks/destructive-guard.sh" >/dev/null 2>&1; hang_rc=$?
    hang_log="$(tail -n1 "$GT_CFG/harness/log/guard-decisions.jsonl" 2>/dev/null)"
    chk "L6 cwd '$cw': hook terminates (rc ${hang_rc}, not a timeout) and a row is logged" \
        "$([ "$hang_rc" != 124 ] && printf '%s' "$hang_log" | jq -e '.guard=="destructive-guard"' >/dev/null 2>&1 && echo 1 || echo 0)" "rc=$hang_rc log=$hang_log"
  done

  # ---------------- T: self-timeout -> DG-TIMEOUT (batch B1b) ----------------
  GT_XENV=()   # ask enabled: a timeout on the main thread must still be a hard deny
  # Test-only hang: honoured only with HARNESS_GUARD_TESTING=1. The analysis child records
  # "<child pid> <grandchild pid>" and never finishes; only the watchdog can end it.
  local hp="$GT_BASE/hang.pids" rows0 rows1 t_s t_e p alive=0 npid=0 tmpl
  rm -rf "$GT_CFG/harness/log"; mkdir -p "$GT_CFG/harness/log"; : > "$LOG"; : > "$hp"
  rows0="$(wc -l < "$LOG")"; t_s=$SECONDS
  rc="$(HARNESS_GUARD_TESTING=1 HARNESS_GUARD_TEST_HANG="$hp" HARNESS_GUARD_TIMEOUT=3 gt_guard "$hooks" Bash M P 'rm notes.txt')"
  t_e=$((SECONDS - t_s)); rows1="$(wc -l < "$LOG")"
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$GT_OUT" 2>/dev/null | tr -d '\r')"
  first="$(head -n1 "$GT_ERR" | tr -d '\r')"
  chk "T1 timeout: rc 2" "$([ "$rc" = 2 ] && echo 1 || echo 0)" "rc=$rc"
  chk "A4 main thread, ask enabled, forced timeout: hard deny (rc 2, permissionDecision deny, never ask)" \
      "$([ "$rc" = 2 ] && [ "$(jq -r .hookSpecificOutput.permissionDecision "$GT_OUT" | tr -d '\r')" = deny ] && echo 1 || echo 0)" "rc=$rc"
  chk "T1 timeout: the hang hook really ran (pids recorded)" "$([ -s "$hp" ] && echo 1 || echo 0)"
  chk "T1 timeout: answered within the limit + slack (${t_e}s for a 3 s limit)" "$([ "$t_e" -le 15 ] && echo 1 || echo 0)"
  chk "T1 timeout: stdout is exactly one JSON object" "$([ "$(jq -s 'length' "$GT_OUT" 2>/dev/null | tr -d '\r')" = 1 ] && echo 1 || echo 0)" "$(head -c 300 "$GT_OUT")"
  chk "T1 timeout: permissionDecision deny, reason 'harness destructive-guard DG-TIMEOUT: guard TIMED OUT'" \
      "$([[ $reason == "harness destructive-guard DG-TIMEOUT: guard TIMED OUT"* ]] && [ "$(jq -r .hookSpecificOutput.permissionDecision "$GT_OUT" | tr -d '\r')" = deny ] && echo 1 || echo 0)" "reason: $reason"
  chk "T1 timeout: first stderr line equals the reason" "$([ -n "$reason" ] && [ "$first" = "$reason" ] && echo 1 || echo 0)" "stderr1: ${first:0:120}"
  chk "T1 timeout: reason has an alternative, <= 900 chars, no script-file advice" \
      "$([[ $reason == *" Instead: "* ]] && [ "${#reason}" -le 900 ] && ! [[ ${reason,,} =~ (into|in)\ a\ (script|file)|script\ file ]] && echo 1 || echo 0)"
  chk "T1 timeout: never says 'blocked' (reason, systemMessage, stderr)" \
      "$([[ ${reason,,} == *blocked* ]] || [[ "$(jq -r .systemMessage "$GT_OUT" | tr -d '\r')" == *[Bb]locked* ]] || grep -qi blocked "$GT_ERR" && echo 0 || echo 1)"
  line="$(tail -n1 "$LOG" 2>/dev/null)"
  chk "T1 timeout: exactly one decision-log row, rule DG-TIMEOUT" \
      "$([ "$((rows1 - rows0))" = 1 ] && printf '%s' "$line" | jq -e '.guard=="destructive-guard" and .rule=="DG-TIMEOUT" and .verdict=="timeout"' >/dev/null 2>&1 && echo 1 || echo 0)" "rows $rows0 -> $rows1: $line"
  sleep 1
  for p in $(cat "$hp" 2>/dev/null); do npid=$((npid+1)); kill -0 "$p" 2>/dev/null && alive=$((alive+1)); done
  chk "T1 timeout: no child process left behind (child + grandchild of the analysis)" "$([ "$npid" = 2 ] && [ "$alive" = 0 ] && echo 1 || echo 0)" "pids=$(cat "$hp" 2>/dev/null) alive=$alive"
  for p in $(cat "$hp" 2>/dev/null); do kill -KILL "$p" 2>/dev/null; done   # (only if the check above failed)
  tmpl="$(ls "$GT_TEMP"/dg-guard.* 2>/dev/null | wc -l)"
  chk "T1 timeout: no private output files left in TMPDIR" "$([ "$tmpl" = 0 ] && echo 1 || echo 0)" "$tmpl left"
  # The hang hook needs the test flag; without it the hook is inert and verdicts are unchanged.
  GT_XENV=(HARNESS_GUARD_NO_ASK=1)
  rm -rf "$GT_CFG/harness/log"
  rc1="$(gt_guard "$hooks" Bash M P 'rm notes.txt')"; cp "$GT_OUT" "$GT_BASE/t1.out"; cp "$GT_ERR" "$GT_BASE/t1.err"
  : > "$hp"; rc2="$(HARNESS_GUARD_TEST_HANG="$hp" HARNESS_GUARD_TIMEOUT=abc gt_guard "$hooks" Bash M P 'rm notes.txt')"
  chk "T2 normal deny unaffected (hang var without test flag, invalid limit): rc, stdout, stderr byte-identical" \
      "$([ "$rc1" = 2 ] && [ "$rc2" = 2 ] && [ ! -s "$hp" ] && cmp -s "$GT_BASE/t1.out" "$GT_OUT" && cmp -s "$GT_BASE/t1.err" "$GT_ERR" && echo 1 || echo 0)" "rc $rc1/$rc2"
  chk "T2 normal deny: rule DG-UNTRACKED, one JSON object" \
      "$([ "$(jq -s 'length' "$GT_OUT" 2>/dev/null | tr -d '\r')" = 1 ] && [[ "$(jq -r .hookSpecificOutput.permissionDecisionReason "$GT_OUT" | tr -d '\r')" == "harness destructive-guard DG-UNTRACKED: "* ]] && echo 1 || echo 0)"
  rc="$(HARNESS_GUARD_TIMEOUT=30 gt_guard "$hooks" Bash M P 'rm src/a.py')"
  chk "T2 normal allow unaffected: rc 0, no stdout, no stderr" "$([ "$rc" = 0 ] && [ ! -s "$GT_OUT" ] && [ ! -s "$GT_ERR" ] && echo 1 || echo 0)" "rc=$rc"
  rc="$(gt_guard "$hooks" Bash M P 'echo hello')"
  chk "T2 fast path unaffected: rc 0, no stdout, no stderr" "$([ "$rc" = 0 ] && [ ! -s "$GT_OUT" ] && [ ! -s "$GT_ERR" ] && echo 1 || echo 0)" "rc=$rc"
  tmpl="$(ls "$GT_TEMP"/dg-guard.* 2>/dev/null | wc -l)"
  chk "T2 normal runs leave no private output files in TMPDIR" "$([ "$tmpl" = 0 ] && echo 1 || echo 0)" "$tmpl left"

  echo "=== guard-msg-tests: $MT_PASS pass, $MT_FAIL fail in $((SECONDS-t0))s ==="
  [ "$MT_FAIL" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then mt_main "$@"; exit $?; fi
