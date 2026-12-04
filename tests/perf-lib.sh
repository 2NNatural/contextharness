#!/usr/bin/env bash
# perf-lib.sh — helpers shared by tests/hook-bench.sh, tests/hook-diff.sh and tests/guard-exact.sh.
# Sourced, never executed. Pulls in tests/guard-tests.sh (fixture + gt_guard; its main only runs
# when that file is executed directly).
#
#   Common options (parsed by each script, stored here):
#     --old-ref REF     old hooks = `git show REF:hooks/*` (default HEAD)
#     --old-dir DIR     old hooks = DIR (a directory holding the hook scripts, or holding hooks/)
#                       (--old-dir wins over --old-ref)
#     --new-hooks DIR   new hooks (default <repo>/hooks)
#
# Commands under test are only ever DATA in hook payloads; nothing in them is executed.

PL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$PL_DIR/guard-tests.sh"

PL_OLD_REF=HEAD
PL_OLD_DIR=""
PL_NEW_HOOKS="$GT_REPO/hooks"
PL_OLD=""; PL_NEW=""

# pl_opt <name> <value...>: handle one common option; returns 0 and sets PL_SHIFT (args used) if it was one.
pl_opt() {
  PL_SHIFT=0
  case "$1" in
    --old-ref)   PL_OLD_REF="${2:?--old-ref needs a value}"; PL_SHIFT=2 ;;
    --old-dir)   PL_OLD_DIR="${2:?--old-dir needs a value}"; PL_SHIFT=2 ;;
    --new-hooks) PL_NEW_HOOKS="${2:?--new-hooks needs a value}"; PL_SHIFT=2 ;;
    *) return 1 ;;
  esac
  return 0
}

# pl_resolve <scratch-dir>: sets PL_OLD / PL_NEW (absolute directories of hook scripts).
pl_resolve() {
  local scratch="$1" f n=0 d
  PL_NEW="$(cd "$PL_NEW_HOOKS" 2>/dev/null && pwd)" || { echo "new hooks dir not found: $PL_NEW_HOOKS" >&2; return 1; }
  if [ -n "$PL_OLD_DIR" ]; then
    d="$(cd "$PL_OLD_DIR" 2>/dev/null && pwd)" || { echo "old dir not found: $PL_OLD_DIR" >&2; return 1; }
    [ -f "$d/harness-lib.sh" ] || { [ -f "$d/hooks/harness-lib.sh" ] && d="$d/hooks"; }
    [ -f "$d/harness-lib.sh" ] || { echo "no harness-lib.sh in $PL_OLD_DIR" >&2; return 1; }
    PL_OLD="$d"; PL_OLD_DESC="dir:$d"
  else
    mkdir -p "$scratch/oldhooks"
    for f in $(git -C "$GT_REPO" ls-tree -r --name-only "$PL_OLD_REF" -- hooks); do
      git -C "$GT_REPO" show "$PL_OLD_REF:$f" > "$scratch/oldhooks/${f#hooks/}" || { echo "cannot extract $PL_OLD_REF:$f" >&2; return 1; }
    done
    PL_OLD="$scratch/oldhooks"; PL_OLD_DESC="ref:$PL_OLD_REF"
  fi
  for f in "$PL_OLD"/*.sh; do cmp -s "$f" "$PL_NEW/$(basename "$f")" || n=$((n+1)); done
  PL_NFILES_DIFF="$n"
  echo "old = $PL_OLD_DESC ($(ls "$PL_OLD" | wc -l | tr -d ' ') files)  new = $PL_NEW  differing hook files: $n"
}

# pl_norm <dir>: normalise ONLY clock-dependent text in every file under <dir> (in place).
#   "t":N (journal), guard-log ts/ms, "YYYY-MM-DD HH:MM" dates (stop-gate).
pl_norm() {
  [ -d "$1" ] || return 0
  # bash prints the script path in its warnings ("<dir>/journal.sh: line N: ..."): the two hook
  # directories differ by construction, so both become @HOOKS@ (the line number is still compared).
  local hx=() d
  for d in "$PL_OLD" "$PL_NEW"; do
    [ -n "$d" ] && hx+=(-e "s#$(printf '%s' "$d" | sed 's/[][\.*^$#+?(){}|]/\\&/g')/#@HOOKS@/#g")
  done
  find "$1" -type f -print0 | LC_ALL=C xargs -0 -r sed -E -i "${hx[@]}" \
    -e 's/cfg-(spec-)?(old|new)(-[0-9]+)?/CFGSHARD/g' \
    -e 's/"t":[0-9]+/"t":0/g' \
    -e 's/"ts":"[0-9TZ:-]+"/"ts":"@TS@"/g' \
    -e 's/"ms":[0-9]+/"ms":0/g' \
    -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}(:[0-9]{2})?/@DATE@/g'
}

# pl_compare_dirs <label> <olddir> <newdir> <private 0|1>: diff -r two result trees; prints a summary line,
# sets PL_N (files compared on the old side) and PL_D (differences). private=1 prints names only (no content).
pl_compare_dirs() {
  local label="$1" a="$2" b="$3" priv="${4:-0}" line k=0 shown=0 f
  PL_N="$(find "$a" -type f -name '*.rc' | wc -l | tr -d ' ')"
  PL_D=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    PL_D=$((PL_D+1))
    if [ "$shown" -lt 12 ]; then
      shown=$((shown+1))
      f="${line#Files }"; f="${f%% and *}"
      echo "  DIFF $label: $(printf '%s' "${line//$a\//}" | sed -e "s#$b/##g")"
      if [ "$priv" != 1 ] && [ -f "$f" ] && [ "$k" -lt 3 ]; then
        k=$((k+1))
        diff "$f" "${f/$a/$b}" 2>&1 | head -8 | cut -c1-240 | sed 's/^/      /'
      fi
    fi
  done < <(diff -rq "$a" "$b" 2>&1)
  [ "$PL_D" -le 12 ] || echo "  ... $((PL_D-12)) more"
}

# pl_skip <tag> <encoded command>: fork-free twin of gt_skip_reason (returns 0 = the row cannot run here)
pl_skip() {
  case "$1" in *NEEDS=junction*) [ "$GT_CAN_JUNCTION" = 1 ] || return 0 ;; esac
  case "$1" in *NEEDS=symlink*) [ "$GT_CAN_SYMLINK" = 1 ] || return 0 ;; esac
  case "$1" in *NEEDS=win*) [ "$GT_HAVE_CYG" = 1 ] || return 0 ;; esac
  case "$2" in *@PW@*|*@PWU@*) [ "$GT_HAVE_CYG" = 1 ] || return 0 ;; esac
  return 1
}

# pl_sample <limit> <n>: awk filter selecting exactly min(limit,n) evenly spaced lines of stdin.
pl_sample() { awk -v l="$1" -v n="$2" 'l <= 0 || l >= n || int(NR*l/n) > int((NR-1)*l/n)'; }

# pl_median / pl_p90 over whitespace separated numbers (stdin), integer ms.
pl_stats() {  # prints "median p90 min max"
  sort -n | awk '{ a[NR]=$1 } END { if (!NR) { print "- - - -"; exit }
    m = (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2
    i = int(0.9 * NR + 0.999999); if (i < 1) i = 1; if (i > NR) i = NR
    printf "%d %d %d %d\n", m, a[i], a[1], a[NR] }'
}
