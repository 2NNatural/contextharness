# Changelog

## Unreleased — destructive-guard slimmed to a tripwire

- `hooks/destructive-guard.sh` rewritten: 2,848 lines of adversarial shell parsing become a ~300-line accident tripwire (split on `; & && || |` and newlines, strip simple quotes, judge the first word of each segment). It still judges `rm`/`rmdir`/`unlink`/`shred`, `mv` overwrites, `git clean -f`, `git rm`, `find -delete`/`-exec rm` and the PowerShell/cmd equivalents, with the same safe classes (nonexistent, scratch, git-ignored, clean tracked, session ledger; a credential-named file is never safe outside scratch), the same contract (ask on the main thread, deny for a subagent or `HARNESS_GUARD_NO_ASK=1`) and the same overrides. It no longer tries to catch disguised commands (`r''m`, `$'\x72m'`, aliases, `eval`, `bash -c`, `xargs`, scripts); `docs/LIMITATIONS.md` says so. Commands naming no delete verb are allowed before `jq` or `git` start. Dropped: the decision log, the in-script watchdog, the registered-worktree exception.
- Removed `tests/guard-*.sh`/`.tsv`, `tests/hook-bench.sh`, `tests/hook-diff.sh`, `tests/perf-lib.sh` and tests T32/T41*-T41zu; one compact section T41 (39 cases) replaces them. T42f now checks that the credential-name pattern has one copy.
- `hooks/journal.sh` uses `H_SECRET_RE` from `harness-lib.sh` (it no longer reads the pattern out of the guard file); `harness-lib.sh` loses the guard-only log, redaction and `h_sid_clean`/`h_lc_az` helpers.

## Unreleased — Gemini runs in the repository, read-only by rules

- `harness gemini-evaluate` / `gemini-ask` no longer copy the repository. agy runs in it with per-run rules passed by `--settings <temp file>` (never saved): `command(*)` is allowed, so Gemini may run the project's tests and read-only scripts; `write_file(*)`, `mcp(*)`, three command regexes (destructive commands, git commands that change the repo, commands naming `.env`/key files) and `read_file` of blacklisted files are denied. A temp folder with `files.txt` and `git.txt` is attached with `--add-dir` (agy has no list or search tool). Failure output shows agy's denial notices and says when agy finished without an answer; a GEMINI-WARNING is printed if `git status --porcelain` differs after the run.
- Blacklist: gitignore-style patterns from `~/.claude/harness/gemini-deny` (shipped defaults from `config/gemini-deny`, replaced on install), `gemini-deny.local` (operator) and `<repo>/.claude/harness/gemini-deny` (project), applied to tracked and untracked files; `path:<absolute>` lines block paths anywhere; home credential folders and old Gemini reports are always blocked. Git-ignored logs and results stay readable.
- Not a sandbox: command rules match command text only, so a script can do what its text does not show; any non-blacklisted file the user can read is readable; tests Gemini runs may write files. Verified with a real agy 1.5.25 run on Windows only; Linux not run.
- `harness doctor` checks agy: installed, signed in, configured slug listed by `agy models` (an "off" line with the hint when absent). `install.sh --with-gemini` (part of `--recommended`) installs agy when missing (winget on Windows, Google's install script elsewhere); `HARNESS_NO_AGY_INSTALL=1` skips it; a failed install never fails the installer. Without it, "Next steps" prints the hint.
- Docs and skills updated; tests T40p-x updated, T40y-ad and T40ae-ai added; the test suite sets `HARNESS_NO_AGY_INSTALL=1`.

## Unreleased — /gemini-evaluate

- `skills/gemini-evaluate/`: manual-only skill (`disable-model-invocation: true`; never auto-triggered, unlike the Codex second opinion). Claude states the repo's intended purpose and the locations of existing evidence, runs `harness gemini-evaluate`, returns Gemini's assessment verbatim and attributed, then stops.
- `harness gemini-evaluate [--model <slug>] <purpose-file> [evidence-file]`: sends the fixed neutral evaluation prompt through the Antigravity CLI (`agy -p --model <slug> --output-format json --disable-slash-commands`, per the official CLI reference and headless docs) in the repository under per-run deny rules (see the entry above), and fails on any status other than SUCCESS. `--mode plan` is not used: it prepends `/plan` to the prompt. Default slug `gemini-4-neon-high` (each report and status line records the run's input/thinking/output tokens), kept only in `config/gemini-model` (installed to `~/.claude/harness/gemini-model`).
- `skills/gemini-ask/` and `harness gemini-ask [--model <slug>] <question-file> [context-file]`: manual-only, scoped counterpart. The same runner wraps one specific question in a fixed neutral prompt that asks for an assessment, not for changes. Claude gives Gemini facts and locations but not its own view, relays the answer verbatim, then responds to it as a peer, with disagreements kept visible and no edits. Outside a git repository it runs in an empty directory; `gemini-evaluate` refuses there.
- Gemini's reply is written unedited to a report file (`<repo>/.claude/harness/gemini/<timestamp>-<kind>.md`, with the prompt as sent; `~/.claude/harness/gemini/` outside a repo), never to stdout. `/gemini-evaluate` never reads the report into Claude's context. `/gemini-ask` reads it once and does not repeat it. Reports are git-ignored (the folder carries its own `.gitignore`), so they are never committed, and they are blocked from Gemini's reading so they cannot anchor a new run.
- Tests T40p–x; T42a/T42b no longer count or require core listing for manual-only skills (they are not loaded into context).

## Unreleased — self-compact mod, report discipline

- `mods/self-compact/`: plugin giving the model a `compact_context` tool (runs `/compact` at the end of the turn). `install.sh` always copies it to `~/.claude/mods/self-compact`; `--with-self-compact` (also part of `--recommended`) adds env keys `CLAUDE_CODE_ENABLE_FUNCTION_HOOKS=1`, `CLAUDE_CODE_PLUGIN_DIRS` and `CLAUDE_CODE_SUBAGENT_MODEL=sonnet` (default only for agents without a pinned model) to `settings.json`, never overwriting an existing value; `--remove-self-compact`, `--uninstall` and `--rollback` undo it. Tests T56a-f.
- `core/CLAUDE.md`: `executor` is always sonnet (raise effort to `high`; opus only after a failed high-effort sonnet run); a late agent notification gets a one-line reply; compaction is automatic and the model calls `compact_context` at breakpoints.
- `agents/` scout, executor, verifier, architect: final report capped at 150 words.

## 3.0.0 — lean (2026-12-04)

Smaller always-on rules, fewer and shorter agent spawns, one source of truth for both vendors.

- **One shared core.** `core/CORE.md` holds every rule that applies to Claude Code and Codex. `install.sh` writes it, plus `core/CLAUDE.md` (Claude-only addendum: main thread vs agents, hooks, skills, Codex toggle), into the `model-harness` block of `~/.claude/CLAUDE.md`, and with `--with-codex-agents` plus `core/CODEX.md` into `~/.codex/AGENTS.md`. `routing-rules.md` and `codex/AGENTS.block.md` are gone; Codex now gets the same Normal/Careful rules as Claude (it had a divergent Light/Standard/High copy).
- **Always-loaded text** (o200k tokens): Claude 2,533 → ~1,230 (core block + every agent and skill description); Codex 434 → ~650 (now the full shared core, not a 6-bullet summary). Tests T42a/T42a2 enforce the budgets; T42g checks both installed blocks are generated from the same core file and that no shipped file repeats a core rule.
- **Cheaper routing by default.** The main thread makes small edits (1–2 known files), quick answers and short commands itself; `executor` is for larger or multi-file changes and noisy commands. Independent checking stays: a non-trivial change goes to a `verifier` that did not write it, with a short scoped prompt (changed files, what to prove, commands); a trivial one-liner may be self-checked by running it. Codex lists "independent check: not done" when it checked its own non-trivial change. The full routing table left the always-on block; agent descriptions carry routing.
- **Trimmed agents and skills** (same steps and checks, less prose): agent bodies −30–60 %, skills audit/plan/review/verify/routing-refresh −35–60 %. `skills/audit/STANDARD.md` is unchanged (loaded verbatim). Agent replies are capped shorter (executor/verifier ~15 lines).
- **destructive-guard fast allow.** A command up to 64 KB with no quote, backslash, caret, backtick, `$`, glob/brace character, `-EncodedCommand` or delete verb is allowed before the watchdog and analysis child start (the child's own test for that case, so verdicts are identical; `ls -la` 23 → 16 ms).
- **stop-gate CRLF fix.** With a jq that has no `-b` option and writes CR LF (older Windows builds), numeric jq results carried a CR, `[ … -gt 0 ]` failed and the gate let unverified code through. Results are now stripped of the CR. T37sgm's shim now rejects `-b` like those builds; the old shim only reproduced the case where the real jq lacked `-b`.
- Tests: T6/T8/T13/T14 use `core/`; T28a looks for the "syntax + code + unknowns" trigger in the always-loaded audit description; T49 migrates a v2 install (old blocks in CLAUDE.md and AGENTS.md, retired ops-guard registered) to v3.
- **Codex review fixes** (before release): only a trusted `verify.sh` is run (an untrusted or changed one goes to the operator); Codex reports non-trivial self-checked work as UNVERIFIED until a separate agent or the operator checks it; non-trivial features state acceptance criteria first; Codex second opinions need the operator's request AND the toggle in every skill; Careful runs `plan` then `review` and always gets the verifier pass; `learn` is named for operator-caught mistakes; verifier attacks, verify-skill proof items (screenshots, exact integer rounding, simulate first) and skill triggers restored; main-thread edits must be small, understood and low-risk.
- **Installer fixes** (pre-existing): `--rollback` and `--uninstall` now cover `~/.codex/AGENTS.md` (exact bytes restored; a file that did not exist is removed again); content outside the harness block is kept byte for byte (no added final newline); malformed or unwritable CLAUDE.md / AGENTS.md is refused before anything is written; `tests/run-tests.sh` aborts if it cannot create its sandbox. Tests T50–T54 (incl. a policy-contract check of the installed text).
- **Installer re-review fixes:** every install/uninstall gets its own backup directory (`<timestamp>-NN`, claimed with mkdir), so two runs in the same second no longer share one and a Codex copy cannot leak into a plain install's backup; a final newline the installer had to add before the block is remembered and removed again on uninstall, so install then uninstall is byte-exact. Test T55.
- See `docs/V3-MIGRATION.md`.

## Unreleased — lean harness

- Two modes only: Normal (executor + separate scoped verifier) and Careful (only when asked or for irreversible/data work). `routing-rules.md`, plan/review/audit/verify skills and the verifier are aligned; verification is scoped to changed files. `tests/run-tests.sh --only <regex>` runs a scoped subset.

## Unreleased — destructive-guard asks on the main thread

- `destructive-guard`: where it would block a main-thread command it now returns the "ask" decision, so the operator gets an Allow/Deny prompt showing the command. Subagents, `DG-TIMEOUT` and `DG-INTERNAL` keep the hard deny; `HARNESS_GUARD_NO_ASK=1` restores the hard deny for the main thread. The decision log records verdict `ask`.

## Unreleased — review budget

Replaces the uncapped write -> full audit -> broad rewrite -> full audit loop. Design is
settled with the auditor while it is still a one-page brief (High: always; Standard: risky
parts; max 2 rounds, `VERDICT: AGREE|OBJECT`), the code is built once and audited fully once,
fixes are minimal patches, and later rounds are delta re-checks against a snapshot. Hard cap:
3 auditor rounds on code per task (`Review rounds: n/3`).
- `routing-rules.md`: Standard/High rows, autonomy "criteria are met" definition, new
  "Review budget" section (flow, cap, precedence over the full Audit Standard).
- `skills/plan` (design brief + gate), `skills/review` (brief as input, one batch with
  severities, snapshot, minimal-patch rule, delta re-check, cap), `skills/audit` (round
  check, delta target, precedence), `agents/architect.md` (design review and delta re-check
  request types). `STANDARD.md` is unchanged.
- `harness review-snapshot [diff <id>]`: immutable tree id of the working tree including
  untracked files, built in a temporary index (real index, tree, stash and HEAD untouched).
- Tests T48a-f.
- Token discipline (from a 14-day transcript measurement: large tool results re-billed every
  later turn): executor/verifier context-discipline rule (grep first, read ranges, no
  re-reads, long output to a log file, show exit code + last ~40 lines); architect, scout
  and oracle drop "your context is disposable"/"be exhaustive" for search-first, ranges,
  `file:line`; architect reply cap ~60 lines except full audits.
- `routing-rules.md`: delegate only to the five agents (never built-in Explore, general-purpose
  or Plan); executor stays sonnet, opus only after a sonnet failure on the same spec or when
  the architect plan marks the step; one coherent change per executor spawn (batching rule in
  `plan` and `review`); one verifier pass per code state (the `review` dispatch; `verify` skill
  made consistent); `/compact` is suggested by relevance (finished feature, new direction),
  not at ~70% context; the `[context: ~N%]` meter is information only (hook unchanged).
- Design brief lives in `.claude/harness/BRIEF.md`; STATE.md keeps short pointer lines (< 2 KB)
  because session-state.sh re-injects only the first 2000 bytes of STATE.md on resume.
- Repro in a verifier/executor (never the main thread), handed to the fixing executor.

## Unreleased — fixes from the Codex cross-vendor design review

Codex (`harness codex-review plan`, gpt-6.1-sol, codex-cli 0.162.1, Windows) reviewed the
v2 design on 2026-11-23. Its 15 findings were re-verified with real hooks and real jq (none
refuted); four more defects surfaced during that verification. The fixes were then reviewed
again by a Claude architect and by Codex (`review` tier, gpt-6-luna; the 73 KB diff went
through the new stdin path), which found several fixes only partial; a second round
addressed them. A third review (Claude architect plus Codex `review`) found regressions and
gaps in that round; a third, convergence-only round fixed them. Not everything is fully
closed: per-finding status (resolved, or mitigated with the residue listed in
docs/LIMITATIONS.md) is in docs/ARCHITECTURE.md › Codex cross-vendor review and the two
review tables after it.

### Removed — the `ops-guard` hook
- `ops-guard` (the ask before deploy / publish / infrastructure / force-push / push-to-main /
  destructive DB / credential reads / `harness off` and recipe-trust changes) is gone. The
  rules in routing-rules.md still tell the model not to do those things unless asked; nothing
  enforces it any more. `destructive-guard` is unchanged.
- `./install.sh` (any run, and `--uninstall`) removes a previously installed copy: its
  registrations under every matcher and `hooks/ops-guard.sh`; all other hooks are untouched.
  Old entries below that mention it are history.

### Fixed — stop-gate false alarm ("you changed code and ran nothing", empty file list)
- Windows jq writes CRLF, so `"x.md\r"` reached the journal and no doc-extension test matched;
  harness-lib now uses `jq -b` and strips CR. When the Stop payload's cwd was not in a git
  repo the fallback counted every edit by any agent anywhere (scratch files, docs) as project
  code and blocked with an empty "Changed:" list. Edits are now scoped to the project root
  (path spellings C:\, c:/, /c/ and case are one place; the root is recovered from the
  newest edited file's git repo), docs edited after a run no longer cancel it, and the gate
  never blocks without naming a changed file.
- ops-guard: credential reads via `sed --expression=`, `grep -nf/-hf/-Ff`, `--file=`, `rg --files`
  ask again; deploy-like names split on backslash/camelCase/digits and `deployment`/`redeploy`/
  `predeploy`/`postdeploy` ask; the notes/check/dry exemption needs every later token harmless.

### Fixed — ops-guard precision
- **Search patterns are not file paths.** `grep -rn credentials src` no longer asks; the
  pattern/script of grep, rg, egrep, fgrep, awk and sed is skipped, file operands
  (`grep KEY .env`) and `cat` are still judged. Fixtures such as `credentials.json` keep asking.
- **Whole-token deploy matching.** Script, npm-script, make-target and `bash script` names are
  split at `- _ . : /` and ask on a token deploy/release/publish/prod/production/migrate
  (`reproduce`, `product-docs`, `publisher-test`, `release-notes`, `deploy-check` are quiet).
- **`clean`/`flush` only for databases.** `rake clean`, `rails assets:clean` are quiet;
  `db:drop|reset|flush|clean|purge`, `manage.py flush` and `flyway clean` ask.
- docs/LIMITATIONS.md: edit-tool matching is by suffix (a Write to `docs/harness/off.md` does not ask).

### Fixed — destructive-guard precision (both directions)
- **Windows paths.** Targets and scratch roots are canonicalised (backslashes, `C:/`,
  `/c/`, letter case, `..`, 8.3 short names, symlinks/junctions) and relative targets are
  joined onto the payload `cwd`. Deletes inside `%TEMP%` and the session scratchpad are no
  longer blocked in every spelling agents use; a path that only LOOKS like it is in temp
  (a junction into the project) is judged at its real location. `\\?\`, UNC,
  drive-relative and unresolvable short names block.
- **Temp roots themselves** (`/tmp`, `%TEMP%`, `C:/`, `/`, `<TEMP>/claude`) are no longer
  treated as scratch.
- **Glob hole closed (was fail-open).** `rm notes*` or `cd sub && rm *.log` used to be
  judged as the non-existent `notes`/`sub/` and allowed; globs are now expanded in the
  command's directory and every match is judged.
- **Quoted text no longer arms the guard** (`grep -rn "rm -rf x"`, `echo "please mv it"`),
  except when the command can run quoted text as code (eval, `$(`, backticks, xargs,
  `-exec`, shells, …).
- **git clean** is judged by its own dry run instead of always blocked; `-n` is allowed;
  `-ff`, `-i` and unknown flags block.
- **PowerShell tool guarded.** The hook is registered for `Bash|PowerShell`; an existing
  Bash-only registration is upgraded by `./install.sh` and `harness doctor` warns about it.
- **Files this session created with the Write tool** can be deleted again while unchanged
  (ledger written by `journal`; credential-named files excluded).
- **Deny text** lists every blocked target with a reason class, says what is allowed and
  not to retry in another form, and no longer prints a ready-to-paste
  `HARNESS_ALLOW_DESTRUCTIVE=1 <command>` line.
- **Shell-word tokenizer (fail-open holes closed).** An independent verifier ran ~1,550
  payloads through the new and old guard. The Bash command is now split into whole shell
  words (quotes, escapes, continuations, here-documents, `$( )`, backticks) before anything
  is judged, so names with spaces (`rm "my notes.txt"`), `\rm`, `rm.exe`, `/usr/bin/rm`,
  `"git" clean`, `git --no-pager clean` and wrapper prefixes (`sudo`, `env`, `time`,
  `nohup`, `command`, `exec`, `timeout`, `busybox`) are all seen. Strings run by `bash -c`,
  `eval`, `trap`, `watch`, `su -c`, `cmd /c` and `powershell -c` are judged; a `cd` inside them
  makes relative targets unresolvable. Verbs behind `xargs`, `parallel`, `find -exec`,
  `find -delete`, `ssh`/`docker`/`wsl` or a shell reading stdin block.
- **Unresolvable words block**: a variable assigned more than once, appended, unset or
  read; `$( )`/backtick arguments to `git clean`; `{}` placeholders; `%VAR%` in cmd strings.
- **Repository history protected**: a directory that is, holds or is above a `.git` is
  never restorable (`rm -rf .` in a clean repo, a nested repo). Assume-unchanged and
  skip-worktree files are not "clean". Credential-named files inside ignored directories
  are caught; a directory too large to scan fully blocks.
- **Session scratchpads**: the scratchpad directory itself, task output next to it and
  other sessions' scratchpads are no longer scratch.
- **mv** judges an existing destination that would be overwritten (also `-t`).
- **Trailing dots/spaces** in Windows names are resolved as Windows does.
- **PowerShell**: `&Remove-Item`, `.Remove-Item`, quoted comma lists, `rm.exe`, full-path
  `git.exe`/`rm.exe`, and `git rm` (now judged in both tools).
- **Inline override** counts only as a leading assignment of the delete command itself.
- **cd followed precisely**: after `cd <literal dir> &&`, targets are judged in that
  directory only (`cd /tmp/x && rm -rf *` is allowed again).
- **Backstop (round 3): never less strict than main on unaccounted verbs.** The raw command
  is normalised and its delete verbs counted; the scan must account for every one
  (judged, or recognised as data). Closes split spellings (`r"m"`, `r\m`, `rm${IFS}x`,
  `$'\x72m'`), dynamic command words (`$x f`, `$(echo rm) f`, `$COMSPEC /c del f`), shell
  options before `-c` (`bash -o pipefail -c`), wrapper options (`time -p rm`), scripts fed
  through stdin or process substitution (`bash /dev/stdin <<<`, `bash <(…)`, `… | sh`,
  `powershell -`), CRLF here-documents, arithmetic `$(( $(…) ))`, unknown executors
  (`strace "rm" f`, `| at now`).
- **cmd.exe** delimiters `, ; =`, `^` and `""` escapes and nested `cmd /c` are read as cmd
  reads them; **PowerShell** backtick escapes in command names; `-EncodedCommand` always
  denied; **git mv** judged like mv.
- **Git state is read once per repository** (status + ls-files, case-insensitive on
  Windows): a Write-created file that was later committed and edited is no longer allowed
  by the ledger; credential files are matched in any letter case and never ledgered.
- **Fail closed without awk**; **caps**: more than 200 targets or 25 s = too-many-targets;
  the installer gives the hook a 60-second timeout.
- **Usability**: `rm --help`, `man rm`, `which rm`, `command -v rm`, `Get-Help Remove-Item`,
  `Get-Command rm` are allowed.
- **Round 4 — inert means inert.** A delete verb is data only as a plain operand of an
  allow-listed command with no program-running option (`rg --pre`, `fd -x`, `man -P`,
  `sort --compress-program`, `git grep -O`), no environment-assignment prefix holding a
  verb (any variable name), and no git `-c` / `--config-env` / `git config` value holding
  one. A variable holding a verb may not be used later. Package runners (`npm exec`,
  `npx`, `dlx`, `run … -- rm`) with a delete program are denied; package-name
  subcommands are not. sed `e` (with addresses) and awk `system`/pipes with a verb are
  denied. Glob/brace command words that can name a verb are denied. Move-type deleters
  (`tar --remove-files`, `zip -m`, `7z -sdel`, `rsync --remove-source-files`, `robocopy
  /MOV /MIR /PURGE`, `trash`) are judged on their sources. PowerShell script blocks /
  InvokeScript with a verb are denied.
- **Round 4 — over-blocking fixed**: `docker`/`podman rm|rmi|… rm`, `xargs grep -l rm`,
  `find -exec grep rm`, `aws s3 rm s3://…`, `gsutil rm gs://…`, `mv --help`, `tldr rm`,
  `cmd /c "echo rm"`, PowerShell `Remove-Item Env:FOO` / `Get-ChildItem *rm*` / `npm rm x`.
- **Round 4 — performance**: normalisation and counting run in one linear awk pass
  (split/join, not gsub); file targets are looked up in a per-repository index without
  starting processes; 200 tracked targets are judged in about 2.5 s; a command over 64 KB
  with a verb is denied without analysis; more than 1,000 simple commands is
  too-many-targets.
- **Final review**: no remaining hole that main blocks; known limits (unparseable payloads fail open, some sync/move deleters and option spellings not recognised, slow 30–64 KB commands, path-spelling duplicates in the installer upgrade) are listed in docs/LIMITATIONS.md.
- **Round 4 — installer**: the guard is registered with `"onFailure": "block"` and a
  60-second timeout; a plain re-install upgrades an existing registration lacking
  either; `harness doctor` warns. An EXIT trap turns any unexpected exit status into a deny.

### Fixed — verification gate
- **Shell-only edits arm the gate.** The journal marks commands that may write files
  (`sed -i`, redirections, `cp`/`mv`, `git checkout` …), matched anywhere at a word
  boundary (`for … do sed -i`, `find -exec`, `(…)`, `env X=1 …`, `bash -c '…'`); the
  stop-gate then checks git for changes instead of only after Edit/Write events. Quoted
  text (search patterns, messages, jq/awk programs) does not count; the string of
  `bash -c '…'` does. When no code file was edited with an edit tool, the block says code
  changed on disk rather than "You changed code". Outside git, shell-only writes still do
  not arm the gate (documented).
- **Committing does not escape the gate.** SessionStart records HEAD. When the session ran
  a commit-creating git command (`commit`, `am`, `cherry-pick`, `revert`, `rebase`,
  `merge`; marked in the journal), files changed by commits since session start count as
  changes. The operator's own commits, a `git pull` and a branch switch do not. Sessions
  started on an older version, a missing or unreachable start commit, and commits made
  through an alias or script fall back to working-tree changes.
- **A tracked file deleted after the tests ran** counts as changed at the session's latest
  edit or may-write command, so the earlier run no longer covers it.
- **A recipe modified after it was trusted, or deleted during the session,** blocks once,
  then releases as UNVERIFIED. It no longer falls back silently to weak mode, where any
  code run counted. A session that starts on a branch that never had the recipe is in weak
  mode (SessionStart records whether the recipe existed).
  The block no longer tells the agent to `git checkout` the recipe. A session that changes
  only the recipe gets one visible note per request. New `harness untrust-verify [dir]`
  removes a project's trust record (for a recipe removed on purpose).
- **A torn journal line** no longer disables the gate or the loop detector; unreadable
  records count as activity, and outside git as a change.
- **Content fingerprints** (`git hash-object`, files up to 5 MB, non-ASCII names included)
  replace size + mtime, so a same-size edit with a preserved mtime is still a change for
  any file git lists as changed. On Windows, a clean tracked file rewritten at the same
  size with its old mtime restored is not listed by `git status` (Git for Windows has no
  ctime check) and is not seen. Files
  changed while the recipe runs are re-verified at the next stop instead of being certified
  by that run; outside git this covers the files the edit journal knows.
- **Recipes are always bounded.** Without `timeout`/`gtimeout`, a shell watchdog stops the
  recipe's process tree (TERM, then KILL, which is no longer cancelled when the top process
  exits) and reports a timeout; with them, `-k 5` escalates to KILL when supported.
  `verify.last` reads RUNNING while it runs, so a hook killed from outside never leaves a
  stale PASSED. Non-numeric `HARNESS_VERIFY_TIMEOUT` / `HARNESS_CODEX_TIMEOUT` values fall
  back to the default; the watchdog's mark file falls back to `/tmp`, then the harness
  directory, when `TMPDIR` is not writable. Background processes left by a recipe that
  *succeeds* are not stopped (documented).
- **Evidence classification**: `"ls"`, `env ls`, `'cat' x`, `env -u X ls`, `nice -n 5 ls`,
  `xargs grep …` and the closing words of `if … fi`, `for … done`, `case … esac`, `{ …; }`
  no longer count as running code.

### Fixed — safety hooks
- **ops-guard**: `git -C`/`-c`, `kubectl`/`helm -n`/`--context`, `docker -H`, quoted command
  names, and wrappers with option operands (`env -u X`, `sudo -u u`, `nice -n 5`,
  `timeout [-k 5] 60`, `xargs -n 1`, `( … )`) no longer hide the command; the strings of
  `bash -c '…'`, `sh -c "…"`, `bash --norc -c '…'` and `bash -c $'…'` are checked too;
  `env -i` alone is no longer treated as an environment dump, `( env )` is. Windows
  backslash paths to credential files ask. `harness off` and `harness untrust-verify` ask,
  also quoted, wrapped or inside `bash -c`, and so does `… | xargs harness`. ops-guard now
  also sees Write/Edit/MultiEdit/NotebookEdit and asks before they touch
  `~/.claude/harness/off`, `…/trust` (matched in any letter case, as on NTFS and APFS) or
  the gate's own `…/harness/state/`; an edit-tool payload that never mentions `harness`
  skips jq. `./install.sh` replaces the old `Bash|Read` matcher instead of adding a second
  entry: with the hook flags, and also on a plain `./install.sh` when ops-guard is already
  registered. `harness doctor` warns about a registration without Write/Edit.
  `trust-verify` aimed at another project (an argument, or a `cd` anywhere: subshell,
  braces, `bash -c`) asks, and so does re-trusting behind a wrapper (`timeout 60`,
  `env -u X`, `nice`, `stdbuf`, `xargs`); a command that only mentions trust-verify (a grep,
  an echo, a commit message) does not. Every ask is appended to the session's `ops.log`.
- **Trust lookups match the exact project key** — trusting `proj2` no longer trusts `proj`,
  and a superproject's trust no longer covers its submodules.
- **destructive-guard** follows literal `cd`/`pushd` before a delete, also after
  `VAR=value`, `{`, `then`, `do`, `else`, `!` (an unknown target blocks, and so does a
  relative `cd` after a non-empty `CDPATH` set or exported anywhere earlier in the command;
  a leading `cd "$(git rev-parse --show-toplevel)"` resolves to the repository root), and treats git-ignored files named like credentials (`.env*`, keys) as
  unrecoverable — also inside a wholly ignored directory (bounded scan: depth 3, 5,000
  files, `node_modules`/`.venv`/`venv`/`.git` skipped).
- Command splitting uses awk instead of a GNU-only `sed` newline replacement.

### Fixed — CLI, installer, tests
- `harness codex-review` sends the prompt on stdin (`codex exec … -`), so large diffs no
  longer exceed the argument limit (about 32 KB on Windows); this ran live on Windows
  (73 KB, `review` tier). It is bounded by the same watchdog when no timeout binary exists.
  All four tiers (`review`, `plan`, `security --yes`, `judgment --yes`) and the one-shot
  fallback retry have now run live (codex-cli 0.162.1, Windows, 2026-11-23/24).
  `harness detect` writes `python` into suggested commands when `python3` is absent.
- The watchdog finds descendants with `ps -A -o pid= -o ppid=` (MSYS/Cygwin: `ps -al`;
  `ps -ef` last), so a user name with a space cannot shift the columns.
- Installer backup pruning no longer uses `head -n -5`, which aborts the install on macOS.
- `tests/live-hooks.sh` runs a preflight and aborts (exit 2, not a pass) when the sandbox
  cannot reach the model; checks are no longer evaluated on errored sessions; the ops-guard
  check requires proof the guard fired (`ops.log`). Optional `LIVE_COPY_CREDENTIALS=1`
  copies your credentials file into the throwaway config (off by default; deleted on exit).
- Live test and benchmark runner run `claude` through `h_run_bounded`, so they stay bounded
  without `timeout`/`gtimeout`; they, and the graders, resolve Python (`python3` or
  `python`); T44 rejects grader failures caused by a missing interpreter.

### Tests
Regression tests for every finding (T34g–h, T36f–j, T37s–zn, T38i–s, T40g–k, T41k–o, T42f,
T46a, T47a–b), including negative tests (wrapped re-trust asks; quoted read-only commands
do not arm the gate; an operator commit or a pull does not block a doc-only session).
T37zh and T40k poll instead of sleeping a fixed time. On Windows 11 / Git Bash:
132 → 186 passed, 0 failed, 2 skipped (T10, T14 — platform capabilities).
`LIVE_COPY_CREDENTIALS=1 bash tests/live-hooks.sh` ran on Windows Git Bash (haiku) on
2026-11-24, with the second-round code and again with the final third-round code: 7 passed, 0 failed both times. `bench/run.sh` was syntax-checked
only; the Linux and macOS suites were not re-run.

## 2.0.0 — verification-first upgrade

Baseline for comparison: v1 at commit `34eb046`.

### Why
An audit of v1 found that its model routing was real, but almost everything about
*correctness* was a request to the model in an always-loaded instruction block. v2 moves
the behaviours that matter into hooks and scripts that run whether or not the model
remembers them, and shrinks what is always loaded.

### Added — enforced, not requested
- **`stop-gate` hook.** When the agent tries to finish and code changed since the last
  successful check, it runs the project's trusted `verify.sh` and blocks on failure (with
  the output), or — when no recipe exists yet — blocks once if nothing that runs code was
  executed after the last change. Bounded to two blocks per request; when it gives up it
  tells the operator the work is UNVERIFIED instead of looping or staying silent.
- **`journal` hook.** Records every edit and command per session. Detects an agent stuck
  repeating the same failing command three times and injects a change-strategy instruction.
- **`session-state` hook.** Takes a git checkpoint at session start (`harness undo`), and
  after a resume or compaction re-injects the project's task state plus the files edited
  and the last verification result. A fresh session gets one line, not the content.
- **`ops-guard` hook.** Turns deploy / publish / infrastructure / force-push / push-to-main
  / destructive database commands / credential-file reads into an explicit operator
  decision. In an unattended session the action does not run.
- **Trusted verify recipes.** `harness trust-verify` records a recipe's hash outside the
  project. A recipe that arrives with a cloned repo, or is edited after being trusted, is
  never auto-run, and re-trusting requires the operator — the agent cannot rewrite its own
  exam.

### Added — workflow
- **Three rigor modes** (Light / Standard / High assurance) chosen by the orchestrator from
  what is at stake, with explicit escalation triggers.
- **Skills:** `plan` (sharpen → acceptance criteria → approach), `verify` (find or create
  the project recipe; proof matched to project type), `review` (non-author review, findings
  must reproduce), `learn` (mistake → strongest prevention → prove it → record at the right
  scope), `parallel` (worktree fan-out with a "should this be parallel at all" gate).
- **`verifier` agent** — adversarial QA that runs the change and cannot edit it.
- **`harness` CLI** — `detect` (project type, real test/run commands, risk signals),
  `trust-verify`, `status`, `stats` (real per-model token use from transcripts), `lessons`
  (recurrence ledger), `codex-review` (read-only cross-vendor review via `codex exec`),
  `undo`, `doctor`, `off` / `on` (kill switch).
- **Reporting contract:** Done · Checked · Not checked / open · Needs you, with
  *implemented / tested / verified / deployed* used precisely.

### Changed
- **Always-loaded core block: 14,440 → 7,441 bytes (−48%).** The Audit Standard (unchanged
  text) moved into the `audit` skill as `STANDARD.md`; Codex detail moved into the `review`
  skill and `config/codex-tiers`. A test fails the build if the block exceeds 8,000 bytes.
- **Destructive guard is git-aware.** It now blocks only what git cannot restore (untracked
  files, files with uncommitted changes, anything outside the project). Clean tracked files
  and git-ignored build output can be removed. It ignores heredoc bodies, respects command
  boundaries and resolves literal scratch-path variables. In the baseline benchmark the v1
  guard blocked a legitimate cleanup and the run still reported success.
- **Codex invocation** goes through a tested wrapper (`harness codex-review`) with a
  read-only sandbox, instead of an unverified assumption about a plugin subagent. Codex
  model IDs live in exactly one file; v1 had two copies that had already drifted.
- **Installer:** `--recommended` (everything on), `--with-workflow-hooks` /
  `--remove-workflow-hooks`, `--rollback`, `--uninstall`, `--with-codex-agents`, honours
  `CLAUDE_CONFIG_DIR`, snapshots what it replaces (last five kept), refuses a malformed
  `CLAUDE.md` before changing anything, installs whole skill directories, and derives the
  top-model ID from `agents/oracle.md` instead of three hardcoded strings.
- **`executor`** must reproduce a bug before fixing it, add a failing-first test, exercise
  the behaviour (not just build), and never weaken a test or recipe to pass.
- **`routing-refresh`** must update the oracle pin's reverse dependencies in the same diff
  (the gap that left v1's tests asserting a stale ID), and edits Codex tiers in
  `config/codex-tiers`.

### Preserved
The four routing agents and their models/efforts, the escalation ladder, the Audit Standard
text, `/audit`, the interface inventory, the context meter, the Codex toggle and its
read-only policy, `routing-refresh` and its diff-then-confirm gate, `codex-refresh.sh`, and
the default install's promise never to touch `settings.json`.

### Tests
63 → 133 deterministic tests, plus `tests/live-hooks.sh` (7 checks against the real Claude
Code build) and a benchmark suite under `bench/`.

### Migration from v1
```sh
cd harness && git pull
./install.sh --recommended          # or plain ./install.sh to keep hooks exactly as they were
~/.claude/scripts/harness doctor
```
- Nothing in your own `CLAUDE.md` or `settings.json` outside the harness's block and hook
  entries is changed. A backup is taken first; `./install.sh --rollback` restores it.
- If you had `--with-context-hook` / `--with-destructive-guard`, they keep working and are
  updated in place.
- The Codex toggle file is untouched. If you customised the Codex tier table in
  `routing-rules.md`, move those IDs to `config/codex-tiers`.
- Behaviour change to expect: the destructive guard now allows deleting build output and
  clean tracked files; with the workflow hooks on, the agent may be held for an extra turn
  when it tries to finish without having run anything.
