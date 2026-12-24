# gemini-self-compact

Zero-dependency stdio MCP server exposing `compact_context` for Gemini Neon running through Antigravity ACP in T3 Code.

## How it works
1. Neon calls `compact_context({ focus?, resume_instruction? })` at any natural breakpoint (no minimum token floor — the model decides when verbatim history is no longer needed).
2. The server acquires a per-thread lock, checks recursive-loop guards, merges `focus` with `.claude/harness/STATE.md`, recent `journal.jsonl` edits, and `verify.last`, and records the pre-compaction token count.
3. It queues a fresh-context rollover in the **same visible T3 thread** via `t3_thread_send` (`mode: "queue"`, `freshContext: true`).
4. When the current turn ends, T3 starts a brand-new Antigravity ACP session automatically; the `PreInvocation` `context-meter` hook verifies and reports the actual token reduction.

## Registration in T3 Code
Installed to `~/.claude/mods/gemini-self-compact/server.mjs` by `./install.sh --orchestrator gemini`.
Register once in T3 Code via `t3_mcp_server_update` (`name: "gemini-self-compact"`, `command: "node"`, `args: ["<path>/server.mjs"]`).
