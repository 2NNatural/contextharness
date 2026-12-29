import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const SERVER = path.resolve(
  path.dirname(new URL(import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, "$1")),
  "..",
  "mods",
  "gemini-self-compact",
  "server.mjs",
);

function runMcp(messages, envExtra = {}, cwd = os.tmpdir()) {
  const input = messages.map((m) => JSON.stringify(m)).join("\n") + "\n";
  const res = spawnSync(process.execPath, [SERVER], {
    input,
    encoding: "utf8",
    cwd,
    env: { ...process.env, ...envExtra },
    timeout: 10000,
  });
  assert.equal(res.status, 0, `server exited ${res.status}: ${res.stderr}`);
  return res.stdout
    .trim()
    .split(/\r?\n/)
    .filter(Boolean)
    .map((l) => JSON.parse(l));
}

const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "ch-gemini-compact-"));
const fakeClaude = path.join(tmpRoot, "claude");
const fakeRepo = path.join(tmpRoot, "repo");
fs.mkdirSync(path.join(fakeRepo, ".claude", "harness"), { recursive: true });
fs.writeFileSync(path.join(fakeRepo, ".claude", "harness", "STATE.md"), "# Task State\n- Goal: Ship feature X\n");

// Create fake transcript with small context (12k tokens) — must STILL be allowed!
const transcript = path.join(tmpRoot, "transcript.jsonl");
fs.writeFileSync(
  transcript,
  [
    JSON.stringify({ role: "assistant", usage: { input_tokens: 10000, output_tokens: 2000 } }),
    JSON.stringify({ role: "assistant", usage: { input_tokens: 11000, output_tokens: 1500 } }),
  ].join("\n") + "\n",
);

const baseEnv = {
  CLAUDE_CONFIG_DIR: fakeClaude,
  T3CODE_THREAD_ID: "thread-test-1",
  ANTIGRAVITY_CONVERSATION_ID: "conv-session-A",
  ANTIGRAVITY_TRANSCRIPT_PATH: transcript,
  HARNESS_COMPACT_DRY_RUN: "1",
};

// 1. initialize + tools/list + tools/call (small context allowed!)
const out1 = runMcp(
  [
    { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2024-11-05" } },
    { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} },
    { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "compact_context", arguments: { focus: "Finished step 1; next is step 2." } } },
  ],
  baseEnv,
  fakeRepo,
);

assert.equal(out1.length, 3);
assert.equal(out1[0].result.serverInfo.name, "gemini-self-compact");
assert.equal(out1[1].result.tools[0].name, "compact_context");
assert.equal(out1[2].result.isError, false, `expected success, got: ${out1[2].result.content[0].text}`);
assert.match(out1[2].result.content[0].text, /Compaction queued/);
assert.match(out1[2].result.content[0].text, /13k tokens/);

// Verify STATE.md updated and pending verification file written
const updatedState = fs.readFileSync(path.join(fakeRepo, ".claude", "harness", "STATE.md"), "utf8");
assert.match(updatedState, /Finished step 1; next is step 2\./);
const pending = JSON.parse(fs.readFileSync(path.join(fakeClaude, "harness", "state", "compact-pending-thread-test-1.json"), "utf8"));
assert.equal(pending.preTokens, 12500);
assert.equal(pending.preConversationId, "conv-session-A");

// 2. Duplicate call in the exact same ACP session must be blocked
const out2 = runMcp(
  [{ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "compact_context", arguments: { focus: "again" } } }],
  baseEnv,
  fakeRepo,
);
assert.equal(out2[0].result.isError, true);
assert.match(out2[0].result.content[0].text, /already queued/);

// 3. Immediate recursive call in a brand-new session with <2 assistant turns must be blocked
const emptyTranscript = path.join(tmpRoot, "transcript-new.jsonl");
fs.writeFileSync(emptyTranscript, JSON.stringify({ role: "assistant", usage: { input_tokens: 4000, output_tokens: 500 } }) + "\n");
const out3 = runMcp(
  [{ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "compact_context", arguments: { focus: "loop" } } }],
  { ...baseEnv, ANTIGRAVITY_CONVERSATION_ID: "conv-session-B", ANTIGRAVITY_TRANSCRIPT_PATH: emptyTranscript },
  fakeRepo,
);
assert.equal(out3[0].result.isError, true);
assert.match(out3[0].result.content[0].text, /loop guard/i);

// 4. After 2+ assistant turns in the new session, compact_context succeeds even if context is still small
fs.appendFileSync(emptyTranscript, JSON.stringify({ role: "assistant", usage: { input_tokens: 5000, output_tokens: 600 } }) + "\n");
const out4 = runMcp(
  [{ jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "compact_context", arguments: { focus: "Done with step 2." } } }],
  { ...baseEnv, ANTIGRAVITY_CONVERSATION_ID: "conv-session-B", ANTIGRAVITY_TRANSCRIPT_PATH: emptyTranscript },
  fakeRepo,
);
assert.equal(out4[0].result.isError, false);
assert.match(out4[0].result.content[0].text, /Compaction queued/);

// 5. Real Antigravity top-level PLANNER_RESPONSE transcript schema (input_tokens + cache_read_tokens + output_tokens)
const agyTranscript = path.join(tmpRoot, "transcript-agy.jsonl");
fs.writeFileSync(
  agyTranscript,
  [
    JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "hi" }),
    JSON.stringify({ step_index: 1, type: "PLANNER_RESPONSE", input_tokens: 20000, cache_read_tokens: 0, output_tokens: 1000 }),
    JSON.stringify({ step_index: 2, type: "PLANNER_RESPONSE", input_tokens: 5000, cache_read_tokens: 21000, output_tokens: 500 }),
  ].join("\n") + "\n",
);
const out5 = runMcp(
  [{ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "compact_context", arguments: { focus: "Antigravity schema test." } } }],
  { ...baseEnv, T3CODE_THREAD_ID: "thread-test-agy", ANTIGRAVITY_CONVERSATION_ID: "conv-session-C", ANTIGRAVITY_TRANSCRIPT_PATH: agyTranscript },
  fakeRepo,
);
assert.equal(out5[0].result.isError, false, `expected success on Antigravity schema, got: ${out5[0].result.content[0].text}`);
assert.match(out5[0].result.content[0].text, /27k tokens/);
const pendingAgy = JSON.parse(fs.readFileSync(path.join(fakeClaude, "harness", "state", "compact-pending-thread-test-agy.json"), "utf8"));
assert.equal(pendingAgy.preTokens, 26500);

fs.rmSync(tmpRoot, { recursive: true, force: true });
console.log("PASS: gemini-self-compact MCP tests (5/5)");
