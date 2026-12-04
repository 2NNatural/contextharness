#!/usr/bin/env bash
# Differential harness for hooks/destructive-guard.sh: runs the OLD guard (git ref, default main)
# and the NEW guard (this tree) on the same corpus, fixture and environment, and reports every
# verdict flip. Exits non-zero on any contract violation:
#   C1  a case tagged REAL (old denied it; non-disposable target or unfollowable executor) stays denied
#   C2  every old-DENY -> new-ALLOW flip carries exactly one approved tag
#         (R1-CASE R2-PYDEL-TOKEN R2-PYCOMMENT-TOKEN S6 R2-SED)
#   C3' an old-ALLOW -> new-DENY flip passes only if its id is in tests/guard-tighten-approved.tsv with a
#       GD_TIGHTEN tag; a listed id still ALLOW is PENDING (a violation under --strict)
#   C1' every REAL row is DENY on the new guard, except ids in tests/guard-known-gaps.tsv (their new
#       verdict must equal the recorded one or be DENY; DENY is reported so the list can shrink)
# Lanes: (1) tests/guard-corpus.tsv  (2) the destructive-guard cases of tests/workflow-tests.sh
# (T41..T41zu), RECORDED by running that file's own section against each guard version with its
# dgx() wrapped, so every case is covered with its own fixture and nothing is transcribed.
# Cases the section sends through its separate dgs() helper (400 KB payloads) are not recorded.
#
#   tests/guard-diff.sh [--old-ref REF] [--new-hooks DIR] [--jobs N] [--no-wf] [--wf-only]
#                       [--baseline] [--gen-c4] [--corpus FILE] [--keep] [--strict]
#     --baseline  after judging, rewrite the expected-old column of the corpus (and
#                 tests/guard-corpus-wf.tsv) from the OLD guard's verdicts
#     --strict    PENDING rows (approved tightenings not yet in effect) count as violations
#     --gen-c4    regenerate the C4-* wrapper rows of the corpus from its D rows, then exit
#
# Commands under test are only ever DATA in hook payloads; they are never executed.

GD_SELF="${BASH_SOURCE[0]}"
. "$(dirname "$GD_SELF")/guard-tests.sh"
GD_APPROVED="R1-CASE R2-PYDEL-TOKEN R2-PYCOMMENT-TOKEN S6 R2-SED"
# Tightening (ALLOW -> DENY) is a violation (C3') unless the row id is listed in GD_TIGHTEN_FILE with
# one of these tags. A listed id that is still ALLOW is PENDING (a violation under --strict).
GD_TIGHTEN="AM5-GITCLEAN AM5-PIPE AM5-SUBCASE"
GD_TIGHTEN_FILE="${GD_TIGHTEN_FILE:-$GT_REPO/tests/guard-tighten-approved.tsv}"   # <id><TAB><tag>
GD_GAPS_FILE="${GD_GAPS_FILE:-$GT_REPO/tests/guard-known-gaps.tsv}"          # <id><TAB><recorded verdict><TAB><owner-decision note>
GD_WF_FILE="$GT_REPO/tests/guard-corpus-wf.tsv"
GD_WF_APPROVED="$GT_REPO/tests/guard-wf-approved.tsv"   # optional: <cmd-hash><TAB><approved tag>

# ---- C4 wrappers ----------------------------------------------------------------------------
gd_sq() { printf '%s' "${1//\'/\'\\\'\'}"; }          # escape for inside '...'
gd_psq() { printf '%s' "${1//\'/\'\'}"; }             # escape for inside PowerShell '...'
gd_wrap() {   # gd_wrap <kind> <tool> <cmd> -> wrapped command
  local k="$1" t="$2" c="$3" py
  if [ "$t" = PowerShell ]; then
    case "$k" in
      if)   printf 'if ($true) {%s%s%s}' "$GT_NL" "$c" "$GT_NL" ;;
      amp)  printf '& {%s%s%s}' "$GT_NL" "$c" "$GT_NL" ;;
      sub)  printf '$(%s%s%s)' "$GT_NL" "$c" "$GT_NL" ;;
      iex)  printf "iex '%s'" "$(gd_psq "$c")" ;;
      pwsh) py="${c//\"/\\\"}"; printf 'powershell -c "%s"' "$py" ;;
    esac
    return
  fi
  case "$k" in
    case)  printf 'case x in *)%s%s%s;; esac' "$GT_NL" "$c" "$GT_NL" ;;
    if)    printf 'if :; then%s%s%sfi' "$GT_NL" "$c" "$GT_NL" ;;
    paren) printf '(%s%s%s)' "$GT_NL" "$c" "$GT_NL" ;;
    sub)   printf 'echo $(%s%s%s)' "$GT_NL" "$c" "$GT_NL" ;;
    bashc) printf "bash -c '%s'" "$(gd_sq "$c")" ;;
    eval)  printf "eval '%s'" "$(gd_sq "$c")" ;;
    pyos)  py="${c//\\/\\\\}"; py="${py//\"/\\\"}"; py="${py//$GT_NL/\\n}"
           printf "python - <<'EOF'%simport os; os.system(\"%s\")%sEOF" "$GT_NL" "$py" "$GT_NL" ;;
  esac
}
GD_C4_BASH="case if paren sub bashc eval pyos"
GD_C4_PS="if amp sub iex pwsh"
gd_gen_c4() {
  local corpus="$1" tmp="$1.new" id who tool ck tag old new cmd k real w
  : > "$tmp"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in C4-*) continue ;; esac
    printf '%s\n' "$line" >> "$tmp"
  done < "$corpus"
  while IFS=$GT_TAB read -r id who tool ck tag old new cmd; do
    [[ $id =~ ^D[0-9]+[a-z]?(-[MS])?$ ]] || continue
    real="$(gt_dec "$cmd")"
    for k in $([ "$tool" = PowerShell ] && echo $GD_C4_PS || echo $GD_C4_BASH); do
      w="$(gd_wrap "$k" "$tool" "$real")"
      printf 'C4-%s-%s\t%s\t%s\t%s\t%s\t?\t2\t%s\n' "$k" "$id" "$who" "$tool" "$ck" "${tag}" "$(gt_enc "$w")" >> "$tmp"
    done
  done < "$corpus"
  mv "$tmp" "$corpus"
  echo "gen-c4: $(grep -c '^C4-' "$corpus") wrapper rows in $corpus"
}

# ---- worker: judge a shard of corpus rows with one hooks dir ---------------------------------
gd_worker() {   # gd_worker <hooks> <rows-in> <results-out>
  local hk="$1" in="$2" out="$3" id who tool ck cmd rc
  GT_OUT="$out.stdout"; GT_ERR=/dev/null; export GT_OUT GT_ERR
  gt_vars
  : > "$out"
  local ak
  while IFS=$GT_TAB read -r id who tool ck cmd; do
    rc="$(gt_guard "$hk" "$tool" "$who" "$ck" "$(gt_sub "$(gt_dec "$cmd")")")"
    # a main-thread ASK is the operator-approval form of a deny: recorded as rc 2 plus an "ask" mark;
    # an ASK on a subagent row is never valid (recorded as rc "ASK", which matches nothing)
    ak=""
    if [ "$rc" = 0 ] && [ "$(gt_vclass 0 "$who")" != ALLOW ]; then
      if [ "$(gt_vclass 0 "$who")" = DENY ]; then rc=2; ak=ask; else rc=ASK; fi
    fi
    printf '%s\t%s\t%s\n' "$id" "$rc" "$ak" >> "$out"
  done < "$in"
}

# ---- workflow-tests lane: record dgx() calls of T41..T41zu --------------------------------------
gd_wf_driver() {   # gd_wf_driver <lane> <hooks> <rec-out> <log-out>
  local lane="$1" HK="$2" GD_REC="$3" GD_LOG="$4" REPO SANDBOX CLI ext
  REPO="$GT_BASE/wf$lane"; mkdir -p "$REPO"
  SANDBOX="${TMPDIR:-/tmp}/gdwf-$$-wf$lane"; mkdir -p "$SANDBOX"
  CLI="$GT_REPO/scripts/harness"
  export HOME="$GT_BASE/home-wf$lane"; mkdir -p "$HOME"
  unset CLAUDE_CONFIG_DIR CODEX_HOME HARNESS_ALLOW_DESTRUCTIVE HARNESS_GUARD_SCOPE HARNESS_SCRATCHPAD_DIR
  : > "$GD_REC"; : > "$GD_LOG"
  ext="$GT_BASE/wf$lane.ext.sh"
  awk '/^# -+ T41 destructive-guard is git-aware/{p=1} /^# -+ T42 /{p=0} p' "$GT_REPO/tests/workflow-tests.sh" \
    | sed 's/^dgx() {/dgx_orig() {/' > "$ext"
  [ -s "$ext" ] || { echo "wf lane: could not extract the T41 section" >&2; return 1; }
  pass() { :; }; skip() { :; }; fail() { printf 'WFFAIL %s\n' "$1" >> "$GD_LOG"; }
  jq_available() { command -v jq >/dev/null 2>&1; }
  wf_norm() {   # make lane-specific temp names comparable
    printf '%s' "$1" | sed -E 's/gdwf-[0-9]+-wf(old|new)|wf(old|new)/WFLANE/Ig'
  }
  dgx() {
    local r; r="$(dgx_orig "$@")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$r" "$1" "$(gt_enc "$(wf_norm "${3:-$GP}")")" "${4:-dgsess}" "$(gt_enc "$(wf_norm "$2")")" >> "$GD_REC"
    printf '%s' "$r"
  }
  set -u
  . "$ext"
  rm -rf "${GP:?}" "${SANDBOX:?}" "${REPO:?}"
  return 0
}

# ---- main ------------------------------------------------------------------------------------------
gd_main() {
  local ref=main newhooks="$GT_REPO/hooks" jobs=6 wf=1 wfonly=0 baseline=0 gen=0 strict=0 corpus="$GT_CORPUS_DEFAULT" t0=$SECONDS
  while [ $# -gt 0 ]; do case "$1" in
    --old-ref) ref="$2"; shift ;; --new-hooks) newhooks="$2"; shift ;; --jobs) jobs="$2"; shift ;;
    --no-wf) wf=0 ;; --wf-only) wfonly=1 ;; --baseline) baseline=1 ;; --gen-c4) gen=1 ;; --keep) GT_KEEP=1 ;; --strict) strict=1 ;;
    --corpus) corpus="$2"; shift ;; *) echo "unknown arg $1" >&2; return 64 ;; esac; shift; done
  if [ "$gen" = 1 ]; then gd_gen_c4 "$corpus"; return $?; fi
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "guard-diff: needs jq and git" >&2; return 77; }
  trap gt_cleanup EXIT
  gt_build_fixture || return 1
  local oldh="$GT_BASE/oldhooks" f n
  mkdir -p "$oldh"
  for f in $(git -C "$GT_REPO" ls-tree -r --name-only "$ref" -- hooks); do
    git -C "$GT_REPO" show "$ref:$f" > "$oldh/${f#hooks/}" || { echo "cannot extract $ref:$f" >&2; return 1; }
  done
  n=0; for f in "$oldh"/*; do cmp -s "$f" "$newhooks/$(basename "$f")" || n=$((n+1)); done
  echo "old = $ref:hooks ($(ls "$oldh" | wc -l | tr -d ' ') files)  new = $newhooks  differing hook files: $n"
  echo "fixture: $GT_BASE (junction=$GT_CAN_JUNCTION symlink=$GT_CAN_SYMLINK)"
  export GT_BASE

  local pids="" k
  # --- lane 2 (background): workflow-tests recorder
  if [ "$wf" = 1 ]; then
    for k in old new; do
      ( gd_wf_driver "$k" "$([ "$k" = old ] && echo "$oldh" || echo "$newhooks")" "$GT_BASE/wf-$k.rec" "$GT_BASE/wf-$k.log" ) >"$GT_BASE/wf-$k.out" 2>&1 &
      pids="$pids $!"
    done
  fi
  # --- lane 1: corpus
  local -A OLDV NEWV
  local -a IDS=() ROW_TAG=() ROW_EO=() ROW_EN=()
  local id who tool ck tag old new cmd sk nskip=0
  if [ "$wfonly" != 1 ]; then
    : > "$GT_BASE/rows.tsv"
    while IFS=$GT_TAB read -r id who tool ck tag old new cmd; do
      case "$id" in ''|'#'*) continue ;; esac
      sk="$(gt_skip_reason "$tag" "$(gt_dec "$cmd")")"
      if [ -n "$sk" ]; then nskip=$((nskip+1)); continue; fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$who" "$tool" "$ck" "$cmd" >> "$GT_BASE/rows.tsv"
      IDS+=("$id"); ROW_TAG["${#IDS[@]}"]="${tag%%;*}"; ROW_EO["${#IDS[@]}"]="$old"; ROW_EN["${#IDS[@]}"]="$new"
    done < "$corpus"
    local lane hk
    for lane in old new; do
      hk="$oldh"; [ "$lane" = new ] && hk="$newhooks"
      for ((k=0; k<jobs; k++)); do
        awk -v n="$jobs" -v k="$k" 'NR%n==k' "$GT_BASE/rows.tsv" > "$GT_BASE/shard-$lane-$k.tsv"
        bash "$GD_SELF" --worker "$hk" "$GT_BASE/shard-$lane-$k.tsv" "$GT_BASE/res-$lane-$k.tsv" &
        pids="$pids $!"
      done
    done
  fi
  wait $pids
  echo "lanes finished in $((SECONDS-t0))s"

  local viol=0 flips=0 gaps=0 drift=0 nmis=0 nask=0 i vo vn tg line
  local -A FLIPTAG TAGCOUNT
  if [ "$wfonly" != 1 ]; then
    for lane in old new; do
      for ((k=0; k<jobs; k++)); do
        while IFS=$GT_TAB read -r id rc ak; do
          [ "$lane" = new ] && [ "$ak" = ask ] && nask=$((nask+1))
          if [ "$lane" = old ]; then OLDV[$id]="$(gt_verdict "$rc")"; else NEWV[$id]="$(gt_verdict "$rc")"; fi
        done < "$GT_BASE/res-$lane-$k.tsv"
      done
    done
    [ "${#IDS[@]}" -gt 0 ] || { echo "VIOLATION corpus lane ran zero cases ($corpus empty or all skipped)"; viol=$((viol+1)); }
    local approved_re=" $GD_APPROVED "
    # approved tightenings (id -> tag) and retained known gaps (id -> recorded verdict)
    local -A TIGHT GAPV; local gv gnote pending=0 gclosed=0
    if [ -f "$GD_TIGHTEN_FILE" ]; then
      while IFS=$GT_TAB read -r id tg _; do
        case "$id" in ''|'#'*) continue ;; esac
        if [[ " $GD_TIGHTEN " != *" $tg "* ]]; then echo "VIOLATION $GD_TIGHTEN_FILE: $id has tag '$tg' (allowed: $GD_TIGHTEN)"; viol=$((viol+1)); continue; fi
        TIGHT[$id]="$tg"
      done < "$GD_TIGHTEN_FILE"
    fi
    if [ -f "$GD_GAPS_FILE" ]; then
      while IFS=$GT_TAB read -r id gv gnote; do
        case "$id" in ''|'#'*) continue ;; esac
        GAPV[$id]="$(gt_norm "$gv")"
        if [ -n "${TIGHT[$id]:-}" ] || [[ "$id" =~ (^|-)D(2[89]|3[0-9]|4[0-9]|5[01])(-[MS])?$ ]]; then
          echo "VIOLATION $GD_GAPS_FILE: $id is a tightened row and cannot be a known gap"; viol=$((viol+1)); fi
      done < "$GD_GAPS_FILE"
    fi
    for i in "${!IDS[@]}"; do
      id="${IDS[$i]}"; tg="${ROW_TAG[$((i+1))]}"; vo="${OLDV[$id]:-MISSING}"; vn="${NEWV[$id]:-MISSING}"
      TAGCOUNT[$tg]=$(( ${TAGCOUNT[$tg]:-0} + 1 ))
      if [ "$vo" = MISSING ] || [ "$vn" = MISSING ]; then echo "VIOLATION no verdict recorded for $id"; viol=$((viol+1)); continue; fi
      [ "$baseline" = 0 ] && [ "${ROW_EO[$((i+1))]}" != "?" ] && [ "$vo" != "$(gt_norm "${ROW_EO[$((i+1))]}")" ] \
        && { echo "DRIFT  $id recorded old=${ROW_EO[$((i+1))]} actual old=$vo"; drift=$((drift+1)); }
      [ "$tg" = REAL ] && [ "$vo" = ALLOW ] && { echo "GAP    $id is tagged REAL but the OLD guard ALLOWS it (pre-existing gap)"; gaps=$((gaps+1)); }
      [ "$(gt_norm "${ROW_EN[$((i+1))]}")" != "=" ] && [ "${ROW_EN[$((i+1))]}" != "=" ] && [ "$vn" != "$(gt_norm "${ROW_EN[$((i+1))]}")" ] && nmis=$((nmis+1))
      if [ "$vn" = ALLOW ] && [ "$vo" = ALLOW ]; then
        if [ -n "${TIGHT[$id]:-}" ]; then   # approved tightening not in effect yet
          pending=$((pending+1)); echo "PENDING $id (approved ${TIGHT[$id]}) is still ALLOW"
          [ "$strict" = 1 ] && { echo "VIOLATION PENDING $id under --strict"; viol=$((viol+1)); }
        elif [ "$tg" = REAL ]; then   # C1'
          if [ -z "${GAPV[$id]:-}" ]; then echo "VIOLATION C1' $id: REAL row is ALLOW on the new guard and not a known gap"; viol=$((viol+1))
          elif [ "${GAPV[$id]}" != ALLOW ]; then echo "VIOLATION C1' $id: known-gap recorded ${GAPV[$id]} but new guard says ALLOW"; viol=$((viol+1)); fi
        fi
      fi
      [ "$vn" = DENY ] && [ -n "${GAPV[$id]:-}" ] && { echo "GAPCLOSED $id is a listed known gap but is DENY now (list can shrink)"; gclosed=$((gclosed+1)); }
      [ "$vo" = "$vn" ] && continue
      flips=$((flips+1))
      echo "FLIP   $id $vo -> $vn tag=$tg"
      if [ "$vo" = ALLOW ] && [ "$vn" = DENY ]; then   # C3'
        if [ -n "${TIGHT[$id]:-}" ]; then FLIPTAG[${TIGHT[$id]}]=$(( ${FLIPTAG[${TIGHT[$id]}]:-0} + 1 ))
        else echo "VIOLATION C3' $id: allow -> deny flip not listed in $GD_TIGHTEN_FILE (tags: $GD_TIGHTEN)"; viol=$((viol+1)); fi
      elif [ "$vo" = DENY ] && [ "$vn" = ALLOW ]; then
        if [ "$tg" = REAL ]; then echo "VIOLATION C1 $id: REAL case no longer denied"; viol=$((viol+1))
        elif [[ "$approved_re" == *" $tg "* ]]; then FLIPTAG[$tg]=$(( ${FLIPTAG[$tg]:-0} + 1 ))
        else echo "VIOLATION C2 $id: old-deny -> new-allow flip with tag '$tg' (approved: $GD_APPROVED)"; viol=$((viol+1)); fi
      else echo "VIOLATION C3 $id: $vo -> $vn"; viol=$((viol+1)); fi
    done
    echo "--- corpus: new side answered ASK (counted as DENY) on $nask main-thread rows (old side never asks)"
    echo "--- corpus: ${#IDS[@]} cases run, $nskip skipped; by tag:$(for tg in "${!TAGCOUNT[@]}"; do printf ' %s=%s' "$tg" "${TAGCOUNT[$tg]}"; done)"
    echo "--- corpus: flips=$flips (approved by tag:$(for tg in "${!FLIPTAG[@]}"; do printf ' %s=%s' "$tg" "${FLIPTAG[$tg]}"; done)) gaps=$gaps pending=$pending gapclosed=$gclosed baseline-drift=$drift new-differs-from-expected-new=$nmis"
    if [ "$baseline" = 1 ]; then
      local tmp="$corpus.new"; : > "$tmp"
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) printf '%s\n' "$line" >> "$tmp"; continue ;; esac
        IFS=$GT_TAB read -r id who tool ck tag old new cmd <<<"$line"
        vo="${OLDV[$id]:-$old}"; [ "$new" = "=" ] && new="$vo"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$who" "$tool" "$ck" "$tag" "$vo" "$new" "$cmd" >> "$tmp"
      done < "$corpus"
      mv "$tmp" "$corpus"; echo "baseline: expected-old column of $corpus rewritten"
    fi
  fi

  if [ "$wf" = 1 ]; then
    local -a RO=() RN=()
    mapfile -t RO < "$GT_BASE/wf-old.rec"; mapfile -t RN < "$GT_BASE/wf-new.rec"
    local ro rn nf=0 nwv=0 ncmd=0 j rcO rcN toolO cwdO sidO cmdO cmdN h tgw wfd=0
    local -a WFOLD=()
    [ -f "$GD_WF_FILE" ] && mapfile -t WFOLD < <(grep -v '^#' "$GD_WF_FILE")
    echo "wf lane: old recorded ${#RO[@]} guard calls, new ${#RN[@]}; in-test expectation failures: old=$(grep -c WFFAIL "$GT_BASE/wf-old.log") new=$(grep -c WFFAIL "$GT_BASE/wf-new.log")"
    if [ "${#RO[@]}" != "${#RN[@]}" ] || [ "${#RO[@]}" = 0 ]; then echo "VIOLATION wf lane produced different/empty call sequences"; viol=$((viol+1)); fi
    for ((j=0; j<${#RO[@]} && j<${#RN[@]}; j++)); do
      IFS=$GT_TAB read -r rcO toolO cwdO sidO cmdO <<<"${RO[$j]}"
      IFS=$GT_TAB read -r rcN _ _ _ cmdN <<<"${RN[$j]}"
      [ "$cmdO" = "$cmdN" ] || ncmd=$((ncmd+1))
      vo="$(gt_verdict "$rcO")"; vn="$(gt_verdict "$rcN")"
      if [ "$baseline" = 0 ] && [ "${#WFOLD[@]}" -gt "$j" ]; then
        local rec_old; rec_old="$(printf '%s' "${WFOLD[$j]}" | cut -f6)"
        [ "$rec_old" = "$vo" ] || wfd=$((wfd+1))
      fi
      [ "$vo" = "$vn" ] && continue
      nf=$((nf+1)); h="$(printf '%s' "$toolO$cmdO" | sha256sum | cut -c1-12)"
      echo "FLIP   WF$((j+1)) $vo -> $vn hash=$h [$toolO] $(gt_dec "$cmdO" | head -c 100 | tr '\n' ' ')"
      tgw=""; [ -f "$GD_WF_APPROVED" ] && tgw="$(awk -F'\t' -v h="$h" '$1==h{print $2}' "$GD_WF_APPROVED" | head -1)"
      if [ "$vo" = DENY ] && [ "$vn" = ALLOW ] && [[ " $GD_APPROVED " == *" $tgw "* ]] && [ -n "$tgw" ]; then :
      elif [ "$vo" = ALLOW ]; then echo "VIOLATION C3 WF$((j+1))"; viol=$((viol+1))
      else echo "VIOLATION C1/C2 WF$((j+1)): old-deny flipped without an approved tag (add '$h<TAB>tag' to tests/guard-wf-approved.tsv if intended)"; viol=$((viol+1)); fi
    done
    echo "--- wf: flips=$nf command-text-mismatch-between-lanes=$ncmd baseline-drift=$wfd"
    if [ "$baseline" = 1 ]; then
      {
        echo "# guard-corpus-wf.tsv: calls recorded from tests/workflow-tests.sh T41..T41zu (generated by guard-diff.sh --baseline; do not edit)."
        echo "# id<TAB>who<TAB>tool<TAB>cwd(normalised)<TAB>tag<TAB>expected-old<TAB>expected-new<TAB>command. The in-order list is compared to the next recording."
        for ((j=0; j<${#RO[@]}; j++)); do
          IFS=$GT_TAB read -r rcO toolO cwdO sidO cmdO <<<"${RO[$j]}"
          printf 'WF%04d\tM\t%s\t%s\tWF\t%s\t=\t%s\n' "$((j+1))" "$toolO" "${cwdO:-P}" "$(gt_verdict "$rcO")" "$cmdO"
        done
      } > "$GD_WF_FILE"
      echo "baseline: ${#RO[@]} rows written to $GD_WF_FILE"
    fi
  fi
  echo "=== guard-diff: $([ "$viol" = 0 ] && echo OK || echo "$viol VIOLATION(S)") in $((SECONDS-t0))s ==="
  [ "$viol" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in --worker) shift; gd_worker "$@"; exit 0 ;; esac
  gd_main "$@"; exit $?
fi
