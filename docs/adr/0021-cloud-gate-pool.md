# ADR 0021: cloud land gates get their own verify:<repo> pool, sized by the live devcloud fleet

Status: accepted (coordinator ba444d3f, 2026-12-25: "for cloud-executed codai gates, verify:codai capacity = live codai
burst members + 1 (option a)", to apply after 9c2f8fb3's per-member claims are on main - 610651f60ded - and after the
gate-cache install; "computed from -ListLive, one shared definition"). Amends ADR 0014 D4 (the queue's single capacity)
for queues that configure it; supersedes the 2026-12-17 load-hold exemption matcher. Option (b), autoscaler demand from
local gate waiters, is parked.

## Context

- **Every codai land gate shared one slot.** verify:codai had capacity 1, cloud gate or local gate alike. A cloud gate
  (`scripts/ops/cloud-land-gate.ps1`) uploads, runs on a devcloud member and polls: it forks nothing heavy here. On
  2026-12-24/25 pre-gates queued 11-14 deep at cap 1 while devcloud members idled, and a 40-min local pytest held the
  only slot. The interim fixes were by hand: bursts (+1 for 60 min), then a sticky capacity of 4 (01:13:45Z, journaled),
  which also lets four LOCAL gates run at once.
- **The member choice is now safe for parallel gates.** 9c2f8fb3's wrapper (on main at 610651f60ded) takes one claim
  per running gate under a machine mutex, prefers a FREE live member and otherwise shares the least-loaded one, and
  `-ListLive -Json` prints the live set by the wrapper's own rule: autoscale/<stem>.json updated within 15 min, state
  RUNNING, heartbeatAgeSec <= 900, no active cloud-down marker, the primary included as last preference.
  - VERIFIED 01:17:19Z: two concurrent gates on distinct members (codai-b4, codai-b3).
  - The autoscaler does not scale up from local gate waiters. A cap of live + 1 lets the extra gate queue on the
    least-loaded member, and the post-submit demand (busy + 1 > running) then resumes or spawns a member.
- **The 2026-12-17 exemption was dead code.** `Test-CloudGateWrapper` was meant to exempt cloud gates from the machine
  load hold. It enumerated the `landGate` hashtable's own properties (Keys, Values, SyncRoot) instead of its commands,
  so it never matched a ticket. It would also have treated every repo's gate wrapper as cloud, including local ones
  (agentq's `gate.ps1 -LocalOnly`).

## Decision

1. **Explicit configuration.** `landGateCloud.<repo>` = { wrapper, listLive, extra, cacheSec, maxAgeMin, timeoutSec }
   (codai: `scripts/ops/cloud-land-gate.ps1`, `-ListLive -Json`, 1, 60, 15, 90). A ticket is a **cloud gate** when its
   purpose is `land gate`/`land pregate` (only a land produces them) and its cmd names that wrapper.
2. **Two pools in verify:<repo>.** A ticket competes only inside its own pool:
   - **cloud pool**: capacity = max(sticky capacity, liveCount + extra);
   - **local pool**: the sticky capacity (+ burst), so local gates stay at 1 and the RAM/commit guards keep applying
     to them.
   Ranking (priority, in-lock gate first, fair share) is unchanged inside a pool.
3. **One definition of "live".** The count is the wrapper's own `-ListLive -Json`, run from the repo's shared clone
   (main).
   - It is cached in `<queue>\cloud-live.json` for `cacheSec`.
   - A cloud gate waiter refreshes it BEFORE the scheduler mutex, one refresher at a time.
   - Each change of the count, and each failure, is journaled (`cloud-live`).
4. **Fail closed.** A count older than `maxAgeMin`, a failed run, a timeout or output without `liveCount` gives the
   cloud pool the sticky capacity, which is today's behaviour. A broken probe can never raise a cap.
5. **The load-hold exemption uses the same classifier.** A cloud gate is not held by the machine-load hold.
6. **Visible.** `status` prints `== CLOUD GATES verify:<repo>: cloud pool cap N (live L + E, -ListLive S s ago); local
   pool cap M`, and `status -Json` carries `cloudGates`. Status only reads the cache; it never runs -ListLive.

Rejected:
- **Raising the sticky capacity.** That is the stopgap. It also lets local gates run in parallel, and it does not follow
  the fleet.
- **Counting members from the autoscale files directly.** That would be a second definition beside the wrapper's.

## Consequences

- With 4 live members, up to 5 cloud gates and 1 local gate run at once. The fifth cloud gate queues on the
  least-loaded member, and that is the autoscaler's demand signal.
- When the fleet shrinks, the pool shrinks with it at the next refresh (60 s); running gates are never stopped.
- The stopgap sticky capacity 4 on verify:codai goes back to 1 when this is installed (journaled, backup), so local
  gates are serialized again.
- Cloud gates still take `gate:machine` (cap `gateMachineCap`, 8). At live 4 that is 5 + 1 of 8; follow-up if the fleet
  grows past ~6.
- Rollback: delete `landGateCloud.codai` from the live config. The queue returns to one pool at the sticky capacity.

## Tests

Suite `verify cloud pool` (`ps/tests/test-verify-cloud-pool.ps1`) uses a fixture shared clone with a fake wrapper whose
`-ListLive` count the test controls. It judges the journal's `acquired`/`done` order: `done` is journaled before a
ticket is removed, so a replay never shows an overlap that did not happen.
- A: the classifier, including the real 2026-12-25 ticket shape; no config means no cloud gate; the dead matcher is gone.
- B1/B2: with live 2, three cloud gates hold at once and never four.
- B3: a local gate starts while the cloud pool is full.
- B4: local gates run one at a time; the live count is journaled.
- B5: a failing -ListLive falls back to the sticky 1 and is journaled once.
- B6: `status` and `status -Json` show the pools.

On the release engine (49784d8f) the suite fails A1, A2, B1 (`acquired: c1`, one cloud gate at a time), B3 (the local
gate waited behind it) and B6. On this branch it is green in 40 s.
