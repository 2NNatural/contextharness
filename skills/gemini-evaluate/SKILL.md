---
name: gemini-evaluate
description: Manual only (/gemini-evaluate). Independent read-only Gemini evaluation (via the Antigravity CLI) of the repository against its intended purpose; returns Gemini's assessment unedited and stops.
argument-hint: "[intended purpose] [--model <gemini-model-id>]"
disable-model-invocation: true
---

# gemini-evaluate — one independent Gemini evaluation, then stop

The operator typed `/gemini-evaluate`. This skill is never started on your own judgment, never suggested as a routine step, and never chained from another skill. You launch the evaluation and relay it. You do not evaluate, adjudicate, or fix.

Arguments: `$ARGUMENTS`

## 1. Purpose
If the arguments state the intended purpose, use it verbatim. Otherwise write one neutral paragraph describing what this repository is meant to do, taken from its own README/docs (what it claims to do and for whom), not your opinion of how well it does it. A `--model <id>` argument selects the Gemini model (an `agy models` slug); otherwise the default in `~/.claude/harness/gemini-model` is used (Gemini 4 Neon).

## 2. Evidence locations
List the paths of evidence that already exists in the repo: test suites and how they are run, benchmark or result files, logs, reports. Paths and one-line labels only; no conclusions, no characterisation of what they show. Do not run, generate or edit anything to produce new evidence unless the operator asked for it.

## 3. Run
Write the purpose to `<scratch>/purpose.txt` and the evidence list to `<scratch>/evidence.txt` (a scratch directory outside the repo), then from the repository root run, once:

```
~/.claude/scripts/harness gemini-evaluate [--model <id>] <scratch>/purpose.txt <scratch>/evidence.txt
```

The script sends the fixed evaluation prompt (do not alter, extend or reframe it), runs it headless through the Antigravity CLI (`agy -p`) from the repository root so it reads the repository directly, read-only, and warns if the working tree changed. GEMINI-UNAVAILABLE / GEMINI-FAILED: report the line as-is and stop; do not substitute your own evaluation.

## 4. Return
Reply with, in order:
- One line: `Gemini evaluation (<model>), purpose as given: "<purpose>"`.
- Gemini's assessment exactly as printed between the `=== Gemini evaluation` markers: complete, unedited, not summarised, reordered, filtered, softened or annotated.
- Any WARNING the script printed, verbatim.

Then stop. Do not add agreement, rebuttal, ranking or a summary of findings; do not start fixes, branches, plans or follow-up agents. Implementation happens only if the operator asks for it afterwards.
