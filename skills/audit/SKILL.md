---
name: audit
description: Run a full Audit Standard audit of a target (a diff, a path, a module, or the current branch). Use ONLY when the operator asks (never on your own, not in Normal mode): the user says "audit", "review this", "check this", "verify this", "is this safe", runs /audit, or uses the shorthand "syntax + code + unknowns". Loads the Audit Standard verbatim from its own STANDARD.md, reads the project's INTERFACES.md, gathers liveness evidence via scout, and routes the verdict to a read-only architect.
---

# /audit — Audit Standard runner

You orchestrate one audit. You do NOT audit anything yourself: you assemble the
prompt, dispatch, and gate the result. The verdict comes from `architect`
(read-only, effort high or above) and is returned to the user UNCHANGED.

## Step 0 — Resolve the target

The target is a diff, a path, a module, or "current branch" (=
`git diff <merge-base with main> <snapshot-id>` from `harness review-snapshot`, so untracked
files are included, plus the changed-files list). If the
target is ambiguous, ask ONE question and stop. Never guess a target — auditing
the wrong thing and reporting clean is the worst outcome.

**Precedence and budget.** This skill is the FULL audit and applies the standard in full.
Design-gate reviews of a brief and delta re-checks are harness-internal modes (see `plan`
and `review`); they do not run this skill and do not trigger the full standard.
The design brief lives in `.claude/harness/BRIEF.md`; give it (with "Deviations") to the
architect as settled design. *Round check:* if STATE.md shows `Review rounds` at 3/3 or a full audit already done for
this task, do not start another unless the operator asked for it (the only thing that opens a new
budget). The Careful-mode pre-release audit counts against the same budget: if the
snapshot diff is empty the earlier full audit stands; if code changed and the budget is
spent, STOP and ask the operator. *Delta target:* given a prior findings list and a
`harness review-snapshot diff <id>` output, run the delta mode instead (previous findings
resolved? new defect in the changed lines? trace their consumers and boundaries per A1 and
B8, no re-run over unchanged code; a blocker in unchanged code may be reported, labelled
"missed in round 1"). *Pre-release:* if no code changed since the last full audit's
snapshot (`harness review-snapshot diff <id>` is empty), that audit stands as the full
one; report it rather than re-running. Full audits keep the Audit Standard verbatim,
including when dispatched to Codex (tell it to apply `~/.claude/skills/audit/STANDARD.md` in
full and give the required output lists).

## Step 1 — Load the Audit Standard verbatim (never from memory)

The standard is single-sourced in `STANDARD.md` next to this file
(`~/.claude/skills/audit/STANDARD.md`). Read it fresh every run; never paraphrase it and
never rely on a remembered copy.

Integrity check: the text must contain ALL of `Required output shape`, `Pre-live gate`,
`Claims verified`, `Unknowns and how to close them`. If the file is missing or any marker
is absent, ABORT with:

> Audit Standard not found — run ./install.sh from the harness repo and retry.

Running a degraded audit is itself a silent fallback, which the standard forbids.

## Step 2 — Read the interface inventory (if present)

Look for `./INTERFACES.md`, then `docs/INTERFACES.md`. If neither exists, note its
absence and that `--init-inventory` creates one, continue the audit, and record the
missing inventory as an Unknown. Include the inventory verbatim in the `architect`
prompt.

## Step 3 — Fan out `scout` calls for liveness evidence (cap: 8)

Dispatch one `scout` per link, as a single parallel-dispatch message. If there are
more than 8 links, distribute them evenly across exactly 8 scouts (multiple links
per scout). If there are more than ~48 links (more than 6 per scout), STOP and
offer the user either narrowing the audit target or routing to `oracle` per the
routing note in the standard. Never silently drop a link — any link that ends up
uncovered must be named explicitly in Unknowns.

Verbatim scout prompt template (fill in the link):

> For the link `<link>` (mechanism: `<mechanism>`), determine liveness. Search
> logs, journals, and any other observable record for evidence this link has
> actually executed. Do not read source code to infer that it "should" run. Only
> observed output counts. Return exactly:
> VERDICT: LIVE | NEVER-FIRED | NO-EVIDENCE-SOURCE
> EVIDENCE: the single most recent matching line (≤200 chars) with file/journal +
> timestamp, or "none"
> SAMPLE: one real join-key value observed in that evidence, or "none"

## Step 4 — Dispatch `architect`, effort high (xhigh if multi-system)

Build the `architect` prompt in this exact order:

1. The standard, pasted verbatim, prefixed: "Apply this standard in full to the
   audit below. All five sections A–E are in scope. End with the four required
   lists, present even when empty."
2. The target (diff / path / module / current-branch diff).
3. The inventory verbatim, or "no INTERFACES.md present" if Step 2 found none.
4. The liveness table gathered in Step 3, followed by: "These are
   observed-liveness findings gathered by scouts. Treat NEVER-FIRED and
   NO-EVIDENCE-SOURCE links as broken per rule 6."
5. "Return the audit as your final message. Do not summarize it."

## Step 5 — Gate the verdict (hard gate)

Return the architect's verdict UNCHANGED. Check that all four required lists are
present (Claims verified/assumed; Links with liveness evidence/never fired;
Irreversible actions and their verified guards; Unknowns and how to close them).

- All four present → return the verdict as-is.
- Any missing → you may NOT report the change as clean/passed/no-issues. Re-dispatch
  `architect` ONCE with: "Your verdict is missing these required lists: <names>.
  Return the complete audit including them." If they are still missing after the
  retry, return the verdict prefixed with the header:

  > AUDIT INCOMPLETE — verdict is missing required list(s): <names>. Treat this as
  > unverified, not as clean.

Never write the missing lists yourself — you did not do the analysis.

## Step 6 — Codex second opinion (toggle-gated; alongside, never instead)

Check `test -e ~/.claude/codex-routing.on`. Absent → do nothing Codex-related. Present →
you MAY additionally get a read-only second opinion: write the audit target and the
standard to a scratch file and run `~/.claude/scripts/harness codex-review <class> <file>`
with class `security` (vulnerability audit), `judgment` (subjective design or mechanism
flaws: math, market/execution mechanisms, formal-verification parameters, algorithm and
data-model design, efficiency and data audits) or `review` (adversarial review of a risky
change). `security` and `judgment` print CONFIRM-NEEDED: ask the operator, then re-run
with `--yes`. Model IDs and efforts live only in `~/.claude/harness/codex-tiers`.

If the command reports CODEX-OFF, CODEX-UNAVAILABLE or CODEX-FAILED, say so in one line
and return the Claude verdict alone. Present both opinions separately, clearly labelled;
never merge them; never let the Codex opinion downgrade a Claude finding.

## Failure modes (handle explicitly)

- Standard not loadable → abort per Step 1. Never audit from memory.
- No INTERFACES.md → proceed, record as an Unknown.
- Scouts find no log or journal at all for a link → NO-EVIDENCE-SOURCE, treated as
  broken, not unknown; pass that through to `architect` unchanged.
- Inventory too large (>~48 links) → stop, offer the user narrowing or `oracle`.
- Target ambiguous → ask one question, stop.
