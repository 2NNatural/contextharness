#!/usr/bin/env bash
# Regression suite for install.sh. Runs entirely in a sandbox HOME under mktemp;
# never touches the real ~/.claude. Exits 0 only if all tests pass.
set -u

REPO="${HARNESS_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# Abort before any test if the sandbox cannot be created: an empty SANDBOX would point every
# "$SANDBOX/..." path at the filesystem root.
SANDBOX="$(mktemp -d 2>/dev/null)" || SANDBOX=""
case "$SANDBOX" in /?*) ;; *) echo "FATAL: cannot create a sandbox directory (mktemp -d failed; is TMPDIR writable?); no test was run" >&2; exit 2 ;; esac
[ -d "$SANDBOX" ] && [ -w "$SANDBOX" ] || { echo "FATAL: sandbox $SANDBOX is not a writable directory; no test was run" >&2; exit 2; }
trap 'rm -rf "${SANDBOX:?}"' EXIT
# No test may install software or use the network: the installer skips installing agy.
export HARNESS_NO_AGY_INSTALL=1
# Skip install.sh's live tier probe for the whole suite: it shells out to the
# real `claude` CLI (up to 25s) on every run without --top-model, ~21 times.
# The T16 and T20 tests explicitly unset it so they still exercise the real fallback path.
export HARNESS_SKIP_PROBE=1
# The suite sandboxes via HOME; a CLAUDE_CONFIG_DIR from the caller would defeat that.
unset CLAUDE_CONFIG_DIR CODEX_HOME
run() { HOME="$1" bash "$REPO/install.sh" >/dev/null 2>&1; }
file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}
# Scoped run: --only <regex> (or HARNESS_TEST_ONLY) reports only tests whose id (first word of the
# message) matches; others stay silent and uncounted. Non-matching sections are not run at all: both
# files are re-generated through tests/filter-sections.awk (prelude + "# @setup" blocks + sections that
# contain a matching id) and that copy is run. Granularity is the section; no filter = original code path.
ONLY="${HARNESS_TEST_ONLY:-}"
while [ $# -gt 0 ]; do case "$1" in --only) ONLY="${2:-}"; shift;; esac; shift; done
if [ -n "$ONLY" ] && [ -z "${HARNESS_FILTERED:-}" ]; then
  mkdir -p "$SANDBOX/filtered"; export HARNESS_TEST_ONLY="$ONLY" HARNESS_FILTERED=1 HARNESS_REPO="$REPO"
  awk -f "$REPO/tests/filter-sections.awk" < "$REPO/tests/workflow-tests.sh" > "$SANDBOX/filtered/workflow-tests.sh"
  awk -f "$REPO/tests/filter-sections.awk" < "${BASH_SOURCE[0]}" > "$SANDBOX/filtered/run-tests.sh"
  export HARNESS_WF_SRC="$SANDBOX/filtered/workflow-tests.sh"
  [ -n "${HARNESS_KEEP_FILTERED:-}" ] && cp -r "$SANDBOX/filtered/." "$HARNESS_KEEP_FILTERED/"
  bash "$SANDBOX/filtered/run-tests.sh"; exit $?
fi
sel() { [ -z "$ONLY" ] || { local id="${1%% *}"; [[ $id =~ $ONLY ]]; }; }
P=0; F=0; S=0
pass() { sel "$1" || return 0; echo "PASS: $1"; P=$((P+1)); }
fail() { sel "$1" || return 0; echo "FAIL: $1"; F=$((F+1)); }
skip() { sel "$1" || return 0; echo "SKIP: $1"; S=$((S+1)); }

# Detect symlink support directly rather than sniffing uname: Git Bash's
# `ln -s` silently copies instead of symlinking without elevated privileges
# or Developer Mode on Windows, which would otherwise make T10 a false fail.
symlinks_supported() {
  local probe_dir target link ok
  probe_dir="$(mktemp -d)"
  target="${probe_dir}/target"
  link="${probe_dir}/link"
  printf 'x' > "${target}"
  ln -s "${target}" "${link}" 2>/dev/null
  ok=1
  [ -L "${link}" ] && ok=0
  rm -rf "${probe_dir}"
  return "${ok}"
}

# Capability probe: is jq available for the settings.json merge tests?
jq_available() { command -v jq >/dev/null 2>&1; }

# Detect whether chmod 000 makes a file look unreadable, either by blocking
# reads or by clearing its mode bits (install.sh checks both, so root, which
# can read anything, still sees mode 000). On NTFS (including via Git
# Bash/MSYS), chmod 000 does neither, which would make T14 a false fail.
chmod_000_enforced() {
  local probe_file ok mode
  probe_file="$(mktemp)"
  printf 'x' > "${probe_file}"
  chmod 000 "${probe_file}"
  ok=1
  cat "${probe_file}" >/dev/null 2>&1 || ok=0
  mode="$(stat -c '%a' "${probe_file}" 2>/dev/null || stat -f '%Lp' "${probe_file}" 2>/dev/null)"
  case "${mode}" in 0|00|000|0000) ok=0 ;; esac
  chmod 644 "${probe_file}"
  rm -f "${probe_file}"
  return "${ok}"
}

# T1 fresh install
H="$SANDBOX/t1"; mkdir -p "$H"; run "$H"
[ "$(ls "$H/.claude/agents" | sort | tr '\n' ' ')" = "architect.md executor.md oracle.md scout.md verifier.md " ] && pass "T1 five agents installed" || fail "T1 agents"
[ "$(grep -cxF '<!-- model-harness:start -->' "$H/.claude/CLAUDE.md")" = 1 ] && pass "T1 exactly one block" || fail "T1 block count"

# T2 idempotency
cp "$H/.claude/CLAUDE.md" "$SANDBOX/before"; run "$H"
cmp -s "$SANDBOX/before" "$H/.claude/CLAUDE.md" && pass "T2 second run byte-identical" || fail "T2 not idempotent"

# T3/T4 user content above and below the block preserved through replace
H="$SANDBOX/t3"; mkdir -p "$H/.claude"
printf '# personal\nabove content\n' > "$H/.claude/CLAUDE.md"; run "$H"
printf '\n# trailing\nbelow content\n' >> "$H/.claude/CLAUDE.md"; run "$H"
grep -q 'above content' "$H/.claude/CLAUDE.md" && grep -q 'below content' "$H/.claude/CLAUDE.md" \
  && [ "$(grep -cxF '<!-- model-harness:start -->' "$H/.claude/CLAUDE.md")" = 1 ] \
  && pass "T3/T4 content above+below preserved through replace" || fail "T3/T4 content lost"

# T5 pre-existing file without trailing newline
H="$SANDBOX/t5"; mkdir -p "$H/.claude"; printf 'no newline' > "$H/.claude/CLAUDE.md"; run "$H"
grep -qx -- '<!-- model-harness:start -->' "$H/.claude/CLAUDE.md" && pass "T5 marker on its own line" || fail "T5 marker merged"

# T6 rules-file update flows through on re-run
W="$SANDBOX/repo"; cp -R "$REPO" "$W"; rm -rf "$W/.claude" "$W/.git"
H="$SANDBOX/t6"; mkdir -p "$H"; HOME="$H" bash "$W/install.sh" >/dev/null 2>&1
sed 's/^# ContextHarness$/# ContextHarness v2-marker/' "$W/core/CORE.md" > "$W/core/CORE.md.new" \
  && mv "$W/core/CORE.md.new" "$W/core/CORE.md"
HOME="$H" bash "$W/install.sh" >/dev/null 2>&1
grep -q 'Harness v2' "$H/.claude/CLAUDE.md" && pass "T6 updated rules replace old block" || fail "T6 stale block"

# T7 orphan start marker -> refuse, file untouched
H="$SANDBOX/t7"; mkdir -p "$H/.claude"
printf 'above\n<!-- model-harness:start -->\nstale\nmust survive\n' > "$H/.claude/CLAUDE.md"
cp "$H/.claude/CLAUDE.md" "$SANDBOX/t7.orig"
if run "$H"; then fail "T7 should have refused (exited 0)"; else
  cmp -s "$SANDBOX/t7.orig" "$H/.claude/CLAUDE.md" && pass "T7 orphan start: refused, file untouched" || fail "T7 refused but file modified"
fi

# T8 duplicate blocks -> refuse, file untouched
H="$SANDBOX/t8"; mkdir -p "$H"; run "$H"
awk '/^<!-- model-harness:start -->$/{f=1} f; /^<!-- model-harness:end -->$/{f=0}' "$H/.claude/CLAUDE.md" > "$SANDBOX/t8.blk"; cat "$SANDBOX/t8.blk" >> "$H/.claude/CLAUDE.md"
cp "$H/.claude/CLAUDE.md" "$SANDBOX/t8.orig"
if run "$H"; then fail "T8 should refuse on 2 blocks"; else
  cmp -s "$SANDBOX/t8.orig" "$H/.claude/CLAUDE.md" && pass "T8 duplicate blocks: refused, untouched" || fail "T8 modified"
fi

# T9 out-of-order markers -> refuse
H="$SANDBOX/t9"; mkdir -p "$H/.claude"
printf '<!-- model-harness:end -->\nmiddle\n<!-- model-harness:start -->\ntail\n' > "$H/.claude/CLAUDE.md"
if run "$H"; then fail "T9 should refuse out-of-order markers"; else pass "T9 out-of-order markers: refused"; fi

# T10 symlinked CLAUDE.md preserved (dotfile-repo setups)
if symlinks_supported; then
  H="$SANDBOX/t10"; mkdir -p "$H/.claude" "$SANDBOX/dotfiles"
  printf 'dotfile content\n' > "$SANDBOX/dotfiles/CLAUDE.md"
  ln -s "$SANDBOX/dotfiles/CLAUDE.md" "$H/.claude/CLAUDE.md"
  run "$H"; run "$H"
  [ -L "$H/.claude/CLAUDE.md" ] && grep -q 'model-harness:start' "$SANDBOX/dotfiles/CLAUDE.md" \
    && grep -q 'dotfile content' "$SANDBOX/dotfiles/CLAUDE.md" \
    && pass "T10 symlink preserved, target updated" || fail "T10 symlink severed"
else
  skip "T10 (symlinks unsupported on this platform)"
fi

# T11 permissions preserved through replace
H="$SANDBOX/t11"; mkdir -p "$H"; run "$H"; chmod 644 "$H/.claude/CLAUDE.md"; run "$H"
perms=$(file_mode "$H/.claude/CLAUDE.md")
[ "$perms" = "644" ] && pass "T11 perms preserved (644)" || fail "T11 perms changed: $perms"

# T12 marker mentioned in prose (substring) does NOT trigger replace
H="$SANDBOX/t12"; mkdir -p "$H/.claude"
printf 'docs: the block sits between `<!-- model-harness:start -->` markers\n' > "$H/.claude/CLAUDE.md"
run "$H"
grep -q 'docs: the block' "$H/.claude/CLAUDE.md" \
  && [ "$(grep -cxF '<!-- model-harness:start -->' "$H/.claude/CLAUDE.md")" = 1 ] \
  && pass "T12 prose mention ignored; real block appended" || fail "T12 substring false-positive"

# T13 missing agents/ -> clear upfront error
W2="$SANDBOX/repo2"; mkdir -p "$W2"; cp "$REPO/install.sh" "$W2/"; cp -R "$REPO/core" "$W2/"
H="$SANDBOX/t13"; mkdir -p "$H"
if HOME="$H" bash "$W2/install.sh" >/dev/null 2>"$SANDBOX/t13.err"; then fail "T13 should error"; else
  grep -q 'agents not found' "$SANDBOX/t13.err" && pass "T13 missing agents/: clear error" || fail "T13 wrong error: $(cat "$SANDBOX/t13.err")"
fi

# T14 unreadable rules file -> upfront error, CLAUDE.md untouched
if chmod_000_enforced; then
  W3="$SANDBOX/repo3"; cp -R "$REPO" "$W3"; rm -rf "$W3/.git" "$W3/.claude"; chmod 000 "$W3/core/CORE.md"
  H="$SANDBOX/t14"; mkdir -p "$H"
  if HOME="$H" bash "$W3/install.sh" >/dev/null 2>"$SANDBOX/t14.err"; then fail "T14 should error"; else
    grep -q 'cannot read' "$SANDBOX/t14.err" && pass "T14 unreadable rules: upfront error" || fail "T14 wrong error"
  fi
  chmod 644 "$W3/core/CORE.md"
else
  skip "T14 (chmod 000 unreadable-file enforcement unsupported on this platform)"
fi

# T15: --top-model opus rewrites installed oracle.md; re-run with --top-model fable restores it
H="$SANDBOX/t15"; mkdir -p "$H"
HOME="$H" bash "$REPO/install.sh" --top-model opus >/dev/null 2>&1
installed_oracle="$H/.claude/agents/oracle.md"
if grep -qx 'model: opus' "$installed_oracle" \
   && ! grep -q 'claude-fable-5' "$installed_oracle" \
   && grep -qx 'model: claude-fable-5-2\[1m\]' "$REPO/agents/oracle.md"; then
  pass "T15a opus: installed oracle has model: opus, repo copy unchanged"
else
  fail "T15a opus: installed oracle model wrong or repo copy modified"
fi
# Now switch back to fable in the same HOME
HOME="$H" bash "$REPO/install.sh" --top-model fable >/dev/null 2>&1
if grep -qx 'model: claude-fable-5-2\[1m\]' "$installed_oracle"; then
  pass "T15b fable: re-run restores installed oracle to model: claude-fable-5-2[1m]"
else
  fail "T15b fable: installed oracle not restored"
fi

# T16: no flag, stdin not a TTY -> defaults to fable silently
# Strip ANTHROPIC_API_KEY and claude CLI from PATH so probe is deterministically inconclusive.
H="$SANDBOX/t16"; mkdir -p "$H"
env -u ANTHROPIC_API_KEY -u HARNESS_SKIP_PROBE HOME="$H" PATH="/usr/bin:/bin" bash "$REPO/install.sh" </dev/null >/dev/null 2>&1
if grep -qx 'model: claude-fable-5-2\[1m\]' "$H/.claude/agents/oracle.md"; then
  pass "T16 non-TTY default: installed oracle retains model: claude-fable-5-2[1m]"
else
  fail "T16 non-TTY default: installed oracle wrong"
fi

# T17: --top-model with invalid value -> exits non-zero, prints error, installs nothing
H="$SANDBOX/t17"; mkdir -p "$H"
if HOME="$H" bash "$REPO/install.sh" --top-model gpt5 >/dev/null 2>"$SANDBOX/t17.err"; then
  fail "T17 should exit non-zero for invalid --top-model"
else
  if grep -qiE 'fable|opus' "$SANDBOX/t17.err"; then
    pass "T17 invalid --top-model: exits non-zero, error mentions valid values"
  else
    fail "T17 invalid --top-model: exited non-zero but error doesn't mention valid values: $(cat "$SANDBOX/t17.err")"
  fi
fi

# T18: skill file installs into the sandbox HOME
H="$SANDBOX/t18"; mkdir -p "$H"; run "$H"
if [ -f "$H/.claude/skills/routing-refresh/SKILL.md" ] \
   && grep -q 'name: routing-refresh' "$H/.claude/skills/routing-refresh/SKILL.md"; then
  pass "T18 routing-refresh skill installed to HOME"
else
  fail "T18 skill not installed"
fi

# T19: skills copy is idempotent (second run byte-identical)
cp "$H/.claude/skills/routing-refresh/SKILL.md" "$SANDBOX/t19.before"; run "$H"
cmp -s "$SANDBOX/t19.before" "$H/.claude/skills/routing-refresh/SKILL.md" \
  && pass "T19 skill install idempotent" || fail "T19 skill changed on re-run"

# T20: tier probe falls back to fable when no API access (non-TTY, no key, no claude CLI)
H="$SANDBOX/t20"; mkdir -p "$H"
env -u ANTHROPIC_API_KEY -u HARNESS_SKIP_PROBE HOME="$H" PATH="/usr/bin:/bin" \
  bash "$REPO/install.sh" </dev/null >/dev/null 2>&1
if grep -qx 'model: claude-fable-5-2\[1m\]' "$H/.claude/agents/oracle.md"; then
  pass "T20 no-API probe falls back to fable"
else
  fail "T20 probe fallback wrong: $(grep '^model:' "$H/.claude/agents/oracle.md")"
fi

# T21: install.sh neither creates the Codex toggle nor clobbers an existing one
H="$SANDBOX/t21"; mkdir -p "$H"; run "$H"
[ ! -e "$H/.claude/codex-routing.on" ] && pass "T21a fresh install leaves Codex toggle OFF (absent)" || fail "T21a toggle created"
touch "$H/.claude/codex-routing.on"; run "$H"
[ -e "$H/.claude/codex-routing.on" ] && pass "T21b re-run preserves Codex toggle" || fail "T21b toggle clobbered"

# T22 default install does NOT create the hook or touch settings.json
H="$SANDBOX/t22"; mkdir -p "$H"; run "$H"
[ ! -e "$H/.claude/hooks/context-meter.sh" ] && [ ! -e "$H/.claude/settings.json" ] \
  && pass "T22 default install leaves hook + settings.json absent" || fail "T22 hook/settings created by default"

# T23 --with-context-hook installs the script executable
# (--top-model opus pinned throughout T23-T26 to skip the live tier probe,
#  which shells out to a real `claude` CLI if present and can mutate the
#  sandbox settings.json as an unrelated side effect — irrelevant here but
#  would make the settings-merge assertions below non-deterministic.)
H="$SANDBOX/t23"; mkdir -p "$H"
HOME="$H" bash "$REPO/install.sh" --top-model opus --with-context-hook >/dev/null 2>&1
[ -f "$H/.claude/hooks/context-meter.sh" ] && [ -x "$H/.claude/hooks/context-meter.sh" ] \
  && pass "T23 hook script installed + executable" || fail "T23 hook not installed"

# T24 settings.json merge: valid JSON, our command present, idempotent
if jq_available; then
  grep -q 'context-meter.sh' "$H/.claude/settings.json" \
    && jq empty "$H/.claude/settings.json" 2>/dev/null \
    && pass "T24a settings.json merged, valid, references hook" || fail "T24a merge/validity"
  cp "$H/.claude/settings.json" "$SANDBOX/t24.before"
  HOME="$H" bash "$REPO/install.sh" --top-model opus --with-context-hook >/dev/null 2>&1
  cmp -s "$SANDBOX/t24.before" "$H/.claude/settings.json" \
    && pass "T24b merge idempotent (second run byte-identical)" || fail "T24b not idempotent"
else
  skip "T24 (jq unavailable — settings merge path skipped)"
fi

# T25 merge preserves pre-existing user settings.json content (model + a user hook)
if jq_available; then
  H="$SANDBOX/t25"; mkdir -p "$H/.claude"
  printf '{"model":"opus","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"/usr/bin/true"}]}]}}\n' \
    > "$H/.claude/settings.json"
  HOME="$H" bash "$REPO/install.sh" --top-model opus --with-context-hook >/dev/null 2>&1
  jq empty "$H/.claude/settings.json" 2>/dev/null \
    && [ "$(jq -r '.model' "$H/.claude/settings.json")" = "opus" ] \
    && grep -q '/usr/bin/true' "$H/.claude/settings.json" \
    && grep -q 'context-meter.sh' "$H/.claude/settings.json" \
    && pass "T25 existing settings + user hook preserved through merge" || fail "T25 user settings clobbered"
else
  skip "T25 (jq unavailable)"
fi

# T26 --remove-context-hook strips our entry, keeps user content, removes script
if jq_available; then
  HOME="$H" bash "$REPO/install.sh" --top-model opus --remove-context-hook >/dev/null 2>&1
  [ ! -e "$H/.claude/hooks/context-meter.sh" ] \
    && jq empty "$H/.claude/settings.json" 2>/dev/null \
    && ! grep -q 'context-meter.sh' "$H/.claude/settings.json" \
    && grep -q '/usr/bin/true' "$H/.claude/settings.json" \
    && [ "$(jq -r '.model' "$H/.claude/settings.json")" = "opus" ] \
    && pass "T26 remove: hook gone, user settings intact" || fail "T26 remove wrong"
else
  skip "T26 (jq unavailable)"
fi

# T27 hook logic: above-band prints [context: ~N%], below-band prints nothing
HOOK="$REPO/hooks/context-meter.sh"
if jq_available && [ -f "$HOOK" ]; then
  TJ="$SANDBOX/t27.jsonl"
  printf '%s\n' '{"type":"assistant","isSidechain":false,"message":{"model":"claude-fable-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":900000,"output_tokens":0}}}' > "$TJ"
  out="$(printf '{"session_id":"t27a","transcript_path":"%s"}' "$TJ" \
         | TMPDIR="$SANDBOX/t27state_a" bash "$HOOK" 2>/dev/null)"
  echo "$out" | grep -qE '\[context: ~9[0-9]%\]' && pass "T27a fires above band" || fail "T27a no fire: '$out'"
  printf '%s\n' '{"type":"assistant","isSidechain":false,"message":{"model":"claude-fable-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":100000,"output_tokens":0}}}' > "$TJ"
  out="$(printf '{"session_id":"t27b","transcript_path":"%s"}' "$TJ" \
         | TMPDIR="$SANDBOX/t27state_b" bash "$HOOK" 2>/dev/null)"
  [ -z "$out" ] && pass "T27b silent below band" || fail "T27b unexpected output: '$out'"
else
  skip "T27 (jq unavailable or hook missing)"
fi

# T28 Audit Standard propagates into the installed CLAUDE.md and architect.md
H="$SANDBOX/t28"; mkdir -p "$H"
HOME="$H" bash "$REPO/install.sh" --top-model opus >/dev/null 2>&1
if sed -n 's/^description: //p' "$H/.claude/skills/audit/SKILL.md" | grep -q 'syntax + code + unknowns' \
   && awk '/^<!-- model-harness:start -->$/{f=1;next} /^<!-- model-harness:end -->$/{f=0} f' "$H/.claude/CLAUDE.md" | grep -q '`audit`' \
   && [ "$(grep -c -e 'Required output shape' -e 'Pre-live gate' -e 'Claims verified' -e 'Unknowns and how to close them' "$H/.claude/skills/audit/STANDARD.md")" -ge 4 ]; then
  pass "T28a audit trigger in the always-loaded audit description, skill listed in the CLAUDE.md block; full standard (4 integrity markers) in skills/audit/STANDARD.md"
else
  fail "T28a audit trigger or installed STANDARD.md missing/incomplete"
fi
grep -q 'Audit Standard' "$H/.claude/agents/architect.md" \
  && pass "T28b installed architect.md references the Audit Standard" \
  || fail "T28b architect.md missing Audit Standard reference"

# T29 /audit skill installs
[ -f "$H/.claude/skills/audit/SKILL.md" ] && grep -q 'name: audit' "$H/.claude/skills/audit/SKILL.md" \
  && pass "T29 audit skill installed to HOME" || fail "T29 audit skill not installed"

# T30 --init-inventory: creates in CWD, never overwrites, never touches ~/.claude
PROJ="$SANDBOX/t30proj"; mkdir -p "$PROJ"
H="$SANDBOX/t30"; mkdir -p "$H"
( cd "$PROJ" && HOME="$H" bash "$REPO/install.sh" --init-inventory >/dev/null 2>&1 )
if [ -f "$PROJ/INTERFACES.md" ] && grep -q 'Last verified live' "$PROJ/INTERFACES.md"; then
  pass "T30a --init-inventory creates ./INTERFACES.md in the project dir"
else
  fail "T30a --init-inventory did not create INTERFACES.md"
fi
[ ! -d "$H/.claude" ] && pass "T30b --init-inventory never touches ~/.claude" \
  || fail "T30b --init-inventory wrote to ~/.claude"
printf 'MY OWN INVENTORY\n' > "$PROJ/INTERFACES.md"
( cd "$PROJ" && HOME="$H" bash "$REPO/install.sh" --init-inventory >/dev/null 2>&1 )
[ "$(cat "$PROJ/INTERFACES.md")" = "MY OWN INVENTORY" ] \
  && pass "T30c --init-inventory never overwrites an existing file" \
  || fail "T30c --init-inventory clobbered an existing INTERFACES.md"
if ( cd "$PROJ" && HOME="$H" bash "$REPO/install.sh" --init-inventory --top-model opus >/dev/null 2>&1 ); then
  fail "T30d --init-inventory should refuse to combine with other flags"
else
  pass "T30d --init-inventory refuses to combine with other flags"
fi

# T31 destructive-guard opt-in install / merge / remove (mirrors T22-T26)
H="$SANDBOX/t31"; mkdir -p "$H"; run "$H"
[ ! -e "$H/.claude/hooks/destructive-guard.sh" ] \
  && pass "T31a default install leaves the guard absent" || fail "T31a guard installed by default"
HOME="$H" bash "$REPO/install.sh" --top-model opus --with-destructive-guard >/dev/null 2>&1
[ -f "$H/.claude/hooks/destructive-guard.sh" ] && [ -x "$H/.claude/hooks/destructive-guard.sh" ] \
  && pass "T31b guard script installed + executable" || fail "T31b guard not installed"
if jq_available; then
  jq empty "$H/.claude/settings.json" 2>/dev/null \
    && [ "$(jq -r '[.hooks.PreToolUse[]?|select(.matcher=="Bash|PowerShell")|select(any(.hooks[]?; .command|contains("destructive-guard.sh")))]|length' "$H/.claude/settings.json")" -ge 1 ] \
    && grep -q 'destructive-guard.sh' "$H/.claude/settings.json" \
    && pass "T31c PreToolUse Bash|PowerShell registration merged and valid" || fail "T31c guard merge/validity"
  cp "$H/.claude/settings.json" "$SANDBOX/t31.before"
  HOME="$H" bash "$REPO/install.sh" --top-model opus --with-destructive-guard >/dev/null 2>&1
  cmp -s "$SANDBOX/t31.before" "$H/.claude/settings.json" \
    && pass "T31d guard merge idempotent" || fail "T31d guard merge not idempotent"
  HOME="$H" bash "$REPO/install.sh" --top-model opus --with-context-hook >/dev/null 2>&1
  HOME="$H" bash "$REPO/install.sh" --top-model opus --remove-destructive-guard >/dev/null 2>&1
  [ ! -e "$H/.claude/hooks/destructive-guard.sh" ] \
    && jq empty "$H/.claude/settings.json" 2>/dev/null \
    && ! grep -q 'destructive-guard.sh' "$H/.claude/settings.json" \
    && grep -q 'context-meter.sh' "$H/.claude/settings.json" \
    && pass "T31e remove: guard gone, context-meter registration intact" || fail "T31e remove wrong"
  # doctor must not call a real agy (network): a stub that lists the default slug stands in.
  mkdir -p "$SANDBOX/docagy"; printf '#!/bin/sh\necho gemini-4-neon-high\n' > "$SANDBOX/docagy/agy"; chmod +x "$SANDBOX/docagy/agy"
  # Upgrade: an older Bash-only registration makes doctor warn and is replaced (not
  # duplicated) by a plain ./install.sh.
  H="$SANDBOX/t31f"; mkdir -p "$H"; HOME="$H" bash "$REPO/install.sh" --top-model opus --with-destructive-guard >/dev/null 2>&1
  ST="$H/.claude/settings.json"
  jq '.hooks.PreToolUse |= map(if any(.hooks[]?; .command|contains("destructive-guard")) then .matcher="Bash" else . end)' "$ST" > "$ST.t" && mv "$ST.t" "$ST"
  d1="$(PATH="$SANDBOX/docagy:$PATH" HOME="$H" bash "$H/.claude/scripts/harness" doctor 2>&1)"
  HOME="$H" bash "$REPO/install.sh" --top-model opus >/dev/null 2>&1
  d2="$(PATH="$SANDBOX/docagy:$PATH" HOME="$H" bash "$H/.claude/scripts/harness" doctor 2>&1)"
  n="$(jq '[.hooks.PreToolUse[]|select(any(.hooks[]?; .command|contains("destructive-guard.sh")))]|length' "$ST")"
  m="$(jq -r '[.hooks.PreToolUse[]|select(any(.hooks[]?; .command|contains("destructive-guard.sh")))|.matcher]|.[0]' "$ST")"
  printf '%s' "$d1" | grep -q 'destructive-guard: registered for Bash only' && [ "$n" = 1 ] && [ "$m" = "Bash|PowerShell" ] \
    && ! printf '%s' "$d2" | grep -q 'registered for Bash only' \
    && pass "T31f an old Bash-only guard registration: doctor warns; a plain install upgrades it to Bash|PowerShell without duplicating" || fail "T31f upgrade: n=$n m=$m"
  # The guard entry carries "onFailure": "block" and its timeout; an entry with the right
  # matcher but without them is upgraded by a plain install, and doctor warns before.
  H="$SANDBOX/t31g"; mkdir -p "$H"; HOME="$H" bash "$REPO/install.sh" --top-model opus --with-destructive-guard >/dev/null 2>&1
  ST="$H/.claude/settings.json"
  g1="$(jq -c '[.hooks.PreToolUse[]?.hooks[]?|select(.command|contains("destructive-guard.sh"))|{o:.onFailure,t:.timeout}]' "$ST")"
  jq '.hooks.PreToolUse |= map(.hooks |= map(if (.command|contains("destructive-guard")) then del(.onFailure, .timeout) else . end))' "$ST" > "$ST.t" && mv "$ST.t" "$ST"
  d1="$(PATH="$SANDBOX/docagy:$PATH" HOME="$H" bash "$H/.claude/scripts/harness" doctor 2>&1)"
  HOME="$H" bash "$REPO/install.sh" --top-model opus >/dev/null 2>&1
  d2="$(PATH="$SANDBOX/docagy:$PATH" HOME="$H" bash "$H/.claude/scripts/harness" doctor 2>&1)"
  g2="$(jq -c '[.hooks.PreToolUse[]?.hooks[]?|select(.command|contains("destructive-guard.sh"))|{o:.onFailure,t:.timeout}]' "$ST")"
  [ "$g1" = '[{"o":"block","t":60}]' ] && [ "$g2" = '[{"o":"block","t":60}]' ] \
    && printf '%s' "$d1" | grep -q 'onFailure' && ! printf '%s' "$d2" | grep -q 'onFailure' \
    && pass "T31g the guard is registered with \"onFailure\": \"block\" and a 60 s timeout; an entry without them makes doctor warn and is upgraded by a plain install" || fail "T31g: g1=$g1 g2=$g2"
else
  skip "T31c-e (jq unavailable — settings merge path skipped)"
fi

# T32 guard logic: blocked outside scratchpad, allowed inside, escape hatches (mirrors T27)
GUARD="$REPO/hooks/destructive-guard.sh"
if jq_available && [ -f "$GUARD" ]; then
  # A synthetic non-scratch "project" cwd. Cannot use $SANDBOX itself: mktemp -d
  # returns paths under /var/folders (macOS) or $TMPDIR, which the guard's own
  # default SCRATCH_ROOTS already treat as scratch — so anything relative to
  # $SANDBOX would never be flagged as "outside scratch". The guard only does
  # string prefix matching (no filesystem access), so this path need not exist.
  FAKE_PROJ="$REPO/.t32-fake-project"
  gp() { printf '{"tool_name":"Bash","cwd":"%s","tool_input":{"command":%s}}' \
           "$FAKE_PROJ" "$(jq -Rn --arg c "$1" '$c')"; }
  gp 'rm ./NOTES.md' | HARNESS_GUARD_NO_ASK=1 bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 2 ] && pass "T32a blocks rm of a project-relative file" || fail "T32a did not block"
  gp 'rm -rf /tmp/claude-scratch/x' | bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 0 ] && pass "T32b allows rm inside a scratch/temp root" || fail "T32b blocked a scratchpad path"
  gp 'git clean -fd' | HARNESS_GUARD_NO_ASK=1 bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 2 ] && pass "T32c blocks bare git clean (no inspectable target)" || fail "T32c did not block git clean"
  gp 'ls -la' | bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 0 ] && pass "T32d allows a non-destructive command" || fail "T32d blocked a safe command"
  gp 'HARNESS_ALLOW_DESTRUCTIVE=1 rm ./NOTES.md' | bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 0 ] && pass "T32e inline escape hatch allows (main thread)" || fail "T32e escape hatch ignored"
  gp 'rm ./NOTES.md' | HARNESS_ALLOW_DESTRUCTIVE=1 bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 0 ] && pass "T32f env master off switch allows" || fail "T32f env off switch ignored"
  printf '{"tool_name":"Bash","cwd":"%s","agent_id":"a1","agent_type":"executor","tool_input":{"command":"HARNESS_ALLOW_DESTRUCTIVE=1 rm ./NOTES.md"}}' "$FAKE_PROJ" \
    | bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 2 ] && pass "T32g inline hatch refused for a subagent payload" || fail "T32g subagent bypassed the guard"
  out="$(gp 'rm ./NOTES.md' | HARNESS_GUARD_NO_ASK=1 bash "$GUARD" 2>/dev/null)"
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
    && pass "T32h deny emits valid PreToolUse deny JSON on stdout" || fail "T32h bad deny JSON: '$out'"
  out="$(gp 'rm ./NOTES.md' | bash "$GUARD" 2>/dev/null)"
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "ask"' >/dev/null 2>&1 \
    && pass "T32k main thread: the same delete answers ask (Allow/Deny prompt) unless HARNESS_GUARD_NO_ASK=1" || fail "T32k main-thread ask missing: '$out'"
  err="$(gp 'rm ./NOTES.md' | HARNESS_GUARD_NO_ASK=1 bash "$GUARD" 2>&1 >/dev/null)"
  printf '%s' "$err" | grep -q 'HARNESS_ALLOW_DESTRUCTIVE=1' \
    && pass "T32i denial message tells the operator how to proceed" || fail "T32i denial message unhelpful"
  printf 'not json' | bash "$GUARD" >/dev/null 2>&1
  [ $? -eq 0 ] && pass "T32j fails open on an unparseable payload" || fail "T32j failed closed"
else
  skip "T32 (jq unavailable or guard missing)"
fi

# T33 Codex refresh: --refresh-codex gating + scripts/codex-refresh.sh (all stubbed)
# Stubs for codex/npm/powershell go first on PATH so nothing real is called or killed.
STUB="$SANDBOX/t33stub"; mkdir -p "$STUB"; STUBLOG="$SANDBOX/t33.log"; : > "$STUBLOG"
cat > "$STUB/codex" <<'STUBEOF'
#!/usr/bin/env bash
case "$1" in
  --version) echo "codex-cli 1.2.3" ;;
  exec)
    shift; model=""
    while [ $# -gt 0 ]; do case "$1" in --model) model="$2"; shift 2 ;; *) shift ;; esac; done
    echo "codex exec $model" >> "$T33_LOG"
    if [ "$model" = "${T33_REJECT:-}" ]; then
      echo "ERROR: {\"detail\":\"The '$model' model is not supported when using Codex with a ChatGPT account.\"}" >&2; exit 1
    fi
    echo "OK" ;;
esac
STUBEOF
cat > "$STUB/npm" <<'STUBEOF'
#!/usr/bin/env bash
case "$1" in
  view) echo "1.2.3" ;;
  *) echo "npm $*" >> "$T33_LOG" ;;
esac
STUBEOF
cat > "$STUB/powershell" <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
  *Stop-Process*) echo "KILL $*" >> "$T33_LOG" ;;
  *) printf '%s\t%s\t%s\n' 4242 2026-01-01T00:00:00 'node C:\cache\openai-codex\scripts\app-server-broker.mjs serve'
     printf '%s\t%s\t%s\n' 4343 2026-01-01T00:00:01 'node C:\pmbot\bot\x\app-server-broker.mjs serve'
     printf '%s\t%s\t%s\n' 5555 2026-01-01T00:00:02 'notepad.exe readme.txt' ;;
esac
STUBEOF
chmod +x "$STUB/codex" "$STUB/npm" "$STUB/powershell"
export T33_LOG="$STUBLOG"
CR="$REPO/scripts/codex-refresh.sh"
# Safety: the non-dry-run cases below would kill REAL processes if the stubs
# were not resolved first. Refuse to run them unless all three resolve to stubs.
t33_stubbed() {
  local c
  for c in codex npm powershell; do
    [ "$(PATH="$STUB:$PATH" command -v "$c")" = "$STUB/$c" ] || return 1
  done
}

if t33_stubbed; then
H="$SANDBOX/t33a"; mkdir -p "$H"
out="$(HOME="$H" PATH="$STUB:$PATH" bash "$REPO/install.sh" --refresh-codex 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'Codex routing is off' && ! printf '%s' "$out" | grep -q 'codex-refresh:' \
  && [ ! -s "$STUBLOG" ] && [ ! -d "$H/.claude" ] \
  && pass "T33a --refresh-codex with toggle OFF: skip line, exit 0, script not run" || fail "T33a toggle-off gating: rc=$rc '$out'"

H="$SANDBOX/t33b"; mkdir -p "$H/.claude"; touch "$H/.claude/codex-routing.on"; : > "$STUBLOG"
out="$(HOME="$H" PATH="$STUB:$PATH" bash "$REPO/install.sh" --refresh-codex 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'codex-refresh: version: installed 1.2.3 is current' \
  && printf '%s' "$out" | grep -q 'codex-refresh: broker: PID 4242' \
  && pass "T33b --refresh-codex with toggle ON runs the script, exit 0" || fail "T33b toggle-on run: rc=$rc '$out'"

: > "$STUBLOG"
out="$(PATH="$STUB:$PATH" bash "$CR" --dry-run 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'PID 4242 .*dry-run, not killed' \
  && ! printf '%s' "$out" | grep -q 'PID 4343' && ! printf '%s' "$out" | grep -q 'PID 5555' \
  && ! grep -q 'KILL' "$STUBLOG" \
  && pass "T33c --dry-run lists the broker, skips excluded/unrelated, kills nothing" || fail "T33c dry-run: rc=$rc '$out' log='$(cat "$STUBLOG")'"

: > "$STUBLOG"
out="$(PATH="$STUB:$PATH" bash "$CR" 2>&1)"
grep -q 'KILL.*Stop-Process -Id 4242 ' "$STUBLOG" && ! grep -qE 'Id (4343|5555) ' "$STUBLOG" \
  && pass "T33d live run kills the broker only (pmbot\bot excluded by default)" || fail "T33d kill scope: log='$(cat "$STUBLOG")'"

: > "$STUBLOG"
out="$(CODEX_REFRESH_EXCLUDE='openai-codex' PATH="$STUB:$PATH" bash "$CR" --dry-run 2>&1)"
printf '%s' "$out" | grep -q 'PID 4343' && ! printf '%s' "$out" | grep -q 'PID 4242' \
  && pass "T33e CODEX_REFRESH_EXCLUDE overrides the exclusion" || fail "T33e exclude override: '$out'"

: > "$STUBLOG"
out="$(T33_REJECT=gpt-bad PATH="$STUB:$PATH" bash "$CR" --dry-run --probe gpt-good,gpt-bad 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qx 'ACCEPTED gpt-good' \
  && printf '%s' "$out" | grep -q '^REJECTED gpt-bad: .*not supported' \
  && pass "T33f --probe: rejected ID prints REJECTED and exits non-zero" || fail "T33f probe: rc=$rc '$out'"

out="$(PATH="$STUB:$PATH" bash "$CR" --dry-run --probe gpt-good 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qx 'ACCEPTED gpt-good' \
  && pass "T33g --probe: all accepted exits 0" || fail "T33g probe all-accepted: rc=$rc '$out'"
else
  skip "T33a-g (codex/npm/powershell stubs do not shadow real binaries on PATH)"
fi

out="$(PATH="/usr/bin:/bin" bash -c 'command -v codex >/dev/null 2>&1 && echo HAS_CODEX || bash "$0"' "$CR" 2>&1)"; rc=$?
if printf '%s' "$out" | grep -q HAS_CODEX; then
  skip "T33h (a real codex is on /usr/bin:/bin; cannot simulate absence)"
else
  [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'codex CLI not installed' \
    && pass "T33h codex absent: says so, exits 0" || fail "T33h codex-absent: rc=$rc '$out'"
fi

# T33k two codex binaries on PATH: both listed with versions, first wins, WARNING printed
D1="$SANDBOX/t33j1"; D2="$SANDBOX/t33j2"; mkdir -p "$D1" "$D2"
printf '#!/usr/bin/env bash
echo "codex-cli 0.153.4"
' > "$D1/codex"
printf '#!/usr/bin/env bash
echo "codex-cli 0.163.0"
' > "$D2/codex"
chmod +x "$D1/codex" "$D2/codex"
if [ "$(PATH="$D1:$D2:$STUB:$PATH" command -v codex)" = "$D1/codex" ]; then
  out="$(PATH="$D1:$D2:$STUB:$PATH" bash "$CR" --dry-run 2>&1)"
  printf '%s' "$out" | grep -q "binary: $D1/codex 0.153.4 <- WINS"     && printf '%s' "$out" | grep -q "binary: $D2/codex 0.163.0$"     && printf '%s' "$out" | grep -q 'WARNING: multiple codex binaries on PATH'     && pass "T33k multiple codex on PATH: both listed, first wins, WARNING" || fail "T33k multi-binary: '$out'"
else
  skip "T33k (stub dirs do not shadow PATH)"
fi

H="$SANDBOX/t33i"; mkdir -p "$H"; run "$H"
if [ -x "$H/.claude/scripts/codex-refresh.sh" ] && cmp -s "$CR" "$H/.claude/scripts/codex-refresh.sh"; then
  cp "$H/.claude/scripts/codex-refresh.sh" "$SANDBOX/t33i.before"; run "$H"
  cmp -s "$SANDBOX/t33i.before" "$H/.claude/scripts/codex-refresh.sh" \
    && pass "T33i installer copies codex-refresh.sh to ~/.claude/scripts, idempotent" || fail "T33i script changed on re-run"
else
  fail "T33i script not installed to $H/.claude/scripts"
fi

H="$SANDBOX/t33j"; mkdir -p "$H"
out="$(HOME="$H" bash "$REPO/install.sh" 2>&1)"
printf '%s' "$out" | grep -q 'install.sh --refresh-codex' && fail "T33j reminder shown with toggle OFF" || {
  touch "$H/.claude/codex-routing.on"
  HOME="$H" bash "$REPO/install.sh" 2>&1 | grep -q 'install.sh --refresh-codex' \
    && pass "T33j end-of-install --refresh-codex reminder only when toggle ON" || fail "T33j reminder missing with toggle ON"; }

# T56 self-compact mod: always copied; settings.json untouched by a plain install; env keys only with
# --with-self-compact, existing values and other keys kept, idempotent, removable, rolled back.
H="$SANDBOX/t56"; mkdir -p "$H/.claude"
printf '{"model":"opus","env":{"FOO":"bar","CLAUDE_CODE_SUBAGENT_MODEL":"haiku"},"permissions":{"allow":["Bash(ls)"]}}\n' > "$H/.claude/settings.json"
cp "$H/.claude/settings.json" "$SANDBOX/t56.orig"
run "$H"
[ -f "$H/.claude/mods/self-compact/.claude-plugin/plugin.json" ] && [ -f "$H/.claude/mods/self-compact/hooks/register.ts" ] \
  && cmp -s "$H/.claude/settings.json" "$SANDBOX/t56.orig" \
  && pass "T56a plain install copies mods/self-compact and leaves settings.json untouched" || fail "T56a mod copy / settings changed"
HOME="$H" bash "$REPO/install.sh" --with-self-compact >/dev/null 2>&1
if command -v jq >/dev/null 2>&1; then
  jq -e '.env.CLAUDE_CODE_ENABLE_FUNCTION_HOOKS == "1" and (.env.CLAUDE_CODE_PLUGIN_DIRS | endswith("/.claude/mods/self-compact")) and .env.CLAUDE_CODE_SUBAGENT_MODEL == "haiku" and .env.FOO == "bar" and .model == "opus" and .permissions.allow[0] == "Bash(ls)"' "$H/.claude/settings.json" >/dev/null 2>&1 \
    && pass "T56b --with-self-compact adds the env keys, keeps an existing value and every other key" || fail "T56b env merge wrong: $(cat "$H/.claude/settings.json")"
  cp "$H/.claude/settings.json" "$SANDBOX/t56.after"
  HOME="$H" bash "$REPO/install.sh" --with-self-compact >/dev/null 2>&1
  [ "$(jq -S . "$H/.claude/settings.json")" = "$(jq -S . "$SANDBOX/t56.after")" ] \
    && pass "T56c --with-self-compact is idempotent" || fail "T56c settings changed on re-run"
  HOME="$H" bash "$REPO/install.sh" --remove-self-compact >/dev/null 2>&1
  jq -e '(.env | has("CLAUDE_CODE_PLUGIN_DIRS") | not) and (.env | has("CLAUDE_CODE_ENABLE_FUNCTION_HOOKS") | not) and .env.CLAUDE_CODE_SUBAGENT_MODEL == "haiku" and .env.FOO == "bar"' "$H/.claude/settings.json" >/dev/null 2>&1 \
    && pass "T56d --remove-self-compact drops only the values it wrote" || fail "T56d remove wrong: $(cat "$H/.claude/settings.json")"
  HOME="$H" bash "$REPO/install.sh" --uninstall >/dev/null 2>&1
  [ ! -e "$H/.claude/mods/self-compact" ] && pass "T56e --uninstall removes the mod directory" || fail "T56e mod dir left behind"
  H="$SANDBOX/t56r"; mkdir -p "$H/.claude"
  HOME="$H" bash "$REPO/install.sh" --recommended >/dev/null 2>&1
  jq -e '.env.CLAUDE_CODE_SUBAGENT_MODEL == "sonnet" and .env.CLAUDE_CODE_ENABLE_FUNCTION_HOOKS == "1"' "$H/.claude/settings.json" >/dev/null 2>&1 \
    && pass "T56f --recommended activates self-compact" || fail "T56f recommended lacks self-compact env"
else
  skip "T56b-f (jq not installed)"
fi

# @setup workflow tests (hooks, harness CLI, rollback, anti-bloat checks)
. "${HARNESS_WF_SRC:-$REPO/tests/workflow-tests.sh}"

# @setup results
echo ""
echo "=== RESULTS: $P passed, $F failed, $S skipped ==="
[ "$F" -eq 0 ]
