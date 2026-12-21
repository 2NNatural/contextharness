---
name: routing-refresh
description: Update the agents' model choices from live lineups and benchmarks; diff, apply only on approval.
---

# routing-refresh

Research the live lineup, propose per-role models, show a before/after diff, apply ONLY on approval, re-run the installer.

## Rules
1. **Live sources only.** Every model ID, price and context window comes from a page fetched THIS session (or the `claude-api` skill). Performance claims come only from independent boards (Step 3). Vendor positioning, tier names and model cards are not performance evidence (vendor pricing pages are fine for prices).
2. **Never invent an ID.** Copy IDs verbatim from fetched official content; no exact ID → unknown, write it nowhere.
3. **Diff, then confirm.** No file edit before the operator approves an explicit before/after diff.
4. **Edit scope:** `core/CLAUDE.md` (the agent→model names line only); `agents/oracle.md` (`model:` line only); `README.md` model references; `config/codex-tiers` (Codex toggle on only; the ONLY home of Codex IDs); literal occurrences of a replaced oracle ID in `install.sh` and `tests/`. Never edit `agents/scout.md`, `executor.md`, `architect.md`, `verifier.md` (bare aliases Claude Code resolves itself).
5. **Inconclusive → abort with zero edits** and say exactly what was inconclusive.
6. **Codex is toggle-gated:** only if `~/.claude/codex-routing.on` exists, research official OpenAI Codex docs (models page, changelog) and propose `config/codex-tiers` changes, shown separately in the same gated diff. Never edit `.codex/config.toml` or the toggle.
7. **Delegate legwork cheaply:** one `general-purpose` subagent with a `haiku` override at `low` effort (`sonnet` if haiku's extraction is unreliable) fetches pages and returns ONLY compact tables (ID, tier, context, price, source URL; board scores with last-updated dates). No page dumps in the main thread. This is the named exception to "table agents only" (none of them has web tools).

## Steps
1. **Tier probe** (no prompting): 1-token call to the current fable ID (`claude-api` skill, else `claude -p --model <id>`). Success → `--top-model fable`; failure → `opus`; cannot probe → assume fable and say it was assumed.
2. **Claude lineup:** official Anthropic models overview, pricing and news pages; cross-check at least two. Per model: exact ID, tier/alias, context window, price, source URL. Prefer the `claude-api` skill for IDs. Nothing usable → abort (rule 5).
   **Codex lineup (toggle on only):** official Codex docs: IDs, pricing, reasoning efforts. Before the diff run `~/.claude/scripts/codex-refresh.sh --probe <id1>,<id2>,...` (it also restarts the plugin broker); adopt only `ACCEPTED <id>`; for `REJECTED <id>: <error>` quote the error in the report and drop the ID; cause is "unverified" unless a fetched official doc states it. Script missing → `./install.sh` first; no `codex` → propose no Codex ID changes. Effort ceiling `xhigh` (CLI rejects `max`).
3. **Independent benchmarks** for every candidate (all Claude models; Codex-ACCEPTED models if toggled): Artificial Analysis (Intelligence, Coding, blended $/M, speed), LMArena (overall, coding, WebDev), SWE-bench Verified, Aider polyglot, LiveBench, Terminal-Bench. Rated = scores on 2+ boards; unrated models are never routed to by tier name. Board older than 60 days → flag **stale**. Fewer than two boards for the top-model decision → abort.
4. **Pick per task class from the price/performance Pareto frontier** (search/summarize, implementation, reasoning/review, oracle); Codex rows follow their own rule below:
   - Axis: implementation = mean(SWE-bench Verified, Aider); search = AA Intelligence (speed tiebreak); reasoning/review = mean(AA Coding, LMArena coding). Price = AA blended $/M or (input + 3×output)/4. State both.
   - Dominated = another model scores ≥ and costs ≤, strictly better on one. List the frontier by price.
   - scout = cheapest frontier point ≥70% of frontier max · executor/verifier = best score within 10 points of max, cheapest among ties · architect = frontier max unless a point within 3 is cheaper · oracle = max score (and largest context), regardless of price — the only pinned full ID; keep Step 1's tier.
   - **Codex rows keep their role; scores never move a row to another model family.** `review` = the cheap routine second opinion (runs without confirmation) · `plan` = the mid-tier · `security`/`judgment` = the top tier, for costly mistakes (confirmation required). A row's family is the name in its current ID in `config/codex-tiers`. Propose only a newer ACCEPTED version of that same family, and only if it scores at least as well on the boards both appear on and costs no more (otherwise report the tradeoff and leave the row). Keep effort (≤ `xhigh`), the confirm flag and the fallback. Changing a row's family, or running the top tier without confirmation, needs evidence of failures on that row's actual task plus the operator's explicit request; general benchmark scores are not such evidence. Family discontinued or its ID REJECTED → ask the operator, do not substitute.
   - **Alias drift:** for each bare alias, `claude -p --model <alias> --output-format json` and read `modelUsage`; if it resolves to something other than the frontier pick, report it and propose naming the full ID in `core/CLAUDE.md` (agent files stay untouched).
   - Nothing changed → report "policy already current" and stop.
5. **Build edits in memory.** `agents/oracle.md`: swap only the base ID, keeping any `[...]` suffix (`claude-fable-5[1m]` → `claude-fable-6[1m]`); opus tier → `model: opus` with no suffix. When the pin changes, `grep -rn '<old-base-id>' install.sh tests/ README.md` and include every hit. Optional evidence: `~/.claude/scripts/harness stats --days 30` (supports, never justifies, a change).
6. **Diff and confirm (hard gate):** per file, OLD → NEW with a one-line rationale and source URL; detected tier and how; per task the full frontier table (all rated candidates, score, price, dominated-by or "frontier"), the pick, runner-up, boards, scores, price, per-$ figure, stale flags, alias drift. No benchmark → not in the diff. Ask "Apply these changes? (yes/no)"; anything but a clear yes → zero edits.
7. **Apply:** write exactly the shown edits; `bash tests/run-tests.sh` must pass; then `./install.sh --top-model <fable|opus>`; report changes and the installer result, and remind the operator to set `/model` if the top tier changed.

Failure handling: no network or boards unreachable/stale → no edits; name without exact ID → unknown (abort if it blocks the top-model choice); sources contradict → prefer `claude-api` skill, then models/pricing docs over news, else abort; probe cannot run → assume fable and say so; Codex ID rejected → drop it, quote the error.
