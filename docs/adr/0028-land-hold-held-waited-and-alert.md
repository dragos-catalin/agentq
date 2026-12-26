# ADR 0028: a land HOLD is shown as "held Xm, waited Ym", and a hold past 30 minutes is announced, never broken

Status: accepted (coordinator 56d6cfca, 2026-12-26, throughput decisions 1 and 2:
- "held Xm, waited Ym" on the HOLD row: GO, build + enable (display only);
- an alert for a hold over 30 min (a journal line, plus a note to the holder and the coordinator every 15 min): GO,
  build + enable).

Item 3 (a hard timeout at 45 min with requeue at the head, default OFF) is a separate, later decision: ADR 0029.

## Context

On 2026-12-26 at 11:01Z the coordinator escalated "land:codai HELD by FLEET for ~94 min, 17 waiting". The journal
showed otherwise:
- FLEET's ticket had WAITED 90.2 min, been granted at 10:55:24Z, gated in 100 s and landed. It held the lock for 244 s.
- The status HOLD row prints `ageMin`, the ticket's age (queue + hold).
- The waiter's progress line `held by: <session> '<purpose>' [lane] 94.1m` used the same age.

The scheduler has recorded the grant (`acquired`) on every v2 ticket since ADR 0003, so the fix is a display fix. A
genuinely long hold, on the other hand, had no signal until someone read the queue by hand. The reapers act only on a
holder that is dead, wedged (stale and green), futile (its own failures) or stalled (idle with no step event). A long
gate that is alive and progressing is, by design, none of these.

## Decision

1. **held / waited.** Every reader shows a HOLD as `held Xm, waited Ym` (`Format-HoldText`):
   - held = now - `acquired` (`Get-HolderSince`, the same clock the FUTILE and STALLED budgets already use);
   - waited = `acquired` - `created`.

   The readers:
   - the `status` table gains a `hold` column;
   - `status -Json` rows gain `heldMin` / `waitedMin` / `hold`;
   - the waiter's "held by" line uses the same text.

   `ageMin` keeps its meaning (the ticket's age) for every row, so no consumer changes meaning silently.
2. **Long-hold alert** (`landHoldAlert`: `minutes` 30, `everyMin` 15, `notify`: sessions):
   - A land holder past `minutes` of HOLD (from the grant) raises ONE `land-hold-long` journal line. It carries the
     ticket, holder session, heldMin, waitedMin and the threshold.
   - It also sends a notice to the holder's session and to every `notify` session. agentq prints a notice on that
     session's next call, and the source config names the coordinator's session.
   - Any land waiter's poll may raise it (`Invoke-LandWedgeReap`, the hook every land waiter already runs). A stamp per
     ticket under `<coord>/land/`, written under a mutex, makes it one alert per `everyMin` for the whole queue.
   - `minutes` 0 or `AGENTQ_NO_LAND_HOLD_ALERT=1` turns it off.
3. **The alert never acts.** A long hold may be a long, healthy gate, and breaking it would cost the topic its turn.
   Acting on a long hold is item 3's decision, behind its own switch and a day of these alerts as evidence.

## Consequences

- A queue that is merely deep can no longer be read as a stuck holder: the 94-minute misreading becomes "held 4.1m,
  waited 90.2m".
- The `land-hold-long` lines are the evidence item 3 needs: how often a hold passes 30 min, and why.
- Tests: `test-land-holder-reap` HA1/HA2/HB. These cover:
  - the threshold is measured from the grant;
  - the alert fires once per interval;
  - the notices reach the holder and the notify session;
  - nothing is broken;
  - all three readers.
