#!/usr/bin/env bash
# Installs the model-routing harness at user level (~/.claude).
# Idempotent: safe to re-run after every `git pull`.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
AGENTS_DIR="${CLAUDE_DIR}/agents"
SKILLS_SRC="${REPO_DIR}/skills"
SKILLS_DIR="${CLAUDE_DIR}/skills"
CLAUDE_MD="${CLAUDE_DIR}/CLAUDE.md"
# One shared core (both vendors) plus a short per-vendor addendum; build_block wraps them in markers.
CORE_DIR="${REPO_DIR}/core"
RULES_FILE="${CORE_DIR}/CORE.md"
CLAUDE_ADDENDUM="${CORE_DIR}/CLAUDE.md"
CLAUDE_WORKER_FILE="${CORE_DIR}/CLAUDE-WORKER.md"
CODEX_ADDENDUM="${CORE_DIR}/CODEX.md"
GEMINI_ADDENDUM="${CORE_DIR}/GEMINI.md"
HOOKS_SRC="${REPO_DIR}/hooks"
HOOKS_DIR="${CLAUDE_DIR}/hooks"
SETTINGS_FILE="${CLAUDE_DIR}/settings.json"
HOOK_NEEDLE='context-meter.sh'
GUARD_NEEDLE='destructive-guard.sh'
TEMPLATES_SRC="${REPO_DIR}/templates"
SCRIPTS_DIR="${CLAUDE_DIR}/scripts"
CODEX_REFRESH_SRC="${REPO_DIR}/scripts/codex-refresh.sh"
CODEX_TOGGLE="${CLAUDE_DIR}/codex-routing.on"
MODS_SRC="${REPO_DIR}/mods"
MODS_DIR="${CLAUDE_DIR}/mods"
START_MARKER='<!-- model-harness:start -->'
END_MARKER='<!-- model-harness:end -->'

file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

has_any_read_bit() {
  local mode perms owner group other
  mode="$(file_mode "$1")" || return 1
  perms="${mode: -3}"
  owner="${perms:0:1}"
  group="${perms:1:1}"
  other="${perms:2:1}"
  [ $((owner & 4)) -ne 0 ] || [ $((group & 4)) -ne 0 ] || [ $((other & 4)) -ne 0 ]
}

# Best-effort probe for the strongest available model tier.
# Echoes "fable" or "opus", or "" if inconclusive. NEVER fails the install.
# Drives the `claude` CLI in print mode to reuse Claude Code's own resolved
# auth (OAuth/keychain/apiKeyHelper) — no ANTHROPIC_API_KEY required.
probe_top_model() {
  # Test-only escape hatch. tests/run-tests.sh exports HARNESS_SKIP_PROBE=1 so the
  # suite never shells out to the real `claude` CLI (up to 25s per install run,
  # ~21 runs = >2min on Windows). Returns "" = inconclusive, which the caller
  # already handles. Never set this in normal use.
  if [ -n "${HARNESS_SKIP_PROBE:-}" ]; then printf ''; return 0; fi
  if command -v claude >/dev/null 2>&1; then
    local runner=""
    if command -v timeout >/dev/null 2>&1; then runner="timeout 25"
    elif command -v gtimeout >/dev/null 2>&1; then runner="gtimeout 25"; fi
    if ${runner} claude -p --model "${TOP_FABLE_ID}" --max-turns 1 'hi' >/dev/null 2>&1; then
      printf 'fable'; return 0
    fi
    printf 'opus'; return 0
  fi
  if [ -n "${ANTHROPIC_API_KEY:-}" ] && command -v curl >/dev/null 2>&1; then
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
      -H "x-api-key: ${ANTHROPIC_API_KEY}" \
      -H "anthropic-version: 2023-06-01" \
      -H "content-type: application/json" \
      -d '{"model":"'"${TOP_FABLE_ID}"'","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}' \
      https://api.anthropic.com/v1/messages 2>/dev/null)" || { printf ''; return 0; }
    case "${code}" in
      200) printf 'fable'; return 0 ;;
      4*)  printf 'opus';  return 0 ;;
      *)   printf '';      return 0 ;;
    esac
  fi
  printf ''
}

# The top-model ID is single-sourced from agents/oracle.md so the tier probe and
# the post-install message can never drift from the pin (they did, in v1).
TOP_FABLE_PIN="$(sed -n 's/^model: //p' "${REPO_DIR}/agents/oracle.md" 2>/dev/null | head -1 || true)"
[ -n "${TOP_FABLE_PIN}" ] || TOP_FABLE_PIN="fable"
TOP_FABLE_ID="${TOP_FABLE_PIN%%\[*}"

H_HOME="${CLAUDE_DIR}/harness"
BACKUP_ROOT="${H_HOME}/backups"
NL_CLAUDE="${H_HOME}/nl-added.claude"; NL_CODEX="${H_HOME}/nl-added.codex"; NL_GEMINI="${H_HOME}/nl-added.gemini"
VERSION="$(cat "${REPO_DIR}/VERSION" 2>/dev/null || echo unknown)"
WORKFLOW_HOOKS="journal stop-gate session-state"
ALL_HOOKS="context-meter destructive-guard claude-scope-guard ${WORKFLOW_HOOKS}"
# Hooks this installer used to ship. Every install and uninstall takes a leftover copy out
# (registrations in every matcher it was registered under, and the script file).
LEGACY_HOOKS="ops-guard"
CODEX_HOME_DIR="${CODEX_HOME:-${HOME}/.codex}"
CODEX_MD="${CODEX_HOME_DIR}/AGENTS.md"
GEMINI_CONFIG_DIR="${GEMINI_CONFIG_DIR:-${HOME}/.gemini/config}"
GEMINI_MD="${GEMINI_CONFIG_DIR}/GEMINI.md"
GEMINI_HOOKS_FILE="${GEMINI_CONFIG_DIR}/hooks.json"

usage() {
  cat <<USAGE
ContextHarness ${VERSION} installer

  ./install.sh                       install/update agents, skills, scripts and the core rules block
  ./install.sh --recommended         the above plus every safety and workflow hook (best for most people)
  ./install.sh --with-workflow-hooks   journal, stop-gate, session-state
  ./install.sh --with-context-hook | --with-destructive-guard
  ./install.sh --remove-workflow-hooks | --remove-context-hook | --remove-destructive-guard
  ./install.sh --with-codex-agents   also install the shared core (Codex addendum) into ${CODEX_HOME_DIR}/AGENTS.md
  ./install.sh --with-gemini         install the Antigravity CLI (agy) for /gemini-evaluate and /gemini-ask when missing
                                     (part of --recommended; HARNESS_NO_AGY_INSTALL=1 skips it)
  ./install.sh --with-self-compact | --remove-self-compact
                                     activate the self-compact mod (compact_context tool): adds env keys
                                     CLAUDE_CODE_ENABLE_FUNCTION_HOOKS, CLAUDE_CODE_PLUGIN_DIRS and
                                     CLAUDE_CODE_SUBAGENT_MODEL=sonnet to settings.json (part of --recommended)
  ./install.sh --top-model fable|opus  override strongest-tier auto-detection
  ./install.sh --orchestrator claude|gemini
                                     'gemini' installs Gemini Neon orchestrator rules/skills/hooks to
                                     ${GEMINI_CONFIG_DIR}, puts Claude into worker-only + scope-guard mode,
                                     and installs mods/gemini-self-compact for T3 Code (default: claude)
  ./install.sh --rollback            restore the state from before the last install
  ./install.sh --uninstall           remove everything this installer added (your own settings are kept)
  ./install.sh --init-inventory      create INTERFACES.md in the current project (use alone)
  ./install.sh --refresh-codex       update Codex CLI + restart its broker (use alone; toggle-gated)
USAGE
}

# --- Parse flags ---------------------------------------------------------------
TOP_MODEL=""
ORCHESTRATOR="claude"
WITH_CONTEXT_HOOK=0; REMOVE_CONTEXT_HOOK=0
WITH_GUARD=0; REMOVE_GUARD=0
WITH_WORKFLOW=0; REMOVE_WORKFLOW=0
WITH_CODEX_AGENTS=0
WITH_SELF_COMPACT=0; REMOVE_SELF_COMPACT=0
WITH_GEMINI=0
ROLLBACK=0; UNINSTALL=0
INIT_INVENTORY=0; REFRESH_CODEX=0; OTHER_FLAGS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --top-model=*) TOP_MODEL="${1#--top-model=}"; OTHER_FLAGS=1; shift ;;
    --top-model)
      if [ $# -lt 2 ]; then echo "error: --top-model requires a value (fable or opus)" >&2; exit 1; fi
      TOP_MODEL="$2"; OTHER_FLAGS=1; shift 2 ;;
    --orchestrator=*) ORCHESTRATOR="${1#--orchestrator=}"; OTHER_FLAGS=1; shift ;;
    --orchestrator)
      if [ $# -lt 2 ]; then echo "error: --orchestrator requires a value (claude or gemini)" >&2; exit 1; fi
      ORCHESTRATOR="$2"; OTHER_FLAGS=1; shift 2 ;;
    --recommended)             WITH_CONTEXT_HOOK=1; WITH_GUARD=1; WITH_WORKFLOW=1; WITH_SELF_COMPACT=1; WITH_GEMINI=1; OTHER_FLAGS=1; shift ;;
    --with-gemini)             WITH_GEMINI=1;   OTHER_FLAGS=1; shift ;;
    --with-context-hook)       WITH_CONTEXT_HOOK=1;   OTHER_FLAGS=1; shift ;;
    --remove-context-hook)     REMOVE_CONTEXT_HOOK=1; OTHER_FLAGS=1; shift ;;
    --with-destructive-guard)  WITH_GUARD=1;   OTHER_FLAGS=1; shift ;;
    --remove-destructive-guard) REMOVE_GUARD=1; OTHER_FLAGS=1; shift ;;
    --with-workflow-hooks)     WITH_WORKFLOW=1;   OTHER_FLAGS=1; shift ;;
    --remove-workflow-hooks)   REMOVE_WORKFLOW=1; OTHER_FLAGS=1; shift ;;
    --with-codex-agents)       WITH_CODEX_AGENTS=1; OTHER_FLAGS=1; shift ;;
    --with-self-compact)       WITH_SELF_COMPACT=1;   OTHER_FLAGS=1; shift ;;
    --remove-self-compact)     REMOVE_SELF_COMPACT=1; OTHER_FLAGS=1; shift ;;
    --rollback)                ROLLBACK=1; shift ;;
    --uninstall)               UNINSTALL=1; shift ;;
    --init-inventory)          INIT_INVENTORY=1; shift ;;
    --refresh-codex)           REFRESH_CODEX=1; shift ;;
    -h|--help)                 usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 1 ;;
  esac
done

# --- --init-inventory: the ONE mode that writes outside ~/.claude -------------
# Copies templates/INTERFACES.md into the CURRENT working directory's project.
# It writes exactly one file, to $PWD, never overwrites, and exits before the
# tier probe and before ANY ~/.claude work.
if [ "${INIT_INVENTORY}" -eq 1 ]; then
  if [ "${OTHER_FLAGS}" -eq 1 ] || [ "${ROLLBACK}" -eq 1 ] || [ "${UNINSTALL}" -eq 1 ]; then
    echo "error: --init-inventory must be used alone (it writes to the current project, not ~/.claude)" >&2
    exit 1
  fi
  TEMPLATE="${TEMPLATES_SRC}/INTERFACES.md"
  [ -f "${TEMPLATE}" ] && [ -r "${TEMPLATE}" ] \
    || { echo "error: cannot read ${TEMPLATE}" >&2; exit 1; }
  DEST_DIR="$(pwd)"
  case "${DEST_DIR}" in
    "${HOME}"|"${HOME}/"|"${HOME}/.claude"|"${HOME}/.claude/"*|"${CLAUDE_DIR}"|"${CLAUDE_DIR}/"*)
      echo "error: refusing to create INTERFACES.md in ${DEST_DIR} — cd into a project directory first" >&2
      exit 1
      ;;
  esac
  DEST="${DEST_DIR}/INTERFACES.md"
  if [ -e "${DEST}" ]; then
    echo "INTERFACES.md already exists in ${DEST_DIR} — leaving it untouched."
    exit 0
  fi
  cp "${TEMPLATE}" "${DEST}"
  echo "created ${DEST}"
  echo "Fill in one row per cross-process/cross-service link, then keep the"
  echo "'last verified live' column current. /audit reads this file."
  exit 0
fi

# --- --refresh-codex: standalone Codex CLI + plugin-broker refresh -----------
if [ "${REFRESH_CODEX}" -eq 1 ]; then
  if [ "${OTHER_FLAGS}" -eq 1 ] || [ "${INIT_INVENTORY}" -eq 1 ] || [ "${ROLLBACK}" -eq 1 ] || [ "${UNINSTALL}" -eq 1 ]; then
    echo "error: --refresh-codex must be used alone" >&2
    exit 1
  fi
  if [ ! -e "${CODEX_TOGGLE}" ]; then
    echo "Codex routing is off (${CODEX_TOGGLE} absent) — skipping Codex refresh."
    exit 0
  fi
  [ -f "${CODEX_REFRESH_SRC}" ] \
    || { echo "error: ${CODEX_REFRESH_SRC} not found" >&2; exit 1; }
  bash "${CODEX_REFRESH_SRC}" --update
  exit $?
fi

# ============================ shared helpers ==================================

SETTINGS_BACKED_UP=0
backup_settings_once() {
  if [ "${SETTINGS_BACKED_UP}" -eq 0 ] && [ -f "${SETTINGS_FILE}" ]; then
    cp "${SETTINGS_FILE}" "${SETTINGS_FILE}.harness-bak.$(date +%Y%m%d%H%M%S)"
    SETTINGS_BACKED_UP=1
  fi
}

# hook_events <name> -> lines of "<Event>\t<matcher or ->\t<timeout or ->[\t<onFailure or ->]"
hook_events() {
  case "$1" in
    context-meter)     printf 'UserPromptSubmit\t-\t-\n' ;;
    # The guard has no watchdog of its own; "onFailure": "block" makes a timed-out or
    # crashed guard block the call (Claude Code >= 2.1.295; older builds ignore it).
    destructive-guard) printf 'PreToolUse\tBash|PowerShell\t60\tblock\n' ;;
    claude-scope-guard) printf 'PreToolUse\tEdit|Write|MultiEdit|NotebookEdit\t30\tblock\n' ;;
    journal)           printf 'PostToolUse\tEdit|Write|MultiEdit|NotebookEdit|Bash|PowerShell\t-\nPostToolUseFailure\tBash|PowerShell\t-\n' ;;
    stop-gate)         printf 'Stop\t-\t300\n' ;;
    session-state)     printf 'SessionStart\t-\t-\n' ;;
  esac
}
hook_snippet() {  # manual instructions when the merge cannot be done safely
  local name="$1" ev matcher to
  echo "To enable the ${name//-/ } manually, add this to ${SETTINGS_FILE}:" >&2
  while IFS=$'\t' read -r ev matcher to _onf; do
    if [ "${matcher}" = "-" ]; then
      echo "  \"hooks\": { \"${ev}\": [ { \"hooks\": [ { \"type\": \"command\", \"command\": \"${HOOKS_DIR}/${name}.sh\" } ] } ] }" >&2
    else
      local extra=""
      [ "${to}" != "-" ] && extra="${extra}, \"timeout\": ${to}"
      [ -n "${_onf}" ] && [ "${_onf}" != "-" ] && extra="${extra}, \"onFailure\": \"${_onf}\""
      echo "  \"hooks\": { \"${ev}\": [ { \"matcher\": \"${matcher}\", \"hooks\": [ { \"type\": \"command\", \"command\": \"${HOOKS_DIR}/${name}.sh\"${extra} } ] } ] }" >&2
    fi
  done < <(hook_events "${name}")
}
hook_label() {
  case "$1" in context-meter|destructive-guard) printf '%s' "$1" ;; *) printf '%s' "${1//-/ }" ;; esac
}

install_hook() {
  local name="$1" label src dst ev matcher to tmp changed=0 failed=0
  label="$(hook_label "${name}")"; src="${HOOKS_SRC}/${name}.sh"; dst="${HOOKS_DIR}/${name}.sh"
  if [ ! -f "${src}" ]; then echo "warning: ${src} not found; skipping hook install" >&2; return 0; fi
  mkdir -p "${HOOKS_DIR}"
  cp "${src}" "${dst}"; chmod +x "${dst}"
  [ -f "${HOOKS_SRC}/harness-lib.sh" ] && cp "${HOOKS_SRC}/harness-lib.sh" "${HOOKS_DIR}/harness-lib.sh"
  echo "installed hook: ${dst}"
  if ! command -v jq >/dev/null 2>&1; then
    echo "warning: jq not found — hook script copied but not registered" >&2
    hook_snippet "${name}"; return 0
  fi
  [ -e "${SETTINGS_FILE}" ] || touch "${SETTINGS_FILE}"   # may be locked read-only
  [ -s "${SETTINGS_FILE}" ] || printf '{}\n' > "${SETTINGS_FILE}"
  while IFS=$'\t' read -r ev matcher to onf; do
    onf="${onf:--}"
    # Already registered with the SAME matcher, timeout and onFailure: nothing to do.
    # Registered differently (an upgrade: a guard entry
    # without its timeout or "onFailure"): our entry is taken out of its group and
    # re-added once below, never duplicated.
    if jq -e --arg c "${dst}" --arg e "${ev}" --arg m "${matcher}" --arg t "${to}" --arg o "${onf}" '
          [ .hooks[$e][]? | . as $g | .hooks[]? | select(.command == $c)
            | {m: ($g.matcher // "-"), t: (.timeout // null), o: (.onFailure // null)} ]
          | length > 0 and all(.m == $m and ($t == "-" or .t == ($t|tonumber)) and ($o == "-" or .o == $o))' "${SETTINGS_FILE}" >/dev/null 2>&1; then
      continue
    fi
    tmp="$(mktemp)"
    if jq --arg c "${dst}" --arg e "${ev}" --arg m "${matcher}" --arg t "${to}" --arg o "${onf}" '
          .hooks = (.hooks // {})
          | .hooks[$e] = ((.hooks[$e] // [])
              | map(if (.hooks? | type) == "array" then .hooks |= map(select(.command != $c)) else . end)
              | map(select((.hooks? | type) != "array" or (.hooks | length) > 0)))
          | .hooks[$e] += [ ( (if $m == "-" then {} else {matcher: $m} end)
                + { hooks: [ ({type: "command", command: $c} + (if $t == "-" then {} else {timeout: ($t|tonumber)} end)
                              + (if $o == "-" then {} else {onFailure: $o} end)) ] } ) ]
        ' "${SETTINGS_FILE}" > "${tmp}" 2>/dev/null && jq empty "${tmp}" 2>/dev/null; then
      backup_settings_once
      cat "${tmp}" > "${SETTINGS_FILE}"; changed=1
    else
      failed=1
    fi
    rm -f "${tmp:?}"
  done < <(hook_events "${name}")
  if [ "${failed}" -eq 1 ]; then
    echo "warning: could not safely merge ${SETTINGS_FILE}; left untouched" >&2
    hook_snippet "${name}"
  elif [ "${changed}" -eq 1 ]; then
    echo "registered ${label} hook in ${SETTINGS_FILE} (backup written)"
  else
    echo "${label} hook already registered in ${SETTINGS_FILE} (idempotent)"
  fi
}

unregister_hook() {   # removes registrations only; returns 1 if there was nothing to do
  # $2 (optional): match only this exact command string instead of anything containing <name>.sh
  local name="$1" exact="${2:-}" tmp
  command -v jq >/dev/null 2>&1 && [ -f "${SETTINGS_FILE}" ] || return 1
  grep -q "${name}.sh" "${SETTINGS_FILE}" 2>/dev/null || return 1
  tmp="$(mktemp)"
  if jq --arg n "${name}.sh" --arg x "${exact}" '
        if (.hooks? | type) == "object" then
          .hooks |= with_entries(
            if (.value | type) == "array" then
              .value |= ( map(if (.hooks? | type) == "array"
                               then .hooks |= map(select((if $x == "" then ((.command // "") | contains($n)) else ((.command // "") == $x) end) | not)) else . end)
                          | map(select((.hooks? | type) != "array" or (.hooks | length) > 0)) )
            else . end)
        else . end
      ' "${SETTINGS_FILE}" > "${tmp}" 2>/dev/null && jq empty "${tmp}" 2>/dev/null; then
    backup_settings_once
    cat "${tmp}" > "${SETTINGS_FILE}"
    rm -f "${tmp:?}"; return 0
  fi
  rm -f "${tmp:?}"; return 1
}
remove_hook() {
  local name="$1" label
  label="$(hook_label "${name}")"
  if unregister_hook "${name}"; then
    echo "removed ${label} hook registration from ${SETTINGS_FILE}"
  fi
  rm -f "${HOOKS_DIR:?}/${name:?}.sh"
  echo "removed ${HOOKS_DIR}/${name}.sh"
}

# self-compact mod: the files are always copied (step 1f); this activates it through three
# env keys in settings.json. Existing values are never overwritten (warned about instead).
# The plugin dir is written as the host sees it (Windows-style C:/... under Git Bash).
self_compact_dir() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "${MODS_DIR}/self-compact"; else printf '%s' "${MODS_DIR}/self-compact"; fi
}
self_compact_env() {   # -> JSON object of the env keys this mod needs
  jq -n --arg d "$(self_compact_dir)" \
    '{CLAUDE_CODE_ENABLE_FUNCTION_HOOKS: "1", CLAUDE_CODE_PLUGIN_DIRS: $d, CLAUDE_CODE_SUBAGENT_MODEL: "sonnet"}'
}
enable_self_compact() {
  local tmp want
  if [ ! -d "${MODS_DIR}/self-compact" ]; then echo "warning: ${MODS_DIR}/self-compact missing; not activating self-compact" >&2; return 0; fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "warning: jq not found — self-compact copied but not activated. Add to ${SETTINGS_FILE} \"env\": CLAUDE_CODE_ENABLE_FUNCTION_HOOKS=1, CLAUDE_CODE_PLUGIN_DIRS=${MODS_DIR}/self-compact, CLAUDE_CODE_SUBAGENT_MODEL=sonnet" >&2
    return 0
  fi
  [ -e "${SETTINGS_FILE}" ] || touch "${SETTINGS_FILE}"   # may be locked read-only
  [ -s "${SETTINGS_FILE}" ] || printf '{}\n' > "${SETTINGS_FILE}"
  want="$(self_compact_env)"
  tmp="$(mktemp)"
  if jq --argjson w "${want}" '.env = (.env // {}) | .env = ($w + .env)' "${SETTINGS_FILE}" > "${tmp}" 2>/dev/null && jq empty "${tmp}" 2>/dev/null; then
    if ! cmp -s "${tmp}" "${SETTINGS_FILE}" && [ "$(jq -S . "${tmp}")" != "$(jq -S . "${SETTINGS_FILE}")" ]; then
      backup_settings_once
      cat "${tmp}" > "${SETTINGS_FILE}"
      echo "activated self-compact in ${SETTINGS_FILE} (env keys added; backup written)"
    else
      echo "self-compact already active in ${SETTINGS_FILE} (idempotent)"
    fi
    jq -r --argjson w "${want}" '.env | to_entries[] | select(.key as $k | $w | has($k)) | select(.value != $w[.key]) | .key' "${SETTINGS_FILE}" \
      | while IFS= read -r k; do echo "warning: env ${k} already set to a different value in ${SETTINGS_FILE}; left as is" >&2; done
  else
    echo "warning: could not safely merge ${SETTINGS_FILE}; left untouched" >&2
  fi
  rm -f "${tmp:?}"
}
disable_self_compact() {   # drops the env keys only where they still hold the values this installer writes
  local tmp want
  command -v jq >/dev/null 2>&1 && [ -f "${SETTINGS_FILE}" ] || return 1
  grep -q 'CLAUDE_CODE_PLUGIN_DIRS' "${SETTINGS_FILE}" 2>/dev/null || return 1
  want="$(self_compact_env)"; tmp="$(mktemp)"
  if jq --argjson w "${want}" '
        if (.env? | type) == "object" then
          .env |= with_entries(select((.key as $k | $w | has($k)) and .value == $w[.key] | not))
          | if (.env | length) == 0 then del(.env) else . end
        else . end' "${SETTINGS_FILE}" > "${tmp}" 2>/dev/null && jq empty "${tmp}" 2>/dev/null; then
    backup_settings_once
    cat "${tmp}" > "${SETTINGS_FILE}"; rm -f "${tmp:?}"; return 0
  fi
  rm -f "${tmp:?}"; return 1
}

# Insert-or-replace the marked block in a file, preserving everything outside it.
install_block() {   # install_block <target> <block file> <label> <flag: "we added the final newline">
  local target="$1" rules="$2" what="$3" nlflag="$4" starts ends start_line end_line tmp
  mkdir -p "$(dirname "${target}")"
  touch "${target}"
  # Whole-line, fixed-string marker counts (grep -c exits 1 on zero matches; tolerate it).
  starts=$(grep -cxF "${START_MARKER}" "${target}" || true)
  ends=$(grep -cxF "${END_MARKER}" "${target}" || true)
  if [ "${starts}" -eq 0 ] && [ "${ends}" -eq 0 ]; then
    # No separator line: --uninstall takes out exactly the block and the file is as before. A last
    # line without a newline gets one (the marker must start its own line); the flag file records
    # that, so strip_block can take that newline out again (byte-exact round trip).
    rm -f "${nlflag:?}"
    if [ -s "${target}" ] && [ -n "$(tail -c 1 "${target}")" ]; then
      printf '\n' >> "${target}"; mkdir -p "$(dirname "${nlflag}")"; : > "${nlflag}"
    fi
    cat "${rules}" >> "${target}"
    echo "appended ${what} block to ${target}"
  elif [ "${starts}" -eq 1 ] && [ "${ends}" -eq 1 ]; then
    start_line=$(grep -nxF "${START_MARKER}" "${target}" | head -1 | cut -d: -f1)
    end_line=$(grep -nxF "${END_MARKER}" "${target}" | head -1 | cut -d: -f1)
    if [ "${start_line}" -ge "${end_line}" ]; then
      echo "error: harness markers are out of order in ${target}; fix the file by hand and re-run" >&2
      exit 1
    fi
    # head/tail copy the lines outside the block byte for byte (CR, a missing final
    # newline and trailing blank lines included); only the block itself is replaced.
    tmp="$(mktemp)"
    { head -n "$((start_line - 1))" "${target}"; cat "${rules}"; tail -n "+$((end_line + 1))" "${target}"; } > "${tmp}" \
      || { rm -f "${tmp:?}"; echo "error: cannot rewrite ${target}" >&2; exit 1; }
    # Write through the existing inode (not mv): preserves permissions,
    # ownership, and symlinked files (dotfile-repo setups).
    cat "${tmp}" > "${target}"
    rm -f "${tmp:?}"
    echo "updated ${what} block in ${target}"
  else
    echo "error: expected exactly one harness block in ${target}, found ${starts} start / ${ends} end marker(s); refusing to edit — fix the file by hand and re-run" >&2
    exit 1
  fi
}
strip_block() {   # strip_block <target> [flag written by install_block]
  local target="$1" nlflag="${2:-}" tmp s e n
  [ -f "${target}" ] || return 0
  [ "$(grep -cxF "${START_MARKER}" "${target}" || true)" -eq 1 ] && [ "$(grep -cxF "${END_MARKER}" "${target}" || true)" -eq 1 ] || return 0
  s=$(grep -nxF "${START_MARKER}" "${target}" | cut -d: -f1); e=$(grep -nxF "${END_MARKER}" "${target}" | cut -d: -f1)
  [ "${s}" -lt "${e}" ] || return 0
  tmp="$(mktemp)"
  { head -n "$((s - 1))" "${target}"; tail -n "+$((e + 1))" "${target}"; } > "${tmp}"
  # The block was last and install_block added the newline before it: drop that newline again.
  if [ -n "${nlflag}" ] && [ -e "${nlflag}" ] && [ -z "$(tail -n "+$((e + 1))" "${target}")" ] \
     && [ -s "${tmp}" ] && [ -z "$(tail -c 1 "${tmp}")" ]; then
    n=$(wc -c < "${tmp}" | tr -d ' '); head -c "$((n - 1))" "${tmp}" > "${tmp}.nl" && cat "${tmp}.nl" > "${tmp}"; rm -f "${tmp:?}.nl"
  fi
  [ -z "${nlflag}" ] || rm -f "${nlflag:?}"
  cat "${tmp}" > "${target}"; rm -f "${tmp:?}"
  echo "removed harness block from ${target}"
}
# markers_ok <file>: absent, no markers, or exactly one start/end pair in order. Otherwise
# prints why and fails. Run on every target BEFORE anything is written.
markers_ok() {
  local f="$1" s e sl el
  [ -e "${f}" ] || return 0
  [ -f "${f}" ] && [ -r "${f}" ] && [ -w "${f}" ] || { echo "error: ${f} is not a readable, writable file; refusing to install" >&2; return 1; }
  s=$(grep -cxF "${START_MARKER}" "${f}" || true); e=$(grep -cxF "${END_MARKER}" "${f}" || true)
  [ "${s}" -eq 0 ] && [ "${e}" -eq 0 ] && return 0
  if [ "${s}" -eq 1 ] && [ "${e}" -eq 1 ]; then
    sl=$(grep -nxF "${START_MARKER}" "${f}" | cut -d: -f1); el=$(grep -nxF "${END_MARKER}" "${f}" | cut -d: -f1)
    [ "${sl}" -lt "${el}" ] && return 0
    echo "error: harness markers are out of order in ${f}; fix the file by hand and re-run" >&2; return 1
  fi
  echo "error: expected exactly one harness block in ${f}, found ${s} start / ${e} end marker(s); refusing to edit — fix the file by hand and re-run" >&2
  return 1
}

# Everything this installer owns, relative to CLAUDE_DIR. Operator data (trust
# list, lesson ledger, session state, the Codex toggle) is deliberately NOT here.
managed_paths() {
  local f d
  for f in "${REPO_DIR}"/agents/*.md; do echo "agents/$(basename "$f")"; done
  for d in "${SKILLS_SRC}"/*/; do [ -d "$d" ] && echo "skills/$(basename "$d")"; done
  for f in ${ALL_HOOKS} ${LEGACY_HOOKS} harness-lib agy-adapter; do echo "hooks/${f}.sh"; done
  for d in "${MODS_SRC}"/*/; do [ -d "$d" ] && echo "mods/$(basename "$d")"; done
  echo "scripts/codex-refresh.sh"; echo "scripts/harness"; echo "scripts/harness-lib.sh"
  echo "harness/VERSION"; echo "harness/reload-epoch"; echo "harness/codex-tiers"; echo "harness/gemini-model"; echo "harness/gemini-deny"; echo "harness/nl-added.claude"; echo "harness/nl-added.codex"; echo "harness/nl-added.gemini"
  echo "CLAUDE.md"; echo "settings.json"
}
snapshot() {   # tar of the managed paths that currently exist; keeps the last 5
  local ts dir list p old
  ts="$(date +%Y%m%d%H%M%S)"
  [ -d "${CLAUDE_DIR}" ] || mkdir -p "${CLAUDE_DIR}"
  mkdir -p "${BACKUP_ROOT}"
  # One new, empty directory per operation: <timestamp>-NN, claimed with a plain mkdir (fails if it
  # exists), so two runs in the same second never share one and no file of an earlier run (e.g. its
  # Codex copy) leaks into this backup. "-NN" sorts after an older bare <timestamp> and in run order.
  dir=""; for n in $(seq -w 0 99); do mkdir "${BACKUP_ROOT}/${ts}-${n}" 2>/dev/null && { dir="${BACKUP_ROOT}/${ts}-${n}"; break; }; done
  [ -n "${dir}" ] || { echo "error: cannot create a backup directory under ${BACKUP_ROOT}" >&2; exit 1; }
  list="$(mktemp)"
  while IFS= read -r p; do [ -e "${CLAUDE_DIR}/${p}" ] && echo "${p}"; done < <(managed_paths) > "${list}"
  if [ -s "${list}" ]; then tar -C "${CLAUDE_DIR}" -cf "${dir}/files.tar" -T "${list}" 2>/dev/null || true; fi
  cp "${list}" "${dir}/manifest"; rm -f "${list:?}"
  cat "${H_HOME}/VERSION" > "${dir}/from-version" 2>/dev/null || true
  # Codex rules file, only when this run may change it: its exact bytes, or a note that it did not exist.
  if [ "${CODEX_MANAGED:-0}" -eq 1 ]; then
    if [ -f "${CODEX_MD}" ]; then cp "${CODEX_MD}" "${dir}/codex-AGENTS.md"; else : > "${dir}/codex-absent"; fi
  fi
  if [ "${GEMINI_MANAGED:-0}" -eq 1 ]; then
    if [ -f "${GEMINI_MD}" ]; then cp "${GEMINI_MD}" "${dir}/gemini-GEMINI.md"; else : > "${dir}/gemini-md-absent"; fi
    if [ -f "${GEMINI_HOOKS_FILE}" ]; then cp "${GEMINI_HOOKS_FILE}" "${dir}/gemini-hooks.json"; else : > "${dir}/gemini-hooks-absent"; fi
  fi
  # Keep the newest five. awk, not `head -n -5`: BSD head (macOS) rejects negative counts.
  # shellcheck disable=SC2012
  ls -1d "${BACKUP_ROOT}"/*/ 2>/dev/null | sort | awk '{a[NR]=$0} END{for(i=1;i<=NR-5;i++) print a[i]}' | while IFS= read -r old; do
    case "${old}" in "${BACKUP_ROOT}"/2*) rm -rf "${old:?}" ;; esac
  done
}
remove_managed() {
  local p name
  for name in ${ALL_HOOKS}; do unregister_hook "${name}" || true; done
  for name in ${LEGACY_HOOKS}; do unregister_hook "${name}" "${HOOKS_DIR}/${name}.sh" || true; done
  # Strip first: it reads (and clears) the "added a final newline" flag, which is a managed path.
  strip_block "${CLAUDE_MD}" "${NL_CLAUDE}"
  disable_self_compact || true
  while IFS= read -r p; do
    case "${p}" in CLAUDE.md|settings.json|'') continue ;; esac
    rm -rf "${CLAUDE_DIR:?}/${p:?}"
  done < <(managed_paths)
}

# ============================ uninstall / rollback ============================
if [ "${UNINSTALL}" -eq 1 ] || [ "${ROLLBACK}" -eq 1 ]; then
  if [ "${OTHER_FLAGS}" -eq 1 ] || { [ "${UNINSTALL}" -eq 1 ] && [ "${ROLLBACK}" -eq 1 ]; }; then
    echo "error: --rollback and --uninstall must be used alone" >&2; exit 1
  fi
  if [ "${ROLLBACK}" -eq 1 ]; then
    # shellcheck disable=SC2012
    latest="$(ls -1d "${BACKUP_ROOT}"/*/ 2>/dev/null | sort | tail -1)"
    [ -n "${latest}" ] || { echo "error: no backup to roll back to under ${BACKUP_ROOT}" >&2; exit 1; }
    remove_managed
    # settings.json and CLAUDE.md come back exactly as they were, if they existed.
    if [ -f "${latest}files.tar" ]; then tar -C "${CLAUDE_DIR}" -xf "${latest}files.tar"; fi
    # ~/.codex/AGENTS.md: back exactly as it was, or (it did not exist) our block taken out
    # and the file removed if nothing else is left in it. Untouched if that run did not manage it.
    if [ -f "${latest}codex-AGENTS.md" ]; then
      mkdir -p "$(dirname "${CODEX_MD}")"; cat "${latest}codex-AGENTS.md" > "${CODEX_MD}"; echo "restored ${CODEX_MD}"
    elif [ -e "${latest}codex-absent" ] && [ -f "${CODEX_MD}" ]; then
      strip_block "${CODEX_MD}" "${NL_CODEX}"
      if [ ! -s "${CODEX_MD}" ]; then rm -f "${CODEX_MD:?}"; echo "removed ${CODEX_MD} (it did not exist before)"; fi
    fi
    if [ -f "${latest}gemini-GEMINI.md" ]; then
      mkdir -p "$(dirname "${GEMINI_MD}")"; cat "${latest}gemini-GEMINI.md" > "${GEMINI_MD}"; echo "restored ${GEMINI_MD}"
    elif [ -e "${latest}gemini-md-absent" ] && [ -f "${GEMINI_MD}" ]; then
      strip_block "${GEMINI_MD}" "${NL_GEMINI}"
      if [ ! -s "${GEMINI_MD}" ]; then rm -f "${GEMINI_MD:?}"; echo "removed ${GEMINI_MD} (it did not exist before)"; fi
    fi
    if [ -f "${latest}gemini-hooks.json" ]; then
      mkdir -p "$(dirname "${GEMINI_HOOKS_FILE}")"; cat "${latest}gemini-hooks.json" > "${GEMINI_HOOKS_FILE}"; echo "restored ${GEMINI_HOOKS_FILE}"
    elif [ -e "${latest}gemini-hooks-absent" ] && [ -f "${GEMINI_HOOKS_FILE}" ]; then
      rm -f "${GEMINI_HOOKS_FILE:?}"; echo "removed ${GEMINI_HOOKS_FILE} (it did not exist before)"
    fi
    was="$(cat "${latest}from-version" 2>/dev/null)"; [ -n "${was}" ] || was="none (v1 or not installed)"
    case "${latest}" in "${BACKUP_ROOT}"/2*) rm -rf "${latest:?}" ;; esac
    echo "rolled back to the state before the last install (harness version then: ${was})."
    echo "Restart Claude Code for it to take effect."
    exit 0
  fi
  CODEX_MANAGED=1; GEMINI_MANAGED=1; snapshot
  strip_block "${CODEX_MD}" "${NL_CODEX}"
  strip_block "${GEMINI_MD}" "${NL_GEMINI}"
  if [ -f "${GEMINI_HOOKS_FILE}" ] && command -v jq >/dev/null 2>&1; then
    tmp_gh="$(mktemp)"
    if jq 'del(.["context-harness"])' "${GEMINI_HOOKS_FILE}" > "${tmp_gh}" 2>/dev/null && jq empty "${tmp_gh}" 2>/dev/null; then
      cat "${tmp_gh}" > "${GEMINI_HOOKS_FILE}"
      echo "removed context-harness entry from ${GEMINI_HOOKS_FILE}"
    fi
    rm -f "${tmp_gh:?}"
  fi
  remove_managed
  echo "uninstalled. Your own CLAUDE.md content, settings, Codex toggle, trust list and lesson ledger were left in place."
  echo "A backup of what was removed is under ${BACKUP_ROOT} (./install.sh --rollback restores it)."
  exit 0
fi

# ================================ install =====================================

case "${ORCHESTRATOR}" in
  claude|gemini) ;;
  *) echo "error: --orchestrator must be 'claude' or 'gemini', got: '${ORCHESTRATOR}'" >&2; exit 1 ;;
esac

if [ -n "${TOP_MODEL}" ]; then
  case "${TOP_MODEL}" in
    fable|opus) ;;
    *) echo "error: --top-model must be 'fable' or 'opus', got: '${TOP_MODEL}'" >&2; exit 1 ;;
  esac
fi

if [ "${ORCHESTRATOR}" = "gemini" ] && [ -z "${TOP_MODEL}" ]; then
  TOP_MODEL="opus"
fi

# If no flag was given, ALWAYS auto-probe the tier first; only prompt (TTY) or
# default to fable (non-TTY) when the probe is inconclusive.
if [ -z "${TOP_MODEL}" ]; then
  probed="$(probe_top_model || true)"
  case "${probed}" in
    fable|opus)
      TOP_MODEL="${probed}"
      echo "auto-detected top model tier: ${TOP_MODEL}" >&2
      ;;
    *)
      if [ -t 0 ]; then
        while true; do
          printf "Strongest model on your plan? [fable/opus] (default: fable): "
          read -r answer
          case "${answer}" in
            ""|fable) TOP_MODEL="fable"; break ;;
            opus)     TOP_MODEL="opus";  break ;;
            *) echo "Invalid choice '${answer}'. Please enter 'fable' or 'opus'." >&2 ;;
          esac
        done
      else
        TOP_MODEL="fable"
        echo "tier probe inconclusive; defaulting to fable (override with --top-model)" >&2
      fi
      ;;
  esac
fi

# Sanity checks. Also catches invocation via a symlink, where BASH_SOURCE
# resolves to the link's directory instead of the repo.
[ -d "${REPO_DIR}/agents" ] || { echo "error: ${REPO_DIR}/agents not found — run install.sh from inside the repo (not via a symlink)" >&2; exit 1; }
for f in "${RULES_FILE}" "${CLAUDE_ADDENDUM}" "${CODEX_ADDENDUM}"; do
  [ -f "${f}" ] && [ -r "${f}" ] && has_any_read_bit "${f}" \
    || { echo "error: cannot read ${f}" >&2; exit 1; }
done

# Refuse to touch a malformed CLAUDE.md or Codex AGENTS.md BEFORE changing anything else.
markers_ok "${CLAUDE_MD}" || exit 1
CODEX_MANAGED="${WITH_CODEX_AGENTS}"
if [ "${CODEX_MANAGED}" -eq 1 ]; then markers_ok "${CODEX_MD}" || exit 1; fi
GEMINI_MANAGED=0
if [ "${ORCHESTRATOR}" = "gemini" ]; then
  GEMINI_MANAGED=1
  for f in "${GEMINI_ADDENDUM}" "${CLAUDE_WORKER_FILE}"; do
    [ -f "${f}" ] && [ -r "${f}" ] && has_any_read_bit "${f}" \
      || { echo "error: cannot read ${f}" >&2; exit 1; }
  done
  markers_ok "${GEMINI_MD}" || exit 1
fi

# Build each vendor's block from the ONE shared core plus its addendum, wrapped in the
# markers. Line endings are normalized (Windows checkouts may carry CRLF) so every code
# path emits LF-only and re-runs stay byte-identical.
build_block() {   # build_block <addendum> <out>
  { printf '%s\n' "${START_MARKER}"; cat "${RULES_FILE}" "$1"; printf '%s\n' "${END_MARKER}"; } | tr -d '\r' > "$2"
}
CLAUDE_BLOCK="$(mktemp)"; CODEX_BLOCK="$(mktemp)"; GEMINI_BLOCK="$(mktemp)"
trap 'rm -f "${CLAUDE_BLOCK:?}" "${CODEX_BLOCK:?}" "${GEMINI_BLOCK:?}"' EXIT
if [ "${ORCHESTRATOR}" = "gemini" ]; then
  { printf '%s\n' "${START_MARKER}"; cat "${CLAUDE_WORKER_FILE}"; printf '%s\n' "${END_MARKER}"; } | tr -d '\r' > "${CLAUDE_BLOCK}"
  build_block "${GEMINI_ADDENDUM}" "${GEMINI_BLOCK}"
else
  build_block "${CLAUDE_ADDENDUM}" "${CLAUDE_BLOCK}"
fi
build_block "${CODEX_ADDENDUM}" "${CODEX_BLOCK}"

# 0. Snapshot what is about to be replaced, so --rollback can undo this run.
snapshot

# 1. Agents (repo is source of truth — overwrite).
mkdir -p "${AGENTS_DIR}"
for f in "${REPO_DIR}"/agents/*.md; do
  cp "$f" "${AGENTS_DIR}/"
  echo "installed agent: ${AGENTS_DIR}/$(basename "$f")"
done

# 1b. Skills (repo is source of truth — overwrite the tree, including support files).
if [ -d "${SKILLS_SRC}" ]; then
  mkdir -p "${SKILLS_DIR}"
  for d in "${SKILLS_SRC}"/*/; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    mkdir -p "${SKILLS_DIR}/${name}"
    cp -R "$d". "${SKILLS_DIR}/${name}/"
    echo "installed skill: ${SKILLS_DIR}/${name}"
  done
fi

# 1c. Helper scripts, the shared hook library (the `harness` CLI needs it even when
#     no hook is registered), the Codex tier table and the version marker.
mkdir -p "${SCRIPTS_DIR}" "${H_HOME}"
if [ -f "${CODEX_REFRESH_SRC}" ]; then
  cp "${CODEX_REFRESH_SRC}" "${SCRIPTS_DIR}/codex-refresh.sh"
  chmod +x "${SCRIPTS_DIR}/codex-refresh.sh"
  echo "installed script: ${SCRIPTS_DIR}/codex-refresh.sh"
fi
if [ -f "${REPO_DIR}/scripts/harness" ]; then
  cp "${REPO_DIR}/scripts/harness" "${SCRIPTS_DIR}/harness"; chmod +x "${SCRIPTS_DIR}/harness"
  cp "${HOOKS_SRC}/harness-lib.sh" "${SCRIPTS_DIR}/harness-lib.sh"
  echo "installed script: ${SCRIPTS_DIR}/harness"
fi
[ -f "${REPO_DIR}/config/codex-tiers" ] && cp "${REPO_DIR}/config/codex-tiers" "${H_HOME}/codex-tiers"
[ -f "${REPO_DIR}/config/gemini-model" ] && cp "${REPO_DIR}/config/gemini-model" "${H_HOME}/gemini-model"
[ -f "${REPO_DIR}/config/gemini-deny" ] && cp "${REPO_DIR}/config/gemini-deny" "${H_HOME}/gemini-deny"
printf '%s\n' "${VERSION}" > "${H_HOME}/VERSION"
printf '%s-%s\n' "$(date +%s)" "$$" > "${H_HOME}/reload-epoch"

# 1f. Mods (plugin dirs, e.g. self-compact). Copied always; only activated by --with-self-compact.
if [ -d "${MODS_SRC}" ]; then
  mkdir -p "${MODS_DIR}"
  for d in "${MODS_SRC}"/*/; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    mkdir -p "${MODS_DIR}/${name}"
    cp -R "$d". "${MODS_DIR}/${name}/"
    echo "installed mod: ${MODS_DIR}/${name}"
  done
fi
if [ "${REMOVE_SELF_COMPACT}" -eq 1 ]; then
  if disable_self_compact; then echo "removed self-compact env keys from ${SETTINGS_FILE}"; fi
elif [ "${WITH_SELF_COMPACT}" -eq 1 ]; then enable_self_compact; fi

# 1d. Hooks. All opt-in: a plain install never adds a hook to settings.json (it only
# removes a leftover ops-guard, below).
if [ "${REMOVE_CONTEXT_HOOK}" -eq 1 ]; then remove_hook context-meter
elif [ "${WITH_CONTEXT_HOOK}" -eq 1 ]; then install_hook context-meter; fi
if [ "${REMOVE_GUARD}" -eq 1 ]; then remove_hook destructive-guard
elif [ "${WITH_GUARD}" -eq 1 ]; then install_hook destructive-guard; fi
if [ "${REMOVE_WORKFLOW}" -eq 1 ]; then for h in ${WORKFLOW_HOOKS}; do remove_hook "${h}"; done
elif [ "${WITH_WORKFLOW}" -eq 1 ]; then for h in ${WORKFLOW_HOOKS}; do install_hook "${h}"; done; fi
# Keep already-installed hook scripts current on a plain update.
for h in ${ALL_HOOKS} harness-lib; do
  if [ -f "${HOOKS_DIR}/${h}.sh" ] && [ -f "${HOOKS_SRC}/${h}.sh" ]; then
    cp "${HOOKS_SRC}/${h}.sh" "${HOOKS_DIR}/${h}.sh"; chmod +x "${HOOKS_DIR}/${h}.sh"
  fi
done
# ...and take out a hook this installer no longer ships (ops-guard was removed): its
# registrations under every matcher, then its script. Idempotent; other hooks untouched.
for h in ${LEGACY_HOOKS}; do
  if unregister_hook "${h}" "${HOOKS_DIR}/${h}.sh"; then echo "removed retired ${h} hook registration from ${SETTINGS_FILE}"; fi
  # (kept if the settings still name it, e.g. no jq to edit them: a dangling entry is worse)
  if [ -f "${HOOKS_DIR}/${h}.sh" ] && ! grep -qF "${HOOKS_DIR}/${h}.sh" "${SETTINGS_FILE}" 2>/dev/null; then rm -f "${HOOKS_DIR:?}/${h}.sh"; echo "removed retired hook: ${HOOKS_DIR}/${h}.sh"; fi
done
# Same for destructive-guard (former "Bash" -> "Bash|PowerShell").
if [ "${WITH_GUARD}" -eq 0 ] && [ "${REMOVE_GUARD}" -eq 0 ] && [ -f "${HOOKS_DIR}/destructive-guard.sh" ] \
   && grep -q 'destructive-guard.sh' "${SETTINGS_FILE}" 2>/dev/null; then install_hook destructive-guard; fi

# 1e. If top model is opus, rewrite the INSTALLED oracle.md only (repo copy untouched).
INSTALLED_ORACLE="${AGENTS_DIR}/oracle.md"
if [ "${TOP_MODEL}" = "opus" ]; then
  tmp_oracle="$(mktemp)"
  while IFS= read -r line; do
    case "${line}" in
      "model: "*) printf 'model: opus\n' ;;
      "description: "*)
        printf 'description: Last resort, expensive, read-only, fresh context — material too big for the main thread, or architect failed.\n'
        ;;
      *) printf '%s\n' "${line}" ;;
    esac
  done < "${INSTALLED_ORACLE}" > "${tmp_oracle}"
  cat "${tmp_oracle}" > "${INSTALLED_ORACLE}"
  rm -f "${tmp_oracle:?}"
  echo "patched installed oracle.md for top-model=opus"
fi

# 2. Core rules block in CLAUDE.md (everything outside the markers is preserved).
install_block "${CLAUDE_MD}" "${CLAUDE_BLOCK}" "core rules" "${NL_CLAUDE}"

# 3. Optional: portable core for Codex CLI sessions.
if [ "${WITH_CODEX_AGENTS}" -eq 1 ]; then
  install_block "${CODEX_MD}" "${CODEX_BLOCK}" "portable core" "${NL_CODEX}"
fi

# 4. Gemini Neon orchestrator mode (Antigravity + T3 Code).
if [ "${ORCHESTRATOR}" = "gemini" ]; then
  install_block "${GEMINI_MD}" "${GEMINI_BLOCK}" "Gemini Neon orchestrator rules" "${NL_GEMINI}"

  # Copy skills (except gemini-evaluate/gemini-ask, since Neon is Gemini) to ~/.gemini/config/skills/
  GEMINI_SKILLS_DIR="${GEMINI_CONFIG_DIR}/skills"
  mkdir -p "${GEMINI_SKILLS_DIR}"
  for d in "${SKILLS_SRC}"/*/; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    case "${name}" in gemini-evaluate|gemini-ask) continue ;; esac
    mkdir -p "${GEMINI_SKILLS_DIR}/${name}"
    cp -R "$d". "${GEMINI_SKILLS_DIR}/${name}/"
    echo "installed Gemini skill: ${GEMINI_SKILLS_DIR}/${name}"
  done

  # Ensure all hook scripts + agy-adapter.sh are present in HOOKS_DIR
  mkdir -p "${HOOKS_DIR}"
  for h in ${ALL_HOOKS} harness-lib agy-adapter; do
    if [ -f "${HOOKS_SRC}/${h}.sh" ]; then
      cp "${HOOKS_SRC}/${h}.sh" "${HOOKS_DIR}/${h}.sh"; chmod +x "${HOOKS_DIR}/${h}.sh"
    fi
  done

  # Claude worker posture: keep ONLY destructive-guard + claude-scope-guard; remove orchestrator hooks
  for h in context-meter ${WORKFLOW_HOOKS}; do unregister_hook "${h}" || true; done
  install_hook destructive-guard
  install_hook claude-scope-guard

  # Register Antigravity hooks in ~/.gemini/config/hooks.json (idempotent merge, preserves user hooks)
  ADAPTER_PATH="${HOOKS_DIR}/agy-adapter.sh"
  if command -v cygpath >/dev/null 2>&1; then ADAPTER_PATH="$(cygpath -m "${ADAPTER_PATH}")"; fi
  if command -v jq >/dev/null 2>&1; then
    mkdir -p "${GEMINI_CONFIG_DIR}"
    [ -s "${GEMINI_HOOKS_FILE}" ] || printf '{}\n' > "${GEMINI_HOOKS_FILE}"
    tmp_gh="$(mktemp)"
    if jq --arg a "${ADAPTER_PATH}" '
      .["context-harness"] = {
        enabled: true,
        SessionStart: [
          { type: "command", command: ("bash \"" + $a + "\" session-state"), timeout: 15 }
        ],
        PreToolUse: [
          { matcher: "run_command|mcp_t3-code_delegate_task|invoke_subagent", hooks: [
            { type: "command", command: ("bash \"" + $a + "\" pre-tool"), timeout: 30 }
          ]}
        ],
        PostToolUse: [
          { matcher: "run_command|edit_file|write_file", hooks: [
            { type: "command", command: ("bash \"" + $a + "\" post-tool"), timeout: 15 }
          ]}
        ],
        PreInvocation: [
          { type: "command", command: ("bash \"" + $a + "\" context-meter"), timeout: 10 }
        ],
        Stop: [
          { type: "command", command: ("bash \"" + $a + "\" stop-gate"), timeout: 180 }
        ]
      }
    ' "${GEMINI_HOOKS_FILE}" > "${tmp_gh}" 2>/dev/null && jq empty "${tmp_gh}" 2>/dev/null; then
      cat "${tmp_gh}" > "${GEMINI_HOOKS_FILE}"
      echo "registered Antigravity hooks in ${GEMINI_HOOKS_FILE}"
    else
      echo "warning: could not update ${GEMINI_HOOKS_FILE}; left untouched" >&2
    fi
    rm -f "${tmp_gh:?}"
  else
    echo "warning: jq not found — skipping ${GEMINI_HOOKS_FILE} registration" >&2
  fi

  COMPACT_SRV="${MODS_DIR}/gemini-self-compact/server.mjs"
  if command -v cygpath >/dev/null 2>&1; then COMPACT_SRV="$(cygpath -m "${COMPACT_SRV}")"; fi
  cat <<GEMINI_DONE

Done (ContextHarness ${VERSION} — Gemini Neon Orchestrator mode for T3 Code).
  - Orchestrator rules:  ${GEMINI_MD}
  - Orchestrator hooks:  ${GEMINI_HOOKS_FILE}
  - Claude worker rules: ${CLAUDE_MD} (worker-only + destructive-guard + claude-scope-guard)
  - Self-compact MCP:    ${COMPACT_SRV}
    Register once in T3 Code (via t3_mcp_server_update):
      name: "gemini-self-compact", command: "node", args: ["${COMPACT_SRV}"]
  - Undo this install:   ./install.sh --rollback
GEMINI_DONE
  exit 0
fi

ORCH_MODEL="${TOP_FABLE_PIN}"; [ "${TOP_MODEL}" = "opus" ] && ORCH_MODEL="opus"
cat <<DONE

Done (ContextHarness ${VERSION}). Next steps:
  1. Start (or restart) Claude Code.
  2. Run /agents — you should see scout, executor, verifier, architect, and oracle at user level.
  3. Set your orchestrator model once: /model ${ORCH_MODEL}
     (or make it the default by adding  "model": "${ORCH_MODEL}"  to ${SETTINGS_FILE})
  4. To update later: git pull && ./install.sh --top-model ${TOP_MODEL}
  5. Recommended: ./install.sh --recommended   (verification gate, session recovery, safety guards, context meter)
  6. Check the install any time: ${SCRIPTS_DIR}/harness doctor
  7. Undo this install: ./install.sh --rollback
DONE

# Antigravity CLI (agy) for /gemini-evaluate and /gemini-ask. Installed with --with-gemini (part of
# --recommended) when it is missing: winget on Windows where available, otherwise Google's own
# install script. A failed install never fails this installer. HARNESS_NO_AGY_INSTALL=1 skips it.
AGY_SIGNIN="Then run \`agy\` once in a terminal and follow the sign-in (on a server without a browser it prints a link to open elsewhere), and check with: ${SCRIPTS_DIR}/harness doctor"
if command -v agy >/dev/null 2>&1; then :
elif [ "${WITH_GEMINI}" -eq 1 ] && [ -z "${HARNESS_NO_AGY_INSTALL:-}" ]; then
  echo "Installing the Antigravity CLI (agy) for /gemini-evaluate and /gemini-ask..."
  agy_rc=1
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*)
      if command -v winget >/dev/null 2>&1; then
        winget install --id Google.AntigravityCLI -e --source winget --disable-interactivity >/dev/null 2>&1 && agy_rc=0 || agy_rc=$?
      elif command -v powershell >/dev/null 2>&1; then
        powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://antigravity.google/cli/install.ps1 | iex" >/dev/null 2>&1 && agy_rc=0 || agy_rc=$?
      fi ;;
    *)
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL https://antigravity.google/cli/install.sh | bash >/dev/null 2>&1 && agy_rc=0 || agy_rc=$?
      fi ;;
  esac
  if [ "${agy_rc}" -eq 0 ]; then echo "installed: Antigravity CLI (agy). Open a new terminal so it is on PATH. ${AGY_SIGNIN}"
  else echo "Could not install the Antigravity CLI automatically (Gemini skills stay off; everything else is installed). Install it by hand: https://antigravity.google/docs/getting-started/ . ${AGY_SIGNIN}"; fi
else
  echo "Optional (/gemini-evaluate, /gemini-ask): the Antigravity CLI (agy) is not installed. ./install.sh --with-gemini (or --recommended) installs it. ${AGY_SIGNIN}"
fi

if [ -e "${CODEX_TOGGLE}" ]; then
  echo "Codex routing is ON: after any Codex CLI update run ./install.sh --refresh-codex (restarts the plugin's resident broker, which pins the old CLI)."
fi
