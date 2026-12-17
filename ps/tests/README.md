# PowerShell test suites

Each `test-*` file in this folder is one suite. `run-all.ps1` runs the suites against this checkout, not against an
installed copy. A suite runs only if it is in the table at the top of `run-all.ps1`.

## Run

```powershell
pwsh -NoProfile -File ps/tests/run-all.ps1                    # every suite, one after another
pwsh -NoProfile -File ps/tests/run-all.ps1 -List              # print the suite names
pwsh -NoProfile -File ps/tests/run-all.ps1 -Only 'args,slo'   # only these suites
pwsh -NoProfile -File ps/tests/run-all.ps1 -RepoSuites        # the list this repo's gate runs
pwsh -NoProfile -File ps/tests/run-all.ps1 -Skip jobs -LogDir .copilot-tmp/logs -TimeoutMin 25
```

A full run takes a long time, hours on a busy machine. Use `-Only` while you work.

| Switch or variable     | Meaning                                                                                                                                                                                                                                                                                   |
| ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `-Only a,b`            | Run only these suites. Names are exact and not case-sensitive.                                                                                                                                                                                                                            |
| `-Skip a,b`            | Leave these suites out.                                                                                                                                                                                                                                                                   |
| `-List`                | Print the suite names and exit 0.                                                                                                                                                                                                                                                         |
| `-RepoSuites`          | Run the persisted gate list of this repo (`bin/agentq-config.json` → `gateSuites.<repo>`; `AGENTQ_CONFIG` overrides the file). With `-List` it prints the resolved names. A missing key, an unreadable config or a name that is not a suite here exits 2 — never a silent run-everything. |
| `-LogDir <dir>`        | Write the full output of every suite to `<dir>\<name>.log`, pass or fail.                                                                                                                                                                                                                 |
| `-TimeoutMin n`        | Stop a suite and everything it started after `n` minutes and count it as failed. 0 = never.                                                                                                                                                                                               |
| `AGENTQ_TEST_SKIP=a,b` | Same as `-Skip`. Lets a caller skip suites without changing its command line.                                                                                                                                                                                                             |

Pass several names as one comma-separated value. A name that is not in `-List` is an error.

A new suite must also be added to `install.ps1`'s `$map`: the installed gate runs from `~/.copilot`, where a file
the map does not carry does not exist. The `install wiring` suite fails when a suite's file or its tool is missing
from the map, or when the map names a file no checkout has.
When that map entry has to wait for another agent (`install.ps1` in flight), the wiring suite takes one **named,
printed exception**: `$mapExcept` in `test-install-wiring.ps1` names the file and the exact map key it needs, and
reports it on every run, so the hole is never silent. Drop the exception in the same commit that adds the key.

## Output

- One line per suite: `<name> exit=<code> pass=<n> fail=<n> sec=<n>`, then its `FAIL` lines. A `FAIL` whose
  detail continues on the following lines (a command's multi-line output pasted into the detail) is reported as
  ONE line - the continuation is glued onto it - because a `-RepoSuites` run deletes the per-suite logs and the
  report is then the only evidence that survives (2026-12-17: the ` blob=... expect=...` tail of a failing
  check was unrecoverable). A suite's own TALLY line (`fail=0` and the like) is not a check result: check
  results are matched CASE-SENSITIVELY (`PASS`/`FAIL` uppercase), so a lowercase summary line is neither
  counted in `pass=`/`fail=` nor reported as a FAIL line.
- `TIMEOUT after n min` under a suite that was stopped.
- `SKIP <name> (<reason>)`. The reason is `-Skip`, `AGENTQ_TEST_SKIP` or `missing <file>`.
- `TOTAL sec=<n> suites=<n> failed=<n> skipped=<n>`.
- Last line: `ALL SUITES PASS`, `FAILED: <names>` or `NO SUITES RAN`.

Exit code: 0 when every suite passed, 1 when a suite failed or no suite ran, 2 for a bad argument.

## Rules

- A run without arguments must stay as it is: every suite, one after another, in this process. The installer runs it
  that way and refuses to install when the exit code is not 0. Do not make the default run parallel.
- New fields go at the end of a line. Other tools may match the start of the summary lines.
- A new suite prints `PASS <text>` or `FAIL <text>` per check and exits non-zero when a check failed. Write
  them UPPERCASE: the runner matches check results case-sensitively and treats a lowercase `pass=N`/`fail=N`
  line as the suite's own tally, not as a check.
- A suite keeps its state in a temporary folder. It must not read or change the real coordination store.
- A suite must not depend on how busy the machine is. `run-all.ps1` sets `AGENTQ_NO_ADMISSION=1` for every suite,
  so a lease or a build in a suite is never held back by the real load probe. A suite that tests admission clears
  the variable and fakes the probe with `AGENTQ_PROBE_FAKE`. Set the variable yourself when you run one suite
  file directly on a busy machine.
- A suite waits for a state, not for a number of seconds. A helper process that must outlive a check runs until a
  stop file exists; a fixed sleep ends too early on a slow machine.
- A TIMING assertion measures the box as much as the code, so one red sample is not a verdict: retry before
  failing (re-run the measurement with distinct input, or take the best of a few samples spaced over time) and keep
  the rounds and the values in the check's detail. A real regression fails every round; a stall clears.

## What the suites need

PowerShell 7, Git, Node (the version in `.nvmrc`), Python 3 and ripgrep (`rg`) on the path. Windows PowerShell 5.1 is
used when it is there: the editor starts the hooks with it.

## CI

The `ps` job in `.github/workflows/ci.yml` runs every suite on a hosted Windows runner, with `-LogDir` and
`-TimeoutMin 25`. The logs are uploaded as the `ps-logs` artifact and kept for 7 days, also when the job fails. The
hosted image has no ripgrep, so the job installs a pinned release and checks its SHA-256 first.

CI skips no suite today. The job has an `AGENTQ_TEST_SKIP` value for suites that cannot run on a hosted runner. Add a
name there only with the failing line from a real run, and list it here with its reason.

What the job enforces:

- A pull request shows the result of the `ps` check.
- A push to `main` runs the job after the push. A red job does not undo or block that push.
- To make a red job block a change, the repository owner must require the `ps` check in a branch protection rule,
  or the tool that lands changes must run the suites as a gate before it pushes.
