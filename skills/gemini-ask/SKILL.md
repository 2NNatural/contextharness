---
name: gemini-ask
description: Manual only (/gemini-ask). Ask Gemini (via the Antigravity CLI) for an independent, read-only view on a specific question; saves the reply to a file, then Claude engages with it as a peer.
argument-hint: "<question or subject> [--model <agy-model-slug>]"
disable-model-invocation: true
---

# gemini-ask — Gemini's independent view on one specific question

The operator typed `/gemini-ask`. Never start this on your own judgment or chain it from another skill. For a repo-wide assessment the operator uses `/gemini-evaluate` instead.

Arguments: `$ARGUMENTS`

## 1. The question
State the subject as the operator put it. If you need to phrase it, phrase it as something to assess ("the retry logic in X", "proposal A versus keeping B"), never as a request for changes or improvements, and never in a way that signals which answer you expect. If the subject is a proposal (yours or the operator's), name it as the proposal under consideration next to the current state, without advocating for either.

## 2. Context
Write only what Gemini needs to find and understand the subject: the relevant files, tests, results or logs (paths relative to the repository root), the constraints that apply, and the options already on the table. Facts and locations only. Leave out your own view, your reasoning and any conclusions, so Gemini's assessment is independent of yours. Gemini can read git-ignored logs and results and may run the project's existing tests and read-only scripts, but it cannot read blacklisted files (`.env`, key files; the operator adds more in `~/.claude/harness/gemini-deny.local` or `<repo>/.claude/harness/gemini-deny`, or `path:<absolute>` for a place outside the repo): if one matters, say so to the operator in one line first.

## 3. Run
Write the question to `<scratch>/question.txt` and the context to `<scratch>/context.txt` (a scratch directory outside the repo), then from the repository root run, once:

```
~/.claude/scripts/harness gemini-ask [--model <slug>] <scratch>/question.txt <scratch>/context.txt
```

The script wraps the question in a fixed neutral prompt (do not alter or extend it) and runs it headless through the Antigravity CLI (`agy -p`) in the repository with writes, MCP, destructive commands and blacklisted files denied, so Gemini reads the evidence directly and may run existing tests but must not change the project. GEMINI-UNAVAILABLE / GEMINI-FAILED: report the line as-is and stop; do not answer in Gemini's place.

## 4. Return
Gemini's response is saved, unedited, to the report file named on the `GEMINI-OK` line. The operator reads it there.
- Start with one line: `Gemini (<model>) on: "<question as sent>"`, followed by the report path, and any `agy notice:` lines verbatim.
- Read the report once, down to `## Prompt as sent`. Do not reproduce, paraphrase or summarise it in your reply. Refer to its points by topic or a few quoted words.
- Then, under its own heading, **Claude's response to Gemini**: engage with its substantive points as a peer's.
  - For each point that matters: agree and say why, disagree and give the evidence, or say you cannot tell and what would settle it. Read-only checks (reading files, running existing tests) to test a contested claim are fine.
  - Equal standing: Gemini's view is not overruled by default and not deferred to by default. Hold your own position, the current state and every alternative to the same evidentiary standard. If Gemini's argument is stronger than your earlier position, say so plainly and update.
  - Keep disagreements visible. Do not blend the two views into a consensus, drop points you did not address, or recast Gemini's conclusions in your own terms.
  - Where you and Gemini agree that nothing needs to change, say that. It is a valid outcome.

Then stop. Make no edits, branches or follow-up agents. The operator decides what, if anything, happens next.
