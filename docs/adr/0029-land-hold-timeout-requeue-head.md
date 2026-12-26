# ADR 0029: a land hold past `landHoldTimeoutMin` gives the lock up, and the topic's re-run re-queues at the head (default OFF)

Status: accepted (coordinator 56d6cfca, 2026-12-26, throughput decision 3: "45-min timeout with requeue at the head -
GO to build, default OFF; enable only after a day of item-2 data"). Built and shipped OFF: `landHoldTimeoutMin` is
0 in the source config.

## Context

land:<repo> is a capacity-1 lock. On 2026-12-26 it was held about 86% of the day, so every minute of a hold is a
minute of the whole queue's wait.

The reapers (ADR 0028, Context) break a holder only when it is:
- dead;
- wedged (stale and green);
- futile (its own failures);
- stalled (idle, no step event).

A holder that is alive and whose gate is still in flight is none of these, by design, because that gate may be
healthy. So a gate that never comes back (a cloud worker that never claims the job, a runner stuck on a dead
mount) holds the lock with no bound. Only a human breaking the ticket releases it.

ADR 0028 added the long-hold alert, which announces such a hold but never acts.

The MEMORY C1b gate on 2026-12-26 shows the scale: 2577 s in the lock (acquired 11:10:42Z, land-gate-ok 11:54:42Z),
against 3-8 min normally, and no land on main for 49 min.

## Decision

1. **Timeout** (`landHoldTimeoutMin`, default **0 = off**; `AGENTQ_NO_LAND_HOLD_TIMEOUT=1` turns it off for one
   call). A land holder past `landHoldTimeoutMin` minutes of HOLD, measured from the grant (`acquired`, as the alert
   and the FUTILE/STALLED budgets do), loses the lock:
   - The trigger is any land waiter's poll (`Invoke-LandWedgeReap`, after the alert).
   - The break is decided under the per-resource mutex, and only while the ticket file still exists. So the whole
     queue produces one verdict per holder.
   - It is journaled `land-hold-timeout` (ticket, holder session, branch, target, first queue time, bump, heldMin,
     waitedMin, timeoutMin). The ticket is then removed as a `break` whose reason says why and that the re-run
     re-queues at the head.
   - Notices go to the holder's session and to the `landHoldAlert.notify` sessions.
2. **The gate is no shield, the push is.** A gate that has run past the timeout is exactly the case this exists for,
   so `land-gate-progress` does not protect the holder.
   - A push cannot be taken back halfway, so the holder's OWN `land-push-progress` declaration (ticket or pid,
     bounded by `until`) does protect it.
   - An unreadable journal reads as "push in flight", so the check fails closed.
   - The broken holder stops at its next checkpoint (`Assert-LandTicketHeld`, exit 3: nothing more merged or
     pushed). Its `finally` hands absorbed batch members back to the queue, releases the land slot (backed up) and
     records the run.
3. **Re-queue at the head.** At the break, a marker `<coord>/land/hold-timeout-<repo>-<branch>.json` keeps the first
   ticket's queue time and bump. The next `agentq land` of the same branch onto the same target consumes the marker
   under the same mutex (`Invoke-LandRequeueHead`). Its new ticket gets:
   - `rankFrom` = the first ticket's `created`. Ranking ages from `rankFrom` (`Get-RankSince` in `Get-EffPrio`'s
     aging and in `Get-EffClass`'s starvation promotion), so it ranks from the moment it first queued. `created`
     stays the true enqueue time, so no wait metric (the `acquired` row's `waitSec`, `status`, SLO) is inflated.
   - `seq` 0, first among equals, as the existing `land-requeue` does.
   - The larger of the two bumps.

   It is journaled `land-requeue-head` (ticket, `from`, branch, target, `rankFrom`, `timedOutAt`) and printed.

   The marker is used once. It is ignored for another target and dropped after `landHoldRequeueMin` (default 120).
   A land with no marker, which is every land unless one was timed out, pays one `File.Exists`.
4. **Off until measured.** The switch stays 0 until a day of `land-hold-long` lines (ADR 0028) shows how often a hold
   passes 30 min and why. The proposed value is 45.

## Consequences

- With the switch on, one land can hold the lock for at most `landHoldTimeoutMin` plus one push. Today a hold has no
  bound at all.
- A timed-out topic loses one turn, not its place: its re-run ranks from its first queue time.
- Known limit: the timed-out holder's gate is not cancelled. It runs to its end (its in-lock verify ticket still
  occupies a gate slot) and the holder then stops before the push, so that run's result is not used. Cancelling the
  in-lock gate when its land ticket disappears is a follow-up.
- A holder whose last checkpoint before the push is already passed when the break lands may still push, since the
  push is never forced. The next holder's push is then a normal non-fast-forward race (exit 3, re-run). This is the
  same window the other reapers already have.
- Tests: `test-land-holder-reap` HT1-HT5 (red first: HT3/HT4/HT5 failed before the change). They cover:
  - OFF by default;
  - never mid-push;
  - a 50-min hold breaks and the waiter lands;
  - the break text names the timeout and the head requeue;
  - the re-run ranks 1, ahead of a waiter queued 30 min ago;
  - the requeue is used once (a second re-run ranks 2).
