# Background jobs: keep working, wait only when blocked

Agents stalled for hours on background work: a sync terminal "moved to background", a polling loop
in a shared terminal, a `run-build` child hung at `Terminate batch job (Y/N)?` after a foreign Ctrl+C,
a waiter regex (`^RB_EXIT`) that never matched. These tools replace all of that.

Rule: launch long work as a registered job, **keep working on independent items**, and wait only when
everything left depends on the job: one bounded `wait-job` (default bound 10 min, hard cap 30, stall
detection). Past 2× the estimate or 5 min of silent log, the job is SUSPECT: investigate, do not wait
longer.

## Waiting is the LAST resort (2026-12-17)

The habit worth fixing, measured: an agent calls `wait-job` while it still has work it could do, and
burns minutes of wall-clock idling on a job that needs none of its attention. The order of operations:

1. `job-start` → note the id/log, then KEEP WORKING. Never wait right after starting; the job runs
   hidden, in its own console, whether or not anybody is looking at it.
2. While ANY independent item exists (open todo, ripple surface, docs, tests, reviewing your diff),
   do it. A running job is not a reason to idle.
3. Progress checks, cheapest first: `jobs.ps1 list` (instant, read-only) → `agentq status` (which
   lists the jobs that FINISHED since your last check) → only then `wait-job`.
4. `wait-job` is legitimate only when (a) nothing else is left to do this turn, (b) the verdict
   blocks the next step, and (c) you can name the job. If (a) or (b) fails, do not call it.
5. A SHORT bound is a check (`-MaxMin 2`); exit 3 ("still running") or exit 2 ("STALLED", with
   diagnostics) means GO DO SOMETHING ELSE, not "call again now". Raise the bound only when the wait
   is genuinely all that is left.

The MCP `job_wait` tool applies the same rule: its `maxMin` defaults to 2 minutes, and `job_list` is
the check to call while you still have work.

## Usage

```powershell
$b = "$env:USERPROFILE\.copilot\bin"

# start (hidden own console, stdin = empty file, log <cwd>\.copilot-tmp\jobs\<id>.log, ends with EXIT=<n> + DONE)
pwsh -NoProfile -File "$b\job-start.ps1" -Label 'web typecheck' -Command 'pnpm --filter web typecheck' -Cwd E:\gh\codai -ExpectedMin 8
pwsh -NoProfile -File "$b\job-start.ps1" -Label gate -File .copilot-tmp\gate.ps1 -ExpectedMin 20 arg1 'arg two'

# bounded wait (exit 0 DONE, 1 FAILED, 2 STALLED + diagnostics, 3 TIMEOUT = still running)
pwsh -NoProfile -File "$b\wait-job.ps1" -JobId <id>
pwsh -NoProfile -File "$b\wait-job.ps1"                     # no id: auto-binds the CURRENT job
pwsh -NoProfile -File "$b\wait-job.ps1" -JobIds a,b [-All]  # a fan-out: the FIRST finished (or every one)
pwsh -NoProfile -File "$b\wait-job.ps1" -Log <path> -Placement 'cloud:<ws>'   # a cloud-placed run: silence is not a stall
pwsh -NoProfile -File "$b\wait-job.ps1" -Log <path> -Done 'RB_EXIT=|DONE|EXIT=' -Fail 'Traceback|BUILD FAILED' [-Pid <n>] [-MaxMin 10] [-StallMin 5] [-EveryS 15]
pwsh -NoProfile -File "$b\wait-job.ps1" -Pid <n>

# registry
pwsh -NoProfile -File "$b\jobs.ps1" list [-All] [-Json]
pwsh -NoProfile -File "$b\jobs.ps1" show <id> [-Tail 30]
pwsh -NoProfile -File "$b\jobs.ps1" kill <id>
pwsh -NoProfile -File "$b\jobs.ps1" prune [-Days 7]
pwsh -NoProfile -File "$b\jobs.ps1" orphans [-Kill]
```

- `-Done` / `-Fail` are pipe-separated **literal** substrings (ordinal). `^RB_EXIT` matches the text
  `^RB_EXIT`; it is not a regex. A line `EXIT=<n>` / `RB_EXIT=<n>` with n ≠ 0 means FAILED.
- `wait-job` is **event-driven** (2026-12-16): it returns within ~0.25 s of the job ending — the
  runner process exiting, its registry row being rewritten, or the log growing — instead of on the
  next `-EveryS` tick, so the remaining bound is never burned after the work is over. `-EveryS`
  (default 15 s) stays the fallback cadence and the floor for the progress line, which is throttled
  to it (a chatty job cannot flood the wait's output).
- **A cloud-placed run is never STALLED.** When the placement is `cloud:<ws>` (an explicit `-Placement`,
  or the job record's own `placement`), the run's real work is on a VM and its LOCAL log is silent by
  construction, so silence is not a stall. `wait-job` says so explicitly (`cloud — NOT local: …`,
  with the workspace heartbeat `state` from `agentq-cloud.ps1 -Status -Json`) and keeps waiting to the
  bound. A local run's silence is unchanged (still STALLED/exit 2).
- **No `-JobId` auto-binds the CURRENT job**: the newest running job whose `cwd` is the caller's, or the
  single running one; with several candidates and no cwd match it prints the list and exits 2 (it never
  guesses). The notice line `[auto] bound to job <id> …` says which one it took.
- `-JobIds a,b [-All]` is one wait for a fan-out: it returns when the FIRST of them reaches a terminal
  state, or when every one has with `-All`; no per-job stall probe in this mode. It takes the same bound
  as a single wait (`-MaxSec` when given, else `-MaxMin`), and a member whose runner process is gone is
  terminal: its final registry state, else the `EXIT=` line in its log, else `dead` (not clean).
- **Every verdict appends a line to `<coord>/jobs/wake.jsonl`** (`wokeAfterMs` = how long after the
  job's own end the verdict landed) — `sat-report.ps1` aggregates it, so a regression cannot return
  unnoticed.
- `-MaxMin` is capped at 30. STALLED prints the last 30 log lines, the pid's process tree with CPU
  seconds and working set, flags `Terminate batch job (Y/N)`, and shows `agentq status -All` when the
  log mentions a queue.
- `jobs list` states: `running`, `suspect` (runtime > 2× expected, or log silent > 5 min), `done`,
  `failed`, `killed`, `dead` (pid gone or recycled, no EXIT marker).
- `jobs orphans` reports pwsh/node/cmd processes running `.copilot-tmp` scripts, run-build or agentq
  with no live VS Code / copilot ancestor (scheduled-task children are excluded), plus DEAD and
  ownerless registry jobs. It never kills without `-Kill`.

## The cloud prewarm hint

`jobs list` and `wait-job` are where an agent looks at cloud work just before submitting more, so both
print one line when the repo's cloud workspace is SUSPENDED:

```text
note: ws-vitals-win (where vitals runs in the cloud) is SUSPENDED - the next cloud job pays ~41 s
      to resume it. Warm it now: agentq prewarm -Ws vitals-win
```

- Silent while the workspace is RUNNING, silent for a repo with no cloud workspace, and silent in
  `-Json` (which stays parseable, and does not even pay for the measurement).
- The hint itself pays nothing: it reads `<coord>\prewarm\vmstate-<ws>.json`, the record `agentq prewarm`
  writes from the state it just measured, so the two can never disagree about one machine. A record older
  than 30 minutes is ignored - an unknown state says nothing, and a fresh RUNNING record is what keeps
  the line quiet.
- It only ever prints. Warming is `agentq prewarm` (or the `codai-workspace-prewarm` scheduled task),
  never a side effect of listing jobs.

## Registry

`<AGENTQ_HOME or ~/.codai/coord>/jobs/<id>.json`:
`{id,label,command,file,args,cwd,repo,pid,pidStart(UTC ticks),log,expectedMin,startedAt,state,ownerPid,host,exitCode,endedAt}`.
`agentq-sync` mirrors it as `jobs: [{id,label,command(≤500),cwd,repo,host,pid,state,exitCode,expectedMin,startedAt,endedAt,lastOutputAt,log}]`
(computed state, last 7 days, no env values). A gateway that does not know `jobs` ignores the field.

## run-build

- `-TimeoutMin` default is 240 (was 25: a busy queue made it give up and lose its place).
- The build child runs hidden in its own console with stdin from an empty file, so a foreign Ctrl+C
  cannot reach it and no prompt can block it.
- `-WedgeMin` (default 10): build log silent this long → `<ticket>.wedged` beside the agentq ticket,
  shown as `WEDGED(<n>m)` in `agentq status`, cleared when output resumes.
