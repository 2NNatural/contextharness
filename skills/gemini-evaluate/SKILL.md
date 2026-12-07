---
name: gemini-evaluate
description: Manual only (/gemini-evaluate). Independent read-only Gemini evaluation (via the Antigravity CLI) of the repository against its intended purpose; saves Gemini's assessment unedited to a report file and stops.
argument-hint: "[intended purpose] [--model <agy-model-slug>]"
disable-model-invocation: true
---

# gemini-evaluate — one independent Gemini evaluation, then stop

The operator typed `/gemini-evaluate`. This skill is never started on your own judgment, never suggested as a routine step, and never chained from another skill. You launch the evaluation and relay it. You do not evaluate, adjudicate, or fix.

Arguments: `$ARGUMENTS`

## 1. Purpose
If the arguments state the intended purpose, use it verbatim. Otherwise write one neutral paragraph describing what this repository is meant to do, taken from its own README/docs (what it claims to do and for whom), not your opinion of how well it does it. A `--model <slug>` argument selects the model (a slug from `agy models`); otherwise the default in `~/.claude/harness/gemini-model` is used (Gemini 4 Neon, high).

## 2. Evidence locations
List the paths, relative to the repository root, of evidence that already exists in the repo: test suites and how they are run, benchmark or result files, logs, reports. Paths and one-line labels only; no conclusions, no characterisation of what they show. Git-ignored logs and results are readable, and Gemini may run the project's existing tests and read-only scripts. Blacklisted files (`.env`, key files; more via `~/.claude/harness/gemini-deny.local` or `<repo>/.claude/harness/gemini-deny`) are not: if key evidence is one of them, tell the operator in one line before running. Do not run, generate or edit anything to produce new evidence unless the operator asked for it.

## 3. Run
Write the purpose to `<scratch>/purpose.txt` and the evidence list to `<scratch>/evidence.txt` (a scratch directory outside the repo), then from the repository root run, once:

```
~/.claude/scripts/harness gemini-evaluate [--model <slug>] <scratch>/purpose.txt <scratch>/evidence.txt
```

The script sends the fixed evaluation prompt (do not alter, extend or reframe it), runs it headless through the Antigravity CLI (`agy -p`) in the repository with writes, MCP, destructive commands and blacklisted files denied, so Gemini reads the files directly and may run existing tests but must not change the project. GEMINI-UNAVAILABLE / GEMINI-FAILED: report the line as-is and stop; do not substitute your own evaluation.

## 4. Return
Gemini's assessment is saved, unedited, to the report file named on the `GEMINI-OK` line. Do not open or read it: it is for the operator, and reading it would only put it in your context. Reply with exactly:
- `Gemini evaluation (<model>), purpose as given: "<purpose>"`, followed by the report path.
- Any `agy notice:` lines the script printed, verbatim.

Then stop. Do not comment on, summarise or rank the assessment, and do not start fixes, branches, plans or follow-up agents. Implementation happens only if the operator asks for it afterwards.
