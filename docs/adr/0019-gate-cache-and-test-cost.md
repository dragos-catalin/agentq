# ADR 0019: a land pays ONE gate verdict per content (the gate cache), and where agentq's test time goes

Status: accepted (owner, 2026-12-24: "after any change to agentq everything must run, test and land in minutes,
not hours"). Amends ADR 0014's land flow (no re-gating of judged content) and the 2026-12-16 in-queue narrowing.
Supersedes nothing.

All times below are 2026-12-24, measured on this workstation (32 cores) under its usual peer load of 10+ agent
sessions (150-180 pwsh processes).

## Context - the measured cost

### 1. A land paid the same gate three times

The B1-B6 land (`agentq land -Branch fix/agentq-session-liveness`, installed engine) ran its gate three times:

| Run | Where | Duration | Selection |
|---|---|---|---|
| pre-gate round 1 | caller's slot, rebased topic | 52 min | full list |
| pre-gate round 2 | same, because origin/main had moved | 42 min | full list |
| in-queue gate | land slot, under the cap-1 land lock | 50 min | full list |

That is 2 h 25 min for one verdict. Three facts made it so:

- **origin/main moves about every 15 minutes, outside every suite input.** Each move is a tracker-mirror commit
  that touches only `.agentq/state.json`, and no suite reads it. The node tracker tests build their own `.agentq`
  in temp fixtures. So a 45-minute pre-gate almost always sees "main moved" and runs a second round, on the SAME
  suite inputs.
- **The in-queue narrowing was dead code.** Since 2026-12-16 the land engine sets `AGENTQ_GATE_BASE_TREE` to the
  tree the pre-gate passed and prints "gate narrowed to the inputs that moved since the pre-gate". Nothing reads
  that variable. `ps/devcloud/gate.ps1` computes its own base, the merge-base with origin/main. For a topic that
  touches a harness file (`run-all.ps1`, `agentq-config.json`, the gate itself), that base widens to the full
  list every time.
- **The selection refuses an empty run.** "Proved" requires at least one suite to run and one to skip. So even a
  correct base would have re-run everything when nothing relevant moved.

### 2. A full run is long because suites run one after another

Measured full runs (`run-all.ps1`, all suites):

| Run | Parallelism | Wall time |
|---|---|---|
| runs 1-3 | serial | 1 h 43 min to 2 h 49 min |
| this ADR's validation run | `-Parallel 8`, barriers first | see Rollout |

`install.ps1` already gates at `-Parallel 4`; AGENTS.md still advised serial full runs.

### 3. Where a suite's time goes

Each agentq call is a new pwsh process, measured on the task-2 engine:

| Component | Cost |
|---|---|
| bare `pwsh -NoProfile` start | 0.39 s |
| `agentq help` | 1.1 s |
| `agentq status`, empty home | 1.9 s |
| `agentq status`, the live home | 5.3 s |

An instrumented copy split the ~0.55 s of engine start-up:

| Step | Cost |
|---|---|
| compile and argument parsing up to `Get-SessionId` | 170-260 ms |
| dot-sourcing `agentq-v2.ps1` (500 KB; parsing alone is 105 ms) | 130-190 ms |
| the probe, msgs and perf modules | ~80 ms |
| `Register-Agent` (every mutating verb) | ~175 ms; it walks up to 8 parent processes at ~20 ms each |

Suites make dozens to hundreds of such calls.

On top of that, the serial-only "barrier" suites wait on REAL engine bounds:
- `land share lock`: 240 s, including a fixed 50 s sleep and a 1-minute `landSlotWaitMin`;
- `land holder reap`: 150 s, including a fixed 45 s sleep and the stall probe's 60-s throttle;
- also `land precheck`, `land flakes` and `agentq v3`.

Together the barriers are 15-18 min that no amount of parallelism removes.

## Decision

### D1 - the gate cache: a verdict is recorded under a fingerprint of the content

Implemented in `ps/bin/agentq-gate-cache.ps1`, read by `ps/devcloud/gate.ps1` and written only by a full
`run-all.ps1`. The first version (fingerprint of declared roots, records written by the gate itself, narrowed passes
included) was reviewed by coordinator ba444d3f on 2026-12-25 and shipped only under three conditions, which are
now the design:

- **(a) The fingerprint is the WHOLE repo with explicit exclusions.**
  - It covers every tracked blob at HEAD (`git ls-tree -r HEAD`: mode, object id, path), minus the paths matched
    by the repo's exclusion globs `gateCacheExclude.<repo>`. For agentq the list is `.agentq/**` and nothing else:
    the tracker mirror that commits every ~15 min and that no suite reads.
  - The exclusion list itself and the pwsh and node versions are part of the key.
  - It is the same in every checkout of the same content (a leased slot, the rebased pre-gate tree, the land
    slot), and it changes the moment one byte changes anywhere else: ps/, tools/, docs, the README.
  - A tree with any modified, staged or untracked (non-ignored) path outside the exclusions has NO fingerprint.
    It neither reads nor writes a record. A rename is judged by both of its paths. Ignored paths are suite
    output, not content (`.gitignore` is itself in the fingerprint).
  - The globs are literal: `.agentq/**` never matches `agentq/x`. A pattern that is absolute or escapes the
    repo is dropped, so the fingerprint covers MORE, never less.
- **(b) Only a FULL green run records.**
  - The writer is `run-all.ps1`, and only for every suite, or for the repo's whole gate list (`-RepoSuites`,
    which is what `gate.ps1 -LocalOnly` runs when it cannot prove a narrowing).
  - Nothing may be skipped (no `-Only` subset, no `-Skip`, no `AGENTQ_TEST_SKIP`, no missing suite file), and
    the content must be unchanged from the first suite to the last. A red run exited before recording.
  - `gate.ps1` never records, so a narrowed pass never enters the cache.
- **(c) Every record and every hit is a journal line.**
  - `gate-cache-record` (key, head, files, suites, source) and `gate-cache-hit` (key, head, the record's time,
    head and sources) are written with agentq's own journal protocol: the same file and the same mutex as
    `Write-Journal`.
  - The line comes FIRST. A record that cannot be journaled is not written, and a hit that cannot be journaled
    is not used: the gate runs.
  - `gate.ps1 -DryRun` reports what the cache would do and journals nothing.
- **Read.** `gate.ps1` checks the record first, before probing or waking any lane. The gate passes and runs nothing
  ("PASS from the gate cache - ...") when three things hold:
  - a record exists for this fingerprint;
  - it is younger than `gateCacheTtlHours` (24) and not stamped in the future;
  - it names every suite of the gate list.
- **Trust.** A hit is the decision `install.ps1` already makes with `last-green.json` for the installed tree: the
  same content passed. Two limits bound it:
  - The TTL bounds an input outside the repo (the installed axiom, a machine tool).
  - `AGENTQ_GATE_NO_CACHE=1` turns reading and writing off.
- **Scope.** Only a repo with a `gateCacheExclude` entry has a cache. `gate.ps1` is agentq's gate, so codai and
  every other repo run exactly as before. A codai cache under the same three rules is the next step (approved, after
  this install).
- **Activation.** The land runs the TOPIC's own `gate.ps1` (pre-gate and in-queue gate), so the cache works for
  the first topic that contains it, under the installed engine. No engine change is needed.

Effect on the land above: one gate run instead of three; zero after a green full run of the same content.

### D2 - full runs in parallel

- A full run is `run-all.ps1 -Parallel 8`. The barrier list keeps the suites that must own the machine serial,
  and the green record is written exactly as for a serial run.
- **Under `-Parallel` the order is the schedule.**
  - Each serial-only suite used to drain the WHOLE pool where it sat in the table: up to n-1 idle workers waiting
    for the slowest running suite, about 13 times in a full run. A long suite that happened to start last also
    set the finish time.
  - Now the serial-only suites run first, alone and one after another in table order, exactly as before, only
    earlier.
  - Then the pool starts longest-first, by the durations recorded in `~/.codai/coord/suite-seconds.json`. They
    are saved as each suite finishes, so an interrupted run still informs the next one. Unknown suites start
    first, since they may be long.
  - What each suite runs, its isolation, its verdict and the BARRIER lines are unchanged. `-Parallel 1` keeps the
    table order.
- `poolParallel.agentq` raises the land gate from 4 to 8 when the parallel full run is green (see Rollout).
- A load-sensitive check found on the way is made causal, never widened: `agentq v1` case 9, `post-land hook`
  case 7 (2026-12-24).

### D3 - next, measured and not yet done (in this order)

1. **A per-suite result cache for full runs and install.** Each suite is keyed by the content of its declared
   inputs (`agentq-suite-inputs.ps1`, plus the global set), so a change re-runs only the suites whose inputs moved.
   It needs every suite declared; today the map covers the gate list. A first cut is PARKED on
   `perf/agentq-suite-cache` (52c0f11f, not for landing): it lets a narrowed run reuse earlier verdicts, which
   condition (b) forbids, so it comes back only as a proposal that keeps (b) honest.
2. **Engine bounds settable in tests.** Fractional `landSlotWaitMin`, and the stall-probe throttle as config, so
   the barrier suites stop sleeping through real minutes. This is the 15-18 min floor.
3. **`agentq-config.json` stops being an all-suites global.** Only a change to `gateSuites` or `gateCacheExclude`
   should widen to every suite; today adding any unrelated key does.
4. **Cheaper agentq start-up.** Cache `Register-Agent`'s ancestry walk per shell (~140 ms per mutating call), and
   dot-source the rarely used modules lazily.
5. **`AGENTQ_GATE_BASE_TREE`.** Either wire it, with a tree-to-HEAD diff (`Get-AqChangedPaths` uses
   `base...head`, which needs commits), or delete it. Since D1 it only matters when main moved OUTSIDE the
   exclusions between the pre-gate and the land.

## Consequences

- **A re-gate of judged content costs seconds**:
  - a pre-gate round 2 after a tracker-mirror move;
  - the in-queue gate after a passing pre-gate;
  - a retry of a land that failed outside the gate (a push race, a hook).
- **The first gate of a topic is unchanged in kind**: narrowed by the selection, full when a harness file moved.
  D2 makes it faster, and D3 is the plan to make it short.
- **A stale verdict is possible** only when something outside the repo changes the result within the TTL. The
  same exposure already exists for `install.ps1`'s last-green skip. `AGENTQ_GATE_NO_CACHE=1` re-judges.
- **Auditable.** Every record and every hit is on the journal (`gate-cache-record`, `gate-cache-hit`), so "which
  verdict let this land pass" is one journal query.
- **Hot-swap.** Nothing installed changes behaviour until a checkout carrying D1 runs its own gate:
  - no state format changes;
  - the records are new files under `~/.codai/coord/gate-green/<repo>/`;
  - deleting that directory is always safe, and the next gate simply runs.
- **Rollback.** Revert the commit, or set `AGENTQ_GATE_NO_CACHE=1`, or remove `gateCacheExclude.agentq`.

## Tests

Suite `gate cache` (`ps/tests/test-gate-cache.ps1`, in `gateSuites.agentq`): 43 checks, ~2 min.

- **F, the fingerprint (a):**
  - equal across two clones of one commit;
  - covers every tracked file outside the exclusions;
  - unchanged by a commit inside them (the tracker mirror);
  - changed by a commit ANYWHERE else (README, tools/);
  - absent for a modified, staged or untracked path outside them, and for a staged rename judged by either path;
  - not disturbed by an ignored suite output or by dirt inside the exclusions;
  - `.agentq/**` is literal;
  - the exclusion list is part of the key.
- **R, the records (c):**
  - a subset hits, an unknown suite misses;
  - the TTL and a future stamp are honoured;
  - a merge keeps the union, dated by its oldest part;
  - the kill switch works;
  - every record is journaled, and an unjournalable record is not written.
- **W, the REAL `run-all.ps1` as the only recorder (b):**
  - in a fixture repo named `agentq` with stub suites;
  - a narrowed gate list, an `-Only` subset, a red suite and a dirty tree record nothing;
  - the full gate list records exactly what ran, under the key the gate computes, and journals it.
- **G, the real `gate.ps1` over a stub `run-all`:**
  - the gate itself never records;
  - another clone with the same content runs nothing, and the hit is journaled with the record it used;
  - a main that moved only inside the exclusions is still a lookup;
  - one that moved anywhere else runs again;
  - a dirty tree and the kill switch run;
  - `-DryRun` reports the hit without journaling or running;
  - an unjournalable hit is not used;
  - a repo without an exclusion entry runs as before.

Red baseline on the pre-condition code (2026-12-25): 19 FAILED. F threw on the missing API; R4 had no journal line;
W1/W4/W5 showed run-all never recorded the gate list; G1-G11 showed the old gate recording narrowed passes, journaling
nothing and treating a README change as a lookup.

## Rollout (measured)

0. First pooled full run, on the pre-condition branch (92e3ca8c, 2026-12-24 22:43-23:39Z, `-Parallel 8`):
   3377 s for 155 suites, against 10121 s for the last serial green run. 152 green and 3 red, all three in one
   10-minute window of heavy machine load (23:28-23:39Z):
   - `jobs` flat-burn: its "CPU-burning" fixture `while($true){1+1}` printed on every turn and ran at the
     console's pace, ~0.02 core with ~270 consoles on the box. wait-job rightly called that idle, and the case was
     red alone too. Fixed causally: the fixture is now silent (`$null = 1+1`, measured 0.66-0.96 core).
   - `build orphan lock` 3a: green alone (17 s).
   - `runbuild cloud aware`: red alone too, a different case each run. Two causes, both fixed (CHANGELOG):
     - run-build's tree discovery was an O(N^2) `.Parent` sweep, 3-26 s under churn, during which the watch could
       not see output. It is now one kernel snapshot (~0.2 s), and output is re-read before every verdict.
     - h1/h2 timed this box's 10-40 s process start/exit latency. They now judge run-build's own log and the
       burner's own clock, and a CPU-blind mutant still fails h2.
   - Under the same load, `jobs` and `agentq reclaim` went red in targeted pooled runs: `jobs` on second-scale
     bounds (93/93 alone, now serial-only), and `agentq reclaim` on a fixture race (a reused "dead" pid with no
     `procStart`, fixed).
1. Full run of this branch on its committed tree (`run-all.ps1 -Parallel 8`): it writes last-green AND the gate
   verdict. Measured: in the follow-up commit. An edit here after the run would void the record, because the
   fingerprint covers the whole repo.
2. `agentq land` of the branch, under the installed engine: the pre-gate, any second round and the in-queue gate
   run the branch's own `gate.ps1`. Measured: in the follow-up commit.
3. `ps/install.ps1`: last-green MATCH, so the suites are not run again. Then `-Check`, `agentq doctor` and the
   live smoke.
