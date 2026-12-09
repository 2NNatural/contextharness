# ContextHarness

**Version 3.0.0** ("lean"; see [docs/V3-MIGRATION.md](docs/V3-MIGRATION.md)) · a general-purpose harness for Claude Code (with optional OpenAI Codex
review) that lets a nontechnical operator describe what they want in plain English and get
back work that has been shown to function — at the lowest model cost that does the job.

Three ideas, in order of importance:

1. **Done means demonstrated.** A hook blocks the agent from finishing when code changed
   and nothing proved it works. Unproven work is labelled UNVERIFIED, never "done".
2. **Cheapest capable model for each kind of work.** The main thread orchestrates; reading,
   implementing, testing and deep reasoning go to subagents pinned to the right model, each
   with a disposable context.
3. **Rigor in proportion to risk.** Normal mode (default) gives a quick, scoped check by a
   separate checker. Careful mode (when you ask, or work that deletes or migrates data or
   cannot be undone) adds criteria and design agreed first, invariant tests for money or
   data logic, and one independent review.

Start here: **[Operator guide](docs/OPERATOR-GUIDE.md)** (no engineering background needed).

| Document | What it is |
|---|---|
| [docs/OPERATOR-GUIDE.md](docs/OPERATOR-GUIDE.md) | How to use it, what it asks you, what the report words mean |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | How it is built and why |
| [docs/GAP-ANALYSIS.md](docs/GAP-ANALYSIS.md) | What was studied (pstack, Poteto's methodology, Grok Bot, Claude Code, Codex) and the adopt/adapt/defer/reject decision for every capability |
| [docs/BENCHMARK.md](docs/BENCHMARK.md) | The evaluation suite and measured baseline-vs-upgrade results |
| [docs/LIMITATIONS.md](docs/LIMITATIONS.md) | What it does not do, and what to build next |
| [docs/REPORT.md](docs/REPORT.md) | Implementation report: what is implemented, tested, verified, and not |
| [docs/V3-MIGRATION.md](docs/V3-MIGRATION.md) | What changed in v3 and what to do when upgrading from v2 |
| [CHANGELOG.md](CHANGELOG.md) | Every meaningful change from v1, and migration steps |
| [CONTEXT.md](CONTEXT.md) · [PROGRESS.md](PROGRESS.md) · [ROADMAP.md](ROADMAP.md) | This repo's own session memory, history and what's-next |

## Install

```sh
git clone https://github.com/2NNatural/contextharness harness
cd harness
./install.sh --recommended
```

Then restart Claude Code and check:

```sh
~/.claude/scripts/harness doctor
```

Requires `bash`, `git` and `jq`. `--recommended` installs the agents, skills, core rules
and all five hooks. A plain `./install.sh` installs everything except hooks and never
touches `settings.json`. The installer auto-detects your strongest model tier (override
with `--top-model fable|opus`), then prints the one `/model` command to run.

| Command | Effect |
|---|---|
| `./install.sh --recommended` | Everything on (best for most people) |
| `./install.sh` | Agents, skills, scripts, core rules; no hooks |
| `./install.sh --with-workflow-hooks` | journal, stop-gate, session-state |
| `./install.sh --with-context-hook` / `--with-destructive-guard` | the two v1 hooks individually |
| `./install.sh --remove-workflow-hooks` (etc.) | remove a hook group |
| `./install.sh --with-codex-agents` | also write the Codex block (core + Codex addendum) into `~/.codex/AGENTS.md` |
| `./install.sh --with-gemini` | install the Antigravity CLI (`agy`) when missing (winget on Windows, Google's install script elsewhere); part of `--recommended`; `HARNESS_NO_AGY_INSTALL=1` skips it; a failed install never fails the installer |
| `./install.sh --with-self-compact` / `--remove-self-compact` | activate the `mods/self-compact` mod (`compact_context` tool): adds three `env` keys to `settings.json` (existing values kept, incl. `CLAUDE_CODE_SUBAGENT_MODEL=sonnet`, which only sets the default for agents without a pinned model). Part of `--recommended`; the mod files are always copied to `~/.claude/mods` |
| `./install.sh --rollback` | restore the state from before the last install |
| `./install.sh --uninstall` | remove everything the installer added; your own settings stay |
| `cd <project> && <harness>/install.sh --init-inventory` | create `INTERFACES.md` for audits |

Update with `git pull && ./install.sh --recommended`. Upgrading from v1: see
[CHANGELOG.md](CHANGELOG.md#migration-from-v1).

## How it works

```
operator (plain English)
   │
orchestrator — your strongest model; holds decisions and summaries, not file dumps
   │   always-loaded core (~4 KB): routing · rigor modes · definition of done · autonomy · report shape
   │
   ├─ agents     scout (haiku, read) · executor (sonnet, write) · verifier (sonnet, break it)
   │             architect (opus, design/review) · oracle (top model, huge context)
   ├─ skills     plan · verify · review · audit · learn · parallel · routing-refresh   (loaded on demand)
   │             gemini-evaluate · gemini-ask   (manual only)
   └─ hooks      journal · stop-gate · session-state · destructive-guard · context-meter
                 (run every time, whether or not the model remembers the rules)
```

### The hooks

| Hook | When it runs | What it does |
|---|---|---|
| `journal` | after every edit and command | Per-session record; warns once when the same command fails three times in a row |
| `stop-gate` | when the agent tries to finish | Runs the project's trusted `verify.sh`, or blocks once if code changed and nothing was run. Bounded; reports UNVERIFIED rather than looping |
| `session-state` | session start, resume, after compaction | Git checkpoint at start; restores task state so nobody has to re-explain |
| `destructive-guard` | before shell commands | A small tripwire for accidental deletes and overwrites: `rm`/`rmdir`/`mv`/`git clean -f`/`git rm`/`find -delete` and the PowerShell equivalents, when a target is not provably disposable (scratch, git-ignored, clean tracked, or created this session; credential files such as `.env` are never disposable outside scratch). Subagents are denied; on the main thread you get an Allow/Deny prompt showing the command. It does not catch disguised commands (`r''m`, `eval`, scripts). `HARNESS_GUARD_NO_ASK=1` in the hook environment makes the main thread deny too |
| `context-meter` | each prompt | Injects a real `[context: ~N%]` reading at 70/80/90% |

The workflow hooks fail open (a broken hook must never wedge a session); `destructive-guard` is registered with
`"onFailure": "block"`, so a crashed or timed-out guard blocks the call. All are tripwires
against accidents, not a security sandbox. `~/.claude/scripts/harness off` disables the
workflow hooks at once; `harness on` restores them.

### Verification recipes

The first time real work happens in a project, the `verify` skill inspects it
(`harness detect`), writes `.claude/harness/verify.sh` (a fast pass/fail check) and
`VERIFY.md` (how to launch, drive and observe the app), runs it, proves it can fail, and
registers it with `harness trust-verify`. From then on the stop-gate runs it before any
work is reported done. A recipe that came with a cloned repository, or was edited after
being trusted, is not run automatically, and only the operator can re-trust it.

### The `harness` CLI

```sh
~/.claude/scripts/harness doctor          # is everything installed and live?
~/.claude/scripts/harness detect          # project type, real test/run commands, risk signals
~/.claude/scripts/harness status          # is this project's verify recipe trusted?
~/.claude/scripts/harness stats --days 30 # real token use per model
~/.claude/scripts/harness lessons list    # recurring mistake classes
~/.claude/scripts/harness undo            # checkpoints taken at session start
~/.claude/scripts/harness review-snapshot # id of the working tree (incl. untracked) before a code review round; `diff <id>` = delta
~/.claude/scripts/harness gemini-evaluate <purpose-file> [evidence-file]  # used by /gemini-evaluate
~/.claude/scripts/harness gemini-ask <question-file> [context-file]       # used by /gemini-ask
~/.claude/scripts/harness off             # kill switch (harness on to restore)
```

### Gemini evaluation (`/gemini-evaluate`)

A second opinion from a different vendor, run only when you type `/gemini-evaluate [purpose] [--model <slug>]`.
Claude never starts it on its own (the skill has model invocation disabled and is not in the always-loaded rules).
Claude writes down the repository's intended purpose (yours, if you give one) and where its tests and results live,
then sends a fixed, neutral evaluation prompt through the Antigravity CLI in headless mode
(`agy -p --model <slug> --output-format json --disable-slash-commands`). Gemini runs in the repository itself (no
copy) with per-run rules passed by `--settings` (never saved to agy's own settings). Allowed: reading files and running
commands, so it can run the project's tests and read-only scripts. Denied: file writes, MCP tools, destructive commands
(delete, `sudo`, downloads, `ssh`/`scp`), git commands that change the repository, commands naming `.env` or key files,
and reading blacklisted files. The blacklist is gitignore-style patterns from `~/.claude/harness/gemini-deny` (shipped
defaults: `.env*`, `*.pem`, `*.key`, ...; replaced on every install), `~/.claude/harness/gemini-deny.local` (yours, all
projects) and `<project>/.claude/harness/gemini-deny` (one project), matched against tracked and untracked files; a
`path:<absolute path>` line blocks a file or folder anywhere. Credential folders under your home directory and earlier
Gemini reports are always blocked. Git-ignored logs and results stay readable. `agy` has no list or search tool, so a
file list and the git status and recent commits are attached from a temporary folder. The prompt says nothing may be
modified. This is not a sandbox: the command rules match command text only, so a script can do what its text does not
show; Gemini can read any file you can read that is not blacklisted; tests it runs may write files. If `git status`
differs after the run, `harness` prints a GEMINI-WARNING.
Gemini's answer is saved unedited to `.claude/harness/gemini/<timestamp>-evaluate.md` with the prompt as sent.
Claude replies with the path and stops. It never opens the report (no tokens spent on it, no chance to alter it):
no rebuttal, no summary, no fixes until you ask. Reports are git-ignored (the folder carries its own `.gitignore`) and blocked from Gemini's reading, so they are never committed and cannot anchor a new run. The default slug is `gemini-4-neon-high` (`config/gemini-model`; `agy models` lists the others, and an unknown
slug fails instead of silently falling back). Requires `jq` and `agy`. `./install.sh --with-gemini` (part of `--recommended`) installs `agy` when missing (winget on Windows, Google's install script elsewhere; `HARNESS_NO_AGY_INSTALL=1` skips it); by hand: `winget install Google.AntigravityCLI` or https://antigravity.google/docs. Then run `agy` once to sign in; `harness doctor` checks that it is installed, signed in and lists the configured slug. Verified on Windows only (agy 1.5.25); Linux is unverified.

For a narrower question, `/gemini-ask <subject>` sends one specific subject (a module, a design choice, a proposal
next to the current state) through the same rules, wrapped in a fixed prompt with the same tone: assess it
on the evidence, hold the current approach and any alternative to the same standard, no expectation of change.
Claude passes along facts and file locations but not its own view, so Gemini's answer is independent. Gemini's
reply goes to a `-ask.md` report the same way. Claude reads it once and does not repeat it. Its reply is the path
plus its response as a peer: where it agrees, where it disagrees and on
what evidence, and what neither can tell. Disagreements stay visible rather than being merged into a consensus.
Nothing is changed until you decide. Outside a git repository `/gemini-ask` runs with no files attached and saves to `~/.claude/harness/gemini/`.

## Model routing

The always-on block no longer carries a routing table; each agent's `description:` line
carries its routing. The main thread makes small edits (1-2 known files), quick answers and
short commands itself; `executor` is for larger or multi-file changes and noisy commands.
Any non-trivial change is checked by a `verifier` that did not write it.

| Work | Agent | Model | Default effort |
|---|---|---|---|
| Search, reading, digesting logs/diffs/docs | `scout` | haiku | low |
| Scoped implementation, noisy commands | `executor` | sonnet | medium |
| Trying to break a finished change | `verifier` | sonnet | medium |
| Design tradeoffs, hard root causes, risky-change review | `architect` | opus | high |
| More than one window of material; last resort | `oracle` | strongest available | xhigh |

Bare aliases (`haiku`, `sonnet`, `opus`) follow new model releases automatically. Only
`oracle` carries a pinned ID, single-sourced in `agents/oracle.md`. To re-evaluate the
choices against independent benchmarks and current prices, say "refresh the routing
policy" (the `routing-refresh` skill: live sources only, price/performance frontier per
role, diff shown before anything is applied).

Tune it: edit `description:` (how eagerly an agent is used), `model:` or `effort:` in
`agents/*.md`, or the rules in `core/CORE.md` / `core/CLAUDE.md`, then re-run `./install.sh`.

## Audits

Saying "audit", "is this safe", "check this before we go live" or the shorthand
**"syntax + code + unknowns"** runs the Audit Standard: seams one hop past every boundary,
join-key samples from both sides, silent fallbacks, the production-config path, liveness
evidence per link, failure/restart/backpressure/concurrency/time paths, irreversible
actions and their guards, the off switch, negative tests, and explicit unknowns. Every
audit ends with four lists (claims verified/assumed · links with liveness evidence/never
fired · irreversible actions and guards · unknowns); a missing list means the audit is
incomplete, not clean. The standard lives in `skills/audit/STANDARD.md`.

## Optional: Codex as an independent second vendor

Off by default. With OpenAI's Codex CLI installed and logged in:

```sh
touch ~/.claude/codex-routing.on   # on
```

```sh
rm ~/.claude/codex-routing.on      # off
```

When on, the orchestrator may get **read-only** second opinions on genuinely risky changes
and plans through `harness codex-review <class>`, alongside — never instead of — the
Claude review. Codex never writes code here. The four classes (`review`, `plan`,
`security`, `judgment`), their models, efforts and which ones need your confirmation are in
`config/codex-tiers`, the only place Codex model IDs live. Findings from either vendor
count only when reproduced.

After updating the Codex CLI run `./install.sh --refresh-codex` (it restarts the Codex
plugin's resident broker, which otherwise keeps using the old CLI).
`scripts/codex-refresh.sh [--update] [--dry-run] [--probe <id>,...]` does the same by hand
and can probe whether model IDs are accepted. The official
[Codex plugin](https://github.com/openai/codex-plugin-cc) and its `/codex:*` commands
remain available for manual use regardless of the toggle.

## Tests and benchmark

```sh
bash tests/run-tests.sh        # ~230 deterministic tests, sandboxed, no model calls
bash tests/run-tests.sh --only "T42|T1"   # scoped: skips sections with no id matching the regex (or HARNESS_TEST_ONLY=...); granularity is the section, so other ids in a kept section run but stay unreported
```

```sh
bash tests/live-hooks.sh       # 7 checks against your real Claude Code (a few cents)
```

```sh
bash bench/run.sh --arm v2 --ref WORKTREE --flags "--recommended" && bash bench/report.sh
```

See [docs/BENCHMARK.md](docs/BENCHMARK.md) for what the benchmark measures and what it
found.

## Files

| Path | Purpose |
|---|---|
| `core/CORE.md` | Single source of truth: rules shared by Claude Code and Codex |
| `core/CLAUDE.md` · `core/CODEX.md` | Short Claude-only and Codex-only addenda; the installer builds each block as core + addendum |
| `agents/` | scout, executor, verifier, architect, oracle |
| `skills/` | plan, verify, review, audit (+ `STANDARD.md`), learn, parallel, routing-refresh, gemini-evaluate and gemini-ask (manual only) |
| `hooks/` | the five hooks and their shared library |
| `scripts/harness` | the CLI · `scripts/codex-refresh.sh` Codex CLI/broker refresh |
| `config/codex-tiers` | Codex model/effort table |
| `templates/INTERFACES.md` | interface-inventory template for audits |
| `mods/self-compact/` | Claude Code plugin giving the model a `compact_context` tool (installed to `~/.claude/mods/self-compact`) |
| `install.sh` | idempotent installer with rollback |
| `tests/` | deterministic suite and live contract test |
| `bench/` | benchmark tasks, runner and report |
