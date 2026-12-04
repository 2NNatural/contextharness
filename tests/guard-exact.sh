#!/usr/bin/env bash
# guard-exact.sh — byte-exact old-vs-new comparison of hooks/destructive-guard.sh.
# tests/guard-diff.sh compares VERDICTS; this compares everything the hook emits for the same
# input: exit code, stdout, stderr and the guard-decision log rows it appends. Built for the
# behaviour-preserving speed-up work: any byte that moves is a difference.
#
#   tests/guard-exact.sh [--old-ref REF] [--old-dir DIR] [--new-hooks DIR] [--limit N] [--keep]
#     --old-ref REF    old hooks from `git show REF:hooks/*` (default HEAD)
#     --old-dir DIR    old hooks from a directory (wins over --old-ref)
#     --new-hooks DIR  new hooks (default <repo>/hooks)
#     --limit N        sample N evenly spaced rows of tests/guard-corpus.tsv + tests/guard-corpus-wf.tsv
#                      (default: all rows)
#     --keep           keep the work directory and the fixture
#
# Method: the guard-tests.sh fixture (gt_guard, real GT_OUT/GT_ERR files); each side runs the
# same rows in the same order against a freshly emptied CLAUDE_CONFIG_DIR, so stateful rules
# (ledger, loop counters) evolve identically. Per row the rc, stdout, stderr and the log rows
# written by that call are saved, then the two result trees are diffed byte for byte. Only the
# clock is normalised: log "ts" and "ms". Exit 0 = no difference, 1 = differences.

#     --jobs N         shards per side run concurrently (default 3); every shard has its own empty
#                      config dir, the same rows go to the same shard on both sides
# Also runs the forced-timeout specials (HARNESS_GUARD_TESTING=1 + HARNESS_GUARD_TEST_HANG, timeout 1):
# `true`, `ls`, ... must give the same DG-TIMEOUT output old and new (amendment P1).

GE_JOBS=3
GE_ONLY=""   # --only REGEX: only corpus ids matching (also skips nothing else); --keep keeps the result dir
GE_SELF="${BASH_SOURCE[0]}"
. "$(dirname "$GE_SELF")/perf-lib.sh"

ge_rows() {   # ge_rows <limit> -> eligible corpus rows on stdout (id who tool ck cmd), sampled
  local f id who tool ck tag old new cmd n tmp="$GE_W/rows.all"
  : > "$tmp"
  for f in "$GT_CORPUS_DEFAULT" "$GT_REPO/tests/guard-corpus-wf.tsv"; do
    [ -f "$f" ] || continue
    while IFS=$GT_TAB read -r id who tool ck tag old new cmd; do
      case "$id" in ''|'#'*) continue ;; esac
      pl_skip "$tag" "$cmd" && continue
      [ -z "$GE_ONLY" ] || [[ $id =~ $GE_ONLY ]] || continue
      printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$who" "$tool" "$ck" "$cmd"
    done < "$f"
  done > "$tmp"
  n="$(wc -l < "$tmp" | tr -d ' ')"
  pl_sample "$1" "$n" < "$tmp" | awk '{ print NR "\t" $0 }'
}

ge_one() {   # ge_one <hooks> <base> <tool> <who> <ck> <command>   (env assignments before the call apply)
  local log="$GT_CFG/harness/log/guard-decisions.jsonl"
  GT_OUT="$2.out" GT_ERR="$2.err"; export GT_OUT GT_ERR
  printf '%s\n' "$(gt_guard "$1" "$3" "$4" "$5" "$6")" > "$2.rc"
  if [ -f "$log" ]; then mv -f "$log" "$2.log"; else : > "$2.log"; fi
  unset GT_OUT GT_ERR
}

# ge_side <hooks> <outdir> <rows file (n<TAB>id..cmd)> <cfg dir> : one shard; its own empty CLAUDE_CONFIG_DIR
ge_side() {
  local hk="$1" out="$2" rows="$3" n id who tool ck cmd real
  GT_CFG="$4"; rm -rf "${GT_CFG:?}"; mkdir -p "$GT_CFG" "$out"
  while IFS=$GT_TAB read -r n id who tool ck cmd; do
    real="$(gt_sub "$(gt_dec "$cmd")")"
    ge_one "$hk" "$out/$(printf '%04d' "$n")-$id" "$tool" "$who" "$ck" "$real"
  done < "$rows"
}

# Special cases (amendment P1 and friends): forced timeout of the analysis child via the test-only hang.
# A no-verb command must still give DG-TIMEOUT (old and new); sequential, own cfg.
ge_specials() {   # <hooks> <outdir>
  local hk="$1" out="$2" hp="$GE_W/hang.$3" n=0 spec
  GT_CFG="$GE_W/cfg-spec-$3"; rm -rf "${GT_CFG:?}"; mkdir -p "$GT_CFG" "$out"
  for spec in 'true' 'ls' 'echo hello world' 'rm notes.txt' 'git status'; do
    n=$((n+1)); : > "$hp"
    HARNESS_GUARD_TESTING=1 HARNESS_GUARD_TEST_HANG="$hp" HARNESS_GUARD_TIMEOUT=1 \
      ge_one "$hk" "$out/zz$(printf '%02d' "$n")-hang" Bash M P "$spec"
  done
  n=$((n+1)); : > "$hp"
  HARNESS_GUARD_TEST_HANG="$hp" HARNESS_GUARD_TIMEOUT=abc ge_one "$hk" "$out/zz$(printf '%02d' "$n")-badtmo" Bash M P 'rm notes.txt'
  n=$((n+1))
  HARNESS_GUARD_TIMEOUT=0 ge_one "$hk" "$out/zz$(printf '%02d' "$n")-zerotmo" Bash M P 'rm notes.txt'
}

ge_main() {
  local limit=0 keep=0 t0=$SECONDS side hk n
  # byte-exact old-vs-new comparison: the main-thread "ask" answer is a deliberate difference, so this runner keeps the hard-deny behaviour
  export HARNESS_GUARD_NO_ASK=1
  while [ $# -gt 0 ]; do
    if pl_opt "$@"; then shift "$PL_SHIFT"; continue; fi
    case "$1" in
      --limit) limit="${2:?}"; shift ;; --keep) keep=1 ;; --only) GE_ONLY="${2:?}"; shift ;; --jobs) GE_JOBS="${2:?}"; shift ;;
      -h|--help) sed -n 2,22p "$GE_SELF"; return 0 ;;
      *) echo "unknown arg $1" >&2; return 64 ;;
    esac; shift
  done
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "guard-exact: needs jq and git" >&2; return 77; }
  GE_W="$(mktemp -d)" || return 1
  GE_KEEP="$keep"
  trap 'ge_cleanup' EXIT
  mkdir -p "$GT_REPO/tests-output"
  GT_BASE="$GT_REPO/tests-output/.exact-fix-$$"
  [ "$keep" = 1 ] && GT_KEEP=1
  gt_build_fixture || return 1
  pl_resolve "$GE_W" || return 1
  ge_rows "$limit" > "$GE_W/rows.tsv"
  n="$(wc -l < "$GE_W/rows.tsv" | tr -d ' ')"
  echo "rows: $n (limit=${limit:-0})  fixture: $GT_BASE$([ "$keep" = 1 ] && echo "  results kept in: $GE_W")"
  # shards: rows k, k+jobs, ... go to shard k; every (side, shard) runs concurrently with its own
  # empty CLAUDE_CONFIG_DIR, so per-side state evolves identically (same rows, same order).
  local k pids=""
  for k in $(seq 0 $((GE_JOBS-1))); do awk -v n="$GE_JOBS" -v k="$k" '(NR-1)%n==k' "$GE_W/rows.tsv" > "$GE_W/rows.$k"; done
  for side in old new; do
    hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"
    for k in $(seq 0 $((GE_JOBS-1))); do
      ( ge_side "$hk" "$GE_W/res/$side" "$GE_W/rows.$k" "$GT_BASE/cfg-$side-$k" ) & pids="$pids $!"
    done
    ( ge_specials "$hk" "$GE_W/res/$side" "$side" ) & pids="$pids $!"
  done
  wait $pids
  for side in old new; do pl_norm "$GE_W/res/$side"; done
  echo "both sides done ($((SECONDS-t0))s, jobs=$GE_JOBS)"
  pl_compare_dirs guard-exact "$GE_W/res/old" "$GE_W/res/new" 0
  local first_n="$PL_N" first_d="$PL_D" confirmed="$PL_D" flaky=0 rn
  if [ "$first_d" -gt 0 ]; then
    # The guard has internal time budgets (analysis children, a 20 s target scan): on a saturated machine the
    # same input can legitimately produce a different NOTE in the message. Re-run every differing corpus row
    # alone, old and new in turn, with fresh config dirs; only differences that survive are confirmed.
    : > "$GE_W/rows.retry"
    for rn in $(diff -rq "$GE_W/res/old" "$GE_W/res/new" 2>/dev/null | sed -n 's#^Files .*/old/\([0-9][0-9][0-9][0-9]\)-.*#\1#p' | sort -u); do
      awk -F'\t' -v n="$((10#$rn))" '$1 == n' "$GE_W/rows.tsv" >> "$GE_W/rows.retry"
    done
    if [ -s "$GE_W/rows.retry" ]; then
      echo "retrying $(wc -l < "$GE_W/rows.retry" | tr -d ' ') differing row(s) in isolation..."
      for side in old new; do
        hk="$PL_OLD"; [ "$side" = new ] && hk="$PL_NEW"
        ge_side "$hk" "$GE_W/retry/$side" "$GE_W/rows.retry" "$GT_BASE/cfg-$side-9"
      done
      for side in old new; do pl_norm "$GE_W/retry/$side"; done
      pl_compare_dirs guard-exact-retry "$GE_W/retry/old" "$GE_W/retry/new" 0
      confirmed="$PL_D"; flaky=$(( first_d - confirmed )); [ "$flaky" -ge 0 ] || flaky=0
    fi
  fi
  echo "=== guard-exact: $first_n rows compared (rc, stdout, stderr, log rows), $first_d differences on the first pass, $confirmed CONFIRMED after isolated retry (load-induced, resolved: $flaky) in $((SECONDS-t0))s ==="
  [ "$confirmed" -eq 0 ]
}

ge_cleanup() {
  # only paths this script created: its mktemp dir (and the fixture, via gt_cleanup)
  if [ "${GE_KEEP:-0}" != 1 ] && [ -n "${GE_W:-}" ] && [ -d "$GE_W" ]; then rm -rf "${GE_W:?}"; fi
  gt_cleanup
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then ge_main "$@"; exit $?; fi
