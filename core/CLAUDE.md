
**Claude Code.**
- Main thread: small edits (1–2 known files), quick answers, short commands. Else route by agent description: `scout` haiku · `executor` sonnet · `verifier` sonnet · `architect` opus · `oracle` strongest; ladder `scout` → `architect` → `oracle`. Spawn only to save main-thread tokens or gain independence; table agents only, unless a skill names one. One coherent change per `executor`; fan independent lookups out in one message; never parallelize coupled edits.
- Prompts short and self-contained (paths, constraints, done criteria, reply format); keep only conclusions. Effort by difficulty. Failed twice: escalate the model once. Read only needed ranges; send noisy output to an agent or log.
- Hooks: stop-gate blocks finishing if nothing ran since the last edit (run the scoped check). The delete guard may ask Allow/Deny; never route around a block. `[context: ~N%]` is a meter; suggest `/compact` once per boundary.
- Skills: `plan` · `verify` · `review` · `audit` · `learn` · `parallel` · `routing-refresh`.
- Codex: only for an asked-for second opinion with `~/.claude/codex-routing.on` present; read-only via `~/.claude/scripts/harness codex-review`, never writing code.
