# ADR 0016: a spawn broker and a persistent suite host for the console-flash class

Status: accepted as DIRECTION (owner, 2026-12-17); implementation is staged, wave by wave.
Supersedes nothing. Related: the console-flash subsystem (`ps/bin/console-flash-catcher.ps1`,
`ps/bin/console-flash-record.ps1`, `ps/tests/test-start-process-hidden.ps1`, the guard's
`startproc-hide` rule) and the tasks `codai-console-flash-{catcher,report,sync}` +
`codai-console-spawn-scan`.

## Context (all numbers measured 2026-12-16/17 on this machine)

A console window that appears and steals focus is created when a console-subsystem process is started
from a context that has no console to inherit (ShellExecute from a GUI/agent parent). Four layers
exist today: the guard refuses the pattern in agent TOOL commands, a static lint refuses it in
agentq's own tree (and codai has its own equivalent), and the catcher hides any window that still
appears (in ~20-340 ms since the v3.2/v3.3 fast table; the earlier CIM snapshot cost 725 ms and sat in
front of the hide). The remaining cost is architectural: the machine spawns THOUSANDS of short-lived
`pwsh` processes a day (suites, hooks, git helpers), and every spawn is an opportunity for the class,
plus ~0.3-1 s of PowerShell startup+parse each (a suite child re-parses agentq.ps1 + agentq-v2.ps1,
~280 KB, every time).

## Decision

Two reuse-the-service designs are agreed as the direction. They are INDEPENDENT and land in waves;
neither is a prerequisite for the shipped layers.

### B. Spawn broker (`spawnd`)

A long-lived hidden-console service (same proven shape as the resident hook client: `hookc.exe` over
a named pipe, which cut hook cost 3.55x). Callers send a request {exe, args, cwd, env?, mode} and the
broker CreateProcess's the child FROM ITS OWN HIDDEN CONSOLE without CREATE_NEW_CONSOLE, so every
child attaches to a hidden console: windowless by construction, regardless of flags in the calling
script. `mode` covers the two real cases: `inherit` (the default) and `newHidden` (still no window).
Opt-out stays explicit: the approval mint keeps its deliberate visible console (title convention
`Codwen approval`, exempted by the catcher).

Ripple to size before migrating anything: parent chains change (the catcher's attribution, agentq's
wedge detection, guards that read ancestry), job-object inheritance, per-call cwd/env, and the
`-Wait`/exit-code contract. Staged plan:

1. prototype + tests on the measured failure case (a spawn from a console-less parent);
2. inventory which call sites require their OWN console (rare: interactive mints, nested WT);
3. migrate the top churn sites (agentq `run` children, run-all suite children, job-start);
4. accept criteria: zero window events in the catcher log across a full land pre-gate.

### C. Persistent suite host

The land pre-gate spawns ~73 `pwsh` processes per run (one per suite, `-Parallel 4`), each paying the
parse cost above. A persistent host: one pwsh per pool worker, each suite executed in a CHILD RUNSPACE
(function/dot-source state is per-runspace; cwd and env saved/restored around the run; stdout/stderr
captured per suite as run-all does today with files). A crash in a suite that takes the host down is
handled like today's spawn failure: mark that suite crashed, restart the host, continue the wave.
Suites that deliberately spawn children (process/fixture tests) are unaffected - they spawn the same
way they do now.

Benefits: fewer processes (73 -> ~4 per gate), the parse cost paid once per host, and a window
surface that shrinks with the process count. Risks: process-wide env leakage (save/restore is
mandatory), a wedged runspace vs a wedged process (needs a per-suite timeout like today's), and the
host itself becoming a single point of failure (restart wrapper required).
Accept criteria: identical suite verdicts on a frozen tree; gate wall-time strictly lower; the
`-Parallel` semantics preserved (no suite starts before its lane allows).

## Out of scope

Replacing `Start-Process` inside the scripts themselves: the guard + lints already enforce the hidden
forms, and the catcher is the machine-wide backstop. Background jobs (`job-start.ps1`) already run
hidden and are the sanctioned way to run detached work.

## Wave results (measured 2026-12-17)

### B1 - spawn broker prototype, live

`ps/bin/spawn-broker.ps1`, `ps/bin/spawn-broker-client.ps1`, `ps/tests/test-spawn-broker.ps1` - test
ALL PASS (4/4) on the measured failure case, with the catcher PAUSED so nothing can be blamed on
hiding:

- CASE A (control): a raw `Start-Process pwsh` out of a hidden-console pwsh opens a NEW VISIBLE
  window (title `broker-test-raw-child` seen on screen; the probe that pinned the timing saw the
  window at 400 ms and its title at ~2 s);
- CASE B: the SAME spawn through the broker opens NO titled console window in a 10 s observation
  window (the child inherits the broker's hidden console);
- CASE C: the broker forwards the exit code (`cmd /d /c exit 7` - 7) and answers `ping`.

One trap is recorded here because it is the class this whole ADR fights: the first version of the
test built its VBScript launcher with single (undoubled) inner quotes, so wscript failed to PARSE
the file and CASE B "passed" VACUOUSLY - a broken control is worse than a failing one. The doubled
quoting (`.Replace('"', '""')`) is in the test, and the test asserts the control first.

### C1 - suite host prototype, live

`ps/bin/suite-host.ps1` + `ps/tests/test-suite-host.ps1` - ALL PASS (14 checks). Proven on fixtures:
one child runspace per suite inside one process; `Write-Host` AND pipe output captured per suite;
process env + cwd saved and restored around every suite (measured: both leak process-wide); a
per-suite timeout (BeginInvoke + Stop); the host survives throw, timeout, refusal and parse error
and reports a record for each; a mutation run that drops the restore step makes the in-process
env/cwd checker FAIL, so the assertion is not vacuous.

The number that defines wave 2 - the inventory of today's suites:

```text
suite inventory: dir=ps/tests suites=137 hostable=0 refused=137
```

EVERY suite in `ps/tests` ends in a top-level `exit`. A hosted runspace does NOT expose the exit
code: measured, `exit 5` leaves `PSHost.SetShouldExit` uncalled, the state reads Completed and no
stream carries the code - a verdict read from a hosted `exit` would be a guess. The host therefore
REFUSES those suites fail-closed (they keep running through today's spawn path), and wave 2 needs a
verdict-contract change: each suite prints a final machine-readable line (`SUITE-RESULT: PASS|FAIL`)
that the host reads, while `exit N` stays for the process path.
