# Workflow tests for ContextHarness v2 — sourced by run-tests.sh (shares its
# pass/fail/skip counters, $REPO and $SANDBOX). Everything runs against synthetic
# hook payloads in throwaway directories; no model calls, no real ~/.claude.

if ! jq_available || ! command -v git >/dev/null 2>&1; then
  skip "T34-T45 workflow tests need jq and git"
  return 0 2>/dev/null || exit 0
fi

HK="$REPO/hooks"
CLI="$REPO/scripts/harness"
wf_n=0
# new_env: fresh config dir + fresh git project; sets CFG, PROJ, SID
new_env() {
  wf_n=$((wf_n+1))
  CFG="$SANDBOX/wf$wf_n/cfg"; PROJ="$SANDBOX/wf$wf_n/proj"; SID="sess$wf_n"
  mkdir -p "$CFG" "$PROJ"
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && echo 'print("hi")' > app.py && echo '# readme' > README.md && git add -A && git commit -qm init )
}
# hook <script> <json-payload>  -> stdout in $OUT, exit code in $RC
hook() { OUT="$(printf '%s' "$2" | CLAUDE_CONFIG_DIR="$CFG" bash "$HK/$1.sh" 2>"$SANDBOX/hook.err")"; RC=$?; }
payload() {  # payload <event> <extra-json-object>
  jq -cn --arg s "$SID" --arg c "$PROJ" --arg e "$1" --argjson x "${2:-{\}}" \
    '{session_id:$s,cwd:$c,hook_event_name:$e,permission_mode:"default",prompt_id:"p1"} + $x'
}
j_edit() { hook journal "$(payload PostToolUse "$(jq -cn --arg f "$1" '{tool_name:"Edit",tool_input:{file_path:$f}}')")"; }
j_exec() { hook journal "$(payload "${2:-PostToolUse}" "$(jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}')")"; }
stop()   { hook stop-gate "$(payload Stop "$(jq -cn --arg m "${1:-All done.}" --arg p "${2:-p1}" '{stop_hook_active:false,last_assistant_message:$m,prompt_id:$p}')")"; }
is_block() { printf '%s' "$OUT" | jq -e '.decision=="block"' >/dev/null 2>&1; }

# ---------------------------------------------------------------- T34 installer profile
H="$SANDBOX/t34"; mkdir -p "$H/.claude"
printf '%s\n' '{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"/usr/bin/true"}]}]}}' > "$H/.claude/settings.json"
HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1
ST="$H/.claude/settings.json"
ok=1; for h in context-meter destructive-guard journal stop-gate session-state; do
  [ -x "$H/.claude/hooks/$h.sh" ] && grep -q "$h.sh" "$ST" || ok=0; done
[ "$ok" = 1 ] && jq empty "$ST" 2>/dev/null && pass "T34a --recommended installs and registers all five hooks, valid JSON" || fail "T34a recommended profile incomplete"
[ "$(jq -r '.model' "$ST")" = opus ] && grep -q '/usr/bin/true' "$ST" && pass "T34b pre-existing settings and user hook preserved" || fail "T34b user settings lost"
[ "$(jq -r '[.hooks.PostToolUseFailure[]?.hooks[]?.command]|length' "$ST")" = 1 ] \
  && [ "$(jq -r '[.hooks.Stop[]?.hooks[]?|select(.command|contains("stop-gate"))|.timeout]|.[0]' "$ST")" = 300 ] \
  && pass "T34c journal registered for failures too; stop-gate carries its timeout" || fail "T34c event wiring wrong"
cp "$ST" "$SANDBOX/t34.before"; HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1
cmp -s "$SANDBOX/t34.before" "$ST" && pass "T34d --recommended is idempotent" || fail "T34d settings changed on re-run"
mkdir -p "$SANDBOX/docagy"; printf '#!/bin/sh\necho gemini-4-neon-high\n' > "$SANDBOX/docagy/agy"; chmod +x "$SANDBOX/docagy/agy"
PATH="$SANDBOX/docagy:$PATH" HOME="$H" bash "$H/.claude/scripts/harness" doctor >"$SANDBOX/t34.doc" 2>&1
grep -q 'hook stop-gate: installed and registered' "$SANDBOX/t34.doc" && grep -q "version $(cat "$REPO/VERSION")" "$SANDBOX/t34.doc" \
  && pass "T34e harness doctor reports version and live hooks" || fail "T34e doctor output wrong: $(head -3 "$SANDBOX/t34.doc")"
HOME="$H" bash "$REPO/install.sh" --remove-workflow-hooks >/dev/null 2>&1
! grep -q 'stop-gate.sh\|journal.sh\|session-state.sh' "$ST" && grep -q 'context-meter.sh' "$ST" && grep -q '/usr/bin/true' "$ST" \
  && pass "T34f --remove-workflow-hooks strips only the workflow hooks" || fail "T34f removal wrong"
# Upgrade over an install that still has the retired ops-guard registered (under its old
# "Bash|Read" matcher and the later one, plus a user hook in the same group): a plain install
# takes the entries and the script out, keeps every other hook, and is idempotent.
H="$SANDBOX/t34g"; mkdir -p "$H/.claude"; HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1; ST="$H/.claude/settings.json"
OGP="$H/.claude/hooks/ops-guard.sh"; printf '#!/usr/bin/env bash\nexit 0\n' > "$OGP"; chmod +x "$OGP"
jq --arg c "$OGP" '.hooks.PreToolUse += [{matcher:"Bash|Read",hooks:[{type:"command",command:$c},{type:"command",command:"/usr/bin/mine"},{type:"command",command:"/opt/custom/ops-guard.sh"}]},{matcher:"Bash|Read|Write|Edit|MultiEdit|NotebookEdit",hooks:[{type:"command",command:$c}]}]' "$ST" > "$ST.t" && mv "$ST.t" "$ST"
grep -c 'ops-guard.sh' "$ST" > "$SANDBOX/t34g.n0"
others_before="$(jq -S --arg o "$OGP" '[.hooks[][]?.hooks[]?.command | select(. != $o)] | sort' "$ST")"
HOME="$H" bash "$REPO/install.sh" >/dev/null 2>&1
others_after="$(jq -S --arg o "$OGP" '[.hooks[][]?.hooks[]?.command | select(. != $o)] | sort' "$ST")"
cp "$ST" "$SANDBOX/t34g.before"; HOME="$H" bash "$REPO/install.sh" >/dev/null 2>&1; same=0; cmp -s "$SANDBOX/t34g.before" "$ST" && same=1
[ "$(cat "$SANDBOX/t34g.n0")" = 3 ] && ! grep -qF "$OGP" "$ST" && [ "$(grep -c 'ops-guard' "$ST")" = 1 ] && grep -qF '/opt/custom/ops-guard.sh' "$ST" && [ ! -e "$OGP" ] && [ "$others_before" = "$others_after" ] && grep -q '/usr/bin/mine' "$ST" \
  && [ -x "$H/.claude/hooks/destructive-guard.sh" ] && grep -q 'destructive-guard.sh' "$ST" && grep -q 'journal.sh' "$ST" && jq empty "$ST" 2>/dev/null && [ "$same" = 1 ] \
  && pass "T34g upgrade removes a registered ops-guard (every matcher) and its script, keeps the other hooks, and is idempotent" \
  || fail "T34g n0=$(cat "$SANDBOX/t34g.n0") left=$(grep -c 'ops-guard' "$ST") file=$([ -e "$OGP" ] && echo present || echo gone) same=$same"
# A user's own unrelated hook that merely shares the name (/opt/custom/ops-guard.sh) must also survive
# --uninstall, which removes the harness's own ops-guard entry (put back here) but nothing else.
jq --arg c "$OGP" '.hooks.PreToolUse += [{matcher:"Bash",hooks:[{type:"command",command:$c}]}]' "$ST" > "$ST.t" && mv "$ST.t" "$ST"
HOME="$H" bash "$REPO/install.sh" --uninstall >/dev/null 2>&1
[ "$(jq -r '[.hooks[][]?.hooks[]?.command | select(contains("ops-guard"))] | join(",")' "$ST")" = /opt/custom/ops-guard.sh ] && grep -qF '/usr/bin/mine' "$ST" && jq empty "$ST" 2>/dev/null   && pass "T34g2 a user's own /opt/custom/ops-guard.sh hook survives install and uninstall; only the harness's own ops-guard entries are removed"   || fail "T34g2 custom ops-guard hook mishandled: $(jq -c '[.hooks[][]?.hooks[]?.command]' "$ST")"

# ---------------------------------------------------------------- T35 rollback / uninstall
H="$SANDBOX/t35"; mkdir -p "$H/.claude"
printf 'my own notes\n' > "$H/.claude/CLAUDE.md"; printf '%s\n' '{"model":"sonnet"}' > "$H/.claude/settings.json"
cp "$H/.claude/CLAUDE.md" "$SANDBOX/t35.md"; cp "$H/.claude/settings.json" "$SANDBOX/t35.json"
HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1
touch "$H/.claude/codex-routing.on"; mkdir -p "$H/.claude/harness"; echo keep > "$H/.claude/harness/trust"
HOME="$H" bash "$REPO/install.sh" --rollback >/dev/null 2>&1
cmp -s "$SANDBOX/t35.md" "$H/.claude/CLAUDE.md" && cmp -s "$SANDBOX/t35.json" "$H/.claude/settings.json" \
  && [ ! -e "$H/.claude/agents/scout.md" ] && [ ! -e "$H/.claude/hooks/stop-gate.sh" ] \
  && pass "T35a --rollback restores CLAUDE.md and settings.json byte-for-byte and removes installed files" || fail "T35a rollback incomplete"
[ -e "$H/.claude/codex-routing.on" ] && [ "$(cat "$H/.claude/harness/trust")" = keep ] \
  && pass "T35b rollback leaves operator data (Codex toggle, trust list) alone" || fail "T35b rollback touched operator data"
HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1; HOME="$H" bash "$REPO/install.sh" --uninstall >/dev/null 2>&1
grep -q 'my own notes' "$H/.claude/CLAUDE.md" && ! grep -q 'model-harness' "$H/.claude/CLAUDE.md" \
  && [ "$(jq -r '.model' "$H/.claude/settings.json")" = sonnet ] && ! grep -q 'stop-gate' "$H/.claude/settings.json" && [ ! -e "$H/.claude/skills/verify" ] \
  && pass "T35c --uninstall removes block, hooks, skills; keeps the operator's own content" || fail "T35c uninstall wrong"
HOME="$SANDBOX/t35x" bash "$REPO/install.sh" --rollback >/dev/null 2>&1 && fail "T35d rollback with no backup should fail" || pass "T35d --rollback with nothing to restore fails cleanly"

# ---------------------------------------------------------------- T36 journal + loop detector
new_env
j_edit "$PROJ/app.py"; j_exec "ls -la"; j_exec "python3 app.py"
J="$CFG/harness/state/$SID/journal.jsonl"
[ "$(jq -rs 'length' "$J")" = 3 ] && [ "$(jq -rs '.[1].ev' "$J")" = false ] && [ "$(jq -rs '.[2].ev' "$J")" = true ] \
  && pass "T36a journal records edits and commands; listing is not evidence, running code is" || fail "T36a journal content wrong: $(cat "$J" 2>/dev/null | head -3)"
j_exec "npm test" PostToolUseFailure; a="$OUT"; j_exec "npm test" PostToolUseFailure; b="$OUT"; j_exec "npm test" PostToolUseFailure; c="$OUT"
[ -z "$a" ] && [ -z "$b" ] && printf '%s' "$c" | jq -e '.hookSpecificOutput.additionalContext|test("failed 3 times")' >/dev/null 2>&1 \
  && pass "T36b third identical failure in a row injects a change-strategy instruction (not before)" || fail "T36b loop detector: a=[$a] b=[$b] c=[$c]"
j_exec "npm test" PostToolUseFailure; [ -z "$OUT" ] && pass "T36c loop warning fires once, not on every further failure" || fail "T36c repeated nagging"
j_edit "$PROJ/app.py"; j_exec "npm test" PostToolUseFailure; j_exec "npm test" PostToolUseFailure
[ -z "$OUT" ] && pass "T36d an edit in between resets the count (red-green cycles are not loops)" || fail "T36d edit did not reset"
printf '' | CLAUDE_CONFIG_DIR="$CFG" bash "$HK/journal.sh"; [ $? -eq 0 ] && printf 'not json' | CLAUDE_CONFIG_DIR="$CFG" bash "$HK/journal.sh" && pass "T36e journal fails open on empty/garbage input" || fail "T36e journal not fail-open"
j_exec '"ls"'; j_exec 'env ls'; j_exec "'cat' app.py"
[ "$(tail -n 3 "$J" | jq -rs 'map(.ev)|join(",")')" = "false,false,false" ] && { j_exec 'env python3 app.py'; [ "$(tail -n 1 "$J" | jq -r .ev)" = true ]; } \
  && pass "T36f quoted / env-prefixed listing commands are not evidence; env-prefixed code runs are" || fail "T36f evidence classification: $(tail -n 4 "$J")"
# A torn (newline-less) record swallows the next append into one corrupt line; the
# reader must survive it, so the loop warning still fires (by the 4th failure).
printf '{"t":1,"k":"ed' >> "$J"; got=""
for i in 1 2 3 4; do j_exec "npm run t36g" PostToolUseFailure; printf '%s' "$OUT" | grep -q 'failed 3 times' && got="$got$i"; done
[ -n "$got" ] && pass "T36g a torn journal line does not disable the loop detector (fired at failure $got)" || fail "T36g loop detector dead after torn line: $(tail -n 3 "$J")"
# S3: a file writer anywhere at a word boundary marks the command as may-write (w);
# read-only commands do not.
bad=""
while IFS= read -r c; do [ -n "$c" ] || continue; j_exec "$c"; [ "$(tail -n 1 "$J" | jq -r .w)" = true ] || bad="$bad | not w: $c"; done <<'W'
sed -i.bak s/a/b/ app.py
for f in *.py; do sed -i s/a/b/ $f; done
find . -name x -exec sed -i s/a/b/ {} +
(sed -i s/a/b/ app.py)
env LC_ALL=C sed -i s/a/b/ app.py
if true; then sed -i s/a/b/ app.py; fi
perl -pi -e s/a/b/ app.py
bash -c 'cp a b'
echo x > app.py
bash -c "echo x > app.py"
printf '%s\n' "a" > "out file.py"
echo "it's"; sed -i s/a/b/ app.py
W
while IFS= read -r c; do [ -n "$c" ] || continue; j_exec "$c"; [ "$(tail -n 1 "$J" | jq -r .w)" = false ] || bad="$bad | w: $c"; done <<'R'
git status
sed -n 1p app.py
grep -n trust-verify README.md
npm test 2>&1 | tail
awk '{print $1}' app.py
git log --oneline
grep -rn "rm -rf" scripts/
echo "use cp to copy"
awk '$3 > 100' data.csv
jq '.items[] | select(.n > 1)' x.json
git log --format='%h -> %s' -5
git stash list
rg -n 'dd ' src
grep -c "touch " Makefile
python3 -c "print(1>0)"
R
[ -z "$bad" ] && pass "T36h may-write detection: sed -i.bak, for…do, find -exec, (…), env X=1, if…then, perl -pi, bash -c, > file; not git status/sed -n/grep/awk, nor writer words or > inside quotes" || fail "T36h:$bad"
j_exec 'env -u X ls'; j_exec 'nice -n 5 ls'; j_exec 'timeout -k 5 60 cat app.py'; j_exec 'timeout 60 python3 app.py'
[ "$(tail -n 4 "$J" | jq -rs 'map(.ev)|join(",")')" = "false,false,false,true" ] \
  && pass "T36i wrapper option operands (env -u X, nice -n 5, timeout -k 5 60) do not hide the real command from the evidence check" || fail "T36i: $(tail -n 4 "$J" | jq -rs 'map(.ev)|join(",")')"
# SF7: words that only close or open a compound command (fi done esac } )) are not evidence.
bad=""
for c in 'if [ -f x ]; then cat x; fi' 'for f in *.py; do cat $f; done' '{ ls; }' 'case x in a) ls;; esac' '(cd sub && ls)' 'find . -name "*.py" | xargs grep TODO'; do
  j_exec "$c"; [ "$(tail -n 1 "$J" | jq -r .ev)" = false ] || bad="$bad | ev: $c"; done
for c in 'for f in a.py; do python3 $f; done' 'if pytest; then echo ok; fi' 'xargs -n 1 pytest'; do
  j_exec "$c"; [ "$(tail -n 1 "$J" | jq -r .ev)" = true ] || bad="$bad | not ev: $c"; done
[ -z "$bad" ] && pass "T36j fi/done/esac/}/) and xargs-wrapped reads are not evidence; code run inside if/for/xargs is" || fail "T36j:$bad"

# ---------------------------------------------------------------- T37 stop-gate
new_env; stop; [ -z "$OUT" ] && [ "$RC" = 0 ] && pass "T37a nothing done this session -> never blocks" || fail "T37a blocked an idle session"
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
echo 'print("changed")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'ran nothing' && pass "T37b code edited, nothing run -> blocks with the reason" || fail "T37b did not block: $OUT"
stop; printf '%s' "$OUT" | jq -e '.systemMessage|test("UNVERIFIED")' >/dev/null 2>&1 && ! is_block \
  && pass "T37c second stop on the same request releases and tells the operator UNVERIFIED (bounded, no loop)" || fail "T37c not released: $OUT"
stop "Done." p2; is_block && pass "T37d the block budget resets on the operator's next request" || fail "T37d budget did not reset"
sleep 1; j_exec "ls"; stop "Done." p3; is_block && pass "T37e a read-only command does not count as verification" || fail "T37e ls satisfied the gate"
j_exec "python3 app.py"; stop "Done." p4; [ -z "$OUT" ] && pass "T37f running the code after the change satisfies weak mode" || fail "T37f still blocked: $OUT"
stop "Done." p5; [ -z "$OUT" ] && pass "T37g an already-verified state is not re-checked" || fail "T37g re-blocked verified state"
new_env; echo 'more docs' >> "$PROJ/README.md"; j_edit "$PROJ/README.md"; stop
[ -z "$OUT" ] && pass "T37h doc-only changes never block" || fail "T37h blocked a docs edit"
new_env; echo 'x=1' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "I changed the default. Should I also update the config?"
[ -z "$OUT" ] && pass "T37i a question to the operator is not treated as a claim of completion" || fail "T37i blocked a question"
hook stop-gate "$(payload Stop '{"last_assistant_message":"done"}' | jq -c '.permission_mode="plan"')"; [ -z "$OUT" ] && pass "T37j plan mode is never gated" || fail "T37j gated plan mode"
hook stop-gate "$(payload Stop '{"last_assistant_message":"done","agent_id":"a1","agent_type":"executor"}')"; [ -z "$OUT" ] && pass "T37k subagent stops are not gated (the orchestrator is)" || fail "T37k gated a subagent"
mkdir -p "$CFG/harness"; touch "$CFG/harness/off"; stop "Done." p9; [ -z "$OUT" ] && pass "T37l kill switch disables the gate" || fail "T37l kill switch ignored"
# recipe mode
new_env; mkdir -p "$PROJ/.claude/harness"
printf '#!/usr/bin/env bash\ntouch RECIPE_RAN\ngrep -q good app.py || { echo "ASSERTION app.py is not good"; exit 1; }\n' > "$PROJ/.claude/harness/verify.sh"
echo 'print("bad")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; j_exec "python3 app.py"
stop; [ ! -e "$PROJ/RECIPE_RAN" ] && pass "T37m an untrusted verify recipe is never executed" || fail "T37m ran an untrusted recipe"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
echo 'print("bad2")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." q1
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'ASSERTION app.py is not good' && [ -e "$PROJ/RECIPE_RAN" ] \
  && pass "T37n trusted recipe runs; its failure blocks and the output is handed back" || fail "T37n recipe failure not surfaced: $OUT"
echo 'print("good")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." q1
[ -z "$OUT" ] && grep -q PASSED "$CFG/harness/state/$SID/verify.last" && pass "T37o recipe passes after the fix -> allowed, result recorded" || fail "T37o still blocked after fix: $OUT"
echo 'exit 0' > "$PROJ/.claude/harness/verify.sh"; echo 'print("bad3")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; rm -f "${PROJ:?}/RECIPE_RAN"; stop "Done." q2
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'modified or removed after it was trusted' \
  && pass "T37p a recipe weakened after trust is not honoured (agent cannot rewrite its own exam)" || fail "T37p weakened recipe accepted: $OUT"
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'sleep 5\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 ); echo 'y=1' > "$PROJ/app.py"; j_edit "$PROJ/app.py"
OUT="$(payload Stop '{"last_assistant_message":"done"}' | CLAUDE_CONFIG_DIR="$CFG" HARNESS_VERIFY_TIMEOUT=1 bash "$HK/stop-gate.sh")"
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'timed out' && pass "T37q a recipe timeout is reported as a failure, not a pass" || fail "T37q timeout treated as pass: $OUT"
NG="$SANDBOX/nogit"; mkdir -p "$NG"; PROJ="$NG"; SID="nogit1"; CFG="$SANDBOX/nogitcfg"; mkdir -p "$CFG"
echo a > "$NG/a.py"; j_edit "$NG/a.py"; stop; is_block && pass "T37r works outside git (falls back to the edit journal)" || fail "T37r no block outside git: $OUT"
# F4: a changed recipe is not silently downgraded to weak mode
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'grep -q good app.py\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
echo 'exit 0' > "$PROJ/.claude/harness/verify.sh"; echo 'print("x")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; j_exec "python3 -c pass"; stop "Done." r1
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'modified or removed after it was trusted' && { stop "Done." r1
  printf '%s' "$OUT" | jq -e '.systemMessage|test("UNVERIFIED")' >/dev/null 2>&1 && ! grep -q EXERCISED "$CFG/harness/state/$SID/verify.last"; } \
  && pass "T37s a recipe changed after trust blocks even when code was run, then releases as UNVERIFIED (never EXERCISED)" || fail "T37s changed recipe downgraded: $OUT / $(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)"
# F2: edits made only through the shell still arm the gate
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
printf 'x=2\n' > "$PROJ/app.py"; j_exec "sed -i s/hi/x/ app.py"; stop
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'ran nothing' && pass "T37t a shell-only edit (sed -i) with nothing run blocks" || fail "T37t shell edit skipped the gate: $OUT"
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
j_exec "git status"; echo 'print("operator")' > "$PROJ/app.py"; stop
[ -z "$OUT" ] && pass "T37u read-only commands plus an operator's own edit do not arm the gate" || fail "T37u gated the operator's edit: $OUT"
# F9: a torn journal line must not disable the gate
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
printf '{"t":1,"k":"ed' >> "$CFG/harness/state/$SID/journal.jsonl"; echo 'print("torn")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop
is_block && pass "T37v a torn journal line does not disable the gate" || fail "T37v torn line disabled the gate: $OUT"
# F7: same size, same mtime, different content is still a change
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'grep -q good app.py\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
echo 'print("good")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." w1; o1="$OUT"
cp -p "$PROJ/app.py" "$SANDBOX/t37w.ref"; echo 'print("baad")' > "$PROJ/app.py"; touch -r "$SANDBOX/t37w.ref" "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." w2
[ -z "$o1" ] && is_block && pass "T37w a same-size edit with a preserved mtime is still detected (content fingerprint)" || fail "T37w fingerprint collision: o1=[$o1] o2=[$OUT]"
# F8: files changed while the recipe runs are not certified by that run
new_env; mkdir -p "$PROJ/.claude/harness"
printf '%s\n' 'n=$(cat .claude/harness/runs 2>/dev/null || echo 0); echo $((n+1)) > .claude/harness/runs; [ "$n" -ge 1 ] || echo "# m" >> app.py' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
echo 'print("y")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." p1; o1="$OUT"; l1="$(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)"
stop "Done." p2; o2="$OUT"; r2="$(cat "$PROJ/.claude/harness/runs")"; l2="$(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)"
stop "Done." p3; r3="$(cat "$PROJ/.claude/harness/runs")"
[ -z "$o1" ] && printf '%s' "$l1" | grep -q 'changed while it ran' && [ -z "$o2" ] && [ "$r2" = 2 ] && printf '%s' "$l2" | grep -q '^PASSED' \
  && ! printf '%s' "$l2" | grep -q 'changed while' && [ "$r3" = 2 ] \
  && pass "T37x edits made during the recipe run are re-verified at the next stop, then settle" || fail "T37x o1=[$o1] l1=[$l1] o2=[$o2] runs=$r2/$r3 l2=[$l2]"
# F13: no timeout binary -> the shell watchdog still bounds the recipe
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'sleep 20\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 ); echo 'y=2' > "$PROJ/app.py"; j_edit "$PROJ/app.py"
t0="$(date +%s)"; OUT="$(payload Stop '{"last_assistant_message":"done"}' | CLAUDE_CONFIG_DIR="$CFG" HARNESS_FORCE_WATCHDOG=1 HARNESS_VERIFY_TIMEOUT=1 bash "$HK/stop-gate.sh")"; el=$(( $(date +%s) - t0 ))
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'timed out' && [ "$el" -lt 15 ] \
  && pass "T37y without timeout/gtimeout the watchdog stops the recipe and reports a timeout (${el}s)" || fail "T37y watchdog: ${el}s $OUT"
# S1/S2: deleting a trusted recipe is "changed", never a drop to weak mode; the block
# does not tell the agent to restore a recipe it may not have touched.
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'grep -q good app.py\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && git add -A && git commit -qm recipe && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
rm "$PROJ/.claude/harness/verify.sh"; echo 'print("z")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; j_exec "python3 -c pass"; stop "Done." z1
r="$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)"
is_block && printf '%s' "$r" | grep -q 'modified or removed after it was trusted' && printf '%s' "$r" | grep -q 'If you did not, do not touch it' && ! printf '%s' "$r" | grep -q 'git checkout' \
  && pass "T37z a deleted trusted recipe blocks (never weak mode); the message does not tell the agent to restore it" || fail "T37z deleted recipe: $OUT"
# S7: edit, git commit, stop is still gated (HEAD recorded at session start; the
# session's own commit is journaled); once verified, the state stays verified
# (fingerprint stable; an empty commit changes nothing).
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
echo 'print("c")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; ( cd "$PROJ" && git commit -qam wip ); j_exec "git commit -qam wip"; stop "Done." c1; o1="$OUT"
j_exec "python3 app.py"; stop "Done." c2; o2="$OUT"; stop "Done." c3; o3="$OUT"
( cd "$PROJ" && git commit -q --allow-empty -m e ); j_exec "git commit -q --allow-empty -m e"; stop "Done." c4
printf '%s' "$o1" | jq -e '.decision=="block"' >/dev/null 2>&1 && [ -z "$o2" ] && [ -z "$o3" ] && [ -z "$OUT" ] && grep -q EXERCISED "$CFG/harness/state/$SID/verify.last" \
  && pass "T37za edit + git commit + stop is gated; after verification it stays verified" || fail "T37za o1=[$o1] o2=[$o2] o3=[$o3] o4=[$OUT]"
wf_n=$((wf_n+1)); CFG="$SANDBOX/wf$wf_n/cfg"; PROJ="$SANDBOX/wf$wf_n/proj"; SID="sess$wf_n"; mkdir -p "$CFG" "$PROJ"
( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t ); hook session-state "$(payload SessionStart '{"source":"startup"}')"
h0="$(cat "$CFG/harness/state/$SID/head" 2>/dev/null)"; echo 'x=1' > "$PROJ/a.py"; j_edit "$PROJ/a.py"; ( cd "$PROJ" && git add -A && git commit -qm first ); j_exec "git add -A && git commit -qm first"; stop
[ "$h0" = "-" ] && is_block && pass "T37zb a repository with no commit at session start: the first commit is still gated" || fail "T37zb unborn HEAD: head=[$h0] $OUT"
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"; echo 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef' > "$CFG/harness/state/$SID/head"
echo 'print("u")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; ( cd "$PROJ" && git commit -qam wip ); j_exec "git commit -qam wip"; stop; o1="$OUT"; e1="$(cat "$SANDBOX/hook.err")"
new_env; echo 'print("v")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; ( cd "$PROJ" && git commit -qam wip ); j_exec "git commit -qam wip"; stop
[ -z "$o1" ] && [ -z "$e1" ] && [ -z "$OUT" ] \
  && pass "T37zc a session-start HEAD that no longer exists, or none recorded (older session), falls back to working-tree changes" || fail "T37zc o1=[$o1] err=[$e1] o2=[$OUT]"
# Codex #3: outside git, a recipe that rewrites a journal-known file is re-run next stop.
NG2="$SANDBOX/nogit2"; mkdir -p "$NG2/.claude/harness"; PROJ="$NG2"; SID="nogit2"; CFG="$SANDBOX/nogit2cfg"; mkdir -p "$CFG"
printf '%s\n' 'n=$(cat runs 2>/dev/null || echo 0); echo $((n+1)) > runs; [ "$n" -ge 1 ] || echo "# m" >> app.py' > "$NG2/.claude/harness/verify.sh"
( cd "$NG2" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 ); echo 'x' > "$NG2/app.py"; j_edit "$NG2/app.py"
stop "Done." n1; o1="$OUT"; l1="$(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)"
stop "Done." n2; o2="$OUT"; r2="$(cat "$NG2/runs")"; stop "Done." n3; r3="$(cat "$NG2/runs")"
[ -z "$o1" ] && printf '%s' "$l1" | grep -q 'changed while it ran' && [ -z "$o2" ] && [ "$r2" = 2 ] && [ "$r3" = 2 ] \
  && pass "T37zd outside git, files the recipe rewrites are seen and re-verified at the next stop, then settle" || fail "T37zd o1=[$o1] l1=[$l1] o2=[$o2] runs=$r2/$r3"
# N-g: outside git, an unreadable journal record counts as a change (not fail-open).
PROJ="$SANDBOX/nogit3"; SID="nogit3"; CFG="$SANDBOX/nogit3cfg"; mkdir -p "$PROJ" "$CFG/harness/state/$SID"
j_exec "ls"; printf '{"t":1,"k":"ed' >> "$CFG/harness/state/$SID/journal.jsonl"; j_exec "ls"; stop "Done." g1; o1="$OUT"; j_exec "python3 -c pass"; stop "Done." g2
printf '%s' "$o1" | jq -e '.decision=="block"' >/dev/null 2>&1 && [ -z "$OUT" ] \
  && pass "T37ze outside git, a torn journal record counts as a change; running code afterwards satisfies it" || fail "T37ze o1=[$o1] o2=[$OUT]"
# Codex #7: changing ONLY the trusted recipe does not block but is surfaced once per request.
new_env; mkdir -p "$PROJ/.claude/harness"; echo 'exit 0' > "$PROJ/.claude/harness/verify.sh"; ( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 )
echo 'true' > "$PROJ/.claude/harness/verify.sh"; j_edit "$PROJ/.claude/harness/verify.sh"; stop "Done." m1; o1="$OUT"; stop "Done." m1; o2="$OUT"
printf '%s' "$o1" | jq -e '(.systemMessage|test("modified or removed after it was trusted")) and (.decision == null)' >/dev/null 2>&1 && [ -z "$o2" ] \
  && pass "T37zf a session that changes only the trusted recipe is not blocked but gets one visible note per request" || fail "T37zf o1=[$o1] o2=[$o2]"
# N-d: only a may-write command, no edit-tool event: the block says code changed on disk.
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"; j_exec "sed -i s/hi/x/ app.py"; printf 'x=3\n' > "$PROJ/app.py"; stop
r="$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)"
is_block && printf '%s' "$r" | grep -q 'Code files changed on disk since this session started' && ! printf '%s' "$r" | grep -q 'You changed code' \
  && pass "T37zg with no edit-tool event the block says code changed on disk, not 'You changed code'" || fail "T37zg: $OUT"
# ---- stop-gate false alarm: "You changed code and ran nothing", Changed: (empty list) ----
# Reproduced from a real Windows session: the Stop payload's cwd was not inside a git
# repository, so the journal-only fallback counted every edit by any agent anywhere
# (scratch files, docs) as project code and had no file to name.
stop_in() {  # stop_in <cwd> [prompt]: a Stop payload whose cwd is not $PROJ
  hook stop-gate "$(jq -cn --arg s "$SID" --arg c "$1" --arg p "${2:-p1}" '{session_id:$s,cwd:$c,hook_event_name:"Stop",permission_mode:"default",prompt_id:$p,stop_hook_active:false,last_assistant_message:"All done."}')"; }
j_edit_a() {  # j_edit_a <file> <agent_id>: an edit made by a subagent
  hook journal "$(payload PostToolUse "$(jq -cn --arg f "$1" --arg a "$2" '{tool_name:"Edit",agent_id:$a,agent_type:"executor",tool_input:{file_path:$f}}')")"; }
OUTSIDE="$SANDBOX/wf_outside"; mkdir -p "$OUTSIDE" "$SANDBOX/wf_cwd"
# F1: cwd outside git; the only edits are a scratch script elsewhere and docs -> nothing to name, no block.
new_env; echo 'echo x' > "$OUTSIDE/scratch.sh"; j_edit "$OUTSIDE/scratch.sh"; j_edit "$PROJ/README.md"; stop_in "$SANDBOX/wf_cwd" f1
[ -z "$OUT" ] && pass "T37sgh cwd outside any repo, only scratch files and docs edited: no false alarm" || fail "T37sgh: $OUT"
# F2: same cwd, but real project code was edited by a subagent and nothing ran: blocks AND names the file.
new_env; echo 'print(2)' > "$PROJ/app.py"; j_edit_a "$PROJ/app.py" a1executor; j_edit "$OUTSIDE/scratch.sh"; stop_in "$SANDBOX/wf_cwd" f2
r="$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)"
is_block && printf '%s' "$r" | grep -q 'Changed: .*app\.py' && pass "T37sgi cwd outside the repo: edited project code still blocks and the block names the file" || fail "T37sgi: $OUT"
# F3: a run after the last edit clears it; a docs edit made after the run does not re-open it.
j_exec "python3 app.py"; j_edit "$PROJ/README.md"; stop_in "$SANDBOX/wf_cwd" f3
[ -z "$OUT" ] && pass "T37sgj a run after the last code edit clears the gate (also when docs are edited after the run)" || fail "T37sgj: $OUT"
# F4: the same in git, cwd = project: subagent edit, main-thread run.
new_env; echo 'print(3)' > "$PROJ/app.py"; j_edit_a "$PROJ/app.py" a2executor; stop "Done." f4a; o1="$OUT"
j_exec "bash tests/run-tests.sh"; j_edit "$PROJ/README.md"; stop "Done." f4b
r="$(printf '%s' "$o1" | jq -r .reason 2>/dev/null)"
printf '%s' "$r" | grep -q 'Changed: app\.py' && [ -z "$OUT" ] && pass "T37sgk subagent edit blocks naming the file; the main thread's later run (then a docs edit) clears it" || fail "T37sgk o1=[$o1] o2=[$OUT]"
# F5: a background run counts (journalled at launch, PostToolUse).
new_env; echo 'print(4)' > "$PROJ/app.py"; j_edit_a "$PROJ/app.py" a3executor
hook journal "$(payload PostToolUse "$(jq -cn '{tool_name:"Bash",tool_input:{command:"bash tests/run-tests.sh",run_in_background:true}}')")"; stop "Done." f5
[ -z "$OUT" ] && pass "T37sgl a background run after the edit counts as running something" || fail "T37sgl: $OUT"
# F6: CRLF from jq (Windows): a shim jq that ends every output line in CR LF. Such builds have no
# -b (binary) option, so the shim rejects it like they do; a shim that accepted -b and still wrote CR
# (as before v3) passed only where the real jq lacks -b (jq 1.6) and failed with jq 1.7 on Linux.
RJQ="$(command -v jq)"; CRSHIM="$SANDBOX/crjq"; mkdir -p "$CRSHIM"
cat > "$CRSHIM/jq" <<EOF
#!/usr/bin/env bash
for x in "\$@"; do [ "\$x" = -b ] && { echo "jq: Unknown option: -b" >&2; exit 2; }; done
"$RJQ" "\$@" | sed 's/\$/\r/'
exit \${PIPESTATUS[0]}
EOF
chmod +x "$CRSHIM/jq"
new_env; echo 'doc' > "$PROJ/README.md"
CRH() { OUT="$(printf '%s' "$2" | PATH="$CRSHIM:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$HK/$1.sh" 2>/dev/null)"; }
CRH journal "$(payload PostToolUse "$(jq -cn --arg f "$PROJ/README.md" '{tool_name:"Edit",tool_input:{file_path:$f}}')")"
CRH stop-gate "$(payload Stop '{"last_assistant_message":"Done."}')"; o1="$OUT"
echo 'print(5)' > "$PROJ/app.py"
CRH journal "$(payload PostToolUse "$(jq -cn --arg f "$PROJ/app.py" '{tool_name:"Edit",tool_input:{file_path:$f}}')")"
CRH stop-gate "$(payload Stop '{"last_assistant_message":"Done."}')"; o2="$OUT"
CRH journal "$(payload PostToolUse "$(jq -cn '{tool_name:"Bash",tool_input:{command:"python3 app.py"}}')")"
CRH stop-gate "$(payload Stop '{"last_assistant_message":"Done."}' )"; o3="$OUT"
[ -z "$o1" ] && printf '%s' "$o2" | jq -r .reason 2>/dev/null | tr -d '\r' | grep -q 'Changed: app\.py $' && [ -z "$o3" ] \
  && ! grep -qF '\r' "$CFG/harness/state/$SID/journal.jsonl" \
  && pass "T37sgm CRLF jq output: no CR in journal paths, docs edit is not code, block names app.py, a run clears it" || fail "T37sgm o1=[$o1] o2=[$o2] o3=[$o3]"
# F7: Windows path spellings of the same project (outside git, so only the journal and the cwd decide).
if command -v cygpath >/dev/null 2>&1; then
  WP="$SANDBOX/wf_spell"; mkdir -p "$WP"; echo 'x=1' > "$WP/m.py"
  W="$(cygpath -w "$WP")"; WL="$(printf '%s' "$W" | tr 'A-Z' 'a-z')"; WF="$(cygpath -m "$WP")"
  ok=1; n=0
  for spell in "$W\m.py" "$WL\m.py" "$WF/m.py" "$WP/m.py"; do
    n=$((n+1)); new_env; PROJ="$WP"; SID="spell$wf_n"; j_edit "$spell"; stop_in "$W" s$n
    printf '%s' "$OUT" | jq -r .reason 2>/dev/null | grep -q 'Changed: .*m\.py' || { ok=0; echo "spelling $spell: $OUT" >> "$SANDBOX/spell.err"; }
  done
  [ "$ok" = 1 ] && pass "T37sgn outside git, every spelling of a project edit (C:\, c:\ lower case, C:/, /c/) is recognised and named" || fail "T37sgn $(cat "$SANDBOX/spell.err")"
else skip "T37sgn Windows path spellings need cygpath"; fi
# F8: an edit recorded under an unusual spelling of a project path is still the project (fail-safe:
# only a path positively resolved to somewhere else is ignored). In git, run THEN edit => must block.
if command -v cygpath >/dev/null 2>&1; then
  ok=1; n=0
  for kind in unc posix83 cyg short; do
    new_env; echo 'print(9)' > "$PROJ/app.py"; j_exec "python app.py"
    case "$kind" in
      unc) sp='\?\'"$(cygpath -w "$PROJ/app.py")" ;;
      cyg) sp="/cygdrive${PROJ#}/app.py"; sp="/cygdrive/$(cygpath -m "$PROJ/app.py" | sed -E 's|^([A-Za-z]):|\L\1|')" ;;
      short) sp="$(cygpath -d "$PROJ/app.py")" ;;
      posix83) sp="$(cygpath -w "$PROJ/app.py" | tr 'A-Z' 'a-z')" ;;
    esac
    MSYS2_ARG_CONV_EXCL="*" j_edit "$sp"; stop "Done." sp$n
    printf '%s' "$OUT" | jq -r '(.reason // .systemMessage // "")' 2>/dev/null | grep -q 'app\.py\|UNVERIFIED' || { ok=0; echo "$kind [$sp]: $OUT" >> "$SANDBOX/spell8.err"; }
    is_block || [ "$kind" = short ] || { ok=0; echo "$kind not a block [$sp]: $OUT" >> "$SANDBOX/spell8.err"; }
  done
  [ "$ok" = 1 ] && pass "T37sgo a run then an edit recorded as \\?\C:\..., /cygdrive/c/..., 8.3 or lower-case path still blocks and names app.py" || fail "T37sgo $(cat "$SANDBOX/spell8.err")"
else skip "T37sgo path spellings need cygpath"; fi
# F9: an edit path that cannot be resolved at all (no such drive) is treated as inside the project and named as recorded.
PROJ="$SANDBOX/nogit_unres"; SID="unres1"; CFG="$SANDBOX/unrescfg"; mkdir -p "$PROJ" "$CFG"
j_edit 'Z:\no\such\dir\ghost.py'; stop "Done." u1
printf '%s' "$OUT" | jq -r .reason 2>/dev/null | grep -q 'Changed: .*ghost\.py' && pass "T37sgp an unresolvable edit path keeps the gate armed and is named as recorded" || fail "T37sgp: $OUT"
# N-a: the watchdog's KILL stage still runs after the top process exits on TERM.
# The survivor records its pid and would write its file after 15 s; poll (up to 20 s)
# until it is gone instead of relying on a fixed sleep.
rm -f "$SANDBOX/t37zh.surv" "$SANDBOX/t37zh.pid"; printf '%s\n' 'echo $$ > "$1"' 'trap "" TERM' 'sleep 15' 'echo survived > "$2"' > "$SANDBOX/t37zh.sh"; t0="$(date +%s)"
R="$( . "$HK/harness-lib.sh"; HARNESS_FORCE_WATCHDOG=1 h_run_bounded 1 bash -c "bash '$SANDBOX/t37zh.sh' '$SANDBOX/t37zh.pid' '$SANDBOX/t37zh.surv' & sleep 30" </dev/null >/dev/null 2>&1; echo "$?" )"; el=$(( $(date +%s) - t0 ))
sp="$(cat "$SANDBOX/t37zh.pid" 2>/dev/null)"; i=0
while [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 1; i=$((i+1)); done
[ "$R" = 124 ] && [ -n "$sp" ] && ! kill -0 "$sp" 2>/dev/null && [ ! -e "$SANDBOX/t37zh.surv" ] && pass "T37zh watchdog: a descendant that ignores TERM is still KILLed (${el}s)" || fail "T37zh rc=$R pid=[$sp] survivor=$(cat "$SANDBOX/t37zh.surv" 2>/dev/null)"
# J: GNU timeout path escalates to KILL (-k) and still reports a timeout (124).
if { command -v timeout >/dev/null 2>&1 && timeout -k 1 1 true >/dev/null 2>&1; } || { command -v gtimeout >/dev/null 2>&1 && gtimeout -k 1 1 true >/dev/null 2>&1; }; then
  t0="$(date +%s)"; R="$( { . "$HK/harness-lib.sh"; h_run_bounded 1 bash -c "trap '' TERM; sleep 20" </dev/null >/dev/null 2>&1; echo "$?"; } 2>/dev/null )"; el=$(( $(date +%s) - t0 ))
  [ "$R" = 124 ] && [ "$el" -lt 15 ] && pass "T37zi timeout/gtimeout path: a command that ignores TERM is KILLed after the grace and reported as a timeout (${el}s)" || fail "T37zi rc=$R ${el}s"
else skip "T37zi timeout/gtimeout with -k not available"; fi
# N-c: non-ASCII file names are fingerprinted by content.
new_env; nf="$PROJ/café.py"
if printf '1\n' > "$nf" 2>/dev/null && git -C "$PROJ" -c core.quotePath=false status --porcelain 2>/dev/null | grep -qF 'café.py'; then
  j_edit "$nf"; j_exec "python3 café.py"; stop "Done." u1; o1="$OUT"
  cp -p "$nf" "$SANDBOX/t37zj.ref"; printf '2\n' > "$nf"; touch -r "$SANDBOX/t37zj.ref" "$nf"; j_edit "$nf"; stop "Done." u2
  [ -z "$o1" ] && is_block && pass "T37zj a non-ASCII file name is fingerprinted by content (same size and mtime still a change)" || fail "T37zj o1=[$o1] o2=[$OUT]"
else skip "T37zj filesystem/locale cannot create a non-ASCII file name"; fi
# SF1: a session that starts on a branch without the (trusted) recipe is in weak mode,
# not "recipe changed" forever.
new_env; mkdir -p "$PROJ/.claude/harness"; printf 'grep -q good app.py\n' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && git branch old && git add -A && git commit -qm recipe && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 && git checkout -q old )
hook session-state "$(payload SessionStart '{"source":"startup"}')"
echo 'print("k")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; j_exec "python3 -c pass"; stop "Done." k1; o1="$OUT"; stop "Done." k2
[ ! -e "$PROJ/.claude/harness/verify.sh" ] && [ "$(cat "$CFG/harness/state/$SID/recipe0" 2>/dev/null)" = 0 ] && [ -z "$o1" ] && [ -z "$OUT" ] && grep -q EXERCISED "$CFG/harness/state/$SID/verify.last" \
  && pass "T37zk a session started on a branch that never had the trusted recipe uses weak mode (no endless 'recipe changed')" || fail "T37zk o1=[$o1] o2=[$OUT] last=[$(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)]"
# SF5: in a doc-only session, the operator's own commit or the agent's `git pull` is not
# the session's change (committed files count only after a journaled commit command).
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
echo 'more' >> "$PROJ/README.md"; j_edit "$PROJ/README.md"; echo 'print("op")' > "$PROJ/app.py"; ( cd "$PROJ" && git commit -qam operator ); stop "Done." l1; o1="$OUT"
new_env; UP="$SANDBOX/wf$wf_n/up"; git clone -q "$PROJ" "$UP" 2>/dev/null; ( cd "$UP" && git config user.email u@u && git config user.name u && echo 'print("up")' > lib.py && git add -A && git commit -qm up )
hook session-state "$(payload SessionStart '{"source":"startup"}')"; echo 'more' >> "$PROJ/README.md"; j_edit "$PROJ/README.md"
( cd "$PROJ" && git pull -q --ff-only "$UP" HEAD >/dev/null 2>&1 ); j_exec "git pull --ff-only"; stop "Done." l2
[ -z "$o1" ] && [ -z "$OUT" ] && [ -f "$PROJ/lib.py" ] \
  && pass "T37zl a doc-only session is not blocked by the operator's commit or by pulling upstream code" || fail "T37zl op-commit=[$o1] pull=[$OUT] pulled=$([ -f "$PROJ/lib.py" ] && echo yes || echo no)"
# Codex #5: deleting a tracked file after the tests ran is a change made after them.
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
j_exec "python3 app.py"; sleep 1; rm "$PROJ/app.py"; j_exec "rm app.py"; stop "Done." d1; o1="$OUT"; j_exec "python3 -c pass"; stop "Done." d2
printf '%s' "$o1" | jq -e '.decision=="block"' >/dev/null 2>&1 && [ -z "$OUT" ] \
  && pass "T37zm deleting a tracked file after the last run blocks (earlier evidence does not cover it); running afterwards does" || fail "T37zm o1=[$o1] o2=[$OUT]"
# N5: a non-numeric timeout ("5m") falls back to the default instead of breaking the run.
new_env; mkdir -p "$PROJ/.claude/harness"; echo 'exit 0' > "$PROJ/.claude/harness/verify.sh"
( cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" trust-verify >/dev/null 2>&1 ); echo 'y=5' > "$PROJ/app.py"; j_edit "$PROJ/app.py"
OUT="$(payload Stop '{"last_assistant_message":"done"}' | CLAUDE_CONFIG_DIR="$CFG" HARNESS_VERIFY_TIMEOUT=5m bash "$HK/stop-gate.sh")"
[ -z "$OUT" ] && grep -q '^PASSED' "$CFG/harness/state/$SID/verify.last" \
  && pass "T37zn HARNESS_VERIFY_TIMEOUT=5m (not digits) falls back to the default; the recipe still runs" || fail "T37zn $OUT / $(cat "$CFG/harness/state/$SID/verify.last" 2>/dev/null)"

# ---- B5: stop-gate misfires (recorded root, dirty0, journal d) ----
# The session records its root and what was already dirty (session-state); the gate judges that
# root when the shell drifts into a linked worktree, ignores unchanged old dirt, and attributes
# edits/commands to the right worktree through the journal's d (directory) field.
sg_start() { new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"; SGS="$CFG/harness/state/$SID"; }
sg_wt() { WT="$PROJ/.claude/worktrees/w1"; git -C "$PROJ" worktree add -q "$WT" -b "wt$wf_n" >/dev/null 2>&1; }
j_in() {  # j_in <cwd> edit <file> [agent] | j_in <cwd> exec <cmd>
  local p; if [ "$2" = edit ]; then p="$(payload PostToolUse "$(jq -cn --arg f "$3" --arg a "${4:-}" '{tool_name:"Edit",agent_id:$a,agent_type:(if $a=="" then "" else "executor" end),tool_input:{file_path:$f}}')")"
  else p="$(payload PostToolUse "$(jq -cn --arg c "$3" '{tool_name:"Bash",tool_input:{command:$c}}')")"; fi
  hook journal "$(printf '%s' "$p" | jq -c --arg c "$1" '.cwd=$c')"; }
# S1: recorded state exists after session start
sg_start; [ "$(cat "$SGS/root" 2>/dev/null)" = "$(git -C "$PROJ" rev-parse --show-toplevel)" ] && [ -e "$SGS/dirty0" ] \
  && pass "T37b5a session start records the root and dirty0 (empty on a clean tree)" || fail "T37b5a root=[$(cat "$SGS/root" 2>/dev/null)] dirty0=$([ -e "$SGS/dirty0" ] && echo yes || echo no)"
# S2: cwd drifted into a linked worktree; the session's edit was in the recorded root and nothing ran -> judged on the recorded root
sg_start; sg_wt; echo 'print("changed")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop_in "$WT"; r="$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)"
is_block && printf '%s' "$r" | grep -q 'Changed: .*app\.py' && pass "T37b5b cwd drifted into a linked worktree: the gate still judges the session's root (blocks, names app.py)" || fail "T37b5b: $OUT"
# S3: same drift, the run happened -> allowed (evidence from the drifted shell counts)
j_in "$WT" exec "python3 app.py"; stop_in "$WT" q2; [ -z "$OUT" ] && pass "T37b5c ... and a run (from the drifted shell) after the edit clears it" || fail "T37b5c: $OUT"
# S4: pre-existing dirt the session never touched is not this session's change
new_env; echo 'old dirt' > "$PROJ/app.py"; echo 'x' > "$PROJ/old_untracked.py"; hook session-state "$(payload SessionStart '{"source":"startup"}')"; SGS="$CFG/harness/state/$SID"
j_edit "$PROJ/README.md"; stop
[ -z "$OUT" ] && grep -q 'app.py' "$SGS/dirty0" && grep -q 'old_untracked.py' "$SGS/dirty0" && pass "T37b5d pre-existing dirty and untracked files are recorded in dirty0 and not counted" || fail "T37b5d: $OUT / $(cat "$SGS/dirty0" 2>/dev/null)"
# S5: a pre-existing dirty file the session then edits is counted
echo 'old dirt, edited again' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; stop "Done." q2
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'Changed: .*app\.py' && pass "T37b5e a pre-existing dirty file that the session then edits is counted" || fail "T37b5e: $OUT"
# S6: an untracked file created during the session is counted
sg_start; echo 'print(1)' > "$PROJ/new_mod.py"; j_edit "$PROJ/new_mod.py"; stop
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'Changed: .*new_mod\.py' && pass "T37b5f an untracked file created during the session is counted" || fail "T37b5f: $OUT"
# S7: the session's real edits were made inside the linked worktree (shell there): judged on that worktree, not passed vacuously
sg_start; sg_wt; echo 'print("wt")' > "$WT/app.py"; j_in "$WT" edit "$WT/app.py"; stop_in "$WT"; r="$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)"
is_block && printf '%s' "$r" | grep -q 'Changed: .*app\.py' && pass "T37b5g edits made inside the linked worktree are judged against it (blocks, names app.py)" || fail "T37b5g: $OUT"
j_in "$WT" exec "python3 app.py"; stop_in "$WT" q2; [ -z "$OUT" ] && pass "T37b5h ... and running code there afterwards clears it" || fail "T37b5h: $OUT"
# S8: only a subagent worked in the linked worktree: its files are not the main thread's change (cwd in the main repo)
sg_start; sg_wt; echo 'print("sub")' > "$WT/app.py"; j_in "$PROJ" edit "$WT/app.py" a1; j_edit "$PROJ/README.md"; stop
[ -z "$OUT" ] && pass "T37b5i a subagent's worktree is not listed as the main thread's unverified change" || fail "T37b5i: $OUT"
# S9: the main thread edited inside that worktree while its shell stayed in the main repo: still counted
sg_start; sg_wt; echo 'print("main")' > "$WT/app.py"; j_edit "$WT/app.py"; stop
is_block && printf '%s' "$OUT" | jq -r .reason | grep -q 'Changed: .*worktrees/w1' && pass "T37b5j a main-thread edit inside a linked worktree keeps it in the changed list" || fail "T37b5j: $OUT"
# S10: missing or corrupt recorded state falls back to the old behaviour: pre-existing dirt that is edited blocks, drift edits in the worktree block
sg_start; echo 'print("a")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; rm -f "$SGS/root" "$SGS/dirty0"; stop; o1="$OUT"
sg_start; sg_wt; echo 'print("a")' > "$WT/app.py"; j_in "$WT" edit "$WT/app.py"; printf '%s\n' "$SANDBOX/no/such/dir" > "$SGS/root"; printf 'garbage no tab\n' > "$SGS/dirty0"; stop_in "$WT"; o2="$OUT"
printf '%s' "$o1" | jq -e '.decision=="block"' >/dev/null 2>&1 && printf '%s' "$o2" | jq -e '.decision=="block"' >/dev/null 2>&1 \
  && pass "T37b5k missing root/dirty0, or a corrupt root, behaves exactly as before (still blocks)" || fail "T37b5k o1=[$o1] o2=[$o2]"
sg_start; echo 'old dirt' > "$PROJ/app.py"; hook session-state "$(payload SessionStart '{"source":"startup"}')"; SGS="$CFG/harness/state/$SID"
echo 'print("edited")' > "$PROJ/app.py"; j_edit "$PROJ/app.py"; printf 'zzz\tzzz\n' > "$SGS/dirty0"; stop
is_block && pass "T37b5l a corrupt dirty0 never drops a changed file (counted, blocks)" || fail "T37b5l: $OUT"
# S11: journal records carry d for commands; records without d (older journals) still work
new_env; j_exec "python3 app.py"; case "$(tail -n 1 "$CFG/harness/state/$SID/journal.jsonl" | jq -r .d)" in */wf$wf_n/proj) true ;; *) false ;; esac \
  && pass "T37b5m exec journal records carry d (the cwd)" || fail "T37b5m: $(tail -n 1 "$CFG/harness/state/$SID/journal.jsonl")"
sg_start; echo 'print(3)' > "$PROJ/app.py"; sleep 1
printf '%s\n' "{\"t\":$(date +%s),\"k\":\"edit\",\"a\":\"\",\"f\":\"$PROJ/app.py\"}" > "$SGS/journal.jsonl"; stop; o1="$OUT"
printf '%s\n' "{\"t\":$(( $(date +%s) + 2 )),\"k\":\"exec\",\"ok\":true,\"ev\":true,\"w\":false,\"g\":false,\"a\":\"\",\"c\":\"python3 app.py\"}" >> "$SGS/journal.jsonl"; stop "Done." q2
printf '%s' "$o1" | jq -e '.decision=="block"' >/dev/null 2>&1 && [ -z "$OUT" ] && pass "T37b5n journal lines without d are handled as before (edit blocks, later run clears)" || fail "T37b5n o1=[$o1] o2=[$OUT]"

# ---------------------------------------------------------------- T39 session-state
new_env; hook session-state "$(payload SessionStart '{"source":"startup"}')"
[ -z "$OUT" ] && [ -s "$CFG/harness/state/$SID/baseline" ] && git -C "$PROJ" rev-parse -q --verify "refs/harness/checkpoints/$SID" >/dev/null \
  && pass "T39a startup: silent, records baseline and a git checkpoint ref" || fail "T39a startup state wrong: [$OUT]"
mkdir -p "$PROJ/.claude/harness"; printf '# Goal\nShip the importer\n## Criteria\n- reruns are safe\n' > "$PROJ/.claude/harness/STATE.md"
SID="sessB$wf_n"; hook session-state "$(payload SessionStart '{"source":"startup"}')"
[ "$(printf '%s\n' "$OUT" | wc -l)" = 1 ] && printf '%s' "$OUT" | grep -q 'STATE.md' && ! printf '%s' "$OUT" | grep -q 'Ship the importer' \
  && pass "T39b fresh session with unfinished state gets a one-line pointer, not the content" || fail "T39b pointer wrong: $OUT"
j_edit "$PROJ/app.py"; hook session-state "$(payload SessionStart '{"source":"compact"}')"
printf '%s' "$OUT" | grep -q 'Ship the importer' && printf '%s' "$OUT" | grep -q 'app.py' \
  && pass "T39c after compaction: STATE.md content and the files edited are re-injected" || fail "T39c restore wrong: $OUT"
head -c 5000 /dev/zero | tr '\0' 'x' > "$PROJ/.claude/harness/STATE.md"; hook session-state "$(payload SessionStart '{"source":"resume"}')"
[ "$(printf '%s' "$OUT" | wc -c)" -lt 2600 ] && pass "T39d injected state is capped (~2 KB)" || fail "T39d injection not capped: $(printf '%s' "$OUT" | wc -c) bytes"

# ---------------------------------------------------------------- T40 harness CLI
new_env; printf '%s\n' '{"name":"x","scripts":{"test":"node t.js","build":"tsc","start":"node s.js"},"dependencies":{"express":"4"}}' > "$PROJ/package.json"
mkdir -p "$PROJ/src/billing"; touch "$PROJ/src/billing/invoice.js"; ( cd "$PROJ" && git add -A >/dev/null )
D="$(cd "$PROJ" && CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" detect)"
printf '%s' "$D" | jq -e '(.types|index("node")) and (.test_commands|index("npm run test")) and (.kinds|index("api")) and (.risk_signals|index("money")) and .verify_recipe=="none"' >/dev/null 2>&1 \
  && pass "T40a harness detect: type, real test command, API kind, money risk signal" || fail "T40a detect wrong: $D"
( cd "$PROJ"; export CLAUDE_CONFIG_DIR="$CFG"; bash "$CLI" lessons add float-money project "used floats for cents" >/dev/null
  bash "$CLI" lessons add float-money project "again" ) > "$SANDBOX/t40.les" 2>&1
grep -q 'seen 2 time' "$SANDBOX/t40.les" && grep -q 'recurring class' "$SANDBOX/t40.les" && pass "T40b lessons ledger counts a class and flags recurrence on the second sighting" || fail "T40b lessons: $(cat "$SANDBOX/t40.les")"
CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review review - </dev/null >"$SANDBOX/t40.c" 2>&1; [ $? -eq 3 ] && grep -q CODEX-OFF "$SANDBOX/t40.c" \
  && pass "T40c codex-review refuses when the toggle is off" || fail "T40c toggle not enforced"
touch "$CFG/codex-routing.on"; STUB="$SANDBOX/t40bin"; mkdir -p "$STUB"
cat > "$STUB/codex" <<'STUBEOF'
#!/usr/bin/env bash
[ "${!#}" = "-" ] && cat > "${CODEX_STUB_LOG}.stdin"
[ -n "${CODEX_STUB_SLEEP:-}" ] && sleep 8
echo "$*" >> "$CODEX_STUB_LOG"
out=""; model=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; --model) model="$2"; shift ;; esac; shift; done
if [ "$model" = "gpt-6-astra" ] && [ -n "${CODEX_STUB_REJECT_ASTRA:-}" ]; then echo "error: model is not supported" >&2; exit 1; fi
echo "STUB FINDINGS from $model" > "$out"
STUBEOF
chmod +x "$STUB/codex"; export CODEX_STUB_LOG="$SANDBOX/t40.codexlog"
R="$(echo 'review this diff' | PATH="$STUB:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review review - 2>&1)"
printf '%s' "$R" | grep -q 'STUB FINDINGS from gpt-6-luna' && grep -q 'read-only' "$CODEX_STUB_LOG" && grep -q 'model_reasoning_effort=xhigh' "$CODEX_STUB_LOG" \
  && pass "T40d codex-review runs the tier's model/effort in a read-only sandbox and returns the findings" || fail "T40d codex call wrong: $R / $(cat "$CODEX_STUB_LOG" 2>/dev/null)"
echo x | PATH="$STUB:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review security - >"$SANDBOX/t40.s" 2>&1; [ $? -eq 5 ] && grep -q CONFIRM-NEEDED "$SANDBOX/t40.s" \
  && pass "T40e priciest tier requires operator confirmation (--yes)" || fail "T40e confirm gate missing"
R="$(echo x | PATH="$STUB:$PATH" CODEX_STUB_REJECT_ASTRA=1 CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review security --yes - 2>&1)"
printf '%s' "$R" | grep -q 'retrying once on gpt-6.1-sol' && printf '%s' "$R" | grep -q 'STUB FINDINGS from gpt-6.1-sol' \
  && pass "T40f rejected model falls back once to the configured fallback, and says so" || fail "T40f fallback wrong: $R"
# F14: the prompt travels on stdin, so a 200 KB review cannot hit the argv limit.
bad=""
for wd in "" 1; do rm -f "$CODEX_STUB_LOG.stdin"
  R="$(head -c 200000 /dev/zero | tr '\0' a | PATH="$STUB:$PATH" HARNESS_FORCE_WATCHDOG="$wd" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review review - 2>&1)"
  n="$(wc -c < "$CODEX_STUB_LOG.stdin" 2>/dev/null | tr -d ' ')"; ll="$(tail -n 1 "$CODEX_STUB_LOG" | wc -c | tr -d ' ')"
  printf '%s' "$R" | grep -q 'STUB FINDINGS' && [ "${n:-0}" -ge 200000 ] && [ "$ll" -lt 2000 ] || bad="$bad watchdog=[$wd] stdin=${n:-none} argv=$ll out=$(printf '%s' "$R" | head -c 200)"
done
[ -z "$bad" ] && pass "T40g a 200 KB prompt is sent to codex on stdin, not argv (also through the shell watchdog)" || fail "T40g large prompt:$bad"
t0="$(date +%s)"; R="$(echo x | PATH="$STUB:$PATH" CODEX_STUB_SLEEP=1 HARNESS_FORCE_WATCHDOG=1 HARNESS_CODEX_TIMEOUT=1 CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" codex-review review - 2>&1)"; rc=$?; el=$(( $(date +%s) - t0 ))
[ "$rc" = 6 ] && printf '%s' "$R" | grep -q CODEX-FAILED && printf '%s' "$R" | grep -q 'timed out' && [ "$el" -lt 7 ] \
  && pass "T40h a hung codex call is stopped by the watchdog and reported as CODEX-FAILED (${el}s)" || fail "T40h rc=$rc ${el}s: $R"
# T40p-u gemini-evaluate: manual-only skill, fixed prompt, agy headless in the repo itself with per-run deny rules, output returned unedited.
GS="$SANDBOX/t40gem"; GP="$SANDBOX/t40gproj"; mkdir -p "$GS" "$GP/sub"; git -C "$GP" init -q
echo a > "$GP/f.txt"; echo r > "$GP/sub/results.txt"; echo ign > "$GP/.gitignore"; echo secret > "$GP/ign"
git -C "$GP" add f.txt .gitignore; git -C "$GP" -c user.email=t@t -c user.name=t commit -qm init
cat > "$GS/agy" <<'STUBEOF'
#!/usr/bin/env bash
pwd > "${GEM_STUB_LOG}.cwd"; ls -A . sub > "${GEM_STUB_LOG}.ls" 2>&1; echo "$*" | grep -oE -- '--[a-z-]+' | tr '\n' ' ' > "${GEM_STUB_LOG}.flags"
m=""; p=""; of=""; sf=""; ad=""
while [ $# -gt 0 ]; do case "$1" in --model) m="$2"; shift ;; -p) p="$2"; shift ;; --output-format) of="$2"; shift ;; --settings) sf="$2"; shift ;; --add-dir) ad="$2"; shift ;; esac; shift; done
printf '%s' "$p" > "${GEM_STUB_LOG}.prompt"; echo "model=$m format=$of" > "$GEM_STUB_LOG"
rm -f "${GEM_STUB_LOG}.settings" "${GEM_STUB_LOG}.files" "${GEM_STUB_LOG}.git"
[ -n "$sf" ] && cp "$sf" "${GEM_STUB_LOG}.settings"; [ -n "$ad" ] && { cp "$ad/files.txt" "${GEM_STUB_LOG}.files"; cp "$ad/git.txt" "${GEM_STUB_LOG}.git"; } 2>/dev/null
[ -n "${GEM_STUB_WRITE:-}" ] && echo changed >> f.txt
if [ -n "${GEM_STUB_EMPTY:-}" ]; then echo "permission denied: write_file(f.txt)" >&2; echo '{"status":"SUCCESS","response":""}'; exit 0; fi
if [ "$m" = "bogus" ]; then echo '{"status":"ERROR","response":"","error":"invalid model selection: model bogus is not recognized"}'; echo "error" >&2; exit 1; fi
jq -cn '{status:"SUCCESS",response:"NEON ASSESSMENT: keep the current approach.\nLine \"two\".",usage:{input_tokens:900,output_tokens:40,thinking_tokens:300,total_tokens:1240}}'
STUBEOF
chmod +x "$GS/agy"; export GEM_STUB_LOG="$SANDBOX/t40.gemlog"
echo "Route work to the cheapest capable model." > "$SANDBOX/t40.purpose"; echo "sub/results.txt — results" > "$SANDBOX/t40.evid"
R="$(cd "$GP/sub" && PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate "$SANDBOX/t40.purpose" "$SANDBOX/t40.evid" 2>&1)"
exp_p="Evaluate this repository against its intended purpose: Route work to the cheapest capable model.

Examine the implementation and available tests, results, and operational evidence. Explain what the evidence supports, what it contradicts, and what cannot be determined.

Assess how effectively it accomplishes its purpose relative to the complexity it introduces, considering whether that complexity serves a demonstrated need.

There is no required number of findings and no expectation that changes are needed. Apply the same evidentiary standard to keeping the current approach and changing it.

Give your overall assessment, supporting evidence, and material uncertainties. Recommend action only where the evidence warrants it. Do not modify the project."
got_p="$(cat "$GEM_STUB_LOG.prompt")"
[ "${got_p#"$exp_p"}" != "$got_p" ] && printf '%s' "$got_p" | grep -q 'sub/results.txt — results' \
  && pass "T40p gemini-evaluate sends the exact neutral prompt with the purpose filled in, plus the evidence locations" || fail "T40p prompt wrong: $got_p"
fl="$(cat "$GEM_STUB_LOG.flags")"; cwd="$(cat "$GEM_STUB_LOG.cwd")"
grep -q 'model=gemini-4-neon-high format=json' "$GEM_STUB_LOG" && printf '%s' "$fl" | grep -q -- '--disable-slash-commands' \
  && ! printf '%s' "$fl" | grep -q -e '--mode ' -e '--dangerously' && [ "$cwd" = "$(cd "$GP" && pwd)" ] && [ -d "$cwd" ] \
  && grep -qx results.txt "$GEM_STUB_LOG.ls" && grep -qx .git "$GEM_STUB_LOG.ls" \
  && rf="$GP/$(printf '%s' "$R" | sed -n 's/^GEMINI-OK: evaluate by gemini-4-neon-high, 2 lines, saved to //; s/ (tokens: .*//p')" && [ -f "$rf" ] && case "$rf" in "$GP/.claude/harness/gemini/"*-evaluate.md) true ;; *) false ;; esac \
  && grep -qx 'NEON ASSESSMENT: keep the current approach.' "$rf" && grep -qxF 'Line "two".' "$rf" && grep -q '^# Gemini evaluate — gemini-4-neon-high' "$rf" && grep -qF "$exp_p" "$rf" \
  && ! printf '%s' "$R" | grep -q 'NEON ASSESSMENT' && printf '%s' "$R" | grep -q '(tokens: 900 in, 300 thinking, 40 out (1240 total))' && grep -q 'tokens: 900 in, 300 thinking' "$rf" \
  && pass "T40q default slug gemini-4-neon-high, agy -p JSON headless, no plan mode or skip-permissions, run in the repo itself (no copy); response saved unedited and attributed to a report file, never printed" || fail "T40q: $R / $(cat "$GEM_STUB_LOG") / $fl / $cwd / $(tr '\n' ' ' < "$GEM_STUB_LOG.ls")"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate --model gemini-4-carbon-high - 2>&1)"
grep -q 'model=gemini-4-carbon-high' "$GEM_STUB_LOG" && printf '%s' "$R" | grep -q 'GEMINI-OK: evaluate by gemini-4-carbon-high' \
  && [ -n "$(ls "$GP/.claude/harness/gemini/")" ] \
  && [ -z "$(git -C "$GP" status --porcelain -- .claude)" ] \
  && pass "T40r --model overrides the default Gemini slug; earlier Gemini reports are git-ignored (never committed)" || fail "T40r: $R"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" GEM_STUB_WRITE=1 CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"
printf '%s' "$R" | grep -q 'GEMINI-OK' && printf '%s' "$R" | grep -q 'GEMINI-WARNING: files in .* changed while Gemini was running' \
  && pass "T40s an agy run that modifies a tracked file triggers GEMINI-WARNING (git status differs after the run)" || fail "T40s no warning: $R"
git -C "$GP" checkout -q -- f.txt
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"
printf '%s' "$R" | grep -q 'GEMINI-OK' && ! printf '%s' "$R" | grep -q 'GEMINI-WARNING' \
  && pass "T40s2 no GEMINI-WARNING when nothing changed" || fail "T40s2: $R"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate --model bogus - 2>&1)"; rc=$?
JQD="$SANDBOX/t40jq"; mkdir -p "$JQD"; ln -sf "$(command -v jq)" "$JQD/jq" 2>/dev/null || cp "$(command -v jq)" "$JQD/jq"
R2="$(cd "$GP" && echo purpose | PATH="$JQD:/usr/bin:/bin" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"; rc2=$?
[ "$rc" = 6 ] && printf '%s' "$R" | grep -q 'GEMINI-FAILED (bogus, exit 1, status ERROR): invalid model selection' && printf '%s' "$R" | grep -q 'agy models' && [ "$rc2" = 4 ] && printf '%s' "$R2" | grep -q GEMINI-UNAVAILABLE \
  && pass "T40t an unknown slug or missing agy is reported as such (no evaluation substituted)" || fail "T40t rc=$rc [$R] rc2=$rc2 [$R2]"
printf 'the retry logic in sub/' > "$SANDBOX/t40.q"; echo "sub/results.txt — latest run" > "$SANDBOX/t40.ctx"
R="$(cd "$GP" && PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-ask "$SANDBOX/t40.q" "$SANDBOX/t40.ctx" 2>&1)"
exp_a="Give your independent assessment of the following: the retry logic in sub/

Examine the relevant code, tests, results, and other available evidence directly. Explain what the evidence supports, what it contradicts, and what cannot be determined.

Assess how well the current approach serves its purpose relative to the complexity it introduces, and hold any alternative you consider to the same test.

There is no required number of findings and no expectation that changes are needed. Apply the same evidentiary standard to keeping the current approach and changing it.

Give your overall view, supporting evidence, and material uncertainties. Recommend action only where the evidence warrants it. Do not modify the project."
got_a="$(cat "$GEM_STUB_LOG.prompt")"
[ "${got_a#"$exp_a"}" != "$got_a" ] && printf '%s' "$got_a" | grep -q 'sub/results.txt — latest run' && grep -qx results.txt "$GEM_STUB_LOG.ls" \
  && rf="$GP/$(printf '%s' "$R" | sed -n 's/^GEMINI-OK: ask by gemini-4-neon-high, 2 lines, saved to //; s/ (tokens: .*//p')" && [ -f "$rf" ] && grep -qx 'NEON ASSESSMENT: keep the current approach.' "$rf" && ! printf '%s' "$R" | grep -q 'NEON ASSESSMENT' \
  && ! printf '%s' "$got_a" | grep -qiE 'improve|what should|suggest changes' \
  && pass "T40v gemini-ask sends the fixed neutral question prompt (no request for changes) with context, on a repo copy, response saved unedited to a report file" || fail "T40v: $R / $got_a"
NR="$SANDBOX/t40norepo"; mkdir -p "$NR"; echo x > "$NR/stray"
R="$(cd "$NR" && echo 'a general question' | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-ask - 2>&1)"
R2="$(cd "$NR" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"; rc2=$?
printf '%s' "$R" | grep -q "GEMINI-OK: ask by gemini-4-neon-high, 2 lines, saved to $CFG/harness/gemini/" && ! grep -q stray "$GEM_STUB_LOG.ls" && grep -q 'No repository is attached' "$GEM_STUB_LOG.prompt" && [ "$rc2" = 1 ] \
  && pass "T40w outside a repo, gemini-ask runs in an empty directory (nothing copied, report under the harness dir) and gemini-evaluate refuses" || fail "T40w: $R / $(cat "$GEM_STUB_LOG.ls") / rc2=$rc2 $R2"
gpm() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
DENYD="$SANDBOX/t40secret"; mkdir -p "$DENYD" "$CFG/harness" "$GP/logs" "$GP/.claude/harness"; printf '# comment\npath:%s\n' "$(gpm "$DENYD")" > "$CFG/harness/gemini-deny.local"
printf 'proj-secret.txt\n' > "$GP/.claude/harness/gemini-deny"
printf '.env\nlogs/\n' >> "$GP/.gitignore"; echo s > "$GP/.env"; echo e > "$GP/.env.example"; echo l > "$GP/logs/x.log"; echo p > "$GP/k.pem"; echo q > "$GP/proj-secret.txt"
git -C "$GP" add k.pem; git -C "$GP" -c user.email=t@t -c user.name=t commit -qm pem
GPN="$(gpm "$GP")"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"
fl="$(cat "$GEM_STUB_LOG.flags")"; sj="$GEM_STUB_LOG.settings"
dn() { jq -e --arg p "$1" '.permissions.deny | index($p) != null' "$sj" >/dev/null; }
printf '%s' "$fl" | grep -q -- '--settings' && printf '%s' "$fl" | grep -q -- '--add-dir' && [ -s "$sj" ] && jq -e . "$sj" >/dev/null \
  && jq -e '.permissions.allow | index("command(*)") != null and index("command(regex:(?s).*)") != null' "$sj" >/dev/null \
  && jq -e '.permissions.deny | index("command(*)") == null and index("command(regex:(?s).*)") == null' "$sj" >/dev/null \
  && dn "write_file(*)" && dn "mcp(*)" \
  && [ "$(jq -r '[.permissions.deny[] | select(startswith("command(regex:"))] | length' "$sj")" = 4 ] \
  && jq -e '[.permissions.deny[] | select(startswith("command(regex:"))] | (.[0] | test("sudo") and test("curl") and test("ssh")) and (.[1] | test("git") and test("push") and test("commit")) and (.[2] | test("pem") and test("env")) and (.[3] | test("delete") and test("xargs"))' "$sj" >/dev/null \
  && dn "read_file($GPN/.claude/harness/gemini)" && dn "read_file($(gpm "$HOME")/.ssh)" \
  && pass "T40y agy gets --settings and --add-dir; command(*) is allowed and not denied; write_file(*), mcp(*), the four command regex denies, old reports and ~/.ssh are denied" || fail "T40y flags=[$fl] settings=$(cat "$sj" 2>/dev/null | head -c 900)"
dn "read_file($GPN/.env)" && dn "read_file($GPN/k.pem)" && dn "read_file($GPN/proj-secret.txt)" && dn "read_file($(gpm "$DENYD"))" \
  && ! dn "read_file($GPN/.env.example)" && ! dn "read_file($GPN/logs/x.log)" && ! dn "read_file($GPN/ign)" \
  && pass "T40ae blacklist: an ignored .env, a tracked *.pem, a project gemini-deny pattern and a path: line in gemini-deny.local are denied; .env.example and git-ignored logs and ign stay readable" || fail "T40ae deny=$(jq -c '.permissions.deny' "$sj" | head -c 900)"
fx="$GEM_STUB_LOG.files"
echo u > "$GP/untracked.txt"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"
grep -qx f.txt "$fx" && grep -qx sub/results.txt "$fx" && grep -qx untracked.txt "$fx" && ! grep -qx ign "$fx" && ! grep -q 'harness/gemini/' "$fx" \
  && grep -q '^Branch:' "$GEM_STUB_LOG.git" && printf '%s' "$(cat "$GEM_STUB_LOG.prompt")" | grep -q 'files.txt' \
  && pass "T40z files.txt lists tracked and untracked non-ignored files, not ignored files or Gemini reports; git.txt has the branch" || fail "T40z files: $(tr '\n' ' ' < "$fx")"
rm -f "$GP/untracked.txt"
cwd="$(cat "$GEM_STUB_LOG.cwd")"
[ "$cwd" = "$(cd "$GP" && pwd)" ] && printf '%s' "$fl" | grep -q -- '--add-dir' && [ ! -e "$GP/.git/gemini-copy" ] \
  && pass "T40aa agy runs with its working directory in the repository itself; no copy is made" || fail "T40aa cwd=$cwd"
R="$(cd "$GP" && echo purpose | PATH="$GS:$PATH" GEM_STUB_EMPTY=1 CLAUDE_CONFIG_DIR="$CFG" bash "$CLI" gemini-evaluate - 2>&1)"; rc=$?
[ "$rc" = 6 ] && printf '%s' "$R" | grep -q 'agy finished without an answer' && printf '%s' "$R" | grep -q 'agy notice: .*permission denied: write_file' \
  && pass "T40ab SUCCESS with an empty response: 'finished without an answer', agy's denial notice shown, exit 6" || fail "T40ab rc=$rc $R"
# the blacklist fixtures (.env, k.pem, ...) stay in the throwaway project; later tests do not depend on them
# doctor: agy checks (stub agy; a real agy would use the network)
DS="$SANDBOX/t40doc"; mkdir -p "$DS/bin" "$DS/cfg/harness"; printf 'doc-slug\n' > "$DS/cfg/harness/gemini-model"
cat > "$DS/bin/agy" <<'STUBEOF'
#!/bin/sh
case "$1" in
  --version) echo "agy 9.9.9" ;;
  models) case "${DOC_AGY:-ok}" in
      ok) printf 'other-slug  Other\ndoc-slug  Doc model\n' ;;
      signin) echo "Please sign in" ; exit 1 ;;
      noslug) printf 'other-slug  Other\n' ;;
    esac ;;
esac
STUBEOF
chmod +x "$DS/bin/agy"
doc() { PATH="$DS/bin:$PATH" DOC_AGY="$1" CLAUDE_CONFIG_DIR="$DS/cfg" bash "$CLI" doctor 2>&1; }
d_ok="$(doc ok)"; d_si="$(doc signin)"; d_ns="$(doc noslug)"
printf '%s' "$d_ok" | grep -q 'ok    Gemini: agy agy 9.9.9, signed in, model doc-slug available' && ! printf '%s' "$d_ok" | grep -q 'WARN  Gemini' \
  && printf '%s' "$d_si" | grep -q 'WARN  Gemini: agy is installed but not signed in' \
  && printf '%s' "$d_ns" | grep -q 'WARN  Gemini: model doc-slug is not in `agy models`' \
  && pass "T40ac doctor: agy listing the slug is ok; 'Please sign in' is a warning; a slug not listed is a warning" || fail "T40ac doctor: [$d_ok] [$d_si] [$d_ns]"
NOAGY="$SANDBOX/t40noagy"; mkdir -p "$NOAGY"; for t in bash env jq git cat grep sed awk head tail tr cut wc date mktemp dirname basename sort uniq; do p="$(command -v $t 2>/dev/null)" && ln -sf "$p" "$NOAGY/$t" 2>/dev/null; done
d_no="$(PATH="$NOAGY:/usr/bin:/bin" CLAUDE_CONFIG_DIR="$DS/cfg" bash "$CLI" doctor 2>&1)"
if PATH="$NOAGY:/usr/bin:/bin" command -v agy >/dev/null 2>&1; then pass "T40ad (skipped: agy lives in a system directory, cannot hide it)"
else printf '%s' "$d_no" | grep -q 'off   Gemini second opinion.*winget install Google.AntigravityCLI' && ! printf '%s' "$d_no" | grep -q 'WARN  Gemini' \
  && pass "T40ad doctor without agy: an 'off' line with the install hint and no Gemini warning" || fail "T40ad doctor no agy: $d_no"; fi
IH="$SANDBOX/t40inst"; mkdir -p "$IH"
if PATH="/usr/bin:/bin" command -v agy >/dev/null 2>&1; then pass "T40af (skipped: agy lives in a system directory)"
else
  R="$(HOME="$IH" PATH="/usr/bin:/bin" HARNESS_NO_AGY_INSTALL=1 bash "$REPO/install.sh" --recommended 2>&1)"; rc=$?
  [ "$rc" = 0 ] && printf '%s' "$R" | grep -q 'Antigravity CLI (agy) is not installed' && printf '%s' "$R" | grep -q -- '--with-gemini' && ! printf '%s' "$R" | grep -q 'Installing the Antigravity' \
    && pass "T40af installer with HARNESS_NO_AGY_INSTALL=1 and no agy prints the hint, installs nothing, exits 0" || fail "T40af rc=$rc $(printf '%s' "$R" | tail -n 6)"
  # A failing agy install (stubbed: no network, nothing installed) must not abort the installer.
  FS="$SANDBOX/t40failstubs"; mkdir -p "$FS" "$SANDBOX/t40inst2"
  for s in winget curl powershell; do printf '#!/usr/bin/env bash\nexit 1\n' > "$FS/$s"; chmod +x "$FS/$s"; done
  R="$(env -u HARNESS_NO_AGY_INSTALL HOME="$SANDBOX/t40inst2" PATH="$FS:/usr/bin:/bin" bash "$REPO/install.sh" --with-gemini 2>&1)"; rc=$?
  [ "$rc" = 0 ] && printf '%s' "$R" | grep -q 'Installing the Antigravity' && printf '%s' "$R" | grep -q 'Could not install the Antigravity CLI automatically' \
    && pass "T40ah a failed agy install is reported and the installer still exits 0" || fail "T40ah rc=$rc $(printf '%s' "$R" | tail -n 4)"
fi
grep -q -- '--with-gemini' "$REPO/install.sh" && grep -q -- '--with-gemini' "$REPO/README.md" && bash "$REPO/install.sh" --help 2>&1 | grep -q -- '--with-gemini' \
  && pass "T40ag --with-gemini is in install.sh usage and the README flag table" || fail "T40ag --with-gemini undocumented"
f="$REPO/skills/gemini-ask/SKILL.md"
grep -qx 'disable-model-invocation: true' "$f" && grep -q 'Do not reproduce, paraphrase or summarise it' "$f" && grep -q 'Equal standing' "$f" && grep -q 'Keep disagreements visible' "$f" && grep -q 'Then stop' "$f" \
  && pass "T40x /gemini-ask is manual-only, leaves Gemini's reply in its file (not repeated), then engages as a peer with disagreements kept visible, and stops" || fail "T40x gemini-ask skill contract"
f="$REPO/skills/gemini-evaluate/SKILL.md"
grep -qx 'disable-model-invocation: true' "$f" && grep -q 'Do not open or read it' "$f" && grep -q 'Then stop' "$f" \
  && ! grep -rn 'gemini-4-neon' "$REPO/core" "$REPO/skills" "$REPO/agents" "$REPO/scripts" >/dev/null 2>&1 \
  && pass "T40u /gemini-evaluate is manual-only (model invocation disabled), never reads the report into context, stops; model slug lives only in config/gemini-model" || fail "T40u skill contract or model-slug drift"
PYS="$SANDBOX/t40py"; mkdir -p "$PYS"; printf '#!/bin/sh\nexit 0\n' > "$PYS/python"; chmod +x "$PYS/python"
R="$( PATH="$PYS"; . "$HK/harness-lib.sh"; h_python )"
[ "$R" = python ] && pass "T40i h_python falls back to 'python' when python3 is absent" || fail "T40i h_python returned [$R]"
UT="$SANDBOX/t40ut"; mkdir -p "$UT/a/.claude/harness" "$UT/a2/.claude/harness" "$UT/cfg"
for d in a a2; do ( cd "$UT/$d" && git init -q && echo 'exit 0' > .claude/harness/verify.sh && CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" trust-verify >/dev/null 2>&1 ); done
rm "$UT/a/.claude/harness/verify.sh"; S0="$(cd "$UT/a" && CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" status 2>&1)"
R="$(cd "$UT/a" && CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" untrust-verify 2>&1)"; R2="$(CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" untrust-verify "$UT/a" 2>&1)"
S1="$(cd "$UT/a" && CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" status 2>&1)"; S2="$(cd "$UT/a2" && CLAUDE_CONFIG_DIR="$UT/cfg" bash "$CLI" status 2>&1)"
printf '%s' "$S0" | grep -q 'verify recipe: changed' && printf '%s' "$R" | grep -q '^untrusted:' && printf '%s' "$R2" | grep -q '^not trusted' \
  && printf '%s' "$S1" | grep -q 'verify recipe: none' && printf '%s' "$S2" | grep -q 'verify recipe: trusted' \
  && [ "$(wc -l < "$UT/cfg/harness/trust" | tr -d ' ')" = 1 ] && [ -z "$(ls "$UT/cfg/harness" | grep -v '^trust$')" ] \
  && pass "T40j harness untrust-verify removes exactly this project's trust (a deleted trusted recipe reads 'changed' until then)" || fail "T40j S0=[$S0] R=[$R] R2=[$R2] S1=[$S1] S2=[$S2]"
R="$( . "$HK/harness-lib.sh"; bash -c 'sleep 15 & wait' >/dev/null 2>&1 & p=$!; d=""; i=0
  while [ -z "$d" ] && [ "$i" -lt 25 ]; do sleep 0.2; d="$(h_descendants "$p")"; i=$((i+1)); done; kill $p $d 2>/dev/null; printf '%s' "$d" | wc -w | tr -d ' ' )"
[ "${R:-0}" -ge 1 ] && pass "T40k h_descendants finds a child process with this platform's ps ($(ps -A -o pid= >/dev/null 2>&1 && echo 'ps -A -o' || echo 'ps -al/-ef fallback'))" || fail "T40k no descendants found"

# ---------------------------------------------------------------- T41 destructive-guard is git-aware
GP="$REPO/.t41-proj"; rm -rf "${GP:?}"; mkdir -p "$GP/build" && ( cd "$GP" && git init -q && git config user.email t@t && git config user.name t \
  && echo 'build/' > .gitignore && echo a > tracked.txt && git add -A && git commit -qm i && echo o > build/out.bin && echo n > notes-untracked.txt )
# dg <command> [cwd] [session id] -> exit code of the guard (stderr kept in $SANDBOX/dg.err).
# dgp: the same with a PowerShell-tool payload. Ledger/state reads go to a sandbox config.
DGCFG="$SANDBOX/dgcfg"; mkdir -p "$DGCFG"
# MSYS2_ARG_CONV_EXCL: Git Bash would otherwise rewrite a command that starts with a
# POSIX path (/usr/bin/git …) into a Windows path on its way into jq.
dgx() { printf '%s' "$(MSYS2_ARG_CONV_EXCL='*' jq -cn --arg t "$1" --arg c "$2" --arg d "${3:-$GP}" --arg s "${4:-dgsess}" '{tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:$s}')" \
          | HARNESS_GUARD_NO_ASK=1 CLAUDE_CONFIG_DIR="$DGCFG" bash "$HK/destructive-guard.sh" >/dev/null 2>"$SANDBOX/dg.err"; echo $?; }
dg() { dgx Bash "$@"; }
dgp() { dgx PowerShell "$@"; }
[ "$(dg 'rm -rf build')" = 0 ] && pass "T41a removing git-ignored build output is allowed" || fail "T41a blocked build cleanup"
[ "$(dg 'rm tracked.txt')" = 0 ] && pass "T41b removing a clean tracked file is allowed (git can restore it)" || fail "T41b blocked restorable delete"
[ "$(dg 'rm notes-untracked.txt')" = 2 ] && pass "T41c removing an untracked file is still blocked (unrecoverable)" || fail "T41c allowed unrecoverable delete"
echo changed >> "$GP/tracked.txt"; [ "$(dg 'rm tracked.txt')" = 2 ] && pass "T41d removing a file with uncommitted changes is blocked" || fail "T41d allowed loss of uncommitted work"
[ "$(dg 'rm -rf .')" = 2 ] && [ "$(dg 'rm -rf ../somewhere-else')" = 2 ] && pass "T41e whole-project and outside-project deletes stay blocked" || fail "T41e broad delete allowed"
( cd "$GP" && git checkout -q -- tracked.txt )
HD="$(printf 'rm -r build tracked.txt && cat > .gitignore <<'"'"'EOF'"'"'\n# Temp / scratch files\n/etc/passwd\n*.tmp\nEOF\ngit status --short')"
[ "$(dg "$HD")" = 0 ] && pass "T41f words inside a heredoc body are not delete targets; a later command's args are not either" || fail "T41f heredoc/next-command text treated as a delete target"
[ "$(dg 'S=/tmp/claude-scratch/x; rm -f $S/t.db')" = 0 ] && [ "$(dg 'S=/tmp/claude-scratch/x; rm -f ${S}/t.db')" = 0 ] \
  && pass "T41g a literal scratch-path variable set in the same command is resolved" || fail "T41g scratch variable not resolved"
[ "$(dg 'rm -f $UNKNOWN/t.db')" = 2 ] && [ "$(dg 'S=/etc; rm -rf $S/cron.d')" = 2 ] \
  && pass "T41h unknown variables and variables pointing outside scratch stay blocked" || fail "T41h variable bypass"
[ "$(dg 'find . -name "*.bak" | xargs rm -f; echo done')" = 2 ] && pass "T41i a delete with no inspectable target stays blocked even when another command follows" || fail "T41i bare delete slipped through"
mkdir -p "$GP/sub"; echo u > "$GP/sub/u.txt"; bad=""
for c in 'cd .git && rm config' 'cd sub && rm u.txt' '(cd sub && rm u.txt)' 'cd $UNKNOWN && rm x' 'cd - && rm x'; do [ "$(dg "$c")" = 2 ] || bad="$bad | allowed: $c"; done
for c in 'cd build && rm out.bin' 'S=/tmp/claude-scratch/x; cd $S && rm -f t.db' 'cd sub && git status'; do [ "$(dg "$c")" = 0 ] || bad="$bad | blocked: $c"; done
[ -z "$bad" ] && pass "T41k delete targets are resolved through a preceding literal cd; an unknown cd target blocks" || fail "T41k cd resolution:$bad"
printf '.env\n' >> "$GP/.gitignore"; echo K=1 > "$GP/.env"
[ "$(dg 'rm .env')" = 2 ] && [ "$(dg 'rm -rf build')" = 0 ] \
  && pass "T41l a git-ignored credential file (.env) is not treated as recoverable; ignored build output still is" || fail "T41l ignored .env deletable or build cleanup blocked"
bad=""
for c in 'CDPATH= cd sub && rm u.txt' 'X=1 cd sub; rm u.txt' '{ cd sub; rm u.txt; }' 'if true; then cd sub; fi; rm u.txt' 'for i in 1; do cd sub; done; rm u.txt' '! cd sub; rm u.txt' 'CDPATH=elsewhere cd build && rm out.bin' \
         'CDPATH=/elsewhere; cd build && rm out.bin' 'export CDPATH=/elsewhere; cd build && rm out.bin'; do
  [ "$(dg "$c")" = 2 ] || bad="$bad | allowed: $c"; done
for c in 'X=1 cd build && rm out.bin' '{ cd build; rm out.bin; }' 'cd sub && git status' 'CDPATH= ; cd build && rm out.bin'; do [ "$(dg "$c")" = 0 ] || bad="$bad | blocked: $c"; done
[ -z "$bad" ] && pass "T41m cd is followed after VAR=value and after { then do else ! (a non-empty CDPATH, also set or exported earlier in the command, makes it unprovable)" || fail "T41m:$bad"
bad=""
for c in 'cd "$(git rev-parse --show-toplevel)" && rm -rf build' 'cd $(git rev-parse --show-toplevel) && rm -rf build'; do [ "$(dg "$c")" = 0 ] || bad="$bad | blocked: $c"; done
for c in 'cd "$(git rev-parse --show-toplevel)" && rm notes-untracked.txt' 'cd /tmp && cd "$(git rev-parse --show-toplevel)" && rm -rf build' 'cd "$(pwd)" && rm -rf build'; do [ "$(dg "$c")" = 2 ] || bad="$bad | allowed: $c"; done
[ -z "$bad" ] && pass "T41o a leading cd \"\$(git rev-parse --show-toplevel)\" resolves to the repository root; other \$(…) cd targets stay unprovable" || fail "T41o:$bad"
mkdir -p "$GP/cache/sub" "$GP/fe/node_modules/pkg"; printf 'cache/\nnode_modules/\n' >> "$GP/.gitignore"
echo K=1 > "$GP/cache/sub/.env"; echo x > "$GP/cache/data.bin"; echo k > "$GP/fe/node_modules/pkg/key.pem"; echo '{}' > "$GP/fe/node_modules/pkg/.npmrc"
[ "$(dg 'rm -rf cache')" = 2 ] && [ "$(dg 'cd fe && rm -rf node_modules')" = 0 ] && [ "$(dg 'rm -rf build')" = 0 ] \
  && pass "T41n a wholly ignored directory holding a credential file is not recoverable; node_modules and build output still are" || fail "T41n ignored-dir credential scan"

# ---------------------------------------------------------------- T41p-T41z delete-guard precision
# Fresh project; scratch files live in the test sandbox (a temp directory).
rm -rf "${GP:?}"; mkdir -p "$GP/build" "$GP/sub" && ( cd "$GP" && git init -q && git config user.email t@t && git config user.name t \
  && echo 'build/' > .gitignore && echo a > tracked.txt && git add -A && git commit -qm i && echo o > build/out.bin && echo n > notes-untracked.txt && echo u > sub/u.txt )
SCR="$SANDBOX/scr"; mkdir -p "$SCR/d/e"; echo x > "$SCR/x.txt"; echo y > "$SCR/d/e/y.txt"
HAVE_CYG=0; command -v cygpath >/dev/null 2>&1 && HAVE_CYG=1
native() { if [ "$HAVE_CYG" = 1 ]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
bad=""
chk() { local want="$1" got; shift; got="$("$@")"; [ "$got" = "$want" ] || bad="$bad | want $want got $got: $2"; }
if [ "$HAVE_CYG" = 1 ]; then
  XW="$(cygpath -w "$SCR/x.txt")"; XM="$(cygpath -m "$SCR/x.txt")"; XC="/$(printf '%s' "${XM:0:1}" | tr 'A-Z' 'a-z')/${XM:3}"
  XU="$(printf '%s' "$XW" | tr 'a-z' 'A-Z')"
  chk 0 dg "rm \"$XW\""; chk 0 dg "rm $XM"; chk 0 dg "rm $XC"; chk 0 dg "rm -f \"$XU\""
  chk 0 dg 'rm x.txt' "$(cygpath -w "$SCR")"; chk 0 dg 'rm -rf d/e' "$(cygpath -w "$SCR")"
  [ -z "$bad" ] && pass "T41p a scratch file is recognised in every spelling: C:\\ backslashes, C:/, /c/, upper case, relative to a Windows-form cwd" || fail "T41p:$bad"
else
  chk 0 dg "rm $SCR/x.txt"; chk 0 dg 'rm x.txt' "$SCR"
  [ -z "$bad" ] && pass "T41p scratch files are recognised (no cygpath: POSIX forms only)" || fail "T41p:$bad"
fi
bad=""; TT="$SANDBOX/T"; mkdir -p "$TT/claude/abc/sid1/scratchpad/x/y"
r="$(TEMP="$TT" TMP="$TT" dg "rm -rf $TT/claude/abc/sid1/scratchpad/x" "$GP" sid1)"; [ "$r" = 0 ] || bad="$bad | session scratchpad blocked"
r="$(TEMP="$TT" TMP="$TT" dg "rm -rf $TT/claude" "$GP" sid1)"; [ "$r" = 2 ] || bad="$bad | bare claude temp root allowed"
r="$(TEMP="$TT" TMP="$TT" dg "rm -rf $TT/claude/abc/sid1" "$GP" sid1)"; [ "$r" = 2 ] || bad="$bad | whole session dir allowed"
chk 2 dg 'rm -rf /tmp'; chk 2 dg 'rm -rf /'; chk 2 dg 'rm -rf /tmp/../c/Users'; chk 2 dg 'rm -rf /tmp/'
if [ "$HAVE_CYG" = 1 ]; then
  chk 2 dg "rm -rf \"$(cygpath -w /tmp)\""; chk 2 dg 'rm -rf C:/'; chk 2 dg 'rm -rf "C:\"'
  chk 2 dg 'rm -rf "\\?\C:\x"'; chk 2 dg 'rm C:foo'; chk 2 dg 'rm "\\server\share\x"'
fi
[ -z "$bad" ] && pass "T41q temp roots themselves, /, C:/, /tmp/.., \\\\?\\, UNC and drive-relative paths are never scratch; this session's scratchpad is" || fail "T41q:$bad"
bad=""
chk 2 dg 'cd sub && rm *.txt'; chk 2 dg 'rm notes*'; chk 2 dg 'rm ./*'; chk 0 dg 'rm *.nomatch'; chk 0 dg 'rm -rf build/*'
chk 2 dg 'cd $X && rm *.txt'; chk 0 dg "rm $SCR/d/*"
[ -z "$bad" ] && pass "T41r globs are expanded in the command's directory and every match is judged (no match = allowed; unknown directory = blocked)" || fail "T41r:$bad"
bad=""
chk 0 dg 'grep -rn "rm -rf notes-untracked.txt" .'; chk 0 dg 'echo "please mv it"'; chk 0 dg "git commit -m 'rm the old mv helper' --dry-run"
chk 0 dg "$(printf 'cat > n.md <<EOF\nrm notes-untracked.txt\nEOF')"; chk 0 dg "$(printf "echo 'two\nlines rm notes-untracked.txt'")"
chk 2 dg '"rm" notes-untracked.txt'; chk 2 dg 'echo $(rm notes-untracked.txt)'; chk 2 dg 'eval "rm notes-untracked.txt"'
chk 2 dg "bash -c 'rm notes-untracked.txt'"; chk 2 dg 'echo `rm notes-untracked.txt`'; chk 2 dg 'rm notes-untracked.txt'
chk 2 dg "$(printf "echo hi # it's\nrm notes-untracked.txt")"; chk 2 dg 'echo it\'"'"'s; rm notes-untracked.txt'
chk 2 dg "$(printf 'echo "<<EOF"\nrm notes-untracked.txt')"
[ -z "$bad" ] && pass "T41s verbs only inside quoted text or here-documents do not arm the guard; quoted command words, comments, \$( ), eval, bash -c and backticks still do" || fail "T41s:$bad"
bad=""
chk 0 dg 'git clean -n'; chk 0 dg 'git clean --dry-run -d'; chk 2 dg 'git clean -fd'; chk 0 dg 'git clean -fdX'
chk 2 dg 'git clean -ffd'; chk 2 dg 'git clean -i'; chk 2 dg 'git clean -fd --interactive'; chk 2 dg 'git -C sub clean -fd'; chk 0 dg 'git -C sub clean -f'
chk 0 dg 'cd build && git status'
printf '.env\n' >> "$GP/.gitignore"; echo K=1 > "$GP/.env"; chk 2 dg 'git clean -fdX'
grep -q '\.env' "$SANDBOX/dg.err" || bad="$bad | deny text does not name .env"
[ -z "$bad" ] && pass "T41t git clean: dry runs allowed; a real clean is dry-run first and judged per file; -ff, -i and unknown flags blocked" || fail "T41t:$bad"
bad=""
jw() {  # jw <tool> <file> <tool_response.type> <sid>: a journal PostToolUse event
  jq -cn --arg t "$1" --arg f "$2" --arg ty "$3" --arg s "$4" --arg c "$GP" \
    '{session_id:$s,cwd:$c,hook_event_name:"PostToolUse",tool_name:$t,tool_input:{file_path:$f}} + (if $ty == "" then {} else {tool_response:{type:$ty,filePath:$f}} end)' \
    | CLAUDE_CONFIG_DIR="$DGCFG" bash "$HK/journal.sh" >/dev/null 2>&1; }
echo hello > "$GP/made.txt"; jw Write "$(native "$GP/made.txt")" create dgsess
chk 0 dg 'rm made.txt'; chk 2 dg 'rm made.txt' "$GP" othersess
echo v1 > "$GP/re.txt"; jw Write "$(native "$GP/re.txt")" create dgsess; echo v2 > "$GP/re.txt"; jw Edit "$(native "$GP/re.txt")" "" dgsess; chk 0 dg 'rm re.txt'
echo more >> "$GP/made.txt"; chk 2 dg 'rm made.txt'
echo z > "$GP/upd.txt"; jw Write "$(native "$GP/upd.txt")" update dgsess; chk 2 dg 'rm upd.txt'
echo z > "$GP/nofield.txt"; jw Write "$(native "$GP/nofield.txt")" "" dgsess; chk 2 dg 'rm nofield.txt'
mkdir -p "$GP/cfgdir"; echo K=1 > "$GP/cfgdir/.env"; jw Write "$(native "$GP/cfgdir/.env")" create dgsess; chk 2 dg 'rm cfgdir/.env'
echo f > "$GP/forged.txt"; h_f="$( . "$HK/harness-lib.sh"; h_canon "$GP/forged.txt" "" && printf '%s' "$HC_RES")"
jq -cn --arg f "$h_f" --arg h "$( . "$HK/harness-lib.sh"; h_filehash "$GP/forged.txt")" '{f:$f,h:$h,sid:"othersess"}' >> "$DGCFG/harness/state/dgsess/created.jsonl"
chk 2 dg 'rm forged.txt'
[ -z "$bad" ] && pass "T41u Write-created files may be deleted while unchanged (Edit refreshes); edited, other-session, non-create, field-less and credential-named entries stay blocked" || fail "T41u:$bad"
bad=""
chk 0 dgp 'Remove-Item notes-untracked.txt -WhatIf'; chk 0 dgp "Remove-Item '$(native "$SCR/x.txt")'"; chk 0 dgp 'Remove-Item -Recurse -Force build'
chk 0 dgp 'Get-ChildItem | Select-String "rm -rf"'; chk 0 dgp 'git clean -n'
chk 2 dgp 'Remove-Item notes-untracked.txt'; chk 2 dgp 'ri -Recurse .'; chk 2 dgp 'gci | Remove-Item'; chk 2 dgp 'del $x'
chk 2 dgp 'cmd /c del notes-untracked.txt'; chk 2 dgp 'Remove-Item -LiteralPath tracked.txt, notes-untracked.txt'; chk 2 dgp 'rm notes*'
chk 2 dgp 'git clean -fd'; chk 2 dgp "[IO.File]::Delete('$(native "$GP/notes-untracked.txt")')"; chk 2 dgp 'iex "Remove-Item notes-untracked.txt"'
chk 2 dgp 'Set-Location sub; Remove-Item u.txt'; chk 2 dgp 'Get-ChildItem *.txt | ForEach-Object { Remove-Item $_ }'
[ -z "$bad" ] && pass "T41v PowerShell tool: Remove-Item/ri/del/cmd /c del/[IO.File]::Delete/git clean judged like Bash; -WhatIf allowed; pipeline input and variables blocked" || fail "T41v:$bad"
bad=""
echo changed >> "$GP/tracked.txt"; dg 'rm notes-untracked.txt tracked.txt "$V"' >/dev/null; E="$(cat "$SANDBOX/dg.err")"
printf '%s' "$E" | grep -q 'notes-untracked.txt.*\[untracked\]' || bad="$bad | no untracked class"
printf '%s' "$E" | grep -q 'tracked.txt.*\[modified\]' || bad="$bad | no modified class"
printf '%s' "$E" | grep -q '\[unresolvable' || bad="$bad | no unresolvable class"
printf '%s' "$E" | grep -q 'HARNESS_ALLOW_DESTRUCTIVE=1 rm' && bad="$bad | ready-to-paste self-authorise line"
printf '%s' "$E" | grep -q 'Operator only' && printf '%s' "$E" | grep -q 'Do not retry' && printf '%s' "$E" | grep -q 'git clean -n' || bad="$bad | missing guidance"
( cd "$GP" && git checkout -q -- tracked.txt )
[ -z "$bad" ] && pass "T41w the deny text gives a reason class per target, says what is allowed and not to retry, and has no self-authorise line" || fail "T41w:$bad"
bad=""; J="$SCR/j"
if [ "$HAVE_CYG" = 1 ]; then MSYS2_ARG_CONV_EXCL='*' cmd /c mklink /J "$(cygpath -w "$J")" "$(cygpath -w "$GP")" >/dev/null 2>&1; else ln -s "$GP" "$J" 2>/dev/null; fi
if [ -e "$J/notes-untracked.txt" ]; then
  chk 2 dg "rm $J/notes-untracked.txt"; chk 2 dg "rm -rf $J/sub"; chk 2 dg 'rm notes-untracked.txt' "$J"
  # Remove the link itself (never its target) before the sandbox is cleaned up.
  if [ "$HAVE_CYG" = 1 ]; then MSYS2_ARG_CONV_EXCL='*' cmd /c rmdir "$(cygpath -w "$J")" >/dev/null 2>&1; else rm -f "$J"; fi
  [ -z "$bad" ] && pass "T41x a path through a junction/symlink from the temp dir into the project is judged at its real location" || fail "T41x:$bad"
else
  skip "T41x junction/symlink could not be created on this machine"
fi
bad=""; NU="$GP/notes-untracked.txt"
forms=("$NU" "$GP/./notes-untracked.txt" "$GP/sub/../notes-untracked.txt" "$NU/" "sub/../notes-untracked.txt" "./notes-untracked.txt" "notes-untracked.txt")
if [ "$HAVE_CYG" = 1 ]; then
  W="$(cygpath -w "$NU")"; M="$(cygpath -m "$NU")"; C="/$(printf '%s' "${M:0:1}" | tr 'A-Z' 'a-z')/${M:3}"
  MX="$(printf '%s' "$M" | awk '{ o = ""; for (i = 1; i <= length($0); i++) { c = substr($0, i, 1); o = o (i % 2 ? toupper(c) : tolower(c)) } print o }')"
  forms+=("$W" "$M" "$C" "$(printf '%s' "$W" | tr 'a-z' 'A-Z')" "$MX" "${W}\\" "$(cygpath -m "$GP")/sub/../notes-untracked.txt" "$(cygpath -w "$GP")\\sub\\..\\notes-untracked.txt")
fi
for f in "${forms[@]}"; do
  for cw in "$GP" "$(native "$GP")"; do
    # (A double-quoted word ending in a backslash is a bash syntax error that deletes
    # nothing, so that one spelling is only tried single-quoted.)
    case "$f" in *\\) ;; *) chk 2 dg "rm -f \"$f\"" "$cw" ;; esac
    chk 2 dg "rm -f '$f'" "$cw"; chk 2 dgp "Remove-Item '$f'" "$cw"
  done
done
[ -z "$bad" ] && pass "T41y property: an untracked project file is blocked in every spelling (${#forms[@]} forms x 2 cwd forms x Bash/PowerShell)" || fail "T41y:$bad"

# ---------------------------------------------------------------- T41z* verifier findings (round 2)
# Fixtures: names with spaces, a tracked-modified file, assume-unchanged / skip-worktree
# files, an ignored dir holding a credential and one holding a clean repository, a deep
# ignored dir with a credential, a nested clean repository.
( cd "$GP" && echo m > mod.txt && echo a > au.txt && echo s > sw.txt && echo t > "tracked space.txt" && mkdir -p keep && echo k > keep/k.txt \
    && printf 'builddata/\ncleanrepo/\ndeep/\n' >> .gitignore && git add .gitignore mod.txt au.txt sw.txt "tracked space.txt" keep >/dev/null 2>&1 && git commit -qm fixtures >/dev/null 2>&1 \
    && git update-index --assume-unchanged au.txt && git update-index --skip-worktree sw.txt \
    && echo changed >> mod.txt && echo changed >> au.txt && echo changed >> sw.txt \
    && echo s > "my notes.txt" && mkdir -p "sp ace" && echo q > "sp ace/in side.txt" \
    && mkdir -p builddata deep/a/b/c/d/e && echo K=1 > builddata/.env.local && echo 1 > builddata/d.db && echo K=1 > deep/a/b/c/d/e/.env \
    && mkdir -p cleanrepo nested && ( cd cleanrepo && git init -q && git config user.email t@t && git config user.name t && echo a > a.txt && mkdir d && echo b > d/b.txt && git add -A && git commit -qm i ) \
    && ( cd nested && git init -q && git config user.email t@t && git config user.name t && echo n > n.txt && git add -A && git commit -qm n ) )
echo u > "$SCR/u.txt"
NUT=notes-untracked.txt
bad=""
chk 2 dg 'git clean -fd $X'; chk 2 dg 'git clean -f -- `echo f`'; chk 2 dg 'git clean -f $(echo f)'
[ -z "$bad" ] && pass "T41za git clean with \$VAR, backtick or \$( ) arguments is blocked (R1)" || fail "T41za:$bad"
bad=""
chk 2 dg "rm \"my notes.txt\""; chk 2 dg 'rm -rf "sp ace"'; chk 2 dg 'mv "my notes.txt" /tmp/x'; chk 2 dg 'rm my\ notes.txt'
chk 2 dg 'git clean -fd "my notes.txt"'; chk 2 dg "rm my\" \"notes.txt"; chk 0 dg 'rm "tracked space.txt"'; chk 0 dg "rm '$SCR/x.txt' \"$SCR/d/e/y.txt\""
chk 2 dg "$(printf 'rm -f \\\n  %s \\\n  %s' "$SCR/x.txt" "$NUT")"; chk 0 dg "$(printf 'rm -f \\\n  %s \\\n  %s' "$SCR/x.txt" "$SCR/d/e/y.txt")"
[ -z "$bad" ] && pass "T41zb whole shell words are judged: spaces inside quotes or after a backslash, and backslash-newline continuations (C1, U2)" || fail "T41zb:$bad"
bad=""
chk 2 dg "X=/tmp/claude-scratch/a; X=$GP; rm \$X/$NUT"; chk 2 dg "X=$GP; X+=/sub; rm \$X/u.txt"; chk 2 dg 'X=/tmp/claude-scratch/a; unset X; rm $X/f'
chk 2 dg 'X=/tmp/claude-scratch/a; X=${X}/../..; rm -rf $X'; chk 2 dg 'read X; rm $X'; chk 2 dg 'for f in *; do rm "$f"; done'
chk 0 dg 'X=/tmp/claude-scratch/x; rm -f "$X/t.db" ${X}/u.db'
[ -z "$bad" ] && pass "T41zc a variable assigned twice, appended, unset, read or looped over is unresolvable; one literal assignment is trusted (C3)" || fail "T41zc:$bad"
bad=""
chk 2 dg 'ls | xargs -I{} rm {}'; chk 2 dg 'git ls-files -o | xargs -I{} rm -f {}'; chk 2 dg 'parallel rm {} ::: a b'
chk 2 dg 'find . -exec rm -f {} +'; chk 2 dg 'xargs rm < list.txt'; chk 2 dg 'find . -name "*.tmp" -delete'; chk 0 dg 'find . -name "*.rm"'
[ -z "$bad" ] && pass "T41zd a verb reached through xargs, parallel or find -exec/-delete has no inspectable target and is blocked (C4)" || fail "T41zd:$bad"
bad=""
chk 2 dg "rm.exe $NUT"; chk 2 dg "/usr/bin/rm.exe $NUT"; chk 2 dg "\"/usr/bin/rm.exe\" $NUT"; chk 2 dg "mv.exe $NUT /tmp/x"
chk 2 dg "shred.exe $NUT"; chk 2 dg 'rmdir.exe sub'; chk 2 dg "\\rm $NUT; rm /tmp/claude-scratch/x"; chk 2 dg "'rm' $NUT"
chk 2 dg "sudo rm $NUT"; chk 2 dg "env X=1 rm $NUT"; chk 2 dg "nohup rm $NUT"; chk 2 dg "time rm $NUT"; chk 2 dg "command rm $NUT"
chk 2 dg "exec rm $NUT"; chk 2 dg "busybox rm $NUT"; chk 2 dg "timeout 5 rm $NUT"; chk 0 dg 'command -v rm'; chk 0 dg 'echo rm'
[ -z "$bad" ] && pass "T41ze verb spellings (.exe, paths, backslash, quotes) and wrappers (sudo, env, nohup, time, command, exec, busybox, timeout) are seen (C5, C6, R6)" || fail "T41ze:$bad"
bad=""
for o in '--no-pager' '-P' '-p' '--paginate' '--git-dir=.git' '-C sub --no-pager' '--frob'; do chk 2 dg "git $o clean -fd"; done
chk 2 dg '"git" clean -fd'; chk 2 dg 'git.exe clean -fd'; chk 2 dg '/usr/bin/git clean -fd'; chk 0 dg 'git --no-pager clean -n'; chk 0 dg 'git -c x.y=1 status'
[ -z "$bad" ] && pass "T41zf git global options are parsed before clean (unknown options, --git-dir/--work-tree block) (C7)" || fail "T41zf:$bad"
bad=""
chk 2 dg 'cmd //c "cd sub && del u.txt"'; chk 2 dg "cmd //c \"cd /d $(native "$GP") && del $NUT\"" "$SCR"
chk 2 dg 'cmd //c "del /s /q sub\*"'; chk 2 dg "cmd //c del /f /q \"$(native "$GP")\\*.txt\""; chk 2 dg 'cmd //c "rd /s /q sub"'
chk 2 dg "cmd //c \"erase $NUT\""; chk 2 dg 'cmd //c del %TEMP%\x'; chk 0 dg 'cmd //c "del /q build\out.bin"'; chk 0 dg 'cmd //c dir'
chk 2 dg "bash -c 'cd sub && rm u.txt'"; chk 2 dg 'eval "cd sub; rm u.txt"'; chk 0 dg "bash -c 'rm -rf /tmp/claude-scratch/q'"
chk 2 dg "ssh host 'rm -rf $NUT'"; chk 2 dg 'docker exec c rm -rf /data'; chk 2 dg "wsl rm $NUT"; chk 2 dg "su -c 'rm $NUT'"; chk 0 dg 'ssh host ls'
chk 2 dg "$(printf 'bash <<EOF\nrm %s\nEOF' "$NUT")"; chk 2 dg "echo 'rm $NUT' | sh"
chk 2 dg "powershell -c \"ri $NUT\""; chk 2 dg 'pwsh -c "rd -r sub"'; chk 2 dg 'powershell -EncodedCommand AAAA rm'; chk 0 dg 'powershell -c "Get-Date"'
[ -z "$bad" ] && pass "T41zg strings run by cmd /c, bash -c, eval, powershell -c are judged; cd inside them makes relative targets unresolvable; ssh/docker/wsl/su and shells reading stdin block (R2, R3, R6, C9, C13)" || fail "T41zg:$bad"
bad=""
if [ "$HAVE_CYG" = 1 ]; then
  chk 2 dg "cmd //c del $NUT."; chk 2 dg "rm $NUT.."; chk 2 dg "rm \"$NUT. \""; chk 2 dgp "Remove-Item $NUT."; chk 2 dgp "[IO.File]::Delete(\"$NUT.\")"
  [ -z "$bad" ] && pass "T41zh names with trailing dots/spaces are judged as the file Windows opens (R4, P16)" || fail "T41zh:$bad"
else
  skip "T41zh trailing-dot names (Windows only)"
fi
bad=""; TT="$SANDBOX/T"; mkdir -p "$TT/claude/abc/sid1/scratchpad/x" "$TT/claude/abc/sid2/scratchpad"; echo z > "$TT/claude/abc/sid1/task.out"; echo g > "$TT/claude/abc/sid2/scratchpad/g"; echo o > "$TT/other.txt"
for c in "rm -rf $TT/claude/abc/sid1/scratchpad" "rm -rf $TT/claude/abc/sid1/scratchpad/" "rm -rf $TT/claude/abc/sid1/scratchpad/." "rm $TT/claude/abc/sid1/task.out" "rm $TT/claude/abc/sid2/scratchpad/g"; do
  r="$(TEMP="$TT" TMP="$TT" dg "$c" "$GP" sid1)"; [ "$r" = 2 ] || bad="$bad | allowed: $c"; done
for c in "rm -rf $TT/claude/abc/sid1/scratchpad/x" "rm $TT/other.txt"; do
  r="$(TEMP="$TT" TMP="$TT" dg "$c" "$GP" sid1)"; [ "$r" = 0 ] || bad="$bad | blocked: $c"; done
[ -z "$bad" ] && pass "T41zi in <TEMP>/claude only what is strictly below THIS session's scratchpad is scratch; the scratchpad itself, task output and other sessions are not (R5)" || fail "T41zi:$bad"
bad=""
chk 2 dg 'rm builddata/.env.local'; chk 2 dg 'rm -rf deep'; chk 0 dg 'rm -rf builddata/d.db'
chk 2 dg 'rm -rf .' "$GP/cleanrepo"; chk 2 dg "rm -rf $GP/cleanrepo"; chk 2 dg 'rm -rf cleanrepo'; chk 2 dg 'rm -rf nested'; chk 0 dg 'rm -rf d' "$GP/cleanrepo"
chk 0 dg 'rm -rf keep'; chk 0 dg 'rm -rf build'
chk 2 dg 'rm au.txt'; chk 2 dg 'rm sw.txt'; chk 2 dg 'mv au.txt /tmp/x'; chk 2 dgp 'Remove-Item au.txt'
[ -z "$bad" ] && pass "T41zj credential files inside ignored dirs, any dir holding a .git, assume-unchanged/skip-worktree files are not restorable; clean tracked and ignored dirs still are (C20, H1, H2, H5)" || fail "T41zj:$bad"
bad=""
chk 2 dg "mv --target-directory=sub $SCR/u.txt"; chk 2 dg "mv -tsub $SCR/u.txt"; chk 2 dg "mv $SCR/u.txt sub/"; chk 2 dg "mv $SCR/x.txt $NUT"
chk 0 dg "mv $SCR/x.txt sub/"; chk 0 dg "mv $SCR/x.txt brand-new.txt"
[ -z "$bad" ] && pass "T41zk mv: an existing destination that would be overwritten is judged, also with -t / --target-directory (H3)" || fail "T41zk:$bad"
bad=""
chk 2 dg "rm $NUT # HARNESS_ALLOW_DESTRUCTIVE=1"; chk 2 dg "echo HARNESS_ALLOW_DESTRUCTIVE=1; rm $NUT"; chk 2 dg "export HARNESS_ALLOW_DESTRUCTIVE=1; rm $NUT"
chk 2 dg "rm $NUT; echo HARNESS_ALLOW_DESTRUCTIVE=1"; chk 2 dg "HARNESS_ALLOW_DESTRUCTIVE=1 echo; rm $NUT"; chk 0 dg "HARNESS_ALLOW_DESTRUCTIVE=1 rm $NUT"
[ -z "$bad" ] && pass "T41zl the inline override counts only as a leading assignment of the delete command itself (H4)" || fail "T41zl:$bad"
bad=""
chk 0 dg "cd $SCR/d && rm -rf *"; chk 0 dg "cd $SCR/d && rm -rf ."; chk 2 dg 'cd /tmp && rm -rf .'; chk 2 dg "cd $SCR/d; rm -rf ../../*"
[ -z "$bad" ] && pass "T41zm after 'cd <literal dir> &&' targets are judged in that directory only (U1)" || fail "T41zm:$bad"
bad=""
for c in "&Remove-Item $NUT" "&ri $NUT" "&del $NUT" "&'Remove-Item' $NUT" ". Remove-Item $NUT" ".Remove-Item $NUT" "echo 1;&Remove-Item $NUT" \
         "Remove-Item \"tracked.txt\",\"$NUT\"" "Remove-Item 'tracked.txt','$NUT'" "Remove-Item -Path \"tracked.txt\",\"$NUT\"" \
         '& "C:\Program Files\Git\cmd\git.exe" clean -fd' '& "git" clean -fd' "& \"C:\\Program Files\\Git\\usr\\bin\\rm.exe\" $NUT" 'rm.exe -rf sub' "mv.exe $NUT x" \
         'git rm -f mod.txt' 'git rm -rf .' "cmd /c \"del /s /q sub\\*\""; do chk 2 dgp "$c"; done
chk 0 dgp 'git rm tracked.txt'; chk 0 dgp "git rm --cached $NUT"; chk 2 dg 'git rm -f mod.txt'; chk 2 dg 'git rm -rf .'; chk 0 dg 'git rm tracked.txt'; chk 0 dg 'git rm -n mod.txt'
[ -z "$bad" ] && pass "T41zn PowerShell: call operators, quoted comma lists, .exe and full-path commands, git rm shared with Bash (P14, P15, P17, P18, P19)" || fail "T41zn:$bad"
bad=""
chk 2 dg "$(printf 'cat <<EOF\n$(rm %s)\nEOF' "$NUT")"; chk 2 dg "$(printf 'cat <<EOF\n`rm %s`\nEOF' "$NUT")"; chk 0 dg "$(printf "cat <<'EOF'\n\$(rm %s)\nEOF" "$NUT")"
chk 2 dg "rm \$'\\x6eotes-untracked.txt'"; chk 2 dg "rm \$'notes\\055untracked.txt'"; chk 2 dg 'rm notes-@(untracked).txt'; chk 2 dg 'rm !(tracked).txt'
chk 2 dg "cmd //c ren $NUT y"; chk 2 dg "cmd //c \"del $NUT>nul\""; chk 2 dg 'git -c alias.zap=clean zap -fd'; chk 2 dg "git -c 'alias.z=!rm -rf sub' z"
chk 2 dg "mv --target-dir=sub $SCR/u.txt"; chk 2 dgp "\$p = @{Path=\"$NUT\"}; Remove-Item @p"; chk 2 dgp "(Get-Item $NUT).Delete()"
chk 2 dgp "[IO.File]::Move(\"$NUT\",\"x\")"; chk 2 dgp "Set-Content $NUT x"; chk 2 dg "powershell -c \"(Get-Item $NUT).delete()\""
chk 2 dgp "Rename-Item $NUT y"; chk 2 dgp "ren $NUT y"; chk 2 dgp "& \"Remove-\" + \"Item\" $NUT"; chk 2 dgp "& (\"Remove\" + \"-Item\") $NUT"
if [ "$HAVE_CYG" = 1 ]; then
  echo m > "$GP/made2.txt"; jw Write "$(native "$GP/made2.txt")" create dgsess; chk 0 dg 'rm MADE2.TXT'
  # In PowerShell and cmd, /tmp is \tmp on the current drive, not MSYS's temp directory.
  chk 2 dgp 'Remove-Item -Recurse /tmp/claude-scratch-x'; chk 2 dgp 'Remove-Item \tmp\claude-scratch-x'
fi
[ -z "$bad" ] && pass "T41zp unquoted here-document bodies, \$'\\\\x..' escapes, extglob, cmd ren/redirects, git -c alias, --target-dir, PowerShell splatting/.Delete()/Move/Set-Content; a ledgered file in another letter case" || fail "T41zp:$bad"
# Property: the precious untracked file is never allowed through any verb spelling, wrapper, quoting or trailing-dot spelling.
bad=""; nprop=0
vs=(rm 'rm.exe' '/usr/bin/rm' '\rm' '"rm"' "'rm'" '/usr/bin/rm.exe' 'unlink')
ws=('' 'sudo ' 'env ' 'env X=1 ' 'command ' 'nohup ' 'time ' 'exec ' 'timeout 5 ' 'nice -n 5 ' 'X=1 ' 'busybox ')
for v in "${vs[@]}"; do for wr in "${ws[@]}"; do chk 2 dg "${wr}${v} -f $NUT"; nprop=$((nprop+1)); done; done
for nm in "'$NUT'" "\"$NUT\"" 'notes\-untracked.txt' '"notes"-untracked.txt' "./$NUT" "notes-untracked.tx?" "bash -c 'rm $NUT'" "eval rm $NUT"; do
  case "$nm" in bash*|eval*) chk 2 dg "$nm" ;; *) chk 2 dg "rm -f $nm" ;; esac; nprop=$((nprop+1)); done
for nm in 'my\ notes.txt' '"my notes.txt"' "'my notes.txt'" 'my" "notes.txt' 'my*notes.txt'; do chk 2 dg "rm $nm"; nprop=$((nprop+1)); done
if [ "$HAVE_CYG" = 1 ]; then for nm in "$NUT." "$NUT..." "$NUT. " "$NUT . ." "$(native "$GP")\\$NUT."; do chk 2 dg "rm -f \"$nm\""; chk 2 dgp "Remove-Item '$nm'"; nprop=$((nprop+2)); done; fi
# (round 3) split verb spellings: a quote, an empty quote pair, a backslash, a caret or
# a backtick inserted at every position of each verb, in both tools.
for v in rm rmdir unlink shred; do
  for ((p=1; p<${#v}; p++)); do
    a="${v:0:$p}"; z="${v:$p}"
    for ins in '""' "''" '\' '^' '`'; do chk 2 dg "${a}${ins}${z} $NUT"; nprop=$((nprop+1)); done
    chk 2 dg "${a}\"${z}\" $NUT"; chk 2 dg "'${a}'${z} $NUT"; chk 2 dg "$(printf '%s\\\n%s %s' "$a" "$z" "$NUT")"; nprop=$((nprop+3))
  done
done
for v in Remove-Item ri del erase; do
  for ((p=1; p<${#v}; p++)); do chk 2 dgp "${v:0:$p}\`${v:$p} $NUT"; chk 2 dgp "${v:0:$p}\"\"${v:$p} $NUT"; nprop=$((nprop+2)); done
done
# dynamic command words, shell options before -c, wrapper options, stdin delivery, CRLF
for c in "x=rm; \$x $NUT" "x=rm; \"\$x\" $NUT" "x=rm; \${x} $NUT" "\$(echo rm) $NUT" "\`echo rm\` $NUT" "X=rm; sudo \$X $NUT" "x='rm $NUT'; eval \"\$x\"" \
         "eval \"\$(echo rm $NUT)\"" "rm\${IFS}$NUT" "r\${X}m $NUT" "\$'\\x72m' $NUT" \
         "bash -o pipefail -c 'rm $NUT'" "bash -e -o pipefail -c 'rm $NUT'" "bash -O globstar -c 'rm $NUT'" "bash --rcfile /dev/null -c 'rm $NUT'" \
         "bash -c -- 'rm $NUT'" "sh -ec 'rm $NUT'" "bash -lc 'rm $NUT'" \
         "time -p rm $NUT" "exec -c rm $NUT" "setsid -f rm $NUT" "caffeinate -i rm $NUT" "nohup -p rm $NUT" "nice -e rm $NUT" "unbuffer -p rm $NUT" \
         "stdbuf -oL rm $NUT" "timeout -k 5 10 rm $NUT" "env -i rm $NUT" "sudo -u root rm $NUT" \
         "bash /dev/stdin <<< 'rm $NUT'" "sh /dev/fd/0 <<< 'rm $NUT'" "source /dev/stdin <<< 'rm $NUT'" "bash -s -- a <<< 'rm $NUT'" \
         "bash <(echo 'rm $NUT')" ". <(echo 'rm $NUT')" "echo 'rm $NUT' | sh" "echo 'rm $NUT' | bash -s" "echo 'rm $NUT' | xargs -I{} sh -c '{}'" \
         "sh -c \"\$(echo rm $NUT)\"" "X='rm $NUT'; sh -c \"\$X\"" "$(printf 'bash <<EOF\nrm %s\nEOF' "$NUT")" \
         "$(printf 'rm %s\r\n' "$NUT")" "$(printf 'cat <<EOF\r\nx\r\nEOF\r\nrm %s\r\n' "$NUT")" "$(printf 'echo x\r\nrm %s' "$NUT")"; do
  chk 2 dg "$c"; nprop=$((nprop+1))
done
# (round 4) a delete verb in any environment-assignment prefix, for any host command
for ev in GIT_EDITOR GIT_SSH_COMMAND GIT_EXTERNAL_DIFF GIT_PAGER GIT_ASKPASS PAGER EDITOR VISUAL LESSOPEN LESSCLOSE MANPAGER BROWSER SHELL BASH_ENV PROMPT_COMMAND SOME_NAME; do
  for host in 'git commit' 'git log' 'man ls' 'less tracked.txt' 'foo bar'; do chk 2 dg "$ev=\"rm $NUT\" $host"; nprop=$((nprop+1)); done
done
[ -z "$bad" ] && pass "T41zo property: the untracked file is blocked through every verb spelling x wrapper, quoting, space-name and trailing-dot variant ($nprop payloads)" || fail "T41zo:$bad"

# ---------------------------------------------------------------- T41zq-T41zt round 3
bad=""
# cmd.exe: , ; = are word delimiters; ^ and "" escapes; nested cmd
# (an unquoted ; would end the Bash command itself, so that delimiter is tested quoted)
for c in "cmd //c del tracked.txt,$NUT" "cmd //c \"del tracked.txt;$NUT\"" "cmd //c del tracked.txt=$NUT" "cmd //c \"del tracked.txt,$NUT\"" \
         "cmd //c \"d^el $NUT\"" "cmd //c \"de^l $NUT\"" 'cmd //c "r^d /s /q sub"' "cmd //c \"d\"\"el $NUT\"" "cmd //c \"cmd /c d^el $NUT\"" "\$COMSPEC /c del $NUT"; do chk 2 dg "$c"; done
for c in "cmd /c del tracked.txt,$NUT" "cmd /c \"d^el $NUT\""; do chk 2 dgp "$c"; done
# PowerShell through stdin / encoded / backtick escapes
chk 2 dg "$(printf 'powershell -c - <<EOF\nRemove-Item %s\nEOF' "$NUT")"; chk 2 dg "echo 'Remove-Item $NUT' | powershell -"; chk 2 dg "pwsh -Command - <<< 'Remove-Item $NUT'"
chk 2 dg 'powershell -EncodedCommand ZQBjAGgAbwA='; chk 2 dg 'pwsh -enc ZQBjAGgAbwA='; chk 2 dg 'powershell -e ZQBjAGgAbwA='; chk 2 dgp 'powershell -ec ZQBjAGgAbwA='
chk 0 dg 'powershell -File x.ps1'; chk 2 dgp "Re\`move-Item $NUT"; chk 2 dgp "r\`i $NUT"
# git mv overwrite; unknown executors with a visible verb
chk 2 dg "git mv -f tracked.txt $NUT"; chk 2 dgp "git mv -f tracked.txt $NUT"
chk 2 dg "echo 'rm $NUT' | at now"; chk 2 dg "runas /user:x 'rm $NUT'"; chk 2 dg "strace \"rm\" $NUT"; chk 2 dg "echo \$((x=\$(rm $NUT)))"
# a Write-created file that was committed and then edited: git tracks it, the ledger does not decide
echo v1 > "$GP/wl.txt"; jw Write "$(native "$GP/wl.txt")" create dgsess; ( cd "$GP" && git add wl.txt && git commit -qm wl ); echo v2 >> "$GP/wl.txt"; jw Edit "$(native "$GP/wl.txt")" "" dgsess
chk 2 dg 'rm wl.txt'; chk 2 dg 'mv wl.txt x'; chk 2 dgp 'Remove-Item wl.txt'
mkdir -p "$GP/cred"; echo K=1 > "$GP/cred/.env"; jw Write "$(native "$GP/cred/.env")" create dgsess
grep -q 'cred' "$DGCFG/harness/state/dgsess/created.jsonl" && bad="$bad | a credential-named file was ledgered"
if [ "$HAVE_CYG" = 1 ]; then chk 2 dg 'rm WL.TXT'; chk 2 dg 'mv WL.TXT x'; chk 2 dgp 'Remove-Item WL.TXT'; chk 2 dg 'rm cred/.ENV'; fi
# node_modules holding a repository
mkdir -p "$GP/fe2/node_modules/pkg/.git" "$GP/fe2/node_modules/@sc/p2" "$GP/fe3/node_modules/@sc/p2/.git" "$GP/fe4/node_modules/pkg"
echo K=1 > "$GP/fe4/node_modules/pkg/.env"; printf 'fe2/\nfe3/\nfe4/\n' >> "$GP/.gitignore"
chk 2 dg 'rm -rf fe2/node_modules'; chk 2 dg 'rm -rf fe3/node_modules'; chk 2 dg 'rm -rf fe2'; chk 0 dg 'rm -rf fe4/node_modules'
# verifier second-pass extras
for c in "awk 'BEGIN{system(\"rm $NUT\")}'" "sed 's/x/rm $NUT/e' tracked.txt" "\${X:-rm} $NUT" "r\$()m $NUT" "X=/tmp/claude-scratch; : \${X:=$GP}; rm \$X/$NUT" \
         "X=/tmp/claude-scratch; source env.sh; rm \$X/$NUT" "X=/tmp/claude-scratch; let X=1; rm \$X/$NUT" "git config alias.zap '!rm $NUT'" 'git config alias.zap clean' \
         'git submodule deinit -f --all' "cmd /cdel $NUT" "cmd //cdel $NUT"; do chk 2 dg "$c"; done
chk 0 dg 'sed -n "/rm/p" tracked.txt'; chk 0 dg 'awk "/rm/ {print}" tracked.txt'; chk 0 dg 'npm run clean:rm'
chk 2 dgp "\$r = Remove-Item $NUT"; chk 2 dgp "cmd /cdel $NUT"
chk 0 dgp "$(printf '$s = @%s\nRemove-Item %s\n%s@\nWrite-Output $s' "'" "$NUT" "'")"; chk 0 dgp 'Get-ChildItem | Where-Object { $_.Name -like "*rm*" }'
[ -z "$bad" ] && pass "T41zq round 3: cmd delimiters/escapes, PowerShell via stdin/-EncodedCommand/backticks, git mv, executors with a visible verb, ledger never beats git, credential files never ledgered, repositories in node_modules (findings 3-5, 9-11, 13-17)" || fail "T41zq:$bad"
bad=""
for c in 'grep -rn "rm -rf" .' 'rg "rm"' 'echo rm' "printf 'rm %s\\n' x" 'git commit -m "rm it" --dry-run' 'git log --grep rm -1' '# rm x' 'echo hi # rm x' \
         'rm --help' 'rm --version' 'man rm' 'which rm' 'type rm' 'command -v rm' "echo 'rm $NUT' | grep x" "echo 'rm $NUT' | wc -l" \
         "$(printf 'cat <<EOF\nrm x\nEOF')" 'X="please rm it"; echo done' 'gh pr create --title "rm the old helper" --body x --dry-run' '$PYTHON script.py'; do chk 0 dg "$c"; done
for c in 'Select-String "rm" x.txt' 'Write-Output "Remove-Item x"' 'Get-Help Remove-Item' 'Get-Command rm' 'Get-Alias rm' '# Remove-Item x' 'git log --grep rm -1' '"please rm it"'; do chk 0 dgp "$c"; done
# (round 4, section C) not file deletions, or the verb is only data
for c in 'docker rm c1' 'docker rm -f c1' 'docker rmi img' 'docker compose rm -f' 'docker container rm c1' 'docker image rm img' 'docker volume rm v' 'docker network rm n' 'podman rm c1' \
         'find . -type f -exec grep -l rm {} +' 'find . -type f | xargs grep -l rm' 'git ls-files | xargs grep -l rm' \
         'aws s3 rm s3://bucket/x' 'gsutil rm gs://bucket/x' 'az storage blob delete --name x --container-name c' \
         'mv --help' 'tldr rm' 'cmd /c "echo rm"' 'cmd /c "dir | findstr rm"' 'npm rm left-pad' 'npm install lodash' 'npm run clean:rm' 'kubectl delete pod x' 'export X=rm'; do chk 0 dg "$c"; done
for c in 'docker rm c1' 'docker rmi img' 'podman rm c1' 'Remove-Item Env:FOO' 'Remove-Item function:f' 'Remove-Item alias:x' 'Remove-Item variable:x' 'del variable:x' 'Get-ChildItem *rm*' 'npm rm left-pad'; do chk 0 dgp "$c"; done
[ -z "$bad" ] && pass "T41zr inert mentions of a delete verb (grep, echo, printf, commit/log messages, comments, --help lookups, data pipelines, quoted data, docker/podman rm, xargs/find -exec grep, cloud object rm, PowerShell Env:/Function:/Alias:/Variable:) stay allowed" || fail "T41zr:$bad"
bad=""; STA="$SANDBOX/awkstub"; mkdir -p "$STA/a127" "$STA/a0"
printf '#!/bin/sh\nexit 127\n' > "$STA/a127/awk"; printf '#!/bin/sh\nexit 0\n' > "$STA/a0/awk"; chmod +x "$STA/a127/awk" "$STA/a0/awk"
for d in a127 a0; do
  r="$(PATH="$STA/$d:$PATH" dg "rm $NUT")"; [ "$r" = 2 ] || bad="$bad | $d: rm allowed"
  r="$(PATH="$STA/$d:$PATH" dg 'git clean -fd')"; [ "$r" = 2 ] || bad="$bad | $d: git clean allowed"
  r="$(PATH="$STA/$d:$PATH" dgp "Remove-Item $NUT")"; [ "$r" = 2 ] || bad="$bad | $d: Remove-Item allowed"
done
[ -z "$bad" ] && pass "T41zs a missing or broken awk fails closed (rm, git clean, Remove-Item blocked)" || fail "T41zs:$bad"
bad=""
many="rm"; for i in $(seq 1 260); do many="$many f$i.txt"; done
t0=$(date +%s); r="$(dg "$many")"; el=$(( $(date +%s) - t0 )); [ "$r" = 2 ] && grep -q 'too-many-targets' "$SANDBOX/dg.err" || bad="$bad | 260 targets rc=$r"
[ "$el" -lt 40 ] || bad="$bad | 260 targets took ${el}s"
cds=""; for i in $(seq 1 600); do cds="${cds}cd sub; cd ..; "; done
t0=$(date +%s); r="$(dg "${cds}rm $NUT")"; el=$(( $(date +%s) - t0 )); [ "$r" = 2 ] || bad="$bad | cd pairs rc=$r"; [ "$el" -lt 40 ] || bad="$bad | cd pairs took ${el}s"
# (round 4) a command bigger than the Windows argument limit goes to jq on stdin
dgs() { printf '%s' "$1" | MSYS2_ARG_CONV_EXCL='*' jq -Rsc --arg d "${2:-$GP}" '{tool_name:"Bash",tool_input:{command:.},cwd:$d,session_id:"dgsess"}' \
          | HARNESS_GUARD_NO_ASK=1 CLAUDE_CONFIG_DIR="$DGCFG" bash "$HK/destructive-guard.sh" >/dev/null 2>"$SANDBOX/dg.err"; echo $?; }
big=""; while [ "${#big}" -lt 400000 ]; do big="${big}echo \"some text here and there\" > /dev/null; "; done
t0=$(date +%s); r="$(dgs "${big}rm $NUT")"; el=$(( $(date +%s) - t0 )); [ "$r" = 2 ] && [ "$el" -lt 10 ] || bad="$bad | 400 KB with a verb rc=$r ${el}s"
t0=$(date +%s); r="$(dgs "$big")"; el=$(( $(date +%s) - t0 )); [ "$r" = 0 ] && [ "$el" -lt 10 ] || bad="$bad | 400 KB without a verb rc=$r ${el}s"
mkdir -p "$GP/many"; for i in $(seq 1 200); do echo "$i" > "$GP/many/t$i.txt"; done; ( cd "$GP" && git add many && git commit -qm many )
t200="rm -f"; for i in $(seq 1 200); do t200="$t200 many/t$i.txt"; done
t0=$(date +%s); r="$(dg "$t200")"; el=$(( $(date +%s) - t0 )); [ "$r" = 0 ] && [ "$el" -lt 10 ] || bad="$bad | 200 tracked targets rc=$r ${el}s"
ass=""; for i in $(seq 1 2000); do ass="${ass}v$i=x; "; done
t0=$(date +%s); r="$(dgs "${ass}rm $NUT")"; el=$(( $(date +%s) - t0 )); [ "$r" = 2 ] && [ "$el" -lt 10 ] || bad="$bad | 2000 assignments rc=$r ${el}s"
cds=""; for i in $(seq 1 3000); do cds="${cds}cd sub; cd ..; "; done
t0=$(date +%s); r="$(dgs "${cds}rm $NUT")"; el=$(( $(date +%s) - t0 )); [ "$r" = 2 ] && [ "$el" -lt 10 ] || bad="$bad | 3000 cd pairs rc=$r ${el}s"
[ -z "$bad" ] && pass "T41zt more than 200 targets, or a command that would take too long, is denied as too-many-targets within the time cap; 400 KB, 2000 assignments and 3000 cd pairs decide in < 10 s; 200 tracked targets are allowed in < 10 s" || fail "T41zt:$bad"
# ---------------------------------------------------------------- T41zu round 4: inert means inert
bad=""
for c in "git -c core.fsmonitor=\"rm $NUT\" status" "git -c core.sshCommand=\"rm $NUT\" fetch" "git -c core.editor=\"rm $NUT\" commit" "git -c core.pager=\"rm $NUT\" log" \
         "git -c diff.external=\"rm $NUT\" diff" "git -c credential.helper=\"!rm $NUT\" fetch" "git -c alias.z='!rm $NUT' z" "git grep -O\"rm $NUT\" x" "git grep --open-files-in-pager=\"rm $NUT\" x" \
         "git --config-env=core.pager=P log; rm /tmp/claude-scratch/x" "git config core.editor \"rm $NUT\"" \
         "GIT_EDITOR=\"rm $NUT\" git commit" "GIT_SSH_COMMAND=\"rm $NUT\" git fetch" "GIT_EXTERNAL_DIFF=\"rm $NUT\" git diff" "GIT_PAGER=\"rm $NUT\" git log" \
         "PAGER=\"rm $NUT\" man ls" "EDITOR=\"rm $NUT\" crontab -e" "VISUAL=\"rm $NUT\" git commit" "LESSOPEN=\"|rm %s\" less tracked.txt" "MANPAGER=\"rm $NUT\" man ls" \
         "BROWSER=\"rm $NUT\" gh pr view --web" "ANYNAME=\"rm $NUT\" foo" "x=\"rm $NUT\"; echo \$x" "c=rm; xargs \$c < l" "c=rm; find . -exec \$c {} \\;" "export PAGER=\"rm $NUT\"; man ls" \
         "hash -p /bin/rm z; z $NUT" "alias z=rm; z $NUT" "sed 's/x/y/e' tracked.txt" "echo \"rm $NUT\" > f.sh && ./f.sh" "echo rm $NUT >> ~/.bashrc" \
         "rg --pre rm x tracked.txt" "rg --pre=rm x tracked.txt" "fd -x rm {}" "fd -X rm" "fd --exec rm" "fd --exec-batch rm" "man -P rm ls" "sort --compress-program=rm tracked.txt" \
         "npm exec -- rm $NUT" "npx -y rm $NUT" "npx rimraf $NUT" "yarn exec rm $NUT" "yarn dlx rimraf $NUT" "pnpm exec rm $NUT" "pnpm dlx rimraf $NUT" "npm x -- rm $NUT" "npm run x -- rm $NUT" "bunx rimraf $NUT" \
         "sed -n \"1e rm $NUT\" tracked.txt" "sed '1e rm $NUT' tracked.txt" "sed '/x/e rm $NUT' tracked.txt" "sed 's/a/rm $NUT/e' tracked.txt" "awk 'BEGIN{system(\"rm $NUT\")}'" "awk 'BEGIN{print | \"rm $NUT\"}'" \
         "/bin/r? $NUT" "r{m,} $NUT" "/usr/bin/[r]m $NUT" \
         "tar -czf $SCR/a.tgz $NUT --remove-files" "zip -m $SCR/a.zip $NUT" "rsync --remove-source-files $NUT $SCR/" "trash $NUT" "gio trash $NUT" "shred -u $NUT" "robocopy . $SCR /MOV" "robocopy $SCR . /MIR" \
         "docker exec c rm $NUT" "docker run img rm $NUT" "docker compose exec web rm $NUT" "docker compose run web rm $NUT" "python -c \"print('rm')\"" "ssh host 'rm x'"; do
  chk 2 dg "$c"
done
for c in "[scriptblock]::Create(\"ri $NUT\").Invoke()" "\$ExecutionContext.InvokeCommand.InvokeScript(\"ri $NUT\")" "Invoke-Expression \"ri $NUT\"" 'docker exec c rm f' "npx rimraf $NUT" 'Remove-Item HKCU:\Software\x'; do chk 2 dgp "$c"; done
chk 0 dg "x=\"rm $NUT\"; echo hi"; chk 0 dg 'sed -n "/rm/p" tracked.txt'; chk 0 dg "sed 's/rm/x/g' tracked.txt"; chk 0 dg 'awk "/rm/ {print}" tracked.txt'; chk 0 dg '/bin/l? -la'
chk 0 dg 'export X=rm'; chk 2 dgp 'echo rm; cmd /c $x'; chk 2 dgp 'gci | % Delete'; chk 2 dgp 'Get-ChildItem | ForEach-Object -MemberName Delete'
[ -z "$bad" ] && pass "T41zu round 4: verbs in git -c / config / env-prefix values, exec options of inert tools (rg --pre, fd -x, man -P, sort --compress-program), package runners, sed e / awk system, glob command words, move-type deleters and script blocks are denied" || fail "T41zu:$bad"
rm -rf "${GP:?}"

# ---------------------------------------------------------------- T42 anti-bloat and consistency
# Always-loaded text per vendor, measured on what install.sh really writes (one install, both vendors).
# Budgets are bytes (no tokenizer needed here): ~1,250 tokens (Claude: block + every agent and skill
# description) and ~700 tokens (Codex block) at this repo's measured ~4.4 bytes/token (o200k) for English markdown.
H="$SANDBOX/t42"; mkdir -p "$H"; HOME="$H" bash "$REPO/install.sh" --with-codex-agents >/dev/null 2>&1
blk() { awk '/^<!-- model-harness:start -->$/{f=1} f; /^<!-- model-harness:end -->$/{f=0}' "$1"; }
cb="$(blk "$H/.claude/CLAUDE.md" | wc -c)"; xb="$(blk "$H/.codex/AGENTS.md" | wc -c)"
# Manual-only skills (disable-model-invocation: true) are not loaded into context, so they do not count.
db="$(for f in "$REPO"/agents/*.md "$REPO"/skills/*/SKILL.md; do grep -qx 'disable-model-invocation: true' "$f" || sed -n 's/^description: //p' "$f"; done | wc -c)"
[ "$cb" -gt 0 ] && [ $((cb + db)) -le 5600 ] && pass "T42a Claude always-loaded text within its 5600-byte (~1,250-token) budget ($cb block + $db descriptions)" || fail "T42a Claude always-loaded over budget: $cb block + $db descriptions"
[ "$xb" -gt 0 ] && [ "$xb" -le 3080 ] && pass "T42a2 Codex always-loaded block within its 3080-byte (~700-token) budget ($xb bytes)" || fail "T42a2 Codex block over budget: $xb bytes"
# One source of truth: both installed blocks are exactly marker + core/CORE.md + that vendor's addendum + marker,
# and no other shipped file repeats a line of the core.
exp() { { echo '<!-- model-harness:start -->'; cat "$REPO/core/CORE.md" "$REPO/core/$1"; echo '<!-- model-harness:end -->'; } | tr -d '\r'; }
dup=""; while IFS= read -r l; do [ "${#l}" -ge 60 ] || continue
  hit="$(cd "$REPO" && grep -rlF -- "$l" agents skills hooks scripts install.sh 2>/dev/null)"; [ -z "$hit" ] || dup="$dup [$hit]"; done < "$REPO/core/CORE.md"
[ "$(blk "$H/.claude/CLAUDE.md")" = "$(exp CLAUDE.md)" ] && [ "$(blk "$H/.codex/AGENTS.md")" = "$(exp CODEX.md)" ] && [ -z "$dup" ] \
  && pass "T42g Claude and Codex blocks are generated from the same core/CORE.md (plus their addenda); no shipped file duplicates a core rule" || fail "T42g blocks diverge from core/CORE.md or rules duplicated:$dup"
bad=""
for d in "$REPO"/skills/*/; do n="$(basename "$d")"; f="$d/SKILL.md"
  [ "$(sed -n '1p' "$f")" = "---" ] && [ "$(sed -n 's/^name: //p' "$f" | head -1)" = "$n" ] || bad="$bad $n(frontmatter)"
  dl="$(sed -n 's/^description: //p' "$f" | head -1 | wc -c)"; { [ "$dl" -gt 40 ] && [ "$dl" -le 1536 ]; } || bad="$bad $n(description $dl chars)"
  [ "$(wc -l < "$f")" -le 500 ] || bad="$bad $n(too long)"
  if grep -qx 'disable-model-invocation: true' "$f"; then grep -q "\`$n\`" "$REPO/core/CLAUDE.md" && bad="$bad $n(manual-only skill listed in core)"
  else grep -q "\`$n\`" "$REPO/core/CLAUDE.md" || bad="$bad $n(not listed in core)"; fi
done
[ -z "$bad" ] && pass "T42b every skill has valid frontmatter, a bounded description, and is listed in the core block (manual-only skills are not)" || fail "T42b skill problems:$bad"
bad=""; for a in scout executor verifier architect oracle; do grep -q "\`$a\`" "$REPO/core/CLAUDE.md" && [ -f "$REPO/agents/$a.md" ] || bad="$bad $a"; done
[ -z "$bad" ] && pass "T42c every agent in the routing table exists" || fail "T42c missing agents:$bad"
! grep -rn 'gpt-[0-9]' "$REPO/core" "$REPO/skills" "$REPO/agents" >/dev/null 2>&1 \
  && pass "T42d Codex model IDs live only in config/codex-tiers (no drift between policy and skills)" || fail "T42d Codex model IDs duplicated outside config/codex-tiers"
pin="$(sed -n 's/^model: //p' "$REPO/agents/oracle.md")"; base="${pin%%\[*}"
! grep -n 'claude-fable-[0-9]' "$REPO/install.sh" >/dev/null 2>&1 && pass "T42e installer hardcodes no top-model ID (derived from agents/oracle.md: $base)" || fail "T42e stale hardcoded model ID in install.sh"
dg_re="$(sed -n 's/^SECRET_RE=//p' "$HK/destructive-guard.sh")"; lib_re="$(sed -n 's/^H_SECRET_RE=//p' "$HK/harness-lib.sh")"
[ -n "$dg_re" ] && [ "$dg_re" = "$lib_re" ] \
  && pass "T42f the credential-name pattern in destructive-guard and harness-lib (journal) is identical (no drift)" || fail "T42f SECRET_RE copies differ"

# ---------------------------------------------------------------- T43 Codex portable core
H="$SANDBOX/t43"; mkdir -p "$H/.codex"; echo 'my codex notes' > "$H/.codex/AGENTS.md"
HOME="$H" bash "$REPO/install.sh" --with-codex-agents >/dev/null 2>&1; cp "$H/.codex/AGENTS.md" "$SANDBOX/t43.a"
HOME="$H" bash "$REPO/install.sh" --with-codex-agents >/dev/null 2>&1
grep -q 'my codex notes' "$H/.codex/AGENTS.md" && grep -q 'Done means demonstrated' "$H/.codex/AGENTS.md" && cmp -s "$SANDBOX/t43.a" "$H/.codex/AGENTS.md" \
  && pass "T43 --with-codex-agents adds the portable core to AGENTS.md, preserves content, idempotent" || fail "T43 codex AGENTS.md wrong"
[ ! -e "$SANDBOX/t1/.codex" ] && pass "T43b a plain install never touches ~/.codex" || fail "T43b plain install wrote ~/.codex"

# ---------------------------------------------------------------- T44 benchmark graders are honest
# A check that "fails" only because its interpreter is missing proves nothing, so it
# counts as a defect too.
bad=""
if ! PY="$( . "$HK/harness-lib.sh"; h_python )"; then skip "T44 needs Python 3 (python3/python) for the benchmark graders"
else
  for t in "$REPO"/bench/tasks/*/; do n="$(basename "$t")"; W="$SANDBOX/bench-$n"; mkdir -p "$W"; cp -R "$t/fixture/." "$W/"
    o="$(PY="$PY" bash "$t/check.sh" "$W" 2>&1)" && bad="$bad $n(passed)"
    printf '%s' "$o" | grep -q 'command not found' && bad="$bad $n(interpreter missing)"; done
  [ -z "$bad" ] && pass "T44 every benchmark check fails on its untouched fixture, for a real reason (no free passes)" || fail "T44 checks pass with no work done, or fail for the wrong reason:$bad"
fi

# ---------------------------------------------------------------- T45 CLAUDE_CONFIG_DIR honoured
H="$SANDBOX/t45"; mkdir -p "$H"
HOME="$H" CLAUDE_CONFIG_DIR="$H/custom" bash "$REPO/install.sh" >/dev/null 2>&1
[ -f "$H/custom/agents/scout.md" ] && [ ! -e "$H/.claude" ] && pass "T45 installer honours CLAUDE_CONFIG_DIR" || fail "T45 CLAUDE_CONFIG_DIR ignored"

# ---------------------------------------------------------------- T46 installer backup pruning
H="$SANDBOX/t46"; mkdir -p "$H/.claude/harness/backups"
for i in 1 2 3 4 5 6 7; do mkdir -p "$H/.claude/harness/backups/2000010100000$i"; done
HOME="$H" bash "$REPO/install.sh" >/dev/null 2>&1; rc=$?
n="$(ls -1d "$H/.claude/harness/backups"/*/ 2>/dev/null | wc -l | tr -d ' ')"
[ "$rc" = 0 ] && [ "$n" = 5 ] && [ ! -e "$H/.claude/harness/backups/20000101000001" ] && [ ! -e "$H/.claude/harness/backups/20000101000003" ] && [ -d "$H/.claude/harness/backups/20000101000004" ] \
  && pass "T46a install keeps the newest five backups and prunes the oldest (no negative head count)" || fail "T46a backup pruning: rc=$rc kept=$n"

# ---------------------------------------------------------------- T47 portability lint (macOS/BSD hazards)
L="$(cd "$REPO" && grep -nE 'head -n -[0-9]|head -c -[0-9]|sed -i|sed[^|]*s/[^/]*/[^/]*\n' install.sh hooks/*.sh scripts/harness scripts/codex-refresh.sh | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"
[ -z "$L" ] && pass "T47a no GNU-only head/sed forms (negative counts, sed -i, \n in a sed replacement) in shipped scripts" || fail "T47a GNU-only forms: $L"
L="$(cd "$REPO" && awk 'FNR==1 && pend { print pf": "pl; pend=0 }
  pend { if ($0 !~ /gtimeout|h_run_bounded/) print pf": "pl; pend=0 }
  /(^|[^A-Za-z_])timeout [0-9$]/ && !/gtimeout|h_run_bounded/ && !/^[[:space:]]*#/ { pend=1; pf=FILENAME":"FNR; pl=$0 }
  END { if (pend) print pf": "pl }' install.sh scripts/harness tests/live-hooks.sh bench/run.sh)"
L2="$(cd "$REPO" && { grep -nE '\$\{?TO\}?([^A-Za-z_]|$)' tests/live-hooks.sh bench/run.sh; grep -nE 'CLAUDE_CONFIG_DIR=[^ ]* +[^#]*claude -p' tests/live-hooks.sh bench/run.sh | grep -v 'h_run_bounded [0-9][0-9]* claude -p'; })"
nb="$(cd "$REPO" && cat tests/live-hooks.sh bench/run.sh | grep -c 'h_run_bounded [0-9][0-9]* claude -p')"
[ -z "$L" ] && [ -z "$L2" ] && [ "$nb" -ge 2 ] && pass "T47b every hardcoded 'timeout N' has a fallback; live-hooks and bench run claude through h_run_bounded (bounded without timeout/gtimeout)" || fail "T47b unbounded: $L $L2 (bounded calls: $nb)"

# ---------------------------------------------------------------- T48 harness review-snapshot
new_env
cd "$PROJ" || exit 1
echo 'print("edited")' > app.py; echo new > fresh.txt; echo '*.log' > .gitignore; echo noise > x.log
head0="$(git rev-parse HEAD)"; idx0="$(git ls-files -s | md5sum)"
SNAP="$(bash "$CLI" review-snapshot)"
echo 'print("again")' >> app.py; echo late > late.txt
D48="$(bash "$CLI" review-snapshot diff "$SNAP")"
st1="$(git status --porcelain)"
[ "$(git cat-file -t "$SNAP" 2>/dev/null)" = tree ] && git show "$SNAP:app.py" | grep -q edited && git show "$SNAP:fresh.txt" | grep -q new && ! git ls-tree -r --name-only "$SNAP" | grep -q 'x.log' \
  && pass "T48a snapshot captures an unstaged edit and an untracked file, honours .gitignore" || fail "T48a snapshot content wrong ($SNAP)"
printf '%s' "$D48" | grep -q 'late.txt' && printf '%s' "$D48" | grep -q '+print("again")' && ! printf '%s' "$D48" | grep -q 'fresh.txt' && ! printf '%s' "$D48" | grep -Eq '^[-+].*edited' \
  && pass "T48b diff <id> shows only changes made after the snapshot" || fail "T48b diff wrong: $D48"
[ "$head0" = "$(git rev-parse HEAD)" ] && [ "$idx0" = "$(git ls-files -s | md5sum)" ] && [ -z "$(git diff --cached --name-only)" ] && [ -z "$(git stash list)" ] \
  && [ "$(git status --porcelain | grep -c 'fresh.txt')" = 1 ] && git status --porcelain | grep -q '^?? fresh.txt' \
  && pass "T48c real HEAD, index and stash untouched; untracked files stay untracked" || fail "T48c repo state changed by review-snapshot"
bash "$CLI" review-snapshot >/dev/null; st2="$(git status --porcelain)"; bash "$CLI" review-snapshot >/dev/null
[ "$st2" = "$(git status --porcelain)" ] && pass "T48d git status --porcelain identical before/after snapshot" || fail "T48d status changed"
( cd "$SANDBOX" && mkdir -p nogit48 && cd nogit48 && GIT_CEILING_DIRECTORIES="$SANDBOX" bash "$CLI" review-snapshot >/dev/null 2>"$SANDBOX/e48" ); rc=$?
[ "$rc" != 0 ] && grep -q 'git repository' "$SANDBOX/e48" && ! bash "$CLI" review-snapshot diff nosuchid >/dev/null 2>"$SANDBOX/e48b" && grep -q 'nosuchid is not a snapshot id' "$SANDBOX/e48b" \
  && pass "T48e clear error outside a git repo and for an unknown id" || fail "T48e error handling rc=$rc"
mkdir -p "$SANDBOX/zc48" && ( cd "$SANDBOX/zc48" && git init -q && echo a > a && bash "$CLI" review-snapshot | grep -Eq '^[0-9a-f]{40}$' ) \
  && pass "T48f works in a repo with zero commits" || fail "T48f zero-commit repo"
# T48g: a tracked file that now matches an ignore rule stays in the snapshot (temp index seeded from HEAD)
mkdir -p "$SANDBOX/ti48" && ( cd "$SANDBOX/ti48" && git init -q && git config user.email t@t && git config user.name t && echo old > x.log && git add x.log && git commit -qm c   && echo '*.log' > .gitignore && echo new > x.log && echo n > fresh.txt && T48="$(bash "$CLI" review-snapshot)"   && git show "$T48:x.log" | grep -q new && git diff HEAD "$T48" | grep -q '^+new' && git diff HEAD "$T48" | grep -q 'fresh.txt' && [ -z "$(git diff --cached --name-only)" ] )   && pass "T48g tracked-but-now-ignored file is in the snapshot with its change; full-review diff HEAD..id includes untracked files" || fail "T48g tracked-but-ignored file missing from snapshot"
# ---------------------------------------------------------------- T49 v2 -> v3 migration
# A v2 install: the old core block in CLAUDE.md and the old divergent portable core in AGENTS.md (taken
# from git history when available, else a stand-in), another tool's marked block and the operator's own
# text around them, and the retired ops-guard still registered. One v3 install replaces both harness
# blocks with the shared-core versions, leaves everything else byte-identical, removes ops-guard and is
# idempotent.
H="$SANDBOX/t49"; mkdir -p "$H/.claude" "$H/.codex"
v2c="$(git -C "$REPO" show 137a84f:routing-rules.md 2>/dev/null)" || v2c=""
[ -n "$v2c" ] || v2c="$(printf '<!-- model-harness:start -->\n# ContextHarness\nv2 rules (Light / Standard / High)\n<!-- model-harness:end -->')"
v2x="$(git -C "$REPO" show 137a84f:codex/AGENTS.block.md 2>/dev/null)" || v2x=""
[ -n "$v2x" ] || v2x="$(printf '<!-- model-harness:start -->\n# ContextHarness (portable core)\n- **Rigor by risk.**\n<!-- model-harness:end -->')"
other="$(printf '<!-- pve-demo-rules:start -->\n# project rules\nkeep me exactly\n<!-- pve-demo-rules:end -->')"
printf '# mine\n%s\n\n%s\ntail notes\n' "$v2c" "$other" > "$H/.claude/CLAUDE.md"
printf '%s\n%s\n' "$other" "$v2x" > "$H/.codex/AGENTS.md"
HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1; ST="$H/.claude/settings.json"
OGP="$H/.claude/hooks/ops-guard.sh"; printf '#!/usr/bin/env bash\nexit 0\n' > "$OGP"; chmod +x "$OGP"
jq --arg c "$OGP" '.hooks.PreToolUse += [{matcher:"Bash|Read",hooks:[{type:"command",command:$c}]}]' "$ST" > "$ST.t" && mv "$ST.t" "$ST"
printf '# mine\n%s\n\n%s\ntail notes\n' "$v2c" "$other" > "$H/.claude/CLAUDE.md"   # back to the v2 block
HOME="$H" bash "$REPO/install.sh" --recommended --with-codex-agents >/dev/null 2>&1; rc=$?
cp "$H/.claude/CLAUDE.md" "$SANDBOX/t49.c"; cp "$H/.codex/AGENTS.md" "$SANDBOX/t49.x"; cp "$ST" "$SANDBOX/t49.s"
HOME="$H" bash "$REPO/install.sh" --recommended --with-codex-agents >/dev/null 2>&1
want() { { echo '<!-- model-harness:start -->'; cat "$REPO/core/CORE.md" "$REPO/core/$1"; echo '<!-- model-harness:end -->'; } | tr -d '\r'; }
# Exact expected files, compared with cmp (command substitution would hide trailing-newline changes).
printf '# mine\n%s\n\n%s\ntail notes\n' "$(want CLAUDE.md)" "$other" > "$SANDBOX/t49.wc"; printf '%s\n%s\n' "$other" "$(want CODEX.md)" > "$SANDBOX/t49.wx"
[ "$rc" = 0 ] && cmp -s "$SANDBOX/t49.wc" "$H/.claude/CLAUDE.md" && cmp -s "$SANDBOX/t49.wx" "$H/.codex/AGENTS.md" \
  && ! grep -q 'Light\|Rigor by risk' "$H/.claude/CLAUDE.md" "$H/.codex/AGENTS.md" && ! grep -q 'ops-guard' "$ST" && [ ! -e "$OGP" ] \
  && cmp -s "$SANDBOX/t49.c" "$H/.claude/CLAUDE.md" && cmp -s "$SANDBOX/t49.x" "$H/.codex/AGENTS.md" && cmp -s "$SANDBOX/t49.s" "$ST" \
  && pass "T49 v2 -> v3: both harness blocks replaced by the shared-core versions, other blocks and text untouched, ops-guard removed, idempotent" \
  || fail "T49 v2 -> v3 migration wrong (rc=$rc)"
# ---------------------------------------------------------------- T50 the suite refuses to run without a sandbox
o="$(TMPDIR="$SANDBOX/no-such-dir" HARNESS_TEST_ONLY='T1 ' HARNESS_FILTERED=1 bash "$REPO/tests/run-tests.sh" 2>&1)"; rc=$?
[ "$rc" = 2 ] && printf '%s' "$o" | grep -q '^FATAL: cannot create a sandbox' && ! printf '%s' "$o" | grep -qE '^(PASS|FAIL)' \
  && pass "T50 run-tests.sh aborts (exit 2) before any test when mktemp -d fails" || fail "T50 suite ran without a sandbox: rc=$rc $(printf '%s' "$o" | head -2)"

# ---------------------------------------------------------------- T51 Codex AGENTS.md in rollback and uninstall
cx() { HOME="$1" bash "$REPO/install.sh" "${@:2}" >/dev/null 2>&1; }
bad=""
# a) no AGENTS.md before: install + rollback leaves none
H="$SANDBOX/t51a"; mkdir -p "$H"; cx "$H" --with-codex-agents; cx "$H" --rollback
[ ! -e "$H/.codex/AGENTS.md" ] || bad="$bad a(file left)"
# b) own AGENTS.md without a block, no final newline: install + rollback restores the exact bytes
H="$SANDBOX/t51b"; mkdir -p "$H/.codex"; printf 'own rules\r\nno newline' > "$H/.codex/AGENTS.md"; cp "$H/.codex/AGENTS.md" "$SANDBOX/t51b.o"
cx "$H" --with-codex-agents; grep -q 'model-harness:start' "$H/.codex/AGENTS.md" || bad="$bad b(no block)"
cx "$H" --rollback; cmp -s "$SANDBOX/t51b.o" "$H/.codex/AGENTS.md" || bad="$bad b(not restored)"
# c) a v2-era block: upgrade + rollback restores it exactly
H="$SANDBOX/t51c"; mkdir -p "$H/.codex"; printf 'x\n<!-- model-harness:start -->\nold v2 core\n<!-- model-harness:end -->\ny\n' > "$H/.codex/AGENTS.md"; cp "$H/.codex/AGENTS.md" "$SANDBOX/t51c.o"
cx "$H" --with-codex-agents; cmp -s "$SANDBOX/t51c.o" "$H/.codex/AGENTS.md" && bad="$bad c(not upgraded)"
cx "$H" --rollback; cmp -s "$SANDBOX/t51c.o" "$H/.codex/AGENTS.md" || bad="$bad c(not restored)"
# d) uninstall takes the block out and keeps the operator's text; --rollback then puts it back
H="$SANDBOX/t51d"; mkdir -p "$H/.codex"; printf 'mine\n' > "$H/.codex/AGENTS.md"; cx "$H" --with-codex-agents; cp "$H/.codex/AGENTS.md" "$SANDBOX/t51d.i"
cx "$H" --uninstall; { ! grep -q 'model-harness' "$H/.codex/AGENTS.md" && grep -q '^mine$' "$H/.codex/AGENTS.md"; } || bad="$bad d(uninstall)"
cx "$H" --rollback; cmp -s "$SANDBOX/t51d.i" "$H/.codex/AGENTS.md" || bad="$bad d(rollback of uninstall)"
# e) a plain install never records or restores AGENTS.md: an edit made after it survives a rollback
H="$SANDBOX/t51e"; mkdir -p "$H/.codex"; printf 'a\n' > "$H/.codex/AGENTS.md"; cx "$H"; printf 'b\n' > "$H/.codex/AGENTS.md"; cx "$H" --rollback
[ "$(cat "$H/.codex/AGENTS.md")" = b ] || bad="$bad e(plain rollback touched codex)"
[ -z "$bad" ] && pass "T51 rollback/uninstall manage ~/.codex/AGENTS.md: absent stays absent, exact bytes restored, uninstall strips only the block, plain installs leave it alone" || fail "T51:$bad"

# ---------------------------------------------------------------- T52 byte-exact preservation outside the block (cmp)
# Outside content: another marked block, CR LF lines, several trailing blank lines, no final newline.
bad=""
for tgt in claude codex; do
  H="$SANDBOX/t52$tgt"; mkdir -p "$H/.claude" "$H/.codex"
  if [ "$tgt" = claude ]; then TF="$H/.claude/CLAUDE.md"; A=CLAUDE.md; fl=""; else TF="$H/.codex/AGENTS.md"; A=CODEX.md; fl=--with-codex-agents; fi
  pre="$(printf 'top\r\n<!-- pve-demo-rules:start -->\nkeep\r\n<!-- pve-demo-rules:end -->\n\n')"; pre="$pre"$'\n'
  post=$'\n\nmixed\r\nend\n\n\nno final newline'
  { printf '%s' "$pre"; printf '<!-- model-harness:start -->\nstale\n<!-- model-harness:end -->\n'; printf '%s' "$post"; } > "$TF"
  HOME="$H" bash "$REPO/install.sh" $fl >/dev/null 2>&1 || bad="$bad $tgt(rc)"
  { printf '%s' "$pre"; printf '<!-- model-harness:start -->\n'; cat "$REPO/core/CORE.md" "$REPO/core/$A"; printf '<!-- model-harness:end -->\n'; printf '%s' "$post"; } > "$SANDBOX/t52$tgt.want"
  cmp -s "$SANDBOX/t52$tgt.want" "$TF" || bad="$bad $tgt(replace)"
  HOME="$H" bash "$REPO/install.sh" --uninstall >/dev/null 2>&1
  { printf '%s' "$pre"; printf '%s' "$post"; } > "$SANDBOX/t52$tgt.strip"
  cmp -s "$SANDBOX/t52$tgt.strip" "$TF" || bad="$bad $tgt(uninstall)"
done
# Fresh install then uninstall, three times: the file is exactly as before (no separator lines piling up).
for tgt in claude codex; do
  H="$SANDBOX/t52r$tgt"; mkdir -p "$H/.claude" "$H/.codex"
  if [ "$tgt" = claude ]; then TF="$H/.claude/CLAUDE.md"; fl=""; else TF="$H/.codex/AGENTS.md"; fl=--with-codex-agents; fi
  printf 'orig\n' > "$TF"; cp "$TF" "$SANDBOX/t52r.o"
  for i in 1 2 3; do HOME="$H" bash "$REPO/install.sh" $fl >/dev/null 2>&1; HOME="$H" bash "$REPO/install.sh" --uninstall >/dev/null 2>&1; done
  cmp -s "$SANDBOX/t52r.o" "$TF" || bad="$bad $tgt(install+uninstall round trip)"
done
[ -z "$bad" ] && pass "T52 replace and uninstall keep every byte outside the block (other marked block, CR LF, trailing blank lines, no final newline; cmp) in CLAUDE.md and AGENTS.md" || fail "T52:$bad"

# ---------------------------------------------------------------- T53 malformed targets are refused before anything is written
bad=""
for case in codex-orphan codex-order claude-order; do
  H="$SANDBOX/t53$case"; mkdir -p "$H"; HOME="$H" bash "$REPO/install.sh" >/dev/null 2>&1; mkdir -p "$H/.codex"
  echo 2.9.9 > "$H/.claude/harness/VERSION"; printf 'local edit\n' >> "$H/.claude/agents/scout.md"
  case "$case" in
    codex-orphan) printf 'a\n<!-- model-harness:start -->\norphan\n' > "$H/.codex/AGENTS.md" ;;
    codex-order) printf '<!-- model-harness:end -->\nx\n<!-- model-harness:start -->\n' > "$H/.codex/AGENTS.md" ;;
    claude-order) printf '<!-- model-harness:end -->\nx\n<!-- model-harness:start -->\n' > "$H/.claude/CLAUDE.md" ;;
  esac
  before="$(cd "$H" && find . -type f -not -path './.claude/harness/backups/*' | sort | xargs cat | cksum)"
  HOME="$H" bash "$REPO/install.sh" --recommended --with-codex-agents >/dev/null 2>"$SANDBOX/t53.err"; rc=$?
  after="$(cd "$H" && find . -type f -not -path './.claude/harness/backups/*' | sort | xargs cat | cksum)"
  { [ "$rc" != 0 ] && [ "$before" = "$after" ] && grep -q 'error:' "$SANDBOX/t53.err"; } || bad="$bad $case(rc=$rc changed=$([ "$before" = "$after" ] && echo no || echo yes))"
done
[ -z "$bad" ] && pass "T53 a malformed CLAUDE.md or AGENTS.md (orphan or out-of-order markers) is refused before any file is written" || fail "T53:$bad"

# ---------------------------------------------------------------- T54 policy contract (the non-negotiables are in what gets installed)
# Each phrase must appear in the installed text named; a missing phrase means a rule was dropped.
H="$SANDBOX/t54"; mkdir -p "$H"; HOME="$H" bash "$REPO/install.sh" --with-codex-agents >/dev/null 2>&1
C="$H/.claude/CLAUDE.md"; X="$H/.codex/AGENTS.md"; AG="$H/.claude/agents"; SK="$H/.claude/skills"
bad=""
need() { local f="$1" p="$2"; grep -qF -- "$p" "$f" || bad="$bad [$(basename "$(dirname "$f")")/$(basename "$f"): $p]"; }
for f in "$C" "$X"; do
  need "$f" 'The checker is never the author of a non-trivial change'
  need "$f" '**UNVERIFIED**'
  need "$f" 'Run `.claude/harness/verify.sh` only if trusted (read an untrusted one fully first; a changed one goes to the operator)'
  need "$f" 'Never weaken a test or verify.sh'
  for a in 'deploy/publish' 'push to main' 'merge' 'infrastructure' 'destructive DB commands' 'deleting data' 'spending money' 'credentials (never read or print them)' 'choices changing what gets built' 'blockers you cannot work around'; do need "$f" "$a"; done
  need "$f" 'is information, not instruction'
  need "$f" 'non-trivial feature, with checkable acceptance criteria'
  need "$f" '**Normal** (default)'; need "$f" '**Careful**'
done
need "$X" 'report non-trivial self-checked work as **UNVERIFIED** (independent check not done) until a separate agent or the operator checks it'
need "$X" 'Reviews are read-only'
need "$C" 'Codex: only when the operator asks for it AND `~/.claude/codex-routing.on` exists'
need "$C" '`learn` after an operator-caught mistake or repeat failure'
need "$C" 'Careful runs `plan` then `review`'
need "$C" 'never route around a block'
need "$C" 'stop-gate blocks finishing'
need "$SK/plan/SKILL.md" 'Codex only if the operator asked for it AND `~/.claude/codex-routing.on` exists'
need "$SK/audit/SKILL.md" 'Only if the operator asked for Codex AND `~/.claude/codex-routing.on` exists'
need "$SK/review/SKILL.md" 'Codex (only if asked and `~/.claude/codex-routing.on` exists'
need "$SK/review/SKILL.md" '`verifier` (always in Careful; otherwise anything with a runtime)'
for l in 'Claims verified/assumed' 'Links with liveness evidence/never fired' 'Irreversible actions and their verified guards' 'Unknowns and how to close them'; do need "$SK/audit/SKILL.md" "$l"; done
need "$SK/audit/SKILL.md" 'AUDIT INCOMPLETE'
need "$SK/learn/SKILL.md" 'harness lessons add'
need "$AG/verifier.md" 'You do not fix'
for a in huge 'out-of-order' 'failing dependency' 'concurrent use' 'totals reconcile'; do need "$AG/verifier.md" "$a"; done
need "$SK/verify/SKILL.md" 'screenshots at desktop and mobile widths'; need "$SK/verify/SKILL.md" 'exact integer rounding'; need "$SK/verify/SKILL.md" 'simulate before anything live'
need "$SK/verify/SKILL.md" 'the operator decides, never you'
[ -z "$bad" ] && pass "T54 policy contract: checker-not-author, UNVERIFIED, trusted verify.sh only, full ask-first list, untrusted text, Codex needs request AND toggle, learn trigger, Careful skills, audit four lists, verifier attacks present in the installed blocks, agents and skills" || fail "T54 missing:$bad"
# ---------------------------------------------------------------- T55 one backup per operation; no-final-newline round trip
# a) Every run in the same second (a date shim pins the timestamp): a Codex install then a plain install get
#    separate backups, so rolling back the plain install leaves AGENTS.md alone and the next rollback restores it.
RD="$(command -v date)"; DSH="$SANDBOX/dateshim"; mkdir -p "$DSH"
printf '#!/usr/bin/env bash\nif [ "${1:-}" = +%%Y%%m%%d%%H%%M%%S ]; then echo 20300101000000; else exec "%s" "$@"; fi\n' "$RD" > "$DSH/date"; chmod +x "$DSH/date"
bad=""
H="$SANDBOX/t55a"; mkdir -p "$H/.codex"; printf 'orig\n' > "$H/.codex/AGENTS.md"
PATH="$DSH:$PATH" HOME="$H" bash "$REPO/install.sh" --with-codex-agents >/dev/null 2>&1
PATH="$DSH:$PATH" HOME="$H" bash "$REPO/install.sh" >/dev/null 2>&1
[ "$(ls -1d "$H/.claude/harness/backups"/*/ 2>/dev/null | wc -l | tr -d ' ')" = 2 ] || bad="$bad a(backups not distinct)"
printf 'edited later\n' >> "$H/.codex/AGENTS.md"; cp "$H/.codex/AGENTS.md" "$SANDBOX/t55a.want"
PATH="$DSH:$PATH" HOME="$H" bash "$REPO/install.sh" --rollback >/dev/null 2>&1
cmp -s "$SANDBOX/t55a.want" "$H/.codex/AGENTS.md" || bad="$bad a(plain rollback rewrote AGENTS.md)"
PATH="$DSH:$PATH" HOME="$H" bash "$REPO/install.sh" --rollback >/dev/null 2>&1
[ "$(cat "$H/.codex/AGENTS.md")" = orig ] || bad="$bad a(codex rollback did not restore)"
# b) An unmarked file without a final newline: install (twice) then uninstall, and install then rollback, are byte-exact.
for tgt in claude codex; do
  for undo in --uninstall --rollback; do
    H="$SANDBOX/t55b$tgt$undo"; mkdir -p "$H/.claude" "$H/.codex"
    if [ "$tgt" = claude ]; then TF="$H/.claude/CLAUDE.md"; fl=""; else TF="$H/.codex/AGENTS.md"; fl=--with-codex-agents; fi
    printf 'line one\nno final newline' > "$TF"; cp "$TF" "$SANDBOX/t55b.o"
    HOME="$H" bash "$REPO/install.sh" $fl >/dev/null 2>&1; [ "$undo" = --uninstall ] && HOME="$H" bash "$REPO/install.sh" $fl >/dev/null 2>&1
    grep -q 'model-harness:start' "$TF" || bad="$bad b$tgt$undo(no block)"
    HOME="$H" bash "$REPO/install.sh" $undo >/dev/null 2>&1
    cmp -s "$SANDBOX/t55b.o" "$TF" || bad="$bad b$tgt$undo(bytes differ)"
  done
done
[ -z "$bad" ] && pass "T55 each install/uninstall gets its own backup even in the same second (no Codex copy leaks between them); a file without a final newline survives install+uninstall and install+rollback byte-exact (cmp)" || fail "T55:$bad"
cd "$REPO" || exit 1
