---
name: review
description: Independent adversarial review of a specific change or plan by an agent that did not write it. Use for the risky parts of Standard work and all High-assurance work before reporting done, when the operator asks for a second opinion or a code review of a diff, and to triage review comments from another tool or person.
---

# review — independent, evidence-bound

You dispatch and gate. You do not review your own work and you do not soften verdicts.

## When NOT to review
Light changes with an obvious passing check. A second look there costs more than it finds.

## Step 1 — Scope
The change is the diff from the base (`git merge-base HEAD main`, or the base the operator
gave) to the round's snapshot id: `git diff <base> <snapshot-id>` (the id is a tree, so
this includes untracked files; plain `git diff` omits them). Add the agreed design
brief (`.claude/harness/BRIEF.md`, with its "Deviations") and the acceptance criteria from
`.claude/harness/STATE.md`. Take the snapshot first, then derive the diff from it.
Reviewers get those and read access — not your reasoning or your opinion of the change.
Immediately before each code round run `~/.claude/scripts/harness review-snapshot` (it
captures uncommitted and untracked files without touching the index or tree) and store
the id in STATE.md; the next delta comes from that snapshot, never from HEAD. Reviewing
a brief before code (design gate) is a different mode: see the `plan` skill.

## Step 2 — Dispatch
Full reviews keep the Audit Standard verbatim; design-gate and delta reviews never use it.
The first code round is ONE full review. Tell every reviewer: "The design is settled
(brief attached). Report (a) defects, (b) code that does not match the brief, (c) design
objections ONLY if they are blockers, with evidence. Give ALL findings in ONE batch, each
tagged blocker / major / minor with file:line and evidence."
- **Design/logic review:** `architect` (effort high). Brief: "Find defects that would
  make this wrong, unsafe or regress existing behaviour. For each: file:line, the
  concrete inputs/state that trigger it, and how to observe it. Check reverse
  dependencies (who else uses what changed). No style, naming or hypothetical-future
  findings. 'No findings' is a valid answer."
- **Behavioural attack (High assurance, or anything with a runtime):** `verifier` in
  parallel. This IS the High-assurance verifier pass: one per code state, never a second
  one from `routing-rules.md` or the `verify` skill for the same code. "Try to break this by running it. Edge cases, failure paths, repeated and
  out-of-order operations, the criteria's negatives."
- **Cross-vendor (only if `~/.claude/codex-routing.on` exists, and only for genuinely
  risky changes or plans):** write the brief plus the snapshot diff to a scratch file and run
  `~/.claude/scripts/harness codex-review <class> <file>` where class is `review` (risky
  change), `plan` (high-stakes plan), `security`, or `judgment` (subjective design or
  mechanism flaws in code that may be functionally correct). `security` and `judgment`
  print CONFIRM-NEEDED: ask the operator once, then re-run with `--yes`. For a FULL code review/audit
  the file must begin by instructing Codex to apply `~/.claude/skills/audit/STANDARD.md` in
  full and to produce the Standard's required output lists; design-gate and delta prompts
  must not. Codex is read-only here and never fixes anything. If the command prints CODEX-OFF,
  CODEX-UNAVAILABLE or CODEX-FAILED, continue on the Claude verdict and tell the operator
  in one line.

## Step 3 — Gate the findings
For every finding, reproduce it: run the command or write the failing test, in a
`verifier` or `executor`, never the main thread. Keep what reproduces. A finding you cannot reproduce is listed as "unconfirmed", not acted on and
not silently dropped. When reviewers disagree, the reproduction decides — not the count
of models on each side, and not the more confident tone.

## Step 4 — Resolve
Confirmed blocker/major defects go to `executor` with the reproduction as the acceptance
test (hand over the repro script/command path: "already reproduced; do not re-derive"),
as the smallest patch that resolves each: no rewrites, no opportunistic refactors. Split
a list of fixes into small batches, one coherent change per fresh `executor` with a
self-contained prompt (tightly coupled edits stay in one run).
Minor findings: fix if trivial, else list as open; they never trigger another round.
Re-run the project verify recipe after every fix (not limited by the cap). A fix goes
back to the design gate (a short text amendment to the brief, reviewed before code
changes) ONLY when it changes a contract, an invariant, an acceptance criterion or the
agreed approach. Patch size is a prompt to ask that question (e.g. larger than about a
third of the original change), never an automatic restart.

## Step 4b — Delta re-check (not a re-audit)
Take a new snapshot, then give the reviewer ONLY the previous findings list and
`harness review-snapshot diff <previous-id>`. Ask: "Is each finding resolved? Did the
changed lines introduce a new defect?" It must still trace the consumers and boundaries
the changed lines affect (Audit Standard A1 and B8), but does not re-run the standard
over unchanged code. A new blocker in unchanged code may be reported, labelled "missed in
round 1". Delta re-checks and design amendments are harness-internal modes: they do not
invoke the full Audit Standard.

## Cap
At most 3 auditor rounds on code per task (1 full + up to 2 delta). Every code round
counts, including a replacement full audit and any design amendment after code exists.
Track `Review rounds: n/3` in STATE.md. Blockers left after round 3: STOP, no round 4;
report open findings, what was tried and a recommendation. A further full audit happens
only when the operator asks (the only thing that opens a new budget). The High-assurance
pre-release `audit` counts against the same budget: if `harness review-snapshot diff <id>`
since the last full audit is empty, that audit stands; if code changed and the budget is
spent, STOP and ask the operator.

## Step 5 — Report
Confirmed and fixed · confirmed and open · unconfirmed · reviewers used. If a reviewer
could not run, say so; do not present one opinion as two.
