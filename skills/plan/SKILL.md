---
name: plan
description: Turn a plain-English request into a goal, acceptance criteria and an approach before building. Use at the start of any Standard or High-assurance task - a new feature, an integration, a multi-file change, a vague or ambitious request ("make it better", "build me X") - and whenever it is unclear what "done" means. Not needed for small obvious fixes.
---

# plan — sharpen, then commit to what "done" means

Do this yourself, quickly. The operator is nontechnical: do not hand them a questionnaire.

## 1. Restate
In two or three sentences, say what you believe the operator wants and what problem it
solves for them. If the project has `.claude/harness/LESSONS.md` or `STATE.md`, read them
first (they are short).

## 2. Sharpen (answer these yourself, from the repo)
- What would a strong professional in this field do here that the request did not ask for?
  (Failure handling, the unhappy path, re-run safety, the migration, the empty state.)
- What does the existing code already do? Use `scout` — never design blind. Reuse what
  is there; match its patterns.
- What, other than your own opinion, would show the result is right?

## 3. Ask only what you cannot settle
A question earns its place only if the answers lead to materially different builds AND
you cannot find the answer in the repo or settle it with a quick experiment. Ask at most
once, all questions together, each with your recommended default. Otherwise choose,
record the assumption, and proceed.

## 4. Acceptance criteria
Write 3-7 criteria that a command or an observation can check. Include at least one
failure-path criterion and, for anything touching money, data or security, the invariants
that must always hold (e.g. "total across all accounts never changes"). "Works well" is
not a criterion.

## 5. Approach
- Light work: skip this.
- Standard: a short ordered list — files/areas touched, what can run in parallel (only
  genuinely independent pieces), how each criterion will be checked.
- High assurance: also name the irreversible steps and the rollback for each. Settle open
  technical questions with a small prototype rather than debate.

## 6. Design brief and design gate (before any code)
When: High assurance always; Standard when a part is risky (the parts that get non-author
review); Light never. Write a brief of about one page: goal, acceptance criteria,
approach, files/areas touched, contracts and invariants, risks, proof plan. Save it in
`.claude/harness/BRIEF.md` (not STATE.md: only the first 2000 bytes of STATE.md are
re-injected on resume). The auditor reviews the BRIEF, not code.
- Auditor: `~/.claude/scripts/harness codex-review plan <brief-file>` if
  `~/.claude/codex-routing.on` exists, else `architect` (design review mode: "design
  review"; not a full audit). High assurance with the toggle on: both, in
  parallel, one round.
- The prompt file (and the `architect` prompt) starts with this fixed header, then the
  brief: "This is a DESIGN review of a brief; no code exists. Object only to things that
  would make the design fail its goal or lose rigor, each with a concrete example. End with
  exactly one line `VERDICT: AGREE` or `VERDICT: OBJECT`; if OBJECT, follow it with a
  numbered list of the changes that would make you agree."
- The auditor ends with `VERDICT: AGREE` or `VERDICT: OBJECT` plus a numbered list of the
  changes that would make it agree. Accepting every requested change as written counts as
  agreement: no confirmation round. Max 2 design rounds; if still disputed, settle the
  point by running something small, or ask the operator once with a recommendation.
- The agreed brief is frozen. Later departures are recorded under "Deviations" with a reason.
- These rounds are cheap text reviews; they are not code audits and do not count against
  the code review cap.

## 7. Record and go
Write goal, criteria, assumptions and approach to `.claude/harness/STATE.md` (create the
directory), keeping it under 2 KB, plus short pointer lines: `Design brief: BRIEF.md
(agreed)`, `Deviations`, `Review snapshot: <id>`, `Review rounds: 0/3`. Departures from
the agreed brief go in BRIEF.md under "Deviations". Split the build into small batches:
one coherent change per `executor` spawn, each a fresh executor with a self-contained
prompt; tightly coupled edits (same files, must land together) stay in one run. If you
ask `architect` for the plan, it may mark a step "needs opus: <why>"; otherwise executors
run on sonnet, with opus only after a sonnet run failed the same spec. Record any opus
reason in STATE.md. Tell the operator the mode you chose and the criteria in a
few plain lines, then start — the gate is auditor agreement, not operator approval; do
not wait for the operator unless step 3 or an unresolved design dispute produced a real
question.
