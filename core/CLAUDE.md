
**Claude Code.**
- Main thread: small low-risk edits (1–2 known files), quick answers, short commands; never read big files whole (>~100 lines). Else route to `scout` · `executor` (hard spec: `high` effort) · `verifier` · `architect` · `oracle`; ladder `scout` → `architect` → `oracle`. Spawn only to save tokens or gain independence (table agents only unless a skill names one). One coherent change per `executor`; fan independent lookups in one message; never parallelize coupled edits.
- Prompts short & self-contained; keep conclusions only; late notices: one line. Effort by difficulty; failed twice: escalate model once. Send noisy output to an agent or log.
- Never route around a block. Never ask to `/compact` or restart.
- Skills: Careful runs `plan` then `review` · `verify` · `audit` · `learn` after an operator-caught mistake or repeat failure · `parallel` · `routing-refresh`.
- Codex: only when the operator asks for it AND `~/.claude/codex-routing.on` exists; read-only via `~/.claude/scripts/harness codex-review`.
