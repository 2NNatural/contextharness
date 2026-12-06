
**Claude Code.**
- Main thread: small, understood, low-risk edits (1–2 known files), quick answers, short commands; never reads big files whole (>~100 lines). Else route by agent description: `scout` haiku · `executor` sonnet (hard spec: `high` effort) · `verifier` sonnet · `architect` opus · `oracle` strongest; ladder `scout` → `architect` → `oracle`. Spawn only to save main-thread tokens or gain independence; table agents only, unless a skill names one. One coherent change per `executor`; fan independent lookups out in one message; never parallelize coupled edits.
- Prompts short and self-contained (paths, constraints, done criteria, reply format); keep only conclusions; late agent notices: one-line reply. Effort by difficulty. Failed twice: escalate the model once. Send noisy output to an agent or log.
- Hooks: stop-gate blocks finishing if nothing ran since the last edit (run the scoped check). The delete guard may ask Allow/Deny; never route around a block.
- Compaction is automatic; never ask the operator to /compact or start a fresh session. `[context: ~N%]` is a meter, not a trigger. At a task breakpoint with large context, call `compact_context` (with a focus) yourself.
- Skills: Careful runs `plan` then `review` · `verify` · `audit` · `learn` after an operator-caught mistake or repeat failure · `parallel` · `routing-refresh`.
- Codex: only when the operator asks for it AND `~/.claude/codex-routing.on` exists; read-only via `~/.claude/scripts/harness codex-review`, never writing code.
