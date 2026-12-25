# agentq - rules for agents working in THIS repository

Machine-wide coordinator for concurrent coding agents: FIFO tickets per resource, leased worktree slots,
land, cloud execution, bounded background jobs, SLO accounting. One clone, many agents, one queue.

## Source of truth

- `ps/**` IS agentq. `ps/bin/agentq.ps1` (CLI, queue, doctor) dot-sources `ps/bin/agentq-v2.ps1` (leases,
  slots, land, recover); `ps/hooks/*` are the PreToolUse guards; `ps/tests/*` the suites.
- Installed to `C:\Users\vladu\.copilot\` by `pwsh -NoProfile -File ps/install.ps1 [-Suites <names>]`.
  NEVER hand-edit the installed copies - they are artefacts; `ps/install.ps1 -Check` reports drift.
  `ps/install.ps1` runs the suites against this checkout first and REFUSES to install on red.
  It also REFUSES (exit 4, nothing written) when its config merge would drop or change an EXISTING live key of
  `agentq-config.json` (ADR 0025): a live value can be a deliberate mitigation. `-Check` lists each such key; accept
  only the ones you mean, by exact path: `-AcceptConfigChange gateSuites.agentq,landHookToolchainPaths.codai`.
- Docs: `README.md` (CLI surface + exit codes), `docs/agent-contract.md`, `docs/adr/0014-scheduler-bottlenecks.md`
  (fair share, commit/push split), `docs/adr/0010-git-autosync-architecture.md`,
  `docs/ops/repo-readiness-*.md`. Write an ADR for any architectural decision.

## Tests and the green record

- `pwsh -NoProfile -File ps/tests/run-all.ps1 -Parallel 8` runs every suite, 8 at a time. Exit 0 only if all pass.
  The list is the `$suites` table at the top of that file. A suite whose file is missing is a SKIP, not a failure
  (ADR 0009).
  - Under `-Parallel` the serial-only suites (`$serialOnly`) run FIRST, alone and one after another. The pool
    then starts longest-first, by `~/.codai/coord/suite-seconds.json` (ADR 0019 D2).
  - Serial (`-Parallel 1`, the default) took 1 h 43 min to 2 h 49 min on 2026-12-24 under 10+ peer agents.
  - The 2026-11 advice to run serially came from a run of 4 that stalled at 36 of 48 suites. Since then the
    load-sensitive checks have been made causal, and a suite that needs the whole machine is serial-only.
- `-Only a,b`, `-Skip a,b` (ONE comma-separated value), `-List`, `-LogDir <dir>`, `-TimeoutMin n`, `-Parallel n`.
- A full pass writes `.copilot-tmp/last-green.json` ONLY if the hash of `ps/**` is identical at the start AND the
  end of the run. So FREEZE `ps/**` while one runs: a single edit invalidates the record and the whole run.
  That freeze is what makes the next install cost 2 s instead of 95 min.
- **The gate cache (ADR 0019).** A FULL green pass on a clean tree also records a GATE VERDICT, keyed by the whole
  repo at HEAD: every tracked file's blob id minus `gateCacheExclude.agentq` (only `.agentq/**`, the tracker mirror),
  plus that exclusion list and the pwsh/node versions. A dirty or untracked file outside the exclusions means no
  record and no lookup.
  - The land's pre-gate, its second round when main moved, and its in-queue gate then pass from that record in
    seconds ("PASS from the gate cache").
  - So: commit, full run, land. Only `run-all.ps1` records, and only for every suite or the repo's whole gate list
    (`-RepoSuites`): `-Only`, `-Skip` and `AGENTQ_TEST_SKIP` never record. `gate.ps1` only reads.
  - Every record and every hit is a journal line (`gate-cache-record`, `gate-cache-hit`), written before it takes
    effect. `AGENTQ_GATE_NO_CACHE=1` forces a real gate run.
- `-LastGreen` prints the recorded run, both hashes and MATCH/MISMATCH - check it before trusting an install.
- Never relax an assertion to make a suite pass. Two suites were red on 2026-11-21 only because they asserted
  wall-clock seconds on a machine running 20+ peer agents (40.4 s and 9.5 s of pwsh startup): the fix was to make
  the evidence CAUSAL (a journal gap) or CALIBRATED on the startup measured in the same environment - never to
  widen the bound. A guard or a test that fails open is worse than none.

## The one invariant that has already cost real work

**A guard that fails OPEN is worse than no guard.** PowerShell's collection-filtering operators make this easy to
get wrong, and it discarded another agent's uncommitted work exactly once (2026-11-18):

- `@() -notmatch 'x'` filters the collection and yields an **empty array**, which is **falsy** in `if`.
  So `if ($remote -notmatch $sha) { abort }` does NOT abort when `$remote` is empty - it continues.
- `-match` / `-notmatch` against an array **filter** it; they never return a boolean. `$null -notmatch 'x'` is falsy too.

Write every guard as `if (-not $x)`, `if ($x.Count -eq 0)`, `if (-not ($x | Select-Object -First 1))`, or
`if (@($x | Where-Object { $_ -eq $want }).Count -eq 0)`.

Before deleting or moving ANY ref, verify by reading it back (`git ls-remote` for a push, `git rev-parse <ref>:<path>`
against `git hash-object <file>` for a local ref). A failed read must REFUSE the action, never skip the check.

## Commits

- Stage explicit paths only; never `git add -A` / `git add .` / `git commit -a` - other agents' uncommitted work is
  in the tree. Commit through `agentq commit -Paths a,b` (pathspec-only add + commit + push, journal + trailers).
- ADR 0014 D1: the index phase holds `commit:<repo>` (capacity 1 - the index is shared state) and releases it the
  moment HEAD moves; the pre-push gates run in the push phase under `push:<repo>` (capacity 2). A commit must not
  queue behind someone else's lint/typecheck. Measured the same day: 10 s -> under 3.5 s of queue wait.
  `agentq commit -NoPush` stops after the index phase.
- A rejected push fails at once (never a silent retry loop); the commit stays local - fix, then push again.

## Slots, leases, recovery

- Worktrees are fixed leased slots (`E:\gh\.wt\<repo>\task-N`): `agentq lease -Purpose x [-Branch b]`, then
  `agentq unlease -Repo <slot> -LeaseId <id>` when done. Raw `git worktree add/remove` is blocked by the guards.
- Taking over a slot that still holds another session's unsaved work backs it up to
  `refs/backup/wt/<repo>/<slot>/<ts>` BEFORE the reset, journals it, notifies the previous holder and prints it.
  Nothing is discarded - if that line ever stops appearing before a reset, stop and report it.
- `agentq recover -Repo <r> [-Slot s]` lists those backups; `agentq recover -Repo <r> -Ref <ref|sha|slot/stamp>
-To "<path of YOUR slot>" -Apply` restores one (dry run without `-Apply`). It refuses the shared clone and any
  slot leased by another session - `agentq lease -Purpose recover` first, review with `git status` after.

## Resources and exit codes

- Resources: `build:<repo>`, `build:machine` (cap 2, needs free RAM/commit), `install:<repo>`, `commit:<repo>`,
  `push:<repo>`, `deploy:<repo>:<target>`, `cloud:<ws>`, `slot:<repo>:<slot>`, `land:<repo>`.
- Exit: 0 ok, 2 bad usage, 3 busy/refused (queue, freeze, saturation), 4 cloud unavailable or superseded,
  5 conflict, 6-10 verb-specific (README.md). Never bypass a frozen resource - clear it with
  `agentq mark -State clear -Reason '...'`.
- Cloud: `agentq run -Resource build -Where cloud -Ws <ws> -Repo <slot> -- <cmd>` (only committed files reach the
  VM). Local builds go through `run-build.ps1`. Long commands: `job-start.ps1` with `-ExpectedMin`, then
  `wait-job.ps1` (<= 10 min, DONE/STALLED/TIMEOUT) only when everything else depends on it.
- `agentq help` / `agentq help <verb>` is the index of all verbs; `agentq note -Message '...'` leaves a handoff or
  a freeze other agents must see.

## git-autosync - the only writer of a shared clone's branch

Full rationale: `docs/adr/0010-git-autosync-architecture.md`. In short: it skips a repo with an operation in flight
(`index.lock`, `MERGE_HEAD`, rebase, detached HEAD, no upstream, a held `commit:<repo>` ticket); it never drops a
real unpushed commit (replay / hold / refuse-with-a-reason, drop only as a verified twin or a byte-identical
`-Superseded` commit); a dirty path is resolved, never discarded (already-upstream -> staged; whitespace-only ->
superseded with the blob kept; clean 3-way -> merged uncommitted; otherwise parked ONLY when idle >= `-ParkIdleHours`
and no live session touched it < 30 min, else HOLD naming the files); it backs up to `refs/backup/shared-clone/<repo>-<ts>`

- a bundle and verifies the push with `ls-remote` BEFORE moving anything; the move is `git read-tree -m -u HEAD <target>`
- `update-ref`, and the old tip goes to `refs/backup/autosync/<branch>`.

**Never reintroduce a long-lived loop.** The `git-autosync` task runs ONE PASS PER TICK (2-minute repetition trigger,
`MultipleInstances IgnoreNew`, `ExecutionTimeLimit 30 min`, `StartWhenAvailable`). A `-Loop` keeps the copy of the
script it loaded at start, so an edit made mid-life is silently ignored: on 2026-11-18 the per-repo status snapshot
landed while a loop was running and for 20 h it kept syncing but never wrote a status, which read as 'the daemon is
dead'. `-InstallLoop` restores the old model deliberately; `-Install` stops whatever model is live first.

## Verify with the tools, do not read the log

- `git-autosync.ps1 -Doctor` - one command: task installed and repeating, last result, snapshot freshness, ghost
  keys, long-lived loops, and that the newest `refs/backup/*` still resolve. Exit 3 on any FAIL.
- `git-autosync.ps1 -Status` - per-repo verdict of the last pass, its age, FRESH/STALE.
- `git-autosync.ps1 -Explain <repo>` - why that repo is refused or would move; moves nothing.
- The log holds only actions and refusals, never the steady "in sync" state, so a repo's last log line is whatever
  happened days ago. Never read a repo's state from its last log line.

## Invoking a tool with an array parameter

`pwsh -File s.ps1 -Repo a,b` STRINGIFIES the array and binds the extra elements positionally. Use
`pwsh -NoProfile -Command "& '<script>' -Repo @('a','b')"` in tests and shells. The same trap applies to every
agentq verb that takes a list (`-Paths`, `-Scope`, `-Only`, `-Skip`): one comma-separated value, never two words.

## A skip that reaches `run-all` does NOT reach the land gate (2026-12-02)

`run-all.ps1` honours `-Skip` and `env AGENTQ_TEST_SKIP` when you call it DIRECTLY, but the `agentq land`
PRE-GATE does not see that env: the chain is `agentq land` -> `Invoke-GateRun` -> `agentq run -Resource
verify:<repo>` -> `run-build.ps1` -> `gate.ps1 -LocalOnly` -> `run-all.ps1 -RepoSuites`, and the skip
mechanism the gate ends up using is the CONFIG, not the env. Ten land attempts were spent on this before it
was measured (2026-12-02): the gate ran `agentq v3` with `AGENTQ_TEST_SKIP` set and no `SKIP` line appeared.

To narrow the suites the LAND gate runs, point `AGENTQ_CONFIG` at a **reduced copy** of
`ps/bin/agentq-config.json`. The `-RepoSuites` arm resolves `gateSuites.<repo>` from `AGENTQ_CONFIG` when it
is set, so an omitted suite is never in the list and cannot run (no `SKIP` line - it is simply absent):

    $cfg = Get-Content ps/bin/agentq-config.json -Raw | ConvertFrom-Json
    $cfg.gateSuites.agentq = @($cfg.gateSuites.agentq | Where-Object { $_ -notin @('args','land flakes') })
    $cfg | ConvertTo-Json -Depth 30 | Set-Content E:\gh\.scratch\agentq-skip.json -Encoding utf8
    $env:AGENTQ_CONFIG = 'E:\gh\.scratch\agentq-skip.json'   # then: agentq land -Branch <b> -Onto main

A skip is a TEMPORARY measure for a red suite caused by MACHINE LOAD, never a substitute for a fix, and the
reduced config is a scratch file that is never committed - `main` keeps the full list.

- `AGENTQ_TEST_SKIP` DOES work when YOU run `run-all.ps1` (`SKIP <name> (AGENTQ_TEST_SKIP)`); only the land
  path drops it. Prove the mechanism with a one-suite run before blaming the suite.
- `-List` ignores both skip mechanisms: it prints the RESOLVED names, so it cannot tell you whether a skip
  applies (a skipped suite still appears).
- The gate's own line `full list - <reason>` is about its SELECTION narrowing, not `gateSuites`; it does not
  mean your `AGENTQ_CONFIG` was ignored (the log right below it still runs `run-all.ps1 -RepoSuites`).

## The journal `ts` is ISO-8601 UTC, always (2026-11-29)

One append-only journal (`~/.codai/coord/journal.jsonl`) is written by several tools (agentq itself, the guard
hook, `git-autosync`, `shared-clone-janitor`, `agentq-cloud`, `agentq-sync`). `ts` is the EVENT time and MUST be
ISO-8601 UTC - every reader compares it as a string/date, so ONE non-ISO value used to take whole verbs down: the
janitor wrote its stash stamp (`20261123-045110`) as `ts`, `ParseUtc` threw inside `Read-Journal`'s `$since`
filter, and `status`/`bump` failed fleet-wide.

- `ts` = event time (ISO). A stash stamp, a job id or any other value belongs in its OWN field (`stamp`), never in `ts`.
- Writers reject a caller-supplied non-ISO `ts` (it is moved to `stamp`). Do not remove that guard.
- `ParseUtc` is TOLERANT (a bad value reads as the unknown/old sentinel, it never throws). Journal readers use
  `ParseUtcOrNull` and SKIP an unparseable timestamp, counting it so `status`/`since` say how many they dropped.
- `agentq journal-fsck [-Json]` scans every line and exits 1 on a malformed `ts`. The `journal ts` suite (in
  `gateSuites.agentq`) pins the reader guard, the writer guard and the field rename.
