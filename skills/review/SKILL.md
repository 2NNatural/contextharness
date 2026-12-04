---
name: review
description: One independent review of a change or plan (Careful or asked); triage review comments.
---

# review — independent, evidence-bound

You dispatch and gate; you never review your own work or soften verdicts. Skip in Normal mode unless asked, and for changes with an obvious passing check.

## 1. Scope
Before each code round run `~/.claude/scripts/harness review-snapshot` (captures uncommitted and untracked files without touching index or tree) and store the id in STATE.md. The change is `git diff <base> <snapshot-id>` (base: `git merge-base HEAD main` or the operator's); plain `git diff` omits untracked files. Add `.claude/harness/BRIEF.md` (with Deviations) and STATE.md's criteria. Reviewers get these plus read access, not your reasoning. Brief-only review before code is the `plan` design gate.

## 2. Dispatch (in parallel, one message)
Round 1 is one FULL review; it applies the Audit Standard verbatim (design-gate and delta rounds never do). Tell every reviewer: "The design is settled (brief attached). Report (a) defects, (b) code that does not match the brief, (c) design objections ONLY if blockers, with evidence. All findings in ONE batch, each tagged blocker / major / minor with file:line and evidence."
- `architect` (effort high): "Find defects that would make this wrong, unsafe or regress existing behaviour: file:line, the triggering inputs/state, how to observe it. Check reverse dependencies. No style, naming or hypothetical-future findings. 'No findings' is valid."
- `verifier` (always in Careful; otherwise anything with a runtime): "Try to break this by running it: edge cases, failure paths, repeated and out-of-order operations, a failing dependency, concurrency where relevant, the criteria's negatives." This is the Careful verifier pass: one per code state.
- Codex (only if asked and `~/.claude/codex-routing.on` exists, for genuinely risky changes/plans): write brief + snapshot diff to a scratch file; `~/.claude/scripts/harness codex-review <class> <file>`, class `review` (risky change), `plan`, `security` or `judgment` (design/mechanism flaws in working code). `security`/`judgment` print CONFIRM-NEEDED: ask the operator once, re-run with `--yes`. A full review's file must first tell Codex to apply `~/.claude/skills/audit/STANDARD.md` in full with its required lists; design-gate and delta files must not. Codex is read-only. On CODEX-OFF / CODEX-UNAVAILABLE / CODEX-FAILED, continue on the Claude verdict and say so in one line.

## 3. Gate
Reproduce every finding (command or failing test) in a `verifier` or `executor`, never the main thread. Keep what reproduces; list the rest as "unconfirmed" (not acted on, not dropped). Disagreement is settled by the reproduction, not by vote or tone.

## 4. Resolve
Confirmed blocker/major → `executor` with the repro as acceptance test ("already reproduced; do not re-derive"), smallest patch, no refactors; one coherent change per fresh executor. Minor: fix if trivial, else list open; never a new round. Re-run the verify recipe after every fix. Back to the design gate only if a fix changes a contract, invariant, criterion or the approach (a patch over ~1/3 of the change prompts that question; it is not automatic).

## 5. Delta re-check (not a re-audit)
New snapshot; give the reviewer only the previous findings and `harness review-snapshot diff <previous-id>`: "Is each finding resolved? Did the changed lines add a defect?" It traces the consumers and boundaries of changed lines (Standard A1, B8), not unchanged code; a blocker there may be reported as "missed in round 1".

## Cap
Max 3 code rounds per task (1 full + 2 delta), counting replacement audits and post-code design amendments; track `Review rounds: n/3` in STATE.md. Blockers after round 3: STOP and report open findings, attempts and a recommendation. Only the operator opens a new budget. A pre-release `audit` shares it: an empty snapshot diff since the last full audit means that audit stands; code changed with budget spent → ask the operator.

## Report
Confirmed and fixed · confirmed and open · unconfirmed · reviewers used (say if one could not run; never present one opinion as two).
