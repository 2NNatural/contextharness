---
name: verify
description: Prove a change works with scoped checks before reporting done, on "does it work?"/"test this", when a project has no reliable check yet, or when the stop-gate blocks.
---

# verify — evidence, not assertion

## 1. How is this project exercised?
`~/.claude/scripts/harness detect` reports project type, real test/build/run commands, risk signals and `verify_recipe`.

## 2. The project recipe (create once)
- `.claude/harness/verify.sh` — fast deterministic gate, exit 0 only if healthy, under ~2 min: unit tests, a cheap type-check/build, a smoke run of the real thing. `set -euo pipefail`; no network, secrets, deploys or destructive steps; cleans up what it starts; writes outputs only to git-ignored or `mktemp -d` paths (a working-tree change re-arms the stop-gate).
- `.claude/harness/VERIFY.md` (under 60 lines): **Launch**, **Drive** (per main feature), **Observe** (what proves it), **Cleanup**, **Gotchas**. Learn these from the repo, not the operator.

`verify_recipe` = `none`: write both, run `verify.sh` and see it pass; break one thing on purpose and see it fail; undo; then `~/.claude/scripts/harness trust-verify`. `untrusted` (came with the repo): read it fully and trust it only if plainly safe. `changed` (edited after trust): the operator decides, never you. Extending the recipe is good; weakening it hides a defect.

## 3. Scope
From the changed files (journal or `git diff`): only tests covering them (`jest --findRelatedTests`, `vitest related`, pytest by path; else tests beside or named after them), build/type-check that part, exercise the changed behaviour. Shared files widen scope. Full suite only on request or pre-release.

## 4. Proof by change type
| Change | Proof |
|---|---|
| Script / CLI | representative and bad input; show output |
| API | real requests: success, not-found, invalid input; check state after |
| UI | load it (Playwright if available), use the flow, screenshots at desktop and mobile widths, console errors, empty/loading/error states |
| Data pipeline | rows in vs out, run twice (no duplicates), a malformed record, totals reconciled |
| Money | property tests over many cases: conservation, no negatives, exact integer rounding, idempotency, reconciliation; simulate before anything live |
| Concurrency / state | interleavings, duplicate events, every transition incl. illegal ones rejected |
| Migration | replay on a copy; counts and a rollback |

Who checks: in Normal work, run the checks yourself; hand them to `verifier` only when the output is noisy enough to flood the main thread. In Careful work a non-trivial change also gets an independent check: the `review` skill's verifier pass is the one; do not run a second for the same code state.

## 5. Report
Per criterion: what ran, what was seen. Anything not exercised is **UNVERIFIED** with the reason. A passing build is never "verified".
