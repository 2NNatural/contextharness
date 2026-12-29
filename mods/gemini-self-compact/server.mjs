#!/usr/bin/env node
/**
 * gemini-self-compact — Zero-dependency stdio MCP server exposing `compact_context`
 * for Gemini Neon running through Antigravity ACP in T3 Code.
 *
 * How it works:
 *   1. Model calls `compact_context({ focus?, resume_instruction? })` at any natural breakpoint
 *      (no minimum token floor — the model decides when earlier verbatim detail is no longer needed).
 *   2. Enforces atomic locking + recursive-loop guards (no duplicate call in the same ACP session;
 *      no immediate re-compaction in a fresh session before real work has occurred).
 *   3. Persists/merges condensed working state into `.claude/harness/STATE.md` (reusing ContextHarness
 *      state, journal edited files, and last verification result) and records pre-compaction token
 *      count so the next session's `PreInvocation` hook verifies actual context reduction.
 *   4. Calls T3 Code's `t3_thread_send` with `mode: "queue"` and `freshContext: true` targeting
 *      `T3CODE_THREAD_ID`, which preserves the visible T3 thread, starts a clean Antigravity ACP
 *      session after the current turn finishes (zero concurrent writes), and resumes automatically.
 */

import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import crypto from "node:crypto";
import { execFileSync, spawnSync } from "node:child_process";

const SERVER_INFO = { name: "gemini-self-compact", version: "1.0.0" };
const TOOL_DESCRIPTION =
  "Compact this conversation's context at the end of the current turn by rolling over to a fresh Antigravity session in the same T3 thread with your condensed working state preserved. Call it at natural breakpoints (a task finished, switching topics) when earlier verbatim detail is no longer needed — regardless of current context size. Don't call it if you still need exact earlier content. Optional `focus`: what the next session must preserve.";

function harnessDir() {
  return path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude"), "harness");
}

function safeId(raw) {
  return String(raw || "unknown").replace(/[^A-Za-z0-9._-]/g, "_").slice(0, 96);
}

function findProjectRoot(cwd) {
  try {
    const out = execFileSync("git", ["-C", cwd, "rev-parse", "--show-toplevel"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 3000,
    }).trim();
    if (out) return out;
  } catch {
    // Not a git repo
  }
  return cwd;
}

function readTextCapped(filePath, maxBytes) {
  try {
    if (!fs.existsSync(filePath)) return "";
    const buf = fs.readFileSync(filePath);
    if (buf.length <= maxBytes) return buf.toString("utf8").trim();
    return buf.subarray(0, maxBytes).toString("utf8").trim() + "\n...[truncated]";
  } catch {
    return "";
  }
}

function readRecentJournalEdits(stateDir) {
  const jPath = path.join(stateDir, "journal.jsonl");
  if (!fs.existsSync(jPath)) return [];
  try {
    const lines = fs.readFileSync(jPath, "utf8").split(/\r?\n/);
    const seen = new Set();
    const files = [];
    for (let i = lines.length - 1; i >= 0 && files.length < 20; i--) {
      const line = lines[i].trim();
      if (!line) continue;
      try {
        const rec = JSON.parse(line);
        if (rec.k === "edit" && typeof rec.f === "string" && !seen.has(rec.f)) {
          seen.add(rec.f);
          files.push(rec.f);
        }
      } catch {
        // skip torn line
      }
    }
    return files.reverse();
  } catch {
    return [];
  }
}

/**
 * Inspect a transcript JSONL file for (a) the latest observed total token usage and
 * (b) the count of assistant turns in this session (used by the recursive-loop guard).
 */
export function inspectTranscript(transcriptPath) {
  if (!transcriptPath || !fs.existsSync(transcriptPath)) {
    return { tokens: null, assistantTurns: 0 };
  }
  let tokens = null;
  let assistantTurns = 0;
  try {
    const raw = fs.readFileSync(transcriptPath, "utf8");
    for (const line of raw.split(/\r?\n/)) {
      if (!line.trim()) continue;
      let obj;
      try {
        obj = JSON.parse(line);
      } catch {
        continue;
      }
      // Antigravity transcript or Claude transcript formats
      const role = obj.role || obj.type || obj.stepType || "";
      if (
        role === "assistant" ||
        role === "model" ||
        role === "PLANNER_RESPONSE" ||
        role === "CORTEX_STEP_TYPE_PLANNER_RESPONSE"
      ) {
        assistantTurns += 1;
      }
      const u =
        obj.usage ||
        obj.message?.usage ||
        obj.usageMetadata ||
        obj.metadata?.usage ||
        obj.tokenUsage ||
        null;
      if (u && typeof u === "object") {
        const total =
          Number(u.totalTokens ?? u.total_tokens ?? 0) ||
          Number(u.input_tokens ?? u.inputTokens ?? u.promptTokenCount ?? 0) +
            Number(u.cache_creation_input_tokens ?? u.cacheCreationInputTokens ?? 0) +
            Number(u.cache_read_input_tokens ?? u.cacheReadInputTokens ?? u.cache_read_tokens ?? u.cachedContentTokenCount ?? 0) +
            Number(u.output_tokens ?? u.outputTokens ?? u.candidatesTokenCount ?? 0);
        if (total > 0) tokens = total;
      } else if (
        Number(obj.input_tokens ?? 0) > 0 ||
        Number(obj.cache_read_tokens ?? 0) > 0 ||
        Number(obj.output_tokens ?? 0) > 0
      ) {
        const total =
          Number(obj.input_tokens ?? 0) +
          Number(obj.cache_read_tokens ?? 0) +
          Number(obj.cache_creation_tokens ?? 0) +
          Number(obj.output_tokens ?? 0);
        if (total > 0) tokens = total;
      }
    }
  } catch {
    // fail open
  }
  return { tokens, assistantTurns };
}

function resolveTranscriptPath(convId) {
  if (process.env.ANTIGRAVITY_TRANSCRIPT_PATH && fs.existsSync(process.env.ANTIGRAVITY_TRANSCRIPT_PATH)) {
    return process.env.ANTIGRAVITY_TRANSCRIPT_PATH;
  }
  const appData = process.env.ANTIGRAVITY_APP_DATA_DIR;
  if (appData && convId) {
    const candidate = path.join(appData, "brain", convId, ".system_generated", "logs", "transcript.jsonl");
    if (fs.existsSync(candidate)) return candidate;
  }
  return "";
}

function acquireLock(lockPath) {
  const now = Date.now();
  try {
    const fd = fs.openSync(lockPath, "wx");
    fs.writeFileSync(fd, JSON.stringify({ pid: process.pid, ts: now }));
    fs.closeSync(fd);
    return true;
  } catch (err) {
    if (err && err.code === "EEXIST") {
      try {
        const st = fs.statSync(lockPath);
        if (now - st.mtimeMs > 15000) {
          fs.unlinkSync(lockPath);
          const fd = fs.openSync(lockPath, "wx");
          fs.writeFileSync(fd, JSON.stringify({ pid: process.pid, ts: now }));
          fs.closeSync(fd);
          return true;
        }
      } catch {
        return false;
      }
    }
    return false;
  }
}

function releaseLock(lockPath) {
  try {
    fs.unlinkSync(lockPath);
  } catch {
    // ignore
  }
}

function callT3ThreadSend(payload) {
  if (process.env.HARNESS_COMPACT_DRY_RUN === "1") {
    return { ok: true, dryRun: true, delivery: "queued", payload };
  }

  const argsJson = JSON.stringify(payload);
  const callBin = process.env.T3_ACP_MCP_CALL;
  const nodeBin = process.env.T3_ACP_MCP_NODE;
  const entrypoint = process.env.T3_ACP_MCP_ENTRYPOINT;

  if (callBin) {
    const res = spawnSync(callBin, ["t3_thread_send", "-"], {
      input: argsJson,
      encoding: "utf8",
      timeout: 15000,
      windowsHide: true,
    });
    if (res.status === 0) {
      return { ok: true, stdout: (res.stdout || "").trim() };
    }
    return {
      ok: false,
      error: `T3_ACP_MCP_CALL exited ${res.status}: ${(res.stderr || res.stdout || "").trim().slice(0, 400)}`,
    };
  }

  if (nodeBin) {
    const cliArgs = [];
    if (entrypoint) cliArgs.push(entrypoint);
    cliArgs.push("acp-mcp-call", "t3_thread_send", argsJson);
    const res = spawnSync(nodeBin, cliArgs, {
      encoding: "utf8",
      timeout: 15000,
      env: { ...process.env, ELECTRON_RUN_AS_NODE: "1" },
      windowsHide: true,
    });
    if (res.status === 0) {
      return { ok: true, stdout: (res.stdout || "").trim() };
    }
    return {
      ok: false,
      error: `acp-mcp-call exited ${res.status}: ${(res.stderr || res.stdout || "").trim().slice(0, 400)}`,
    };
  }

  return {
    ok: false,
    error: "No T3 ACP MCP bridge found (T3_ACP_MCP_CALL / T3_ACP_MCP_NODE unset).",
  };
}

export function handleCompactContext(args = {}) {
  const threadId = process.env.T3CODE_THREAD_ID || "";
  const convId = process.env.ANTIGRAVITY_CONVERSATION_ID || "nosession";
  const cwd = process.cwd();
  const hDir = harnessDir();
  const stateRoot = path.join(hDir, "state");
  fs.mkdirSync(stateRoot, { recursive: true });

  if (!threadId && process.env.HARNESS_COMPACT_DRY_RUN !== "1") {
    return {
      isError: true,
      text: "compact_context requires T3 Code (T3CODE_THREAD_ID is not set in this environment).",
    };
  }

  const tidKey = safeId(threadId || "dryrun");
  const lockPath = path.join(stateRoot, `compact-lock-${tidKey}.lock`);
  if (!acquireLock(lockPath)) {
    return {
      isError: true,
      text: "Compaction is already in progress for this thread; skipping duplicate request.",
    };
  }

  try {
    const guardPath = path.join(stateRoot, `compact-guard-${tidKey}.json`);
    const nowSec = Math.floor(Date.now() / 1000);
    const cooldownSec = Number(process.env.HARNESS_COMPACT_COOLDOWN_SEC ?? 30);
    const minTurnsAfterRollover = Number(process.env.HARNESS_COMPACT_MIN_TURNS ?? 2);

    const transcriptPath = resolveTranscriptPath(convId);
    const { tokens: preTokens, assistantTurns } = inspectTranscript(transcriptPath);

    let guard = null;
    try {
      if (fs.existsSync(guardPath)) {
        guard = JSON.parse(fs.readFileSync(guardPath, "utf8"));
      }
    } catch {
      guard = null;
    }

    // 1. Prevent duplicate compaction within the exact same ACP session
    if (guard && guard.lastConversationId === convId && convId !== "nosession") {
      return {
        isError: true,
        text: "Compaction is already queued for this session; finish this turn to complete the rollover.",
      };
    }

    // 2. Prevent recursive compaction loops immediately after a fresh rollover
    if (
      guard &&
      typeof guard.lastTimestamp === "number" &&
      nowSec - guard.lastTimestamp < cooldownSec &&
      assistantTurns < minTurnsAfterRollover
    ) {
      return {
        isError: true,
        text: `Compaction loop guard: this fresh session rolled over ${nowSec - guard.lastTimestamp}s ago (${assistantTurns} assistant turns). Complete real work before compacting again.`,
      };
    }

    const focus = typeof args.focus === "string" ? args.focus.trim() : "";
    const resumeInstruction =
      typeof args.resume_instruction === "string" && args.resume_instruction.trim()
        ? args.resume_instruction.trim()
        : "Resume the active task seamlessly using the preserved state above. If the task is already finished, confirm completion briefly and wait for the operator.";

    const root = findProjectRoot(cwd);
    const stateMdPath = path.join(root, ".claude", "harness", "STATE.md");
    const existingStateMd = readTextCapped(stateMdPath, 2500);
    const sessionStateDir = path.join(stateRoot, safeId(convId));
    const editedFiles = readRecentJournalEdits(sessionStateDir);
    const verifyLast = readTextCapped(path.join(sessionStateDir, "verify.last"), 300);

    // Update STATE.md if `.claude/harness/` already exists (or if focus was given inside a project)
    if (focus) {
      try {
        const harnessSub = path.join(root, ".claude", "harness");
        if (fs.existsSync(harnessSub)) {
          const stamp = new Date().toISOString();
          const section = `\n\n## Compaction Handoff (${stamp})\n${focus}\n`;
          if (fs.existsSync(stateMdPath)) {
            fs.appendFileSync(stateMdPath, section, "utf8");
          } else {
            fs.writeFileSync(stateMdPath, `# Task State\n${section}`, "utf8");
          }
        }
      } catch {
        // non-fatal
      }
    }

    const parts = [
      "[Context compacted — fresh Antigravity session in the same T3 thread. Trust this handoff and STATE.md over prior memory. Do not call compact_context again until meaningful new work completes.]",
    ];
    if (focus) {
      parts.push(`## Preserved Focus\n${focus}`);
    }
    if (existingStateMd) {
      parts.push(`## STATE.md\n${existingStateMd}`);
    }
    if (editedFiles.length > 0) {
      parts.push(`## Files Edited Prior to Compaction\n- ${editedFiles.join("\n- ")}`);
    }
    if (verifyLast) {
      parts.push(`## Last Verification\n${verifyLast}`);
    }
    parts.push(`## Next\n${resumeInstruction}`);

    const handoffMessage = parts.join("\n\n");
    const clientRequestId = `compact-${safeId(convId)}-${nowSec}-${crypto.randomBytes(3).toString("hex")}`;

    const sendRes = callT3ThreadSend({
      threadId: threadId || "dryrun",
      message: handoffMessage,
      mode: "queue",
      freshContext: true,
      clientRequestId,
    });

    if (!sendRes.ok) {
      return {
        isError: true,
        text: `Failed to queue T3 fresh-context rollover: ${sendRes.error}`,
      };
    }

    // Record guard + pending verification marker (read by PreInvocation context-meter on next session)
    const nextGuard = {
      lastConversationId: convId,
      lastTimestamp: nowSec,
      preTokens,
      threadId: threadId || "dryrun",
      count: (guard?.count || 0) + 1,
    };
    fs.writeFileSync(guardPath, JSON.stringify(nextGuard, null, 2), "utf8");

    const pendingPath = path.join(stateRoot, `compact-pending-${tidKey}.json`);
    fs.writeFileSync(
      pendingPath,
      JSON.stringify(
        {
          preTokens,
          preConversationId: convId,
          timestamp: nowSec,
          clientRequestId,
          focusSummary: focus.slice(0, 200),
        },
        null,
        2,
      ),
      "utf8",
    );

    const tokNote = preTokens !== null ? ` (pre-compaction context: ~${Math.round(preTokens / 1000)}k tokens)` : "";
    return {
      isError: false,
      text: `Compaction queued${tokNote}: a fresh Antigravity session will start automatically in this thread as soon as this turn ends. Stop now so the rollover can proceed.`,
    };
  } finally {
    releaseLock(lockPath);
  }
}

function sendJson(obj) {
  process.stdout.write(JSON.stringify(obj) + "\n");
}

function handleMessage(msg) {
  if (!msg || typeof msg !== "object") return;
  const { id, method, params } = msg;

  // Notifications have no id
  if (id === undefined || id === null) return;

  if (method === "initialize") {
    sendJson({
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: params?.protocolVersion || "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO,
      },
    });
    return;
  }

  if (method === "ping") {
    sendJson({ jsonrpc: "2.0", id, result: {} });
    return;
  }

  if (method === "tools/list") {
    sendJson({
      jsonrpc: "2.0",
      id,
      result: {
        tools: [
          {
            name: "compact_context",
            description: TOOL_DESCRIPTION,
            inputSchema: {
              type: "object",
              properties: {
                focus: {
                  type: "string",
                  description: "Condensed working state, decisions, and open items the next session must preserve.",
                },
                resume_instruction: {
                  type: "string",
                  description: "Optional next action to run automatically in the fresh session.",
                },
              },
            },
          },
        ],
      },
    });
    return;
  }

  if (method === "tools/call") {
    const toolName = params?.name;
    if (toolName !== "compact_context") {
      sendJson({
        jsonrpc: "2.0",
        id,
        error: { code: -32601, message: `Unknown tool: ${toolName}` },
      });
      return;
    }
    const res = handleCompactContext(params?.arguments || {});
    sendJson({
      jsonrpc: "2.0",
      id,
      result: {
        content: [{ type: "text", text: res.text }],
        isError: Boolean(res.isError),
      },
    });
    return;
  }

  sendJson({
    jsonrpc: "2.0",
    id,
    error: { code: -32601, message: `Method not found: ${method}` },
  });
}

function main() {
  let buf = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (chunk) => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (!line) continue;
      try {
        handleMessage(JSON.parse(line));
      } catch {
        // ignore malformed frames
      }
    }
  });
}

// Run stdio server only when executed directly
const isDirect =
  process.argv[1] && path.resolve(process.argv[1]) === path.resolve(new URL(import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, "$1"));
if (isDirect) {
  main();
}
