---
name: learn
description: Turn a mistake into prevention — operator-caught defect, repeat failure, failed or reverted change, postmortem, session reflection, "make sure this never happens again".
---

# learn — remove the correction, don't repeat it

1. **Root cause**: the mechanism, not the symptom — what was done, what should have been, why the wrong path was easy (missing check, misleading name, absent test, unclear contract, wrong nearby example).
2. **One-off or class?** `~/.claude/scripts/harness lessons add <class-slug> project "<one line>"` prints how often this class was seen. Once and low-impact: fix the instance, stop. Twice, or costly once: continue.
3. **Prevent at the strongest level that fits**: (1) architecture making the wrong state impossible; (2) types, schemas, contracts; (3) DB/app constraints; (4) a test or property check failing on the original mistake; (5) CI/lint rule whose message says what to do; (6) a project skill or a `verify.sh` check; (7) a written note, last resort. Keep it proportionate.
4. **Prove it**: reintroduce the mistake (or replay the bad input), watch the mechanism catch it, restore.
5. **Record**: one line in `.claude/harness/LESSONS.md` (class, prevention, where enforced; cap 30 lines — merge or delete to add; delete lessons now enforced by code). Universal lessons: re-record with scope `global`, then `~/.claude/scripts/harness lessons propose`; a class seen in 2+ projects is a harness-change candidate.

**Not yours to change**: installed hooks, `verify.sh` trust, `~/.claude/CLAUDE.md`, the harness's global skills. Harness changes happen only in the harness repo, on a branch, with a test or benchmark case that fails before and passes after, shipped on operator approval. Tell the operator a candidate exists; do not apply it.
