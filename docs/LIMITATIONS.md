# Limitations and future work

## Known limitations (things v2 does not do, stated plainly)

**Verification**
- The stop-gate's weak mode (no project recipe yet) only proves that *something that runs
  code* was executed after the last change. It catches "edited and declared done without
  running anything"; it does not prove the right thing was run. Recipe mode is as good as
  the project's `verify.sh`.
- The recipe is written by an agent. It is protected against being weakened after it is
  trusted, not against being weak when first written. Read `VERIFY.md` once per project if
  the stakes are high.
- Browser/UI verification depends on Playwright being available in the project or on the
  machine. Nothing is bundled.
- Formal verification is not included.
- Change fingerprints hash file contents up to 5 MB; larger changed files are compared by
  size and modification time only. A file is fingerprinted only once git lists it as
  changed. On Windows, Git for Windows does not check ctime, so a clean tracked file that
  is rewritten with the same size and then has its old mtime restored is not listed by
  `git status` and is not seen as a change. On Linux and macOS the ctime change makes git
  list it. Files that are already in the changed set are compared by content on every
  platform.
- A verify recipe that writes untracked, non-ignored files with changing content (logs,
  timestamps) will re-run at every stop. Keep recipe outputs in ignored or temp paths.
- With `timeout`/`gtimeout`, a recipe that ignores TERM is KILLed five seconds after the
  deadline when that `timeout` supports `-k` (probed once per run); otherwise only TERM is
  sent. Without either binary the stop-gate (and `harness codex-review`, `tests/live-hooks.sh`,
  `bench/run.sh`) use a shell watchdog: at the deadline it takes one process snapshot
  (`ps -A -o pid= -o ppid=`; on MSYS/Cygwin, whose `ps` has no `-o`, `ps -al`; `ps -ef` as
  a last resort), sends TERM to the command and every descendant in it, and KILL two
  seconds later even if the top process already exited. A process that has left that tree
  (daemonised or re-parented, e.g. a server started with `nohup … &` that outlives its
  parent) is not found and may keep running. The descendant kill was verified on Windows
  only; on Linux and macOS it is unexercised. On BusyBox `ps` (Alpine) the snapshot may
  come back empty or mis-parsed, so only the top process is signalled. The watchdog also
  has small race windows: a TERM that arrives between steps can leave a temp mark file or
  one orphaned `sleep`, and the KILL goes to the pids of the snapshot taken two seconds
  earlier.
- A recipe that **succeeds** but leaves a background process behind (`server & … exit 0`)
  is not cleaned up. The watchdog only snapshots the tree at the deadline, and by the time
  the top process has exited its children have been re-parented. The `timeout`/`gtimeout`
  path behaves the same way: it signals only on timeout. Stop background processes inside
  the recipe (for example with `trap 'kill $!' EXIT`).
- Outside git, only Edit/Write tool events count as changes; edits made through the shell
  (`printf x > app.py`, `sed -i`) do not arm the gate there. This is deliberate: outside git
  there is no list of changed files to check against, so counting every may-write command
  would block on each `cmd > /tmp/log` and each doc written through the shell. A recipe run
  is checked for writes only to files the edit journal already knows (their content is part
  of the fingerprint); a recipe that writes other files outside git is not noticed.
- Concurrent journal appends are not guaranteed atomic on every platform (notably Windows);
  unreadable records are tolerated and counted as activity (outside git, as a change), so
  the failure mode is an extra gate check rather than a skipped one.
- Files changed by commits count as session changes only when the session ran a git
  command that creates commits (`commit`, `am`, `cherry-pick`, `revert`, `rebase`, `merge`;
  the journal marks it) and SessionStart recorded the starting HEAD. Consequences:
  - A commit made through an alias, a script or an IDE is not seen. The gate then sees
    working-tree changes only, so "edit, commit that way, stop" is not gated.
  - A session resumed from before the upgrade, or one whose starting commit has since
    been garbage-collected, also sees working-tree changes only.
  - The operator's own commits and a `git pull` or branch switch are not counted, which is
    intended. If the session also made a commit, everything between the starting HEAD and
    the current HEAD counts, including such commits.
  - A commit made on another branch and then left by switching back, or work put away with
    `git stash`, is not in the tree and is not gated.
- The may-write check is deliberately liberal: a writer word anywhere outside quotes
  (`xargs …`, `git stash`, `cp`) or any `>` redirect outside quotes (`cmd > /tmp/x`).
  Quoted text (search patterns, messages, jq/awk programs) is ignored, except the string of
  `bash -c '…'`. Combined with an edit the operator makes in an IDE mid-session, a may-write
  command can produce one block per request. The block then says code "changed on disk
  since this session started" rather than "you changed code".
- A tracked file deleted during the session has no modification time. It counts as changed
  at the time of the session's latest edit or may-write command, so test runs from before
  the deletion do not cover it. When an unrelated may-write command ran after the tests,
  this asks for one extra run.
- Trust holds one recipe hash per project (shared by all branches and worktrees). A branch
  whose recipe content differs from the trusted one reads as "changed". A session that
  starts on a branch without any recipe is in weak mode. Deleting the recipe during the
  session is "changed".
- A trusted recipe that is modified or removed is reported once per request even when the
  agent changed nothing else; the operator resolves it with `harness trust-verify` or
  `harness untrust-verify`.

**Safety hooks are tripwires, not a sandbox**
- `ops-guard` and `destructive-guard` match the leading words of shell commands. Indirection
  defeats them: a wrapper script with an innocent name, `eval`, a Makefile target called
  `ship`, or an MCP tool that deploys. Tools exposed through MCP servers (merging a PR,
  sending email) are covered by Claude Code's own permission prompts, not by these hooks.
- `destructive-guard` reads Bash commands with a shell-word tokenizer (quotes, backslash
  escapes, line continuations, here-documents, `$( )` and backticks) and judges whole
  words. It looks through `sudo`, `env`, `time`, `nohup`, `command`, `exec`, `nice`,
  `timeout`, `busybox` and reads the strings of `bash -c`, `eval`, `trap`, `watch`, `su -c`,
  `cmd /c` and `powershell -c` as commands. A verb reached through `xargs`, `parallel`,
  `find -exec/-delete`, `ssh`/`docker`/`wsl`/…, or a shell reading commands from stdin
  (`bash <<EOF`, `… | sh`) is blocked whenever a delete verb appears anywhere in that
  command. Anything else is not seen: a script file, a shell function or alias, a
  Makefile target, python's `os.remove`, git aliases.
- A word that is not a literal path after tokenizing is unresolvable and blocks: `$VAR`
  (unless assigned exactly once, literally, earlier in the command; a second assignment,
  `+=`, `unset`, `read`, a loop variable or a non-literal value makes it unresolvable),
  `$( )`, backticks, `{a,b}` / `{}` brace forms, `%VAR%` in cmd strings, `~user`.
- `destructive-guard` follows `cd`/`pushd` to literal directories. After `cd <dir> &&`
  the rest is judged in that directory only; after `;`, `||`, `|` or `&` relative
  targets must be disposable from both directories. A `cd` whose target it cannot read
  makes later relative targets unprovable (`$VAR`, `$(…)`, `cd -`, any relative `cd` after
  a non-empty `CDPATH` set earlier in the command). A leading
  `cd "$(git rev-parse --show-toplevel)"` resolves to the repository root. A `cd` inside a
  `bash -c` / `eval` / `cmd /c` string is never followed: relative targets after it block.
  A `CDPATH` already exported in the environment is not considered.
- `destructive-guard` treats git-ignored files as disposable build output, except files
  named like credentials (`.env*`, keys, `credentials`, `secrets.*`), also when they sit
  inside an ignored directory. A directory target is never disposable when it is, holds
  or sits above a `.git` (repository history, unpushed commits, stashes), when it holds a
  credential-named file (tracked or not), or when the scan cannot see all of it (more
  than 20,000 entries). The scan does not look inside `node_modules`, `.venv` or `venv`.
  Files marked assume-unchanged or skip-worktree are never "clean". Ignored local data
  that is not named like a credential (databases, caches with value) can still be
  deleted. Known gaps in the credential names (SECRET_RE is shared with ops-guard and
  unchanged): `*.key`, `*.pfx`, `.git-credentials` and similar are not recognised.
- `destructive-guard` canonicalises every target before judging it: backslashes,
  `C:/`, `/c/`, letter case (lower-cased on Windows), `..`, 8.3 short names, symlinks and
  junctions (through `cd -P` on the deepest existing ancestor; relative paths are joined
  onto the payload's `cwd`). Scratch needs BOTH the spelled path and the resolved path to
  be strictly below a temp root; a root itself, `/`, a drive root, `<TEMP>/claude` and the
  per-project/per-session directories under it are never scratch. It refuses (blocks)
  what it cannot resolve: `\\?\` and UNC paths, drive-relative `C:foo`, other `:` forms
  (alternate data streams, PowerShell drives), `~user`, a short name that does not exist,
  brace lists, and any Windows-form path where `cygpath` is missing. On Windows a target
  spelled in a different letter case than the file on disk is never "clean tracked"
  (git cannot match it), so it is blocked unless it is scratch. Globs are expanded in the
  command's directory (case-insensitively on Windows) and every match is judged; more
  than 100 matches block. Brace expansion is not expanded.
- Files the session created with the Write tool may be deleted again while unchanged.
  The ledger (`~/.claude/harness/state/<session>/created.jsonl`, written by `journal`)
  relies on the PostToolUse `tool_response.type == "create"` field of the Write tool; if a
  Claude Code build does not send it, nothing is ledgered (fails closed). Files created
  by shell commands are never ledgered. The ledger lives in the harness state directory,
  so anything that can write there (a shell command, see below) can forge entries.
- Quoted text is data: a delete verb that appears only as an argument (`grep -rn "rm -rf x"`,
  `echo rm`, a commit message) or inside a here-document body for a non-shell command
  does not arm the guard. A quoted or backslashed command word still counts (`"rm" x`,
  `\rm x`, `rm.exe`, `/usr/bin/rm`). Paths with trailing dots or spaces are judged as the
  file Windows opens (`x.txt.` is `x.txt`). `mv` judges every source, and an existing
  destination file that would be overwritten (also with `-t`/`--target-directory`).
- In `<TEMP>/claude`, only what is strictly below THIS session's
  `<project>/<session>/scratchpad/` is scratch. The scratchpad directory itself, task
  output next to it and other sessions' scratchpads are not.
- The inline override is honoured only as a leading assignment of the one simple command
  it prefixes (`HARNESS_ALLOW_DESTRUCTIVE=1 rm x`, main thread only); a comment, an `echo`
  or an `export` does not count.
- `git clean`: global options are parsed (`-C`, `-c`, `--no-pager`, `-P`, `-p` …); an unknown
  one, `--git-dir`/`--work-tree` or a non-literal word blocks. Only
  `-n --dry-run -d -x -X -q -f/--force -e <pat>` and literal pathspecs are accepted; `-ff`,
  `-i` and anything else block. A dry run is allowed. A real clean is first dry-run by the
  guard (`git clean -n` with the same flags) and every path it would remove is judged; a
  file created between that dry run and the real clean is not seen. `git rm` is judged
  like `rm` in both tools (`--cached` and `-n` are allowed); a quoted pathspec glob blocks.
- PowerShell tool: Remove-Item/ri/rm/rmdir/rd/del/erase, Move-Item/mi/move/mv,
  Clear-Content/clc (also as `name.exe` or a full path, after `&` or `.`), `cmd /c …`,
  `[IO.File]::Delete` and `[IO.Directory]::Delete` with a literal first argument,
  `git clean` and `git rm`. Targets are positionals, `-Path`/`-LiteralPath`/`-Destination`
  values and comma lists (quoted elements are separate targets); `-WhatIf` allows.
  Pipeline input into a verb, `$variables` (including `$env:TEMP`), `(…)`
  sub-expressions, `Invoke-Expression`/`Start-Process`/nested shells, and a verb word used
  as an argument block. `Set-Location`/`cd` to a literal path is followed. It is not a
  PowerShell parser: aliases defined by the user, splatting and .NET calls other than the
  two above are not seen. The PowerShell payload shape (`tool_input.command`) is assumed
  to match Bash; `tests/live-hooks.sh` reports whether it was confirmed live.
- Backstop: the raw command is normalised (quotes, backslashes, carets, PowerShell
  backticks, line continuations, `$IFS`, `${…}` and `$NAME` removed; CRLF read as LF) and
  its delete verbs are counted. Every verb must be accounted for by the scan: judged as a
  real command with resolved targets, or recognised as data (an argument of a known
  non-executing command such as `grep`, `echo`, `printf`, `git commit -m`, `Select-String`,
  `Write-Output`; a comment; a here-document or here-string fed to a non-interpreter; an
  assignment value; a redirection target). Anything else is denied, so a verb that only
  appears as an argument of an unknown command (`strace "rm" f`, `gh … --title "rm x"` is
  allowed because `gh` is listed as non-executing) or of anything that runs its input
  (`… | sh`, `… | at`, `… | xargs`) blocks. A command word that is not a literal (`$x`,
  `"$x"`, `$(…)`, `` `…` ``, `$COMSPEC`) blocks whenever any delete verb is visible in the
  command. With no visible verb a dynamic command word (`$PYTHON script.py`) is allowed.
  The counted set in Bash is main's verbs plus a few unambiguous ones (rm, rmdir, unlink,
  shred, del, erase, rd, mv, ri, Remove-Item, `git … clean`); prose words such as "move",
  "rename" or "clean" alone are not counted there (they are in PowerShell).
- `-EncodedCommand` (and `-e`, `-ec`, `-enc` …) for `powershell`/`pwsh` is always denied;
  a PowerShell script file (`powershell -File x.ps1`, `.\x.ps1`) is not seen, like a Bash
  script file.
- If awk is missing or broken, the guard cannot tokenize and denies every command with a
  visible delete verb (fail closed). Only a missing jq, an unparseable payload or a
  missing harness-lib.sh still let commands through (documented above, T32j).
- Git state is read once per repository per call (file targets are looked up in that
  index without starting a process). Caps and hook timeout: see the size and onFailure
  notes below.
- Repositories inside `node_modules`: a `.git` directly in `node_modules/<pkg>` or
  `node_modules/@scope/<pkg>` blocks the delete; credential files inside `node_modules`
  are not looked for.
- Known limits of `destructive-guard` (final review):
  - A payload jq cannot parse (e.g. a lone `\ud800` surrogate escape in the command) is allowed (fail-open, as on main).
  - Not recognised as deleters: `rsync --delete` / `--del` / `--delete-after` / `--delete-before` / `--remove-sent-files`, `zip --move`, abbreviated long options such as `tar --remo`, `gio remove` / `gio move`, bare `rimraf`, `rclone move` / `moveto` / `sync`, `gsutil rsync -d`.
  - `man -H<program>` (program attached to the option) is not recognised as running a program.
  - A command of roughly 30–64 KB containing a delete verb can take 8–14 s to judge (denied after 20 s); over 64 KB with a verb it is denied without analysis. A verb with no visible spelling (e.g. `$'\x72m'`) counts as "no visible verb" at any size.
  - A clean tracked file spelled with `..` (`rm ../other/file`) is denied by design.
  - A guard registration written with a different path spelling (e.g. `C:/old/…`) is not recognised by the installer upgrade, so a second entry is added.
- Overwrite tools are NOT guarded: `cp` / `cp -f`, `install`, `ln -sf`, `dd of=`,
  `sed -i`, `perl -i`, `rsync` / `rsync --delete`, `truncate`, `curl -o`, `wget -O`, `tee`,
  `>` / `>>` redirection (also inside `cmd /c`), `cmd copy` / `xcopy` / `type nul >`,
  `Copy-Item -Force`, `Out-File`, `Set-Content` via `>`, `Clear-Item`,
  `[IO.File]::WriteAllText` / `Copy` / `Replace`, and deletes through other languages
  (`python -c "os.remove(…)"`, `node -e "fs.unlinkSync(…)"`), package scripts
  (`npm run …`, `make clean`) and decoded payloads with no visible verb
  (`echo cm0gZgo= | base64 -d | sh`, `echo 'f mr' | rev | sh`: the pipeline into `sh` is
  only denied when a verb is visible). Move-type deleters ARE judged on their sources:
  `tar --remove-files`, `zip -m`, `7z a -sdel`, `rsync --remove-source-files`,
  `robocopy /MOV /MOVE` (source) and `/MIR /PURGE` (destination), `trash`, `gio trash`,
  `shred -u`.
- "Inert" is per command and tight: a delete verb is data only as a plain operand of an
  allow-listed command (echo, printf, grep, rg, man, which, git log/commit …) whose
  instance has no option that runs a program (`rg --pre`, `fd -x/-X/--exec`, `man -P/-H`,
  `sort --compress-program`, `git grep -O`, `git rebase -x`, `gh alias`), no
  environment-assignment prefix holding a verb (any name: `GIT_EDITOR=`, `PAGER=`,
  `LESSOPEN=` …), and (for git) no `-c` / `--config-env` / `git config` value holding a verb.
  A standalone assignment holding a verb (`x="rm f"`) is data only while the variable is
  never used afterwards (`echo $x` is then denied too). Package managers: `npm`/`yarn`/
  `pnpm`/`bun` package-name subcommands (install, add, rm, update, ls …) are data; runners
  (`exec`, `x`, `dlx`, `run`, `start`, `npx`, `bunx`) are denied when a delete program
  (rm, rimraf, del-cli, shx, trash …) is among their words. `docker`/`podman rm`,
  `rmi`, `volume rm` … are not file deletes (allowed); `docker run/exec … rm` is denied.
  `aws s3 rm s3://…` / `gsutil rm gs://…` act on remote objects (allowed); local operands
  of their `mv`/`rm` are judged. PowerShell `Remove-Item Env:/Function:/Alias:/Variable:`
  is allowed (no files); registry and other drives stay unresolvable.
- A command word that is a glob or brace pattern able to name a judged command
  (`/bin/r?`, `r{m,}`, `/usr/bin/[r]m`) is denied.
- Size: a command over 64 KB with any visible delete verb is denied without analysis;
  more than 1,000 simple commands, more than 200 targets or 20 seconds of analysis is
  denied as too-many-targets. The guard decides by itself well inside its 60-second hook
  timeout.
- `"onFailure": "block"` (install.sh registers it with the guard and a 60 s timeout; a
  plain re-install adds both to an existing registration; `harness doctor` warns when
  they are missing) makes a crashed or timed-out guard block the call. Claude Code
  builds before 2.1.295 ignore the field and proceed on a hook timeout or crash. The
  guard itself only ever exits 0 (allow) or 2 (deny): an unexpected internal error is
  turned into 2 by an EXIT trap. This is inconsistent with what is guarded: an
  `mv` / `Move-Item` / `git mv` destination that would be overwritten and `Set-Content` are
  judged.
- The inline override is not agent-proof: the main thread can type the leading
  `HARNESS_ALLOW_DESTRUCTIVE=1` prefix itself. It is a tripwire for accidents.
- `git worktree remove --force`, `git worktree prune`, `git checkout -- .`,
  `git reset --hard`, `git restore` and `git stash drop` are not guarded, and neither is
  truncation by redirection (`: > file`).
- `ops-guard` recognises:
  - common global options (`git -C/-c`, `kubectl/helm -n/--context`);
  - wrappers with their option operands (`env -u X`, `sudo -u u`, `nice -n N`,
    `timeout [-k N] N`, `npx`, `xargs -n N`), also inside `( … )`;
  - quoted command words;
  - the string of `bash -c '…'`, `sh -c "…"`, `bash --norc -c '…'` and `bash -c $'…'`.

  It is not a shell parser: unusual option orders, `bash -c` strings that span lines or
  contain escaped quotes, and `eval` still evade it. `… | xargs harness` (subcommand from
  input) asks; other commands fed through xargs are judged by their literal words only.
- Writes to `~/.claude/harness/off`, `…/trust` (in any letter case) or `…/harness/state/…`
  through the Write/Edit/MultiEdit/NotebookEdit tools ask. This needs ops-guard registered
  with the wider matcher: `./install.sh` (plain or with hook flags) upgrades an existing
  registration, and `harness doctor` warns about an old one. Writes through any other
  mechanism (an MCP tool, a script) do not ask.
- Shell writes to the gate's own session state also do not ask. `echo 0 > …/state/<sid>/blocks.p1`
  or `cp x …/state/<sid>/verified` can reset the block budget or fake a pass. The off
  switch and the trust list are checked in Bash commands; the state directory is not,
  because reading `verify.last` there is routine.
- Edit-tool writes are matched by path suffix (`…/harness/off`, `…/harness/trust`), so a
  Write to a project's own `docs/harness/off.md` does not ask (`docs/harness/off` itself
  does). Shell commands are matched by substring, so `cat docs/harness/off.md` still asks.
  Any `cd` word in a command that runs `harness trust-verify`
  (even in a comment) asks.
- `ops-guard` precision rules, and what they let through:
  - `grep`/`rg`/`egrep`/`fgrep`/`awk`/`sed`: the first plain argument is the pattern or
    script and is not judged as a path (`grep -rn credentials src` is quiet); with `-e` or
    `--regexp` every plain argument is a file. File operands, `-f FILE` values and `cat`
    are still checked. An option that takes a value (`-A 3`, `-m 5`) before the pattern
    makes the value look like the pattern, which only ever skips a word that is not a secret path.
  - Deploy/release/publish/prod/production/migrate in script paths, npm/pnpm/yarn/bun
    scripts, make/just/task targets and `bash script` names match whole tokens (split at
    `- _ . : /`), so `reproduce`, `product-docs`, `publisher-test` are quiet while `build:prod`
    and `test-production-config` ask. `deploy`/`release` followed by notes, docs, check,
    dry, plan, test, lint … (`release-notes.sh`, `deploy-check`) does not count.
  - `clean`/`flush` ask only for database tasks: `db:drop|reset|flush|clean|purge`,
    `manage.py flush` (also `python manage.py flush`), `flyway clean`. `rake clean`,
    `rails assets:clean` are quiet; `manage.py sqlflush` only prints SQL and is quiet.
    `bundle exec rake db:drop` is not recognised (wrapper not understood).
  - Known gaps shared with `main` (not fixed): `py -3 manage.py flush`, `python -m django flush`,
    `poetry run` / `uv run` `manage.py`, `bundle exec rake db:drop`, `redis-cli FLUSHDB`,
    `dropdb`, `python deploy.py` / `node deploy.js` / `source deploy.sh` (only the script
    runner forms `./x.sh`, `bash x.sh`, make/just/task and npm/pnpm/yarn/bun are judged),
    `sort`/`nl`/`cut`/`diff`/`tar` on `.env`, and `grep x<.env` (redirection without a space).
  - Run-target names are also split at backslashes, camelCase and letter/digit boundaries
    (`deployProd.sh`, `deploy2.sh`, `C:\proj\deploy.sh`); `deployment`, `redeploy`,
    `predeploy`, `postdeploy` count as deploy. The notes/docs/check/plan/test/lint/dry
    exemption holds only when EVERY token after deploy/release is harmless
    (`deploy-notes-and-ship` still asks). `grep -nf .env`, `--file=.env`,
    `sed --expression=p .env` and `rg --files .env` are judged as credential reads.
  - A bare `env`/`printenv` always asks, including `env | grep X`: segments are judged
    without their pipeline neighbours.
- An existing ops-guard registration written in another path form (e.g.
  `~/.claude/hooks/ops-guard.sh` instead of the absolute path) is not recognised by the
  installer. The upgrade then adds a second entry, so ops-guard runs twice on Bash and Read.
- `harness untrust-verify` rewrites the trust file through a temp file and `mv`. A
  `trust-verify` running at the same moment can lose its line, and a symlinked trust file
  becomes a regular file.
- Outside git, a project's trust key is its physical path (`pwd -P`). Under an MSYS mount
  point (e.g. `%TEMP%` seen as `/tmp`) the same directory can yield two different keys
  depending on the path form used.
- "Read-only" agents (`scout`, `architect`, `oracle`, `verifier`) have no edit tool but do
  have a shell, so read-only is an instruction plus the guards, not an enforced boundary.
- Real protection for production comes from the agent not holding production credentials.
- All hooks fail open: without `jq` they do nothing. `harness doctor` reports this.

**State and recovery**
- `STATE.md` is written by the orchestrator because a rule tells it to. If it is never
  written, recovery falls back to what the journal knows for certain (files edited, last
  verification result) and the git checkpoint.
- The session-start checkpoint covers tracked files only. Files that were never added to git
  are not in it.
- Session state lives under `~/.claude/harness/state` and is pruned after 30 days.

**Codex**
- `harness codex-review` has run live for all four tiers, against codex-cli 0.162.1 on
  Windows:
  - `review` and `plan` on 2026-11-23, including a 73 KB prompt on stdin
    (`codex exec … -`) to gpt-6-luna (xhigh);
  - `security --yes` and `judgment --yes` (gpt-6-astra, high / xhigh) on 2026-11-24.

  The one-shot fallback retry also ran live on 2026-11-24. With a throwaway config naming a
  nonexistent primary model, the wrapper printed "was rejected; retrying once on
  gpt-6.1-sol" and the retry returned (exit 0). The quality of Codex reviews is not
  measured.
- The Codex-side install (`--with-codex-agents`) is a prose core only. None of the
  deterministic hooks run inside Codex CLI sessions.

**Self-improvement**
- The lesson ledger counts recurrences; deciding the right prevention is still a judgement
  made by the model. Harness-level changes are deliberately manual (branch, tests,
  approval).

**Measurement**
- The benchmark is six small tasks with a handful of trials. It can show large differences
  and catch regressions; it cannot resolve small ones. See BENCHMARK.md for exactly what
  was and was not measured.
- Not measured at all: long multi-hour tasks, real UI work in a browser, multi-agent
  parallel work, recovery across genuinely interrupted sessions, and the quality of Codex
  reviews (every tier has run live, but no review was scored).

**Platform**
- Developed on Linux. On Windows 11 (Git Bash) the unit suite passes (186 passed, 0 failed, 2 skipped: T10 needs
  symlinks, T14 needs enforced `chmod 000` — platform capabilities, not defects). The suite
  has not been re-run on Linux after the third fix round.
- `LIVE_COPY_CREDENTIALS=1 bash tests/live-hooks.sh` ran on Windows Git Bash with the haiku
  model on 2026-11-24: "LIVE RESULTS: 7 passed, 0 failed". That run used the round-2 code;
  it was repeated on the final round-3 code with the same result. Both went through `h_run_bounded`.
- Never exercised live:
  - an ops-guard ask on the Write/Edit tools;
  - the `harness untrust-verify` ask;
  - `bench/run.sh` under `h_run_bounded`.
- macOS (bash 3.2, BSD tools) has never been run. Its known portability hazards (negative
  `head` counts, `sed` newline replacement, missing `timeout`) are covered only by a static
  lint test.
- This repo's own `CONTEXT.md` contains historical facts that are now stale (model IDs and
  availability notes from mid-2026). They were left as the operator's record and flagged
  rather than rewritten.

## Future opportunities, in rough priority order

1. **Grow the benchmark from real failures.** Every time the operator catches a defect,
   add it as a task with a hidden check. Twenty to fifty tasks is where pass-rate
   differences become trustworthy.
2. **Port the stop-gate and journal to Codex CLI hooks**, so both tools enforce the same
   definition of done.
3. **Machine-checkable `INTERFACES.md`** for the audit pre-live gate (stale or never-fired
   links fail automatically).
4. **Scheduled maintenance** of project verify recipes (run, report drift) once a
   scheduler is in use.
5. **Per-skill A/B evaluation** so a skill edit must beat the previous version on the
   benchmark before it ships.
6. **Scope guards by agent type** (block shell writes from read-only agents) once the
   `agent_type` payload field is confirmed reliable across Claude Code versions.
7. **A browser verification helper** (thin Playwright wrapper producing screenshots at set
   sizes) for projects that lack one.
8. **Verdicts bound to `git patch-id`** if and when agents are trusted to merge their own
   work.
