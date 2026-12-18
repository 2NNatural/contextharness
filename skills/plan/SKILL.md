---
name: plan
description: Careful mode or asked for a plan — goal, acceptance criteria, approach, agreed design brief.
---

# plan

Do it yourself, quickly; no questionnaire for the operator.

1. **Restate** the want and the problem it solves in 2–3 sentences. Read `.claude/harness/LESSONS.md` and `STATE.md` first if present.
2. **Sharpen from the repo** (one `scout` fan-out, never design blind): what would a strong professional add (failure handling, unhappy path, re-run safety, migration, empty state)? What exists already (reuse it, match its patterns)? What, besides your opinion, would show it is right?
3. **Ask only what you cannot settle**: only if answers lead to materially different builds and neither the repo nor a quick experiment settles it. Once, all questions together, each with your default. Otherwise choose, record the assumption, go.
4. **Acceptance criteria**: 3–7, each checkable by a command or observation; at least one failure path; for money, data or security, the invariants that must always hold. "Works well" is not a criterion.
5. **Approach**: ordered list of files/areas, what is genuinely independent, how each criterion is checked. Name the language & why (design + wall-clock runtime vs. compiled/JIT/native alternatives). Irreversible steps: name each and its rollback. Settle open technical questions with a small prototype, not debate.
6. **Design gate** (risky part only, before code). Write a ~1-page brief to `.claude/harness/BRIEF.md` (only the first 2000 bytes of STATE.md are re-injected on resume): goal, criteria, approach, files, contracts/invariants, risks, proof plan.
   - Reviewer: `architect` in design-review mode. Codex only if the operator asked for it AND `~/.claude/codex-routing.on` exists: then also `~/.claude/scripts/harness codex-review plan <brief-file>`, in parallel, one round.
   - Prompt header, then the brief: "This is a DESIGN review of a brief; no code exists. Object only to things that would make the design fail its goal or lose rigor, each with a concrete example. End with exactly one line `VERDICT: AGREE` or `VERDICT: OBJECT`; if OBJECT, follow it with a numbered list of the changes that would make you agree."
   - Accepting every requested change counts as agreement (no confirmation round). Max 2 rounds; still disputed → run something small, or ask the operator once with a recommendation.
   - The agreed brief is frozen; departures go under "Deviations" in BRIEF.md with a reason. These text rounds do not count against the code-review cap.
7. **Record and go**: STATE.md (under 2 KB) gets goal, criteria, assumptions, approach and pointers `Design brief: BRIEF.md (agreed)`, `Deviations`, `Review snapshot: <id>`, `Review rounds: 0/3`. Build in small batches: one coherent change per fresh `executor` (coupled edits in one run; small edits in the main thread); sonnet unless the plan marks "needs opus" or sonnet already failed (record why in STATE.md). Tell the operator the mode and criteria in a few lines and start; the gate is reviewer agreement, not operator approval.
