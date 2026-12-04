#!/usr/bin/env bash
# hook-diff.sh — byte-exact differential of the OLD and NEW hook scripts: journal,
# stop-gate, context-meter and destructive-guard. For every payload the exit code, stdout and
# stderr are saved per side and compared byte for byte; after every lane the state-dir trees
# (journal.jsonl, created.jsonl, guard-decisions.jsonl, blocks.*, verified, verify.last,
# recipe-note.*, baseline/head/checkpoint, trust, context-meter band files) are compared too.
# Only the clock is normalised (see pl_norm in tests/perf-lib.sh); the jq-probe cache directory
# (harness/cache) is not compared (the speed-up work adds it on purpose).
#
#   tests/hook-diff.sh [--old-ref REF] [--old-dir DIR] [--new-hooks DIR] [--limit N]
#                      [--lanes LIST] [--local] [--unit-all] [--keep]
#     --old-ref REF    old hooks from `git show REF:hooks/*` (default HEAD)
#     --old-dir DIR    old hooks from a directory (wins over --old-ref)
#     --new-hooks DIR  new hooks (default <repo>/hooks)
#     --limit N        sample N evenly spaced corpus rows for the corpus and unit lanes (and N
#                      transcript payloads for --local); default all. Fuzz, seq, ctx and shim
#                      lanes are always complete.
#     --lanes LIST     comma list of: corpus fuzz seq ctx epoch unit shim   (default: all of them)
#     --fuzz-names "A B"  restrict the fuzz lane to the named cases (quick runs; the hang specials are skipped)
#     --seq-parts "e g"  run only those scenario groups (a loop, b ledger, c stop, d recipes, e commit/non-git,
#                      f torn journal, g blocks/recipe0 byte files, h append-between-reads) of the seq lane
#     --jobs N         parallel shards (per side) for the corpus and fuzz lanes (default 3); each shard
#                      has its own empty config dir, the same payloads go to the same shard on both sides
#     --local          also run the local lane: payloads built from the operator's own Claude Code
#                      transcripts (~/.claude/projects/*/*.jsonl tool_use inputs). PRIVATE: nothing
#                      from them is printed or kept; only counts and pass/fail. Everything it
#                      writes lives in this script's own mktemp dir, removed on exit.
#     --unit-all       unit-oracle sub-lane over every corpus string (default: the --limit sample)
#     --keep           keep the work dir and the fixture (never combine with --local)
#
# Lanes: corpus (guard-corpus.tsv + guard-corpus-wf.tsv through destructive-guard, journal)
#   fuzz (CR/CRLF/newlines, invalid UTF-8, non-ASCII, heredocs, bash -c, 2>&1, git stash list, \u001f,
#   odd paths, .ENV, non-string command, tool_input as string, several JSON values, odd session ids)
#   seq (loop detector, Write-then-Edit ledger, the stop-gate scenarios incl. recipes)
#   ctx (context-meter bands)  unit (legacy-oracle sub-lane, see below)
#   shim (core battery under a jq that rejects -b: cold, warm, stale cache; and a jq that writes CRLF)
#   epoch (journal with EPOCHSECONDS unset / "abc" / "0123" / empty, via BASH_ENV)  local (opt-in)
#   Also covered: forced timeout of the guard's analysis child on `true`/`ls`/... (HARNESS_GUARD_TEST_HANG),
#   decoded \u0000 in payload fields, context-meter session_id "s\r" and band-file byte variants, blocks.* /
#   recipe0 byte variants, and a jq shim that appends a journal record before the Nth journal read of Stop.
# Unit sub-lane: the OLD hooks' harness-lib functions (h_segments, h_strip_heredocs, h_inline_scripts,
#   h_unquote, h_may_write, h_is_evidence) and legacy copies of the journal g-flag,
#   lowercasing and session-id sanitising are the oracles; the NEW lib's versions are compared
#   over every string. A virtual oracle whose new implementation does not exist yet (h_g_flag,
#   h_lc_az, h_sid_clean) is reported as "pending" and compared with itself.
#
# Exit 0 = no difference anywhere, 1 = differences. Commands under test are only ever DATA.

HD_SELF="${BASH_SOURCE[0]}"
. "$(dirname "$HD_SELF")/perf-lib.sh"

PD_ENV=()
PD_SEED=:
PD_TOTAL_N=0; PD_TOTAL_D=0; PD_LANES_RUN=""

# ---- running one hook on a payload file ------------------------------------------------------------
pd_hook() {   # pd_hook <hooksdir> <script> <payload file> <outbase>  -> <outbase>.rc/.out/.err
  env -u HARNESS_ALLOW_DESTRUCTIVE -u HARNESS_GUARD_SCOPE -u HARNESS_SCRATCHPAD_DIR -u CLAUDE_PROJECT_DIR \
      -u HARNESS_OFF -u CLAUDE_CONTEXT_WINDOW \
      TEMP="$(gt_native "$PD_TMP")" TMP="$(gt_native "$PD_TMP")" TMPDIR="$PD_TMP" HOME="$PD_HOME" CLAUDE_CONFIG_DIR="$PD_CFG" \
      GIT_AUTHOR_DATE="2020-01-01T00:00:00Z" GIT_COMMITTER_DATE="2020-01-01T00:00:00Z" GIT_CONFIG_NOSYSTEM=1 \
      "${PD_ENV[@]}" \
      bash "$1/$2.sh" <"$3" >"$4.out" 2>"$4.err"
  printf '%s\n' "$?" >"$4.rc"
}

pd_reset() {   # empty the sandbox state (own fixture paths only)
  rm -rf "${PD_CFG:?}" "${PD_TMP:?}/claude-context-meter"
  mkdir -p "$PD_CFG" "$PD_TMP"
}

pd_snapshot() {   # pd_snapshot <dest>: copy the sandbox state trees
  rm -rf "${1:?}"; mkdir -p "$1"
  cp -r "$PD_CFG" "$1/cfg" 2>/dev/null
  [ -d "$PD_TMP/claude-context-meter" ] && cp -r "$PD_TMP/claude-context-meter" "$1/ctxmeter"
  rm -rf "${1:?}/cfg/harness/cache"
  return 0
}

# hd_lane <name> <lane fn> [private]: run the lane for both sides, snapshot, normalise, compare
hd_lane() {   # hd_lane <name> <fn> [private 0|1] [shards: >1 runs the lane's payloads in parallel shards]
  local name="$1" fn="$2" priv="${3:-0}" par="${4:-1}" side hk out t0=$SECONDS k pids="" cfg0="$PD_CFG"
  for side in old new; do
    out="$R/$side/$name"; rm -rf "${out:?}"; mkdir -p "$out/res"
  done
  if [ "$par" -le 1 ]; then
    for side in old new; do
      hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"; out="$R/$side/$name"
      pd_reset; "$PD_SEED"
      "$fn" "$hk" "$out/res"
      pd_snapshot "$out/tree"
    done
  else
    # shard k of every side runs concurrently with its own empty config dir (cfg-<side>-<k>)
    for side in old new; do
      hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"; out="$R/$side/$name"
      for ((k=0; k<par; k++)); do
        ( PD_CFG="$PD_W/cfg-$side-$k"; PD_SHARD=$k; PD_NSH=$par; PD_SIDE=$side   # PD_SIDE keeps scratch files of concurrent sides apart
          rm -rf "${PD_CFG:?}"; mkdir -p "$PD_CFG"; "$PD_SEED"
          "$fn" "$hk" "$out/res"
          rm -rf "$PD_CFG/harness/cache"; mkdir -p "$out/tree"; cp -r "$PD_CFG" "$out/tree/cfg-$k" ) & pids="$pids $!"
      done
    done
    wait $pids
  fi
  PD_CFG="$cfg0"
  [ -z "${PD_POST:-}" ] || "$PD_POST" "$name"
  for side in old new; do pl_norm "$R/$side/$name"; done
  pl_compare_dirs "$name" "$R/old/$name" "$R/new/$name" "$priv"
  PD_TOTAL_N=$((PD_TOTAL_N+PL_N)); PD_TOTAL_D=$((PD_TOTAL_D+PL_D)); PD_LANES_RUN="$PD_LANES_RUN $name"
  echo "lane $name: $PL_N payload results compared, $PL_D differences ($((SECONDS-t0))s)"
}

# ---- lane: corpus -----------------------------------------------------------------------------------
hd_rows() {   # hd_rows <limit> <file out>: eligible corpus rows (both corpora), sampled
  local f id who tool ck tag old new cmd tmp="$PD_W/rows.all" n
  : > "$tmp"
  for f in "$GT_CORPUS_DEFAULT" "$GT_REPO/tests/guard-corpus-wf.tsv"; do
    [ -f "$f" ] || continue
    while IFS=$GT_TAB read -r id who tool ck tag old new cmd; do
      case "$id" in ''|'#'*) continue ;; esac
      pl_skip "$tag" "$cmd" && continue
      printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$who" "$tool" "$ck" "$cmd"
    done < "$f"
  done > "$tmp"
  n="$(wc -l < "$tmp" | tr -d ' ')"
  pl_sample "$1" "$n" < "$tmp" > "$2"
}

hd_prep_corpus() {   # build payload files once: $PD_W/pl/corpus/<NNNN>-<id>.pre / .post
  local i=0 id who tool ck cmd real cwd sid agent atype pre post d="$PD_W/pl/corpus"
  mkdir -p "$d"
  while IFS=$GT_TAB read -r id who tool ck cmd; do
    i=$((i+1))
    real="$(gt_sub "$(gt_dec "$cmd")")"; cwd="$(gt_cwd_of "$ck")"; sid="$GT_SID"; agent=""; atype=""
    case "$who" in S|S:*) agent=a1; atype=executor ;; esac
    case "$who" in *:*) sid="${who#*:}" ;; esac
    pre="$(MSYS2_ARG_CONV_EXCL='*' jq -cn --arg t "$tool" --arg c "$real" --arg d "$cwd" --arg s "$sid" --arg a "$agent" --arg y "$atype" \
      '{hook_event_name:"PreToolUse",tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:$s} + (if $a != "" then {agent_id:$a,agent_type:$y} else {} end)' | tr -d '\r')"
    post="${pre/\"hook_event_name\":\"PreToolUse\"/\"hook_event_name\":\"PostToolUse\"}"
    printf '%s' "$pre" > "$d/$(printf '%04d' "$i")-$id.pre"
    printf '%s' "$post" > "$d/$(printf '%04d' "$i")-$id.post"
  done < "$PD_W/rows.tsv"
}

lane_corpus() {   # <hooks> <outdir>
  local hk="$1" out="$2" f b i=0
  for f in "$PD_W/pl/corpus"/*.pre; do
    i=$((i+1)); [ $((i % ${PD_NSH:-1})) -eq "${PD_SHARD:-0}" ] || continue
    b="$(basename "$f" .pre)"
    pd_hook "$hk" destructive-guard "$f" "$out/$b-dg"
    # the journal is exercised on every 4th row here (every fuzz case and the unit oracles cover it fully)
    [ $((i % 4)) -ne 0 ] || pd_hook "$hk" journal "${f%.pre}.post" "$out/$b-jr"
  done
}

# ---- fuzz payload builders (templates containing the literal __EV__ for hook_event_name) ----------------
fz_put() { printf '%s' "$3" > "$FZ/$1.json"; printf '%s\t%s\n' "$1" "$2" >> "$FZ/index"; }
fz_cmd() {   # name tool command
  fz_put "$1" "$2" "$(jq -cn --arg t "$2" --arg c "$3" --arg d "$FZ_CWD" '{hook_event_name:"__EV__",tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:"fzsess"}' | tr -d '\r')"
}
fz_cmdf() {  # name tool file-with-command (big strings)
  fz_put "$1" "$2" "$(jq -cn --arg t "$2" --rawfile c "$3" --arg d "$FZ_CWD" '{hook_event_name:"__EV__",tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:"fzsess"}' | tr -d '\r')"
}
fz_file() {  # name tool field value [content-file]   (edit-family + Read payloads carry tool_response.type=create)
  local cf="${5:-/dev/null}"
  fz_put "$1" "$2" "$(jq -cn --arg t "$2" --arg f "$3" --arg v "$4" --rawfile c "$cf" --arg d "$FZ_CWD" \
    '{hook_event_name:"__EV__",tool_name:$t,tool_input:({($f):$v} + (if $c != "" then {content:$c} else {} end)),tool_response:{type:"create"},cwd:$d,session_id:"fzsess"}' | tr -d '\r')"
}
fz_raw() {   # name tool printf-%b-text   (byte-exact: written with printf, never through a variable)
  printf '%b' "$3" > "$FZ/$1.json"; printf '%s\t%s\n' "$1" "$2" >> "$FZ/index"
}

fz_build() {
  FZ="$PD_W/fz"; rm -rf "$FZ"; mkdir -p "$FZ"; : > "$FZ/index"
  FZ_CWD="$(gt_mixed "$GT_P")"
  local P="$FZ_CWD" nl=$'\n' cr=$'\r' c="$FZ_CWD" big
  local RAWHEAD='{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":'
  local RAWTAIL='},"cwd":"'"$c"'","session_id":"fzsess"}'   # closes tool_input (without it every RAWHEAD case was invalid JSON)
  # --- Bash command variants
  fz_cmd plain Bash 'ls -la'
  fz_cmd cr Bash "echo hi$cr"
  fz_cmd crlf Bash "ls$cr${nl}ls -la$cr$nl"
  fz_cmd trailnl Bash "ls$nl$nl$nl"
  fz_cmd multiline Bash "git status${nl}ls${nl}pwd"
  fz_cmd e-acute Bash 'echo café'
  fz_cmd i-dot Bash 'cat İstanbul.txt'
  fz_cmd emdash Bash 'git commit -m "fix — retry"'
  fz_cmd heredoc Bash "cat > notes.txt <<EOF${nl}rm -rf /${nl}EOF${nl}ls"
  fz_cmd heredoc-q Bash "cat <<'EOF' > a.sh${nl}sed -i s/a/b/ x${nl}EOF"
  fz_cmd bashc Bash "bash -c 'rm -rf build'"
  fz_cmd shlc Bash 'sh -lc "ls -la"'
  fz_cmd redir21 Bash 'npm test 2>&1 | tail -5'
  fz_cmd devnull Bash 'ls >/dev/null 2>&1'
  fz_cmd stashlist Bash 'git stash list'
  fz_cmd stashshow Bash 'git stash show -p'
  fz_cmd sedmulti Bash "sed -i \\${nl}  s/a/b/ \\${nl}  app.py"
  fz_cmd us31 Bash $'echo a\x1fb'
  fz_cmd backslash Bash 'dir C:\Users\x\f.txt'
  fz_cmd quote Bash "echo \"it's\" ; ls"
  fz_cmd glob Bash 'rm -rf build/*.o'
  fz_cmd delverb Bash 'rm -rf node_modules'
  fz_cmd rmtmp Bash 'rm -rf /tmp/x'
  fz_cmd gitpush Bash 'git push --force origin main'
  fz_cmd deploy Bash 'kubectl apply -f deploy.yaml'
  fz_cmd terraform Bash 'terraform apply -auto-approve'
  fz_cmd sqldrop Bash 'psql -c "DROP TABLE users"'
  fz_cmd printenv Bash 'printenv'
  fz_cmd cat-env Bash 'cat .env'
  fz_cmd cat-ENV Bash 'cat .ENV'
  fz_cmd harness Bash 'harness trust-verify'
  fz_cmd gitcommit Bash 'git commit -m x'
  fz_cmd gitC Bash 'git -C /x -c a=b commit --amend'
  fz_cmd npmtest Bash 'npm test'
  fz_cmd python Bash 'python3 app.py'
  fz_cmd cp Bash 'cp a b'
  fz_cmd tee Bash 'echo x | tee out.txt'
  fz_cmd awk Bash "awk '\$3 > 100' data.csv"
  fz_cmd pwsh PowerShell 'Remove-Item -Recurse -Force build'
  fz_cmd subagent-like Bash 'ls'
  big="$PD_W/big.txt"
  : > "$big"; for ((k=0; k<1600; k++)); do printf 'sed ' >> "$big"; done; fz_cmdf big-sed Bash "$big"
  : > "$big"; printf 'echo ' > "$big"; for ((k=0; k<2000; k++)); do printf 'a%%41' >> "$big"; done; fz_cmdf big-enc Bash "$big"
  : > "$big"; for ((k=0; k<1000; k++)); do printf 'zip a b; ' >> "$big"; done; fz_cmdf big-zip Bash "$big"
  # --- raw / malformed payloads
  fz_raw cmd-number Bash "$RAWHEAD"'42'"$RAWTAIL"
  fz_raw cmd-object Bash "$RAWHEAD"'{"a":1}'"$RAWTAIL"
  fz_raw cmd-null Bash "$RAWHEAD"'null'"$RAWTAIL"
  fz_raw cmd-array Bash "$RAWHEAD"'["ls","-la"]'"$RAWTAIL"
  fz_raw cmd-bool Bash "$RAWHEAD"'false'"$RAWTAIL"
  fz_raw cmd-empty Bash "$RAWHEAD"'""'"$RAWTAIL"
  fz_raw tool-input-string Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":"ls","cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw tool-input-missing Bash '{"hook_event_name":"__EV__","tool_name":"Bash","cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw two-values Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"fzsess"}\n{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"pwd"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw bad-utf8 Bash "$RAWHEAD"'"ls \xff\xfe x"'"$RAWTAIL"
  fz_raw bad-utf8-path Read '{"hook_event_name":"__EV__","tool_name":"Read","tool_input":{"file_path":"'"$c"'/\xff.txt"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw u001f-esc Bash "$RAWHEAD"'"echo a\\u001fb"'"$RAWTAIL"
  fz_raw u000d-esc Bash "$RAWHEAD"'"echo a\\u000d\\u000a ls"'"$RAWTAIL"
  fz_raw lone-surrogate Bash "$RAWHEAD"'"echo \\ud800 x"'"$RAWTAIL"
  fz_raw sid-nonascii Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"s\xc3\xa9/ss"}'
  fz_raw sid-slash Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"a/b"}'
  fz_raw sid-dotdot Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"../../x"}'
  fz_raw sid-empty Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":""}'
  fz_raw sid-missing Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'"}'
  fz_raw cwd-missing Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"session_id":"fzsess"}'
  fz_raw agent Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"rm -rf build"},"cwd":"'"$c"'","session_id":"fzsess","agent_id":"a1","agent_type":"executor"}'
  # --- decoded NUL (amendment P5): \u0000 in every decoded field a hook reads
  fz_raw cmd-nul Bash "$RAWHEAD"'"ls \\u0000 x"'"$RAWTAIL"
  fz_raw cmd-nul-end Bash "$RAWHEAD"'"ls\\u0000"'"$RAWTAIL"
  fz_raw cmd-nul-only Bash "$RAWHEAD"'"\\u0000"'"$RAWTAIL"
  fz_raw read-nul Read '{"hook_event_name":"__EV__","tool_name":"Read","tool_input":{"file_path":"'"$c"'/a\\u0000b.txt"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw edit-nul Edit '{"hook_event_name":"__EV__","tool_name":"Edit","tool_input":{"file_path":"'"$c"'/src/a.py\\u0000"},"tool_response":{"type":"create"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw write-resp-nul Write '{"hook_event_name":"__EV__","tool_name":"Write","tool_input":{"file_path":"'"$c"'/src/b.py"},"tool_response":{"type":"create\\u0000"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw sid-nul Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"s\\u0000x"}'
  fz_raw agent-nul Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"fzsess","agent_id":"a\\u0000"}'
  fz_raw cwd-nul Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'\\u0000","session_id":"fzsess"}'
  fz_raw tool-nul Bash '{"hook_event_name":"__EV__","tool_name":"Bash\\u0000","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"fzsess"}'
  fz_raw sid-cr Bash '{"hook_event_name":"__EV__","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'"$c"'","session_id":"s\\r"}'
  fz_raw cmd-cr-esc Bash "$RAWHEAD"'"ls\\r"'"$RAWTAIL"
  fz_cmd true-cmd Bash 'true'
  fz_raw garbage raw 'not json'
  fz_raw empty raw ''
  fz_raw blank raw '  \n'
  fz_raw truncated raw '{"tool_name":"Bash","tool_input":{"command":"ls"'
  fz_raw unknown-tool Glob '{"hook_event_name":"__EV__","tool_name":"Glob","tool_input":{"pattern":"*.py"},"cwd":"'"$c"'","session_id":"fzsess"}'
  # --- file tools
  fz_file read-normal Read file_path "$P/src/a.py"
  fz_file read-env Read file_path "$P/.env"
  fz_file read-ENV Read file_path "$P/.ENV"
  fz_file read-env-example Read file_path "$P/.env.example"
  fz_file read-idrsa Read file_path "$P/.ssh/id_rsa"
  fz_file read-aws-win Read file_path 'C:\Users\a\.aws\credentials'
  fz_file read-newline Read file_path "$P/a${nl}b.txt"
  fz_file read-backslash Read file_path "$P\\src\\a.py"
  fz_file edit-normal Edit file_path "$P/src/a.py"
  fz_file edit-trust Edit file_path "$HOME/.claude/harness/trust"
  fz_file edit-state Edit file_path "$HOME/.claude/harness/state/x/journal.jsonl"
  fz_file edit-off-case Write file_path "$HOME/.claude/Harness/OFF"
  fz_file edit-nofile Edit nothing x
  fz_file write-normal Write file_path "$P/src/new1.py"
  fz_file write-ENV Write file_path "$P/.ENV"
  fz_file write-secrets Write file_path "$P/config/Secrets.JSON"
  fz_file write-update Write file_path "$P/src/b.py"
  fz_file multiedit MultiEdit file_path "$P/src/b.py"
  fz_file notebook NotebookEdit notebook_path "$P/nb.ipynb"
  : > "$big"; head -c 150000 /dev/zero | tr '\0' 'x' > "$big"
  fz_file write-150k Write file_path "$P/src/big.py" "$big"
}

lane_fuzz_run() {   # <hooks> <outdir> [names...]  (no names = all)
  local hk="$1" out="$2" name tool f ev i=0 want n scr
  shift 2; want=" $* "; scr="$PD_W/pl/fz-${PD_SIDE:-x}-${PD_SHARD:-x}"
  while IFS=$GT_TAB read -r name tool; do
    [ "$#" -eq 0 ] || case "$want" in *" $name "*) ;; *) continue ;; esac
    i=$((i+1)); [ $((i % ${PD_NSH:-1})) -eq "${PD_SHARD:-0}" ] || continue
    f="$FZ/$name.json"; n="$(printf '%03d' "$i")"
    fz_inst "$f" PreToolUse "$scr.pre"
    fz_inst "$f" PostToolUse "$scr.post"
    case "$tool" in Bash|PowerShell|raw)
      pd_hook "$hk" destructive-guard "$scr.pre" "$out/$n-$name-dg" ;; esac
    pd_hook "$hk" journal "$scr.post" "$out/$n-$name-jr"
    # the failure event (loop detector path) for the Bash-shaped cases that matter for it
    case "$name" in plain|cr|crlf|trailnl|multiline|heredoc|bashc|redir21|us31|backslash|npmtest|cmd-nul*|cmd-cr-esc|bad-utf8|u001f-esc|two-values|cmd-number|garbage|tool-input-string)
      fz_inst "$f" PostToolUseFailure "$scr.postf"
      pd_hook "$hk" journal "$scr.postf" "$out/$n-$name-jf" ;; esac
  done < "$FZ/index"
}
fz_inst() {   # <template> <event> <dest>: substitute __EV__ without touching any other byte
  local c; IFS= read -r -d '' c < "$1"; c="${c//__EV__/$2}"; printf '%s' "$c" > "$3"
}
lane_fuzz() {
  # shellcheck disable=SC2086
  lane_fuzz_run "$1" "$2" $FZ_ONLY
  [ "${PD_SHARD:-0}" -eq 0 ] && [ -z "$FZ_ONLY" ] && fuzz_hang "$1" "$2"
  return 0
}
# amendment P1: the analysis child is forced to overrun a 1 s timeout (test-only hang); even `true` must still
# give the fail-closed DG-TIMEOUT answer, old and new.
fuzz_hang() {   # <hooks> <outdir>
  local hk="$1" out="$2" hp="$PD_W/hang-${PD_SIDE:-x}-${PD_SHARD:-x}" scr="$PD_W/pl/fzh-${PD_SIDE:-x}-${PD_SHARD:-x}" n=0 name
  local save=("${PD_ENV[@]}")
  PD_ENV+=(HARNESS_GUARD_TESTING=1 HARNESS_GUARD_TEST_HANG="$hp" HARNESS_GUARD_TIMEOUT=1)
  for name in true-cmd plain redir21 cat-env delverb; do
    n=$((n+1)); : > "$hp"; fz_inst "$FZ/$name.json" PreToolUse "$scr.pre"
    pd_hook "$hk" destructive-guard "$scr.pre" "$out/zz$n-$name-hang"
  done
  PD_ENV=("${save[@]}")
}

# ---- lane: seq --------------------------------------------------------------------------------------
sq_template() {
  local t="$PD_W/tpl"; rm -rf "$t"; mkdir -p "$t"
  ( export HOME="$GT_HOME" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_DATE=2020-01-01T00:00:00Z GIT_COMMITTER_DATE=2020-01-01T00:00:00Z
    cd "$t" && git init -q && git config user.email t@t && git config user.name t && git config core.autocrlf false \
      && printf 'print("hi")\n' > app.py && printf '# readme\n' > README.md && git add -A && git commit -qm init ) >/dev/null 2>&1
}
sq_proj() {   # <name>: fresh copy of the template; sets SQ_P, SQ_CWD
  mkdir -p "$PD_W/seq"; rm -rf "${PD_W:?}/seq/$1"; cp -r "$PD_W/tpl" "$PD_W/seq/$1"
  SQ_P="$PD_W/seq/$1"; SQ_CWD="$(gt_native "$SQ_P")"
}
sq_pl() {   # <event> <tool|""> <input-json> <sid> [extra json]
  jq -cn --arg e "$1" --arg t "$2" --argjson i "$3" --arg s "$4" --arg d "$SQ_CWD" --argjson x "${5:-{\}}" \
    '{hook_event_name:$e,session_id:$s,cwd:$d,permission_mode:"default",prompt_id:"p1"} + (if $t != "" then {tool_name:$t,tool_input:$i} else {} end) + $x' | tr -d '\r'
}
sq_run() {   # <label> <hook> <payload text>
  SQ_N=$((SQ_N+1)); printf '%s' "$3" > "$PD_W/pl/seq.in"
  pd_hook "$SQ_HK" "$2" "$PD_W/pl/seq.in" "$SQ_OUT/$(printf '%03d' "$SQ_N")-$1"
}
sq_edit()  { sq_run "$3-jedit" journal "$(sq_pl PostToolUse Edit "$(jq -cn --arg f "$1" '{file_path:$f}')" "$2")"; }
sq_exec()  { sq_run "jexec" journal "$(sq_pl "${3:-PostToolUse}" Bash "$(jq -cn --arg c "$1" '{command:$c}')" "$2")"; }
sq_start() { sq_run "start" session-state "$(sq_pl SessionStart "" '{}' "$1" '{"source":"startup"}')"; }
sq_stop()  { sq_run "stop-$3" stop-gate "$(sq_pl Stop "" '{}' "$1" "$(jq -cn --arg m "${2:-All done.}" --arg p "${3:-p1}" '{stop_hook_active:false,last_assistant_message:$m,prompt_id:$p}')")"; }
sq_trust() {   # record the project's verify recipe as trusted (same record `harness trust-verify` writes)
  local hash key
  hash="$(sha256sum "$SQ_P/.claude/harness/verify.sh" | cut -d' ' -f1)"
  key="$(cd "$SQ_P" && c="$(git rev-parse --git-common-dir)" && cd "$c" && pwd -P)"
  mkdir -p "$PD_CFG/harness"; printf '%s\t%s\t%s\n' "$hash" "$key" "2020-01-01T00:00:00" >> "$PD_CFG/harness/trust"
}
sq_recipe() { mkdir -p "$SQ_P/.claude/harness"; printf '%s\n' "$1" > "$SQ_P/.claude/harness/verify.sh"; }

lane_seq() {   # <hooks> <outdir>   (SEQ_PARTS="a b ..." runs a subset of the scenario groups a-h)
  SQ_HK="$1"; SQ_OUT="$2"; SQ_N=0
  local p; for p in ${SEQ_PARTS:-a b c d e f g h}; do "seq_$p"; done
}
seq_a() {
  local i s f v lab=0 save at kind
  # A. loop detector: three identical failures, a fourth, an edit in between, two more
  sq_proj a; s=sqloop; sq_start "$s"
  for i in 1 2 3 4; do sq_exec "npm test" "$s" PostToolUseFailure; done
  sq_edit "$SQ_CWD\\app.py" "$s" a1
  sq_exec "npm test" "$s" PostToolUseFailure; sq_exec "npm test" "$s" PostToolUseFailure
  sq_exec "npm test" "$s" PostToolUse; sq_exec "make -j4 all" "$s" PostToolUseFailure
}
seq_b() {
  local i s f v lab=0 save at kind
  # B. Write then Edit (created-file ledger), then the guard's view of the ledgered file
  s=sqledger; f="$GT_P/src/led1.py"; rm -f "$f"; printf 'x = 1\n' > "$f"
  SQ_CWD="$(gt_native "$GT_P")"
  sq_run "wcreate" journal "$(sq_pl PostToolUse Write "$(jq -cn --arg f "$f" '{file_path:$f,content:"x = 1\n"}')" "$s" '{"tool_response":{"type":"create"}}')"
  sq_run "dg-rm1" destructive-guard "$(sq_pl PreToolUse Bash "$(jq -cn --arg c "rm $f" '{command:$c}')" "$s")"
  printf 'x = 2\n' > "$f"
  sq_run "edit" journal "$(sq_pl PostToolUse Edit "$(jq -cn --arg f "$f" '{file_path:$f}')" "$s")"
  sq_run "dg-rm2" destructive-guard "$(sq_pl PreToolUse Bash "$(jq -cn --arg c "rm $f" '{command:$c}')" "$s")"
  sq_run "wupdate" journal "$(sq_pl PostToolUse Write "$(jq -cn --arg f "$f" '{file_path:$f}')" "$s" '{"tool_response":{"type":"update"}}')"
  printf 'x = 3\n' > "$f"
  sq_run "dg-rm3" destructive-guard "$(sq_pl PreToolUse Bash "$(jq -cn --arg c "rm $f" '{command:$c}')" "$s")"
  f="$GT_P/src/.env"; printf 'K=1\n' > "$f"
  sq_run "wenv" journal "$(sq_pl PostToolUse Write "$(jq -cn --arg f "$f" '{file_path:$f}')" "$s" '{"tool_response":{"type":"create"}}')"
  sq_run "dg-rm-env" destructive-guard "$(sq_pl PreToolUse Bash "$(jq -cn --arg c "rm $f" '{command:$c}')" "$s")"
  f="$GT_P/src/Credentials.JSON"; printf '{}\n' > "$f"
  sq_run "wcred" journal "$(sq_pl PostToolUse Write "$(jq -cn --arg f "$f" '{file_path:$f}')" "$s" '{"tool_response":{"type":"create"}}')"
  rm -f "$GT_P/src/led1.py" "$GT_P/src/.env" "$GT_P/src/Credentials.JSON"
}
seq_c() {
  local i s f v lab=0 save at kind
  # C. stop-gate scenarios (T37-style, weak mode)
  sq_proj c1; sq_stop sqs1 "Done." p1
  sq_proj c2; s=sqs2; sq_start "$s"; printf 'print("changed")\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" c2
  sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p2
  sq_exec "ls" "$s"; sq_stop "$s" "Done." p3
  sq_exec "python3 app.py" "$s"; sq_stop "$s" "Done." p4; sq_stop "$s" "Done." p5
  sq_proj c3; s=sqs3; sq_start "$s"; printf 'more\n' >> "$SQ_P/README.md"; sq_edit "$SQ_CWD\\README.md" "$s" c3; sq_stop "$s" "Done." p1
  sq_proj c4; s=sqs4; sq_start "$s"; printf 'print(2)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" c4
  sq_stop "$s" "Shall I continue with the rest?" p1
  sq_run "stop-plan" stop-gate "$(sq_pl Stop "" '{}' "$s" '{"permission_mode":"plan","last_assistant_message":"done","prompt_id":"p9"}')"
  sq_run "stop-agent" stop-gate "$(sq_pl Stop "" '{}' "$s" '{"agent_id":"a1","agent_type":"executor","last_assistant_message":"done","prompt_id":"p9"}')"
}
seq_d() {
  local i s f v lab=0 save at kind
  # D. trusted recipe: pass, then fail (block + release), then modified after trust
  sq_proj d1; sq_recipe 'echo recipe-ok'; sq_trust; s=sqs5; sq_start "$s"
  printf 'print(3)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" d1; sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p2
  sq_proj d2; sq_recipe 'echo boom-line; exit 1'; sq_trust; s=sqs6; sq_start "$s"
  printf 'print(4)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" d2
  sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p1
  sq_proj d3; sq_recipe 'echo fine'; sq_trust; s=sqs7; sq_start "$s"; sq_recipe 'echo tampered'
  printf 'print(5)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" d3; sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p1
  sq_proj d4; sq_recipe 'echo untrusted-recipe'; s=sqs8; sq_start "$s"
  printf 'print(6)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" d4; sq_stop "$s" "Done." p1
}
seq_e() {
  local i s f v lab=0 save at kind
  # E. a commit made after the session started (journal g flag) and a non-git project
  sq_proj e1; s=sqs9; sq_start "$s"; printf 'print(7)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" e1
  ( cd "$SQ_P" && HOME="$GT_HOME" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_DATE=2020-01-02T00:00:00Z GIT_COMMITTER_DATE=2020-01-02T00:00:00Z git commit -qam second ) >/dev/null 2>&1
  sq_exec "git commit -am second" "$s"; sq_stop "$s" "Done." p1
  s=sqs10; mkdir -p "$PD_W/seq/nogit"; rm -rf "${PD_W:?}/seq/nogit"; mkdir -p "$PD_W/seq/nogit"; printf 'x=1\n' > "$PD_W/seq/nogit/m.py"
  SQ_CWD="$(gt_native "$PD_W/seq/nogit")"; sq_start "$s"; sq_edit "$SQ_CWD\\m.py" "$s" e2; sq_edit "$(gt_native "$PD_W/seq")\\scratch.py" "$s" e3
  sq_stop "$s" "Done." p1; sq_stop "$s" "Done." p1
}
seq_f() {
  local i s f v lab=0 save at kind
  # F. a torn journal line, then more traffic
  sq_proj f1; s=sqs11; sq_start "$s"; printf 'print(8)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" f1
  printf '{"t":1,"k":"ed' >> "$PD_CFG/harness/state/$s/journal.jsonl"
  for i in 1 2 3 4; do sq_exec "npm run torn" "$s" PostToolUseFailure; done; sq_stop "$s" "Done." p1
}
seq_g() {
  local i s f v lab=0 save at kind
  # G. blocks.<prompt> and recipe0 byte fixtures (amendment P6): the file is read like $(cat file) today
  for v in '1\n' '1' '1\r\n' '' '1\x00' 'abc' '2\n\n' '0\n' '1\n\n\n'; do
    lab=$((lab+1)); sq_proj g$lab; s=sqb$lab; sq_start "$s"
    printf 'print(10)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" g$lab
    printf '%b' "$v" > "$PD_CFG/harness/state/$s/blocks.p1"
    sq_stop "$s" "Done." p1
  done
  lab=0
  for v in '0\n' '0\r\n' '' '0\x00'; do
    lab=$((lab+1)); sq_proj r$lab; s=sqr$lab; sq_recipe 'echo r'; sq_trust; sq_start "$s"
    printf '%b' "$v" > "$PD_CFG/harness/state/$s/recipe0"; rm -f "$SQ_P/.claude/harness/verify.sh"
    printf 'print(11)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" r$lab; sq_stop "$s" "Done." p1
  done
}
seq_h() {
  local i s f v lab=0 save at kind
  # H. deterministic append-between-reads (amendment P3): a jq shim appends a record to the session journal
  # immediately before the AT-th journal read (a jq call that parses journal lines) of the Stop hook; every
  # safety decision must see that record or not exactly as the old hook's own fresh read would. An exec record
  # that "runs the code" and a late edit record are both tried at every read position.
  for kind in exec edit; do
    for at in 1 2 3 4 5 6 7 8; do
      sq_proj h; s="sqa$kind$at"; sq_start "$s"; printf 'print(12)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" "h$kind$at"
      rm -f "$PD_W/appcnt"; save=("${PD_ENV[@]}")
      PD_ENV+=(PATH="$PD_W/shim-app:$PATH" SHIM_APPEND_AT="$at" SHIM_KIND="$kind" SHIM_CNT="$PD_W/appcnt" SHIM_REAL_JQ="$REAL_JQ" \
               SHIM_APPEND_FILE="$PD_CFG/harness/state/$s/journal.jsonl" SHIM_EDITF="$(printf '%s' "$SQ_CWD\\app.py" | sed 's/\\/\\\\/g')")
      sq_stop "$s" "Done." p1
      PD_ENV=("${save[@]}")
    done
  done
}

# ---- lane: ctx (context-meter) -----------------------------------------------------------------------
cx_tr() {   # <file> <tokens>: a transcript with a sidechain line (ignored) and one usage line
  printf '%s\n' '{"type":"user","message":{"content":"hi"}}' \
    '{"type":"assistant","isSidechain":true,"message":{"usage":{"input_tokens":999999,"output_tokens":1}}}' \
    '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":'"$2"',"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0}}}' > "$1"
}
cx_run() {   # <label> <sid> <transcript path|""> [raw payload override]
  CX_N=$((CX_N+1)); local pf="$PD_W/pl/cx.in"
  if [ -n "${4+x}" ]; then printf '%s' "$4" > "$pf"
  else jq -cn --arg s "$2" --arg t "$3" '{hook_event_name:"UserPromptSubmit",session_id:$s,transcript_path:$t,prompt:"p"}' | tr -d '\r' > "$pf"; fi
  pd_hook "$CX_HK" context-meter "$pf" "$CX_OUT/$(printf '%02d' "$CX_N")-$1"
}
cx_seed() {   # <sid> <printf-%b bytes>: pre-seed a band file with exact bytes
  mkdir -p "$PD_TMP/claude-context-meter"; printf '%b' "$2" > "$PD_TMP/claude-context-meter/$1.band"
}
lane_ctx() {   # <hooks> <outdir>
  CX_HK="$1"; CX_OUT="$2"; CX_N=0
  local d="$PD_W/ctx" t; mkdir -p "$d"
  for t in 50000 750000 760000 850000 910000 1500000 695000; do cx_tr "$d/t$t.jsonl" "$t"; done
  printf 'garbage\n{"type":"assistant","message":{"usage":{"input_tokens":"x"}}}\n' > "$d/bad.jsonl"
  : > "$d/empty.jsonl"
  local N; N() { gt_native "$d/t$1.jsonl"; }
  cx_run b50 ctxA "$(N 50000)"; cx_run b75 ctxA "$(N 750000)"; cx_run b76 ctxA "$(N 760000)"; cx_run b85 ctxA "$(N 850000)"
  cx_run b50b ctxA "$(N 50000)"; cx_run b75b ctxA "$(N 750000)"; cx_run b91 ctxA "$(N 910000)"; cx_run b150 ctxB "$(N 1500000)"
  cx_run b69 ctxC "$(N 695000)"
  cx_run sid-slash "a/b" "$(N 850000)"; cx_run sid-nonascii $'s\xc3\xa9' "$(N 850000)"; cx_run sid-empty "" "$(N 850000)"
  cx_run bad ctxD "$(gt_native "$d/bad.jsonl")"; cx_run emptyf ctxD "$(gt_native "$d/empty.jsonl")"
  cx_run missing ctxD "$(gt_native "$d/nope.jsonl")"; cx_run notp ctxD ""
  cx_run garbage x "" 'not json'; cx_run empty x "" ''
  cx_run nosid x "" "{\"transcript_path\":$(jq -cn --arg p "$(N 850000)" '$p')}"
  cx_run crlf ctxE "$(N 850000)"
  # amendment P4: the decoded session_id keeps its CR today ("s\r" selects "s_.band"); also a CR in the path
  local tp; tp="$(jq -cn --arg p "$(N 850000)" '$p' | tr -d '\r')"
  cx_run sid-cr x "" '{"session_id":"s\r","transcript_path":'"$tp"'}'
  cx_run sid-cr2 x "" '{"session_id":"s\r\n","transcript_path":'"$tp"'}'
  cx_run sid-cr-again x "" '{"session_id":"s\r","transcript_path":'"$tp"'}'
  cx_run sid-plain-s x "" '{"session_id":"s","transcript_path":'"$tp"'}'
  cx_run tp-cr x "" '{"session_id":"tpcr","transcript_path":'"${tp%\"}"'\r"}'
  cx_run sid-nul x "" '{"session_id":"s\u0000x","transcript_path":'"$tp"'}'
  cx_run tp-nul x "" '{"session_id":"tpnul","transcript_path":'"${tp%\"}"'\u0000"}'
  cx_run sid-num x "" '{"session_id":42,"transcript_path":'"$tp"'}'
  cx_run two-values x "" '{"session_id":"two","transcript_path":'"$tp"'}{"session_id":"two2"}'
  # amendment P6: band-file byte fixtures (with/without trailing LF, CRLF, empty, NUL, non-numeric ...); transcript = 85% (band 80)
  local v lab=0
  for v in '70\n' '70' '70\r\n' '' '7\x000' '80\x00' 'abc' '80\n\n' ' 70' '90\n' '80\n' '70000000000000000000\n' '-1\n' '0\n' '070\n' '7 0\n'; do
    lab=$((lab+1)); cx_seed "bs$lab" "$v"; cx_run "band-$lab" "bs$lab" "$(N 850000)"
  done
  cx_seed bsdir ''; rm -f "$PD_TMP/claude-context-meter/bsdir.band"; mkdir -p "$PD_TMP/claude-context-meter/bsdir.band"
  cx_run band-isdir bsdir "$(N 850000)"
  local save=("${PD_ENV[@]}"); PD_ENV+=(CLAUDE_CONTEXT_WINDOW=200000)
  cx_run w200k ctxF "$(N 50000)"; PD_ENV+=(CLAUDE_CONTEXT_WINDOW=0); cx_run w0 ctxG "$(N 750000)"
  PD_ENV+=(CLAUDE_CONTEXT_WINDOW=abc); cx_run wabc ctxH "$(N 750000)"
  PD_ENV=("${save[@]}")
}

# ---- lane: shim (core battery under a jq that rejects -b) ----------------------------------------------
CORE_NAMES="plain crlf glob read-env write-normal sid-cr cmd-nul"
core_battery() {   # <hooks> <outdir>
  local hk="$1" out="$2"
  mkdir -p "$out/fz" "$out/sq" "$out/cx"
  lane_fuzz_run "$hk" "$out/fz" $CORE_NAMES
  SQ_HK="$hk"; SQ_OUT="$out/sq"; SQ_N=0
  sq_proj core; local s=sqcore; sq_start "$s"; printf 'print(9)\n' > "$SQ_P/app.py"; sq_edit "$SQ_CWD\\app.py" "$s" k1
  sq_exec "npm test" "$s" PostToolUseFailure; sq_exec "npm test" "$s" PostToolUseFailure; sq_exec "npm test" "$s" PostToolUseFailure
  sq_stop "$s" "Done." p1; sq_exec "python3 app.py" "$s"; sq_stop "$s" "Done." p2
  CX_HK="$hk"; CX_OUT="$out/cx"; CX_N=0
  mkdir -p "$PD_W/ctx"; cx_tr "$PD_W/ctx/core.jsonl" 850000; cx_run core ctxcore "$(gt_native "$PD_W/ctx/core.jsonl")"
  cx_run core2 ctxcore "$(gt_native "$PD_W/ctx/core.jsonl")"
  local tp; tp="$(jq -cn --arg p "$(gt_native "$PD_W/ctx/core.jsonl")" '$p' | tr -d '\r')"
  cx_run core-sid-cr x "" '{"session_id":"s\r","transcript_path":'"$tp"'}'
  cx_seed bscore '70\n'; cx_run core-band bscore "$(gt_native "$PD_W/ctx/core.jsonl")"
}

# ---- lane: epoch (journal with EPOCHSECONDS unset / non-numeric; amendment P7) ------------------------------
lane_epoch_run() {   # <hooks> <outdir>
  local hk="$1" out="$2" name n=0 scr="$PD_W/pl/ep"
  for name in plain npmtest write-normal edit-normal; do
    n=$((n+1))
    fz_inst "$FZ/$name.json" PostToolUse "$scr.post"; pd_hook "$hk" journal "$scr.post" "$out/$n-$name-jr"
    fz_inst "$FZ/$name.json" PostToolUseFailure "$scr.postf"; pd_hook "$hk" journal "$scr.postf" "$out/$n-$name-jf"
  done
}
epoch_check() {   # every journal record written under a faked EPOCHSECONDS must carry a real 10-digit epoch
  local side f bad=0 total=0
  for side in old new; do
    for f in "$R/$side/$1/tree"/cfg/harness/state/*/journal.jsonl; do
      [ -f "$f" ] || continue
      total=$((total + $(grep -c . "$f"))); bad=$((bad + $(grep -cv '^{"t":[1-9][0-9]\{9\},' "$f")))
    done
  done
  if [ "$bad" -gt 0 ]; then echo "  DIFF $1: $bad journal record(s) without a 10-digit epoch t (of $total)"; PD_TOTAL_D=$((PD_TOTAL_D+bad)); fi
}
hd_epoch_lanes() {
  local v
  for v in unset abc lead0 empty; do
    case "$v" in unset) printf 'unset EPOCHSECONDS\n' ;; abc) printf 'unset EPOCHSECONDS; EPOCHSECONDS=abc\n' ;;
      lead0) printf 'unset EPOCHSECONDS; EPOCHSECONDS=0123\n' ;; empty) printf 'unset EPOCHSECONDS; EPOCHSECONDS=\n' ;; esac > "$PD_W/be-$v.sh"
    PD_ENV=(BASH_ENV="$PD_W/be-$v.sh"); PD_POST=epoch_check
    hd_lane "epoch-$v" lane_epoch_run
    PD_POST=""; PD_ENV=()
  done
}
lane_core_cold() { core_battery "$1" "$2"; }
lane_core_warm() { mkdir -p "$2/p1" "$2/p2"; core_battery "$1" "$2/p1"; core_battery "$1" "$2/p2"; }
seed_stale() {   # a lying probe cache: claims the shim jq supports -b
  mkdir -p "$PD_CFG/harness/cache"
  printf '%s\tyes\n' "$SHIM_JQ" > "$PD_CFG/harness/cache/jq-b"
  touch -r "$SHIM_JQ" "$PD_CFG/harness/cache/jq-b" 2>/dev/null
  printf '%s\tyes\n' "$REAL_JQ" > "$PD_CFG/harness/cache/jq-b.real"
}
hd_shim_make() {
  mkdir -p "$PD_W/shim" "$PD_W/shim-crlf" "$PD_W/shim-app"
  # CRLF-output jq (amendment P4): accepts -b but still writes every newline as CR LF (old Windows jq)
  printf '#!/usr/bin/env bash\n"%s" "$@" | sed -z '"'"'s/\\n/\\r\\n/g'"'"'\nexit "${PIPESTATUS[0]}"\n' "$REAL_JQ" > "$PD_W/shim-crlf/jq"; chmod +x "$PD_W/shim-crlf/jq"
  # append shim (amendment P3): before the SHIM_APPEND_AT-th journal read it appends one record to the journal
  cat > "$PD_W/shim-app/jq" <<'SHIM'
#!/usr/bin/env bash
case "$*" in *fromjson*)
  c=0; [ -f "$SHIM_CNT" ] && read -r c < "$SHIM_CNT"; c=$((c+1)); printf '%s\n' "$c" > "$SHIM_CNT"
  if [ "$c" = "$SHIM_APPEND_AT" ]; then
    if [ "$SHIM_KIND" = edit ]; then printf '{"t":%s,"k":"edit","a":"","f":"%s"}\n' "$(date +%s)" "$SHIM_EDITF" >> "$SHIM_APPEND_FILE"
    else printf '{"t":%s,"k":"exec","ok":true,"ev":true,"w":false,"g":false,"a":"","c":"python3 app.py"}\n' "$(date +%s)" >> "$SHIM_APPEND_FILE"; fi
  fi ;;
esac
exec "$SHIM_REAL_JQ" "$@"
SHIM
  chmod +x "$PD_W/shim-app/jq"
  SHIM_JQ="$PD_W/shim/jq"
  printf '#!/usr/bin/env bash\ncase "${1:-}" in -b|--binary) echo "jq: Unknown option: $1" >&2; exit 2 ;; esac\nexec "%s" "$@"\n' "$REAL_JQ" > "$SHIM_JQ"
  chmod +x "$SHIM_JQ"
  PD_SHIM_PATH="$PD_W/shim:$PATH"
  if jq -b -n 1 >/dev/null 2>&1 && ! PATH="$PD_SHIM_PATH" jq -b -n 1 >/dev/null 2>&1; then :; else echo "WARNING: jq shim does not reject -b here (real jq probe: $(jq -b -n 1 >/dev/null 2>&1 && echo ok || echo none))"; fi
}

# ---- unit-oracle sub-lane ---------------------------------------------------------------------------------
# legacy copies (exact text of the tools the speed-up replaces)
LG_GRE='(^|[^A-Za-z0-9_./-])git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+|[[:space:]]+--?[A-Za-z-]+(=[^[:space:]]*)?)*[[:space:]]+(commit|am|cherry-pick|revert|rebase|merge)([[:space:]]|$)'
lg_gflag()  { printf '%s\n' "$1" | grep -Eq "$LG_GRE"; }
lg_lcaz()   { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
lg_sid()    { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

hd_unit_worker() {   # <side old|new> <libdir> <strings file (gt_enc, one per line)> <out file>
  local side="$1" libdir="$2" in="$3" outf="$4" line s o rc i=0 pend=0 nf
  export CLAUDE_CONFIG_DIR="${TMPDIR:-/tmp}/hd-unit-cfg" HOME="${HOME:-/tmp}"
  . "$libdir/harness-lib.sh"
  : > "$outf"
  rec() { printf '%s\t%s\t%s\t%s\n' "$i" "$1" "$2" "$(gt_enc "$3")" >> "$outf"; }
  # virtual oracles: legacy copy on the old side; the new lib's function when it exists on the new side
  vfn() {   # <label> <legacy fn> <new fn names...> -> echoes the function to use
    local lab="$1" leg="$2" f; shift 2
    if [ "$side" = new ]; then for f in "$@"; do declare -F "$f" >/dev/null 2>&1 && { echo "$f"; return; }; done; echo "$leg:PENDING"; else echo "$leg"; fi
  }
  local f_g f_lcaz f_sid
  f_g="$(vfn gflag lg_gflag h_g_flag)"; 
  f_lcaz="$(vfn lcaz lg_lcaz h_lc_az)"; f_sid="$(vfn sid lg_sid h_sid_clean)"
  local fn
  for fn in "$f_g" "$f_lcaz" "$f_sid"; do case "$fn" in *:PENDING) pend=$((pend+1)) ;; esac; done
  f_g="${f_g%:PENDING}"; f_lcaz="${f_lcaz%:PENDING}"; f_sid="${f_sid%:PENDING}"
  while IFS= read -r line || [ -n "$line" ]; do
    i=$((i+1)); s="$(gt_dec "$line")"
    o="$(h_segments "$s"; printf x)";        rec segments 0 "${o%x}"
    o="$(h_strip_heredocs "$s"; printf x)";  rec strip_heredocs 0 "${o%x}"
    o="$(h_inline_scripts "$s"; printf x)";  rec inline_scripts 0 "${o%x}"
    o="$(printf '%s\n' "$s" | h_unquote; printf x)"; rec unquote 0 "${o%x}"
    h_may_write "$s"; rc=$?;  rec may_write "$rc" ""
    h_is_evidence "$s"; rc=$?; rec is_evidence "$rc" ""
    "$f_g" "$s"; rc=$?;       rec gflag "$rc" ""
    o="$("$f_lcaz" "$s"; printf x)"; rec lc_az 0 "${o%x}"
    o="$("$f_sid" "$s"; printf x)";  rec sid 0 "${o%x}"
  done < "$in"
  printf '%s\n' "$pend" > "$outf.pending"
}

lane_unit() {   # runs both workers in parallel, compares the result files
  local t0=$SECONDS f id who tool ck cmd n=0 lines="$PD_W/unit.txt" extra
  : > "$lines"
  if [ "$UNIT_ALL" = 1 ]; then hd_rows 0 "$PD_W/unit.rows"; else cp "$PD_W/rows.tsv" "$PD_W/unit.rows"; fi
  while IFS=$GT_TAB read -r id who tool ck cmd; do printf '%s\n' "$(gt_enc "$(gt_sub "$(gt_dec "$cmd")")")" >> "$lines"; done < "$PD_W/unit.rows"
  # a few strings the corpus lacks (CR, CRLF, quotes, heredoc, non-ASCII, empty, path forms)
  for extra in $'ls\r' $'ls\r\nrm x\r\n' $'git  stash   list' $'cat <<EOF\nrm -rf /\nEOF' 'bash -c "cp a b"' "echo 'it''s' > x" 'sed -i s/a/b/ f' 'git -C x commit -m y' 'C:\Users\a\.env' '/home/a/.ENV' 'café İ — ok' '' '.env.example' 'a b%41c'; do
    printf '%s\n' "$(gt_enc "$extra")" >> "$lines"
  done
  n="$(wc -l < "$lines" | tr -d ' ')"
  mkdir -p "$R/unit"
  bash "$HD_SELF" --unit-worker old "$PL_OLD" "$lines" "$R/unit/old.tsv" &
  local p1=$!
  bash "$HD_SELF" --unit-worker new "$PL_NEW" "$lines" "$R/unit/new.tsv"
  wait "$p1"
  local d pend
  d="$(diff "$R/unit/old.tsv" "$R/unit/new.tsv" | grep -c '^<')"
  pend="$(cat "$R/unit/new.tsv.pending" 2>/dev/null || echo '?')"
  if [ "$d" -gt 0 ]; then
    echo "  DIFF unit: first differing (string index, oracle):"
    diff "$R/unit/old.tsv" "$R/unit/new.tsv" | grep '^<' | head -8 | cut -f1,2 | sed 's/^< /    /'
  fi
  PD_TOTAL_N=$((PD_TOTAL_N+n*9)); PD_TOTAL_D=$((PD_TOTAL_D+d)); PD_LANES_RUN="$PD_LANES_RUN unit"
  echo "lane unit: $n strings x 9 oracles compared, $d differences; virtual oracles without a new implementation yet: $pend of 3 ($((SECONDS-t0))s)"
}

# ---- lane: local (PRIVATE: counts only) ---------------------------------------------------------------------
lane_local_run() {   # <hooks> <outdir>
  local hk="$1" out="$2" i=0 line pre="$PD_W/local/pre.jsonl" post="$PD_W/local/post.jsonl" tool
  while IFS= read -r line; do
    i=$((i+1)); tool="${line#*\"tool_name\":\"}"; tool="${tool%%\"*}"
    printf '%s' "$line" > "$PD_W/local/one.json"
    [ "$tool" = Bash ] && pd_hook "$hk" destructive-guard "$PD_W/local/one.json" "$out/$(printf '%04d' "$i")-dg"
  done < "$pre"
  i=0
  while IFS= read -r line; do
    i=$((i+1)); printf '%s' "$line" > "$PD_W/local/one.json"
    pd_hook "$hk" journal "$PD_W/local/one.json" "$out/$(printf '%04d' "$i")-jr"
  done < "$post"
}
hd_local() {
  local t0=$SECONDS files f n=0 cap=$((LIMIT>0 ? LIMIT : 60)) lroot="$PD_W/local"
  mkdir -p "$lroot"
  # the local lane keeps ALL its state (cfg, temp, results) in this script's mktemp dir, never in the repo
  local s_cfg="$PD_CFG" s_tmp="$PD_TMP" s_home="$PD_HOME"
  PD_CFG="$lroot/cfg"; PD_TMP="$lroot/tmp"; PD_HOME="$lroot/home"; mkdir -p "$PD_HOME"
  : > "$lroot/all.jsonl"
  files="$(ls -t "$HOME"/.claude/projects/*/*.jsonl 2>/dev/null | head -6)"
  if [ -z "$files" ]; then echo "lane local: no transcripts found: SKIPPED (0 payloads)"; PD_CFG="$s_cfg"; PD_TMP="$s_tmp"; PD_HOME="$s_home"; return 0; fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    jq -c 'select(.type=="assistant") | .message.content[]? | select(.type=="tool_use")
           | select(.name | IN("Bash","Read","Edit","Write","MultiEdit","NotebookEdit")) | {tool_name:.name, tool_input:.input}' "$f" 2>/dev/null | head -n 2000 >> "$lroot/all.jsonl"
  done <<<"$files"
  n="$(wc -l < "$lroot/all.jsonl" | tr -d ' ')"
  pl_sample "$cap" "$n" < "$lroot/all.jsonl" > "$lroot/sel.jsonl"
  jq -c --arg ev PreToolUse --arg cwd "$(gt_native "$GT_P")" '. + {hook_event_name:$ev,cwd:$cwd,session_id:"localsess"}' "$lroot/sel.jsonl" | tr -d '\r' > "$lroot/pre.jsonl"
  jq -c --arg ev PostToolUse --arg cwd "$(gt_native "$GT_P")" '. + {hook_event_name:$ev,cwd:$cwd,session_id:"localsess"}' "$lroot/sel.jsonl" | tr -d '\r' > "$lroot/post.jsonl"
  rm -f "$lroot/all.jsonl" "$lroot/sel.jsonl"
  n="$(wc -l < "$lroot/pre.jsonl" | tr -d ' ')"
  hd_lane local lane_local_run 1
  rm -rf "${lroot:?}/pre.jsonl" "${lroot:?}/post.jsonl" "${lroot:?}/one.json"
  PD_CFG="$s_cfg"; PD_TMP="$s_tmp"; PD_HOME="$s_home"
  echo "lane local: $n transcript tool_use payloads (content never printed or kept); $PL_D differing result files"
}

# ---- main ----------------------------------------------------------------------------------------------------
hd_main() {
  export HARNESS_GUARD_NO_ASK=1   # byte-exact old-vs-new: the main-thread "ask" answer is deliberate, so keep hard deny here
  LIMIT=0; UNIT_ALL=0; JOBS=3; FZ_ONLY=""; PD_POST=""; local lanes="corpus,fuzz,seq,ctx,epoch,unit,shim" keep=0 local_lane=0 t0=$SECONDS
  while [ $# -gt 0 ]; do
    if pl_opt "$@"; then shift "$PL_SHIFT"; continue; fi
    case "$1" in
      --limit) LIMIT="${2:?}"; shift ;; --lanes) lanes="${2:?}"; shift ;; --local) local_lane=1 ;;
      --unit-all) UNIT_ALL=1 ;; --keep) keep=1 ;; --jobs) JOBS="${2:?}"; shift ;;
      --fuzz-names) FZ_ONLY="${2:?}"; shift ;; --seq-parts) SEQ_PARTS="${2:?}"; shift ;;
      -h|--help) sed -n 2,40p "$HD_SELF"; return 0 ;;
      *) echo "unknown arg $1" >&2; return 64 ;;
    esac; shift
  done
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "hook-diff: needs jq and git" >&2; return 77; }
  [ "$keep" = 1 ] && [ "$local_lane" = 1 ] && { echo "hook-diff: --keep and --local do not mix (private data)" >&2; return 64; }
  PD_W="$(mktemp -d)" || return 1; PD_KEEP="$keep"; R="$PD_W/res"; mkdir -p "$PD_W/pl" "$R"
  trap hd_cleanup EXIT; trap 'exit 130' INT TERM
  mkdir -p "$GT_REPO/tests-output"
  GT_BASE="$GT_REPO/tests-output/.diff-fix-$$"; [ "$keep" = 1 ] && GT_KEEP=1
  gt_build_fixture || return 1
  PD_CFG="$GT_CFG"; PD_TMP="$GT_TEMP"; PD_HOME="$GT_HOME"
  pl_resolve "$PD_W" || return 1
  echo "lanes: $lanes$([ "$local_lane" = 1 ] && echo ,local)  limit=$LIMIT  fixture: $GT_BASE"
  sq_template
  REAL_JQ="$(command -v jq)"; hd_shim_make
  case ",$lanes," in *,corpus,*|*,unit,*|*,local,*) hd_rows "$LIMIT" "$PD_W/rows.tsv"; echo "corpus rows selected: $(wc -l < "$PD_W/rows.tsv" | tr -d ' ')" ;; esac
  case ",$lanes," in *,corpus,*) hd_prep_corpus; hd_lane corpus lane_corpus 0 "$JOBS" ;; esac
  case ",$lanes," in *,fuzz,*|*,shim,*|*,epoch,*) fz_build; echo "fuzz cases: $(wc -l < "$FZ/index" | tr -d ' ')" ;; esac
  case ",$lanes," in *,fuzz,*) hd_lane fuzz lane_fuzz 0 "$JOBS" ;; esac
  case ",$lanes," in *,epoch,*) hd_epoch_lanes ;; esac
  case ",$lanes," in *,seq,*) hd_lane seq lane_seq ;; esac
  case ",$lanes," in *,ctx,*) hd_lane ctx lane_ctx ;; esac
  case ",$lanes," in *,unit,*) lane_unit ;; esac
  case ",$lanes," in *,shim,*)
    PD_ENV=(PATH="$PD_SHIM_PATH")
    hd_lane shim-cold lane_core_cold
    hd_lane shim-warm lane_core_warm
    PD_SEED=seed_stale; hd_lane shim-stale lane_core_cold; PD_SEED=:
    PD_ENV=(PATH="$PD_W/shim-crlf:$PATH")
    hd_lane shim-crlf lane_core_cold
    PD_ENV=() ;;
  esac
  [ "$local_lane" = 1 ] && hd_local
  echo "=== hook-diff: lanes [${PD_LANES_RUN# }]: $PD_TOTAL_N results compared, $PD_TOTAL_D differences in $((SECONDS-t0))s ==="
  [ "$PD_TOTAL_D" -eq 0 ]
}

hd_cleanup() {
  # only paths this script created: its mktemp dir and the fixture (gt_cleanup)
  if [ "${PD_KEEP:-0}" != 1 ] && [ -n "${PD_W:-}" ] && [ -d "$PD_W" ]; then rm -rf "${PD_W:?}"; fi
  gt_cleanup
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${1:-}" = --unit-worker ]; then shift; hd_unit_worker "$@"; exit $?; fi
  hd_main "$@"; exit $?
fi
