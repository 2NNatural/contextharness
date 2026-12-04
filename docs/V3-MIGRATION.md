# Moving from v2 to v3 (lean)

**What to do:** `git pull && ./install.sh --recommended` (add `--with-codex-agents` if you use Codex). Restart Claude Code (and Codex). Check with `~/.claude/scripts/harness doctor`. Undo with `./install.sh --rollback` (it also restores `~/.codex/AGENTS.md` when the install used `--with-codex-agents`).

**What the installer changes**
- The `model-harness` block in `~/.claude/CLAUDE.md` is replaced by the v3 block (same markers, so anything else in the file, including other marked blocks, is untouched).
- With `--with-codex-agents`, the block in `~/.codex/AGENTS.md` is replaced by the same shared core plus a short Codex note. Without that flag `~/.codex` is never touched.
- Agents and skills are overwritten with the shorter v3 versions. Your trust list, lessons, session state and Codex toggle are kept.
- A leftover `ops-guard` hook (retired in v2.x) is unregistered and its script removed; your own hooks stay.

**What behaves differently**
- Small edits are made by the main thread instead of an `executor` spawn. A non-trivial change is still checked by a separate `verifier`; a one-line change may be checked by running it.
- Codex sessions follow the same Normal/Careful modes as Claude, and say "independent check: not done" when they checked their own work.
- The rules text the model sees at the start of every session is less than half its v2 size.

**Where things went:** `routing-rules.md` → `core/CORE.md` + `core/CLAUDE.md`; `codex/AGENTS.block.md` → `core/CORE.md` + `core/CODEX.md`. Model names per agent live in each agent's `model:` line and are listed once in `core/CLAUDE.md`.
