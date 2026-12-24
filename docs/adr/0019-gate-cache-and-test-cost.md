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

### D1 - the gate cache: a verdict is recorded under a fingerprint of the suite inputs

Implemented in `ps/bin/agentq-gate-cache.ps1`, read and written by `ps/devcloud/gate.ps1`, and also written by a full
`run-all.ps1`.

- **Fingerprint.** A repo declares the roots its suites read: `gateCacheRoots.agentq` is `ps`, `tools` and
  `.gitattributes`.
  - The fingerprint is `git rev-parse HEAD:<root>` for each root, plus the pwsh and node versions.
  - It is git's own content address, so it is identical in every checkout of the same content: a leased slot, the
    rebased pre-gate tree, the land slot.
  - It changes the moment one byte under a root changes. A move of main elsewhere (the tracker mirror) leaves it
    as it is.
  - A tree with any modified, staged or untracked (non-ignored) path under a root has NO fingerprint: its files on
    disk are not the committed content. It neither reads nor writes a record.
- **Read.** `gate.ps1` checks the record first, before probing or waking any lane. The gate passes and runs nothing
  ("PASS from the gate cache - ...") when three things hold:
  - a record exists for this fingerprint;
  - it is younger than `gateCacheTtlHours` (24) and not stamped in the future;
  - it names every suite of the gate list.
- **Write.**
  - A green `gate.ps1` run records the gate list. A narrowed pass records the whole list too: the gate's own
    verdict already counts a proven skip as passed, and the record only remembers that verdict for these exact
    inputs.
  - A FULL green `run-all.ps1` records every suite, so a land after a green full run is a lookup from its first
    gate.
  - Both writers re-check the fingerprint at the end: content edited mid-run records nothing.
  - A red run records nothing.
- **Trust.** A hit is the decision `install.ps1` already makes with `last-green.json` for the installed tree: the
  same content passed. Two limits bound it:
  - The TTL bounds an input outside the roots (the installed axiom, a machine tool).
  - `AGENTQ_GATE_NO_CACHE=1` turns reading and writing off.
- **Scope.** Only a repo with `gateCacheRoots` has a cache. `gate.ps1` is agentq's gate, so codai and every other
  repo run exactly as before.
- **Activation.** The land runs the TOPIC's own `gate.ps1` (pre-gate and in-queue gate), so the cache works for
  the first topic that contains it, under the installed engine. No engine change is needed.

Effect on the land above: one gate run instead of three; zero after a green full run.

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
   It needs every suite declared; today the map covers the gate list.
2. **Engine bounds settable in tests.** Fractional `landSlotWaitMin`, and the stall-probe throttle as config, so
   the barrier suites stop sleeping through real minutes. This is the 15-18 min floor.
3. **`agentq-config.json` stops being an all-suites global.** Only a change to `gateSuites` or `gateCacheRoots`
   should widen to every suite; today adding any unrelated key does.
4. **Cheaper agentq start-up.** Cache `Register-Agent`'s ancestry walk per shell (~140 ms per mutating call), and
   dot-source the rarely used modules lazily.
5. **`AGENTQ_GATE_BASE_TREE`.** Either wire it, with a tree-to-HEAD diff (`Get-AqChangedPaths` uses
   `base...head`, which needs commits), or delete it. Since D1 it only matters when main moved INSIDE the roots
   between the pre-gate and the land.

## Consequences

- **A re-gate of judged content costs seconds**:
  - a pre-gate round 2 after a tracker-mirror move;
  - the in-queue gate after a passing pre-gate;
  - a retry of a land that failed outside the gate (a push race, a hook).
- **The first gate of a topic is unchanged in kind**: narrowed by the selection, full when a harness file moved.
  D2 makes it faster, and D3 is the plan to make it short.
- **A stale verdict is possible** only when something outside the roots changes the result within the TTL. The
  same exposure already exists for `install.ps1`'s last-green skip. `AGENTQ_GATE_NO_CACHE=1` re-judges.
- **Hot-swap.** Nothing installed changes behaviour until a checkout carrying D1 runs its own gate:
  - no state format changes;
  - the records are new files under `~/.codai/coord/gate-green/<repo>/`;
  - deleting that directory is always safe, and the next gate simply runs.
- **Rollback.** Revert the commit, or set `AGENTQ_GATE_NO_CACHE=1`, or remove `gateCacheRoots.agentq`.

## Tests

Suite `gate cache` (`ps/tests/test-gate-cache.ps1`, in `gateSuites.agentq`): 28 checks, ~40 s.

- **Fingerprint:**
  - equal across two clones of one commit;
  - unchanged by a commit outside the roots;
  - changed by one byte under a root;
  - absent for a modified, staged or untracked path under a root;
  - not disturbed by an ignored suite output or by dirt outside the roots.
- **Records:**
  - a subset hits, an unknown suite misses;
  - the TTL and a future stamp are honoured;
  - a merge keeps the union, dated by its oldest part;
  - the kill switch works.
- **The real `gate.ps1` over a stub `run-all`:**
  - a miss runs and records;
  - another clone with the same content runs nothing;
  - so does a main that moved outside the roots;
  - a change under a root runs again;
  - a red run records nothing;
  - a dirty tree neither reads nor writes;
  - the kill switch runs;
  - a repo without roots runs as before.

With the pre-change `gate.ps1`, G1-G5 fail and the rest of the section cannot run; the module did not exist.

## Rollout (measured)

1. Full run of this branch on its committed tree (`run-all.ps1 -Parallel 8`): it writes last-green AND the gate
   verdict. Measured: RUN_RESULT.
2. `agentq land` of the branch, under the installed engine: the pre-gate, any second round and the in-queue gate
   run the branch's own `gate.ps1`. Measured: LAND_RESULT.
3. `ps/install.ps1`: last-green MATCH, so the suites are not run again. Then `-Check`, `agentq doctor` and the
   live smoke.
