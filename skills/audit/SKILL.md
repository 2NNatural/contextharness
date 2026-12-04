---
name: audit
description: Full Audit Standard audit, only when the operator asks — "audit", "review this", "check this", "verify this", "is this safe", "syntax + code + unknowns", /audit, or a pre-release check.
---

# audit — Audit Standard runner

You assemble, dispatch and gate; you do not audit. The verdict comes from a read-only `architect` (effort high+) and is returned UNCHANGED.

## 0. Target and budget
Target: a diff, path, module, or "current branch" (= `git diff <merge-base with main> <snapshot-id>` from `~/.claude/scripts/harness review-snapshot`, so untracked files count, plus the changed-files list). Ambiguous → ask ONE question and stop; never guess.
This is the FULL audit. Design-gate and delta reviews (`plan`, `review`) never run it. Give `.claude/harness/BRIEF.md` (with Deviations) as settled design. Budget: if STATE.md shows `Review rounds` 3/3 or a full audit already done for this task, do not start another unless the operator asked. Pre-release: if `harness review-snapshot diff <id>` since the last full audit is empty, that audit stands (report it); code changed and budget spent → ask the operator. Given prior findings plus a snapshot diff, run the delta mode instead (findings resolved? new defects in changed lines, tracing their consumers and boundaries per A1/B8; a blocker in unchanged code is labelled "missed in round 1").

## 1. Load the standard verbatim
Read `~/.claude/skills/audit/STANDARD.md` fresh every run; never paraphrase or recall it. It must contain all of `Required output shape`, `Pre-live gate`, `Claims verified`, `Unknowns and how to close them`. Missing file or marker → ABORT with: "Audit Standard not found — run ./install.sh from the harness repo and retry." (A degraded audit is a silent fallback.)

## 2. Interface inventory
`./INTERFACES.md`, else `docs/INTERFACES.md`. None → continue, note that `./install.sh --init-inventory` creates one, and record it as an Unknown. Include it verbatim.

## 3. Liveness scouts (cap 8, one parallel message)
One `scout` per link; over 8 links, spread evenly over exactly 8. Over ~48 links → STOP and offer narrowing or `oracle`. Never drop a link silently; uncovered links go to Unknowns. Prompt:
> For the link `<link>` (mechanism: `<mechanism>`), determine liveness. Search logs, journals, and any other observable record for evidence this link has actually executed. Do not read source code to infer that it "should" run. Only observed output counts. Return exactly:
> VERDICT: LIVE | NEVER-FIRED | NO-EVIDENCE-SOURCE
> EVIDENCE: the single most recent matching line (≤200 chars) with file/journal + timestamp, or "none"
> SAMPLE: one real join-key value observed in that evidence, or "none"

No log source at all is NO-EVIDENCE-SOURCE (broken, not unknown).

## 4. Dispatch `architect` (high; xhigh if multi-system), prompt in this order
1. The standard verbatim, prefixed: "Apply this standard in full to the audit below. All five sections A–E are in scope. End with the four required lists, present even when empty."
2. The target. 3. The inventory, or "no INTERFACES.md present".
4. The liveness table, then: "These are observed-liveness findings gathered by scouts. Treat NEVER-FIRED and NO-EVIDENCE-SOURCE links as broken per rule 6."
5. "Return the audit as your final message. Do not summarize it."

## 5. Gate (hard)
Required lists: Claims verified/assumed; Links with liveness evidence/never fired; Irreversible actions and their verified guards; Unknowns and how to close them. All present → return as-is. Any missing → never report clean; re-dispatch once: "Your verdict is missing these required lists: <names>. Return the complete audit including them." Still missing → prefix: "AUDIT INCOMPLETE — verdict is missing required list(s): <names>. Treat this as unverified, not as clean." Never write the lists yourself.

## 6. Codex (alongside, never instead)
Only if the operator asked for Codex AND `~/.claude/codex-routing.on` exists: write target + standard to a scratch file; `~/.claude/scripts/harness codex-review <class> <file>` with `security` (vulnerabilities), `judgment` (design/mechanism flaws: math, market/execution, algorithms, data models, efficiency) or `review` (risky change); tell Codex to apply STANDARD.md in full with its required lists. `security`/`judgment` print CONFIRM-NEEDED: ask, then `--yes`. Model IDs live only in `~/.claude/harness/codex-tiers`. CODEX-OFF/UNAVAILABLE/FAILED → one line, Claude verdict alone. Present both separately labelled; never merge; Codex never downgrades a Claude finding.
