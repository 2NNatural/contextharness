---
name: parallel
description: Build 3+ independent pieces (disjoint files) in isolated worktrees, then integrate.
---

# parallel — isolation first, only when it pays

Multi-agent work costs several times the tokens. Go parallel only if ALL hold: three or more meaningful pieces; disjoint file sets; no piece needs another's unfinished output; a check per piece. Otherwise one `executor`, sequentially.

1. **Contract first**: shared interfaces/schemas/types are decided and committed before fan-out; every shared file has one owner.
2. **One worktree per worker**: `executor` with `isolation: worktree`. Worktrees start from the default branch unless `worktree.baseRef` is `head`, so commit the contract first.
3. **Brief each worker**: its files (all else read-only), the contract, its criteria, and the required report: `PASS | ISSUES | BLOCKED`, commit SHA, commands run.
4. **Track in STATE.md**: piece, owner, status, branch. A worker missing SHA/commands is re-run once; then it is a gap, and a gap is not a pass.
5. **Judge by side effects**: the branch exists and its check passes when YOU run it.
6. **Integrate one at a time** onto the working branch, running the verify recipe after each merge. A conflict means the split was wrong: resolve it in one place with one owner.
7. **Final pass**: full verify on the result, then `review` in Careful mode. Remove finished worktrees.

Competing designs: write the scoring rubric before spawning, keep it from the candidates, take the winner, graft only proven pieces.
