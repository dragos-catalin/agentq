# ADR 0026: a dead job names its cause - a job killed with its agent host reads "re-run it", not a bare `dead`

Status: accepted (coordinator 56d6cfca, 2026-12-26: "Proposal A (dead-job classification host-reboot / host-exit /
inferred / unknown, state stays 'dead', red-first): GO for the batch after batch 3's install. B stays rejected.").
Builds on the job registry (`ps/bin/agentq-jobs-lib.ps1`, job-start / jobs / wait-job / agentq-sync) and on the
"jobs finished recently" notice (2026-12-17, ADR 0009's read-only status contract).

## Context

`job-start.ps1` launches a long command as a registered background job. A job is `dead` when its runner pid is gone
and its log has no `EXIT=` line. That one word covered four different events:

- the job was killed **with its agent host**;
- the machine **rebooted**;
- the runner **crashed** or ran out of memory;
- someone **stopped** it by hand.

Only the first two say nothing about the work. Measured on 2026-12-26:

- **Every tool-call shell of the Copilot app runs in its own Windows job object** with
  `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` (LimitFlags 0x2000), and breakaway is not allowed. The job object holds exactly
  that shell and its conhost (QueryInformationJobObject, JobObjectBasicProcessIdList).
- **A job-start runner stays in that job object.** job-start launches it with ShellExecute + Hidden: that gives it its
  own console and no inherited handles, but not a way out of a job object. Running runners (20261226-060950-b578,
  20261226-062359-3552) were `IsProcessInJob = True` after the shells that launched them had exited, so the job handle
  is held by the session's `copilot.exe`.
- **A job therefore dies whenever its session's agent process exits.** That happens at an app restart and also when the
  app shuts down a single session.
- **The 05:58Z app restart killed two KI-36 jobs** (20261226-055831-59a7 and -055832-baf5). Their logs stop at
  05:58:33Z and 05:59:37Z, and the machine had not rebooted (LastBootUpTime 2026-12-18).
- **Both read as a plain `dead`**, with `endedAt` 06:09:54Z, the time a reaper judged them.
- **The agents had to rediscover why.** The `agentq status` notice ("jobs: N finished") listed only `done|failed|killed`,
  so a dead job never reached the agent that started it.

## Decision

1. **job-start records the evidence** in the registry row:
   - `hostPid` + `hostStart`: the nearest ANCESTOR whose image is an agent host. The list is agentq.ps1's
     `AgentHostNames`; test-jobs pins that the two copies are equal. For the app this is the session's `copilot.exe`.
   - `hostName`.
   - `jobScope`: `kill-on-close` / `job` / `none` / `unknown`, from IsProcessInJob + QueryInformationJobObject on
     job-start's own process, whose job object the runner inherits.
   - `bootAt`.

2. **`Get-JobDeathCause` names the cause** of a runner that is gone without an EXIT line:
   - `host-reboot` - the machine booted after the job started.
   - `host-exit` - the recorded host (pid + start time) is gone. The evidence names the host, a newer instance of the
     same image when one exists ("the app or the session restarted"), and the kill-on-close job object.
   - `host-exit-inferred` - an older record with no host fields, where every live agent host started after the job's
     last output.
   - `unknown` - anything else, including a dead runner whose host is still alive ("a crash, OOM or a manual kill").

3. **The state stays `dead`.** The hub's push schema accepts exactly six states, and a seventh rejected the whole push on
   2026-11-24/25 (see Get-JobView). The cause travels in new optional fields (`deadCause`, `deadEvidence`) that are not
   mirrored to the hub.

4. **Readers show the cause; reapers store it once.**
   - `jobs list` shows `DEAD[host-exit]`.
   - `jobs show` and `wait-job` print `cause: ... - not a verdict on the work: re-run it` for a host cause.
   - The status notice now lists STORED `dead` rows too, with the cause. It stays read-only and stateless.
   - Reapers (agentq-sync, `jobs reap`, `jobs orphans -Kill`) store the cause and write ONE `job-dead` journal line
     (`ts` ISO-8601 UTC). They act only on a `running`/`starting` row, so a job is journalled once.
   - A computed view never re-judges a stored `dead` row; it shows the cause its reaper stored.

5. **A reaped runner whose log HAS the EXIT line finished.** The reaper stores `done`/`failed` with that code instead of
   `dead`: only the runner's last registry write was lost. Before this change it stored `dead`, a false death.

6. **Rejected: making jobs survive their host.** A launcher outside the session's job object (a scheduled task, WMI)
   would let a job outlive an app restart, but kill-on-close without breakaway is the app's chosen cleanup policy, and
   escaping it would be a bypass of host containment. Work that must survive a restart lives in the cloud with its own
   max-run and self-delete.

## Consequences

- An agent that comes back after a restart reads "killed with its agent host ... re-run it" at its next status call,
  instead of re-diagnosing a bare `dead`.
- job-start pays one Add-Type (the job-object probe) per job. A failure reads `unknown`, never an error.
- An older registry row has no host fields. Its cause is inferred only when every live agent host is newer than its last
  output; otherwise it is `unknown`. Inferred causes are never presented as certain.
- Tests: test-jobs.ps1 (15 new checks, red on the batch-3 tools) and test-jobs-since.ps1 (2 new checks, red on the
  batch-3 library).
