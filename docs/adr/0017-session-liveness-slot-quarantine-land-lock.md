# ADR 0017: a lease follows its holder SESSION; a dirty broken slot is quarantined; a land never holds the lock for a slot it cannot get

Status: accepted (coordinator a51e87c8 for the owner, 2026-12-24). Amends ADR 0012 (the owner-pid ladder, the
`leaseMaxIdleMin` cap, the inline dead-owner takeover), ADR 0013 (subagents write in their lead's slot) and ADR 0014
(D5 slot share: the land slot is exempt). Supersedes nothing.

All times below are 2026-12-24 UTC, measured from the live journal and the sessions' own output.

## Context

### B1 - live holders lost their leases

- 03:03Z the Copilot app restarted. Its `copilot` host process is shared by several sessions, and
  `Get-AgentHostPid` records that host as the lease's owner pid. 03:10-03:15Z the scheduled dead-lease reaper
  (codai repo) found "pid N does not exist" for codai `task-1..12`, `pregate-2` and agentq `task-1/2` and freed them
  through `agentq unlease` (then `-Force`). Every holder was alive and working: for 10 of the 13 codai leases the
  holder session had journalled an agentq event 0.5-41 min earlier.
- 07:11Z codai/task-10 (WS9, session 509571e9) was freed the same way six minutes after its slot was touched: the
  lease had been taken from a detached scheduled task, so its owner pid exited at once.
- The holders kept working in slots they no longer owned. WS2 ran `git reset --hard` and a commit in task-8 after
  WS9 had leased it, discarding WS9's uncommitted edits to 7 tracked gateway files (recovered by hand); term-70088
  was handed WS3's task-7; WS5 ran a checkout in WS3's task-5.
- `agentq unlease` decided a foreign break on the chat sidecar (written by the guard hook, which does not run in
  Copilot-app sessions) and the owner pid; `New-Lease`'s dead-owner branch took a clean slot of a dead-pid owner at
  idle 0; `agentq-reclaim -Apply` passed `-ForceLive` on every release.

A pid is a process; an agent is a conversation that outlives its processes (an app restart, a fresh process per
tool call, a detached task). Using the pid as proof of death was the defect.

### B2 - a dirty slot went back to the pool

- 07:15-07:17Z three leases (WS7 a877b9dd twice, term-70088 once) were handed codai/task-10 while WS9 was still
  writing there; each died on `cannot check out branch ...: Your local changes to the following files would be
  overwritten by checkout: packages/providers/src/translate.ts`. The other 12 slots were held, so WS7's lands stalled.
- codai/scratch-1, an EMPTY directory (no `.git`) since 2026-12-21T17:59Z, failed 7 leases of 4 sessions today:
  `Backup-Slot` threw "no valid HEAD" before `Initialize-Slot`, which re-creates a worktree in an empty directory,
  could run.

### B3 - a published topic landed as a silent no-op

`Resolve-LandRef` preferred `refs/heads/<topic>` over `origin/<topic>`. After `agentq publish` pushed the real commit
only to origin, the stale local branch (created by the lease at old main) made the pre-gate say "nothing to land" and
the land report success: WS9's P7a `c8fe61a42668` and P7b `fce777446384`.

### B4 - the land lock was held for the whole wait for the land slot

- 07:22:34Z `agentq land` (pid 107396, ffad2294) acquired `land:codai`, then waited INSIDE `New-Lease` for the single
  `land` worktree: `Test-SlotShareRefusal` charged that lease to the session's fair share (only `pregate` was
  exempt; `landTicketExempt` covers the ticket, not the lease). The share swung with the measured machine budget
  (enforcement computed cap 15 while `status` showed 48 at the same instant: the two sampled memory at different
  times of a long-lived process). At `landSlotWaitMin` (30) it exited 3 at 07:52:34Z, holding the cap-1 lock for the
  whole wait, so every other land of the repo waited behind it.
- 08:38Z a waiter's reaper broke 66b5b4de's holder ticket 47d7fe6e as STALLED ("held 35.2 min, no step event for 30
  min") while its in-lock gate was queued on `verify:codai`; the gate passed at 08:43:08Z and the holder (pid 71320)
  still held the `land` slot. The waiter that took the lock then waited for that slot and was reaped in turn at
  08:40:53Z; two ticketless holders kept polling for the slot until stopped by hand. Root causes (VERIFIED):
  R1 the stall check filtered the journal by the ticket's `repo`, which is a PATH (`E:\gh\codai`), so it never saw
  a step event or a declaration; R2 "held" was measured from `created` (queue time), not `acquired`; R3 FUTILE
  counted every failure on the resource since creation, by anyone, environment failures included; R4 nothing made
  a reaped holder stop.

### B5 - an environment failure was reported as a conflict

Some agent processes run with a restricted token (Windows RedirectionGuard, os error 448) and cannot traverse
pnpm's links. codai's `.husky/pre-push` runs `build-perf.mjs check --fast` (a local typecheck) for any push that
touches `apps/` or `packages/`; in a restricted process it exits 3 ("environment, not a budget verdict"). 08:04Z
WS8's restricted holder (c7049aa0) pushed a batch with one TypeScript topic: the push failed, bisect split the batch,
and WS8's own topic was reported exit 5 "conflict" although a fresh merge-tree onto origin/main was clean.

### B6 - one stale member refused the whole batch

08:49Z ffad2294's holder absorbed WS7's topic, whose base was stale on two files; the revert guard refused the whole
batch (exit 7) and nothing landed.

## Decision

### Leases (B1)

1. **The holder is a session; a pid is evidence of life, never proof of death.** Every working agentq call of a
   harness CONVERSATION id (`COPILOT_SESSION_ID`, `COPILOT_AGENT_SESSION_ID`, `CLAUDE_SESSION_ID`,
   `CODEX_SESSION_ID` - stable across tool calls and host restarts) touches `<SysRoot>/sessions/<session>.beat`
   (`Touch-SessionBeat`: every non-read-only verb, plus `since`). `AGENTQ_SESSION`, `term-<pid>` and `nostable-*`
   keys never beat: they are per test or per process, and a beat under them would keep a fixture's dead holder alive.
2. **A task / pinned / scratch lease is not stale while its session beat is younger than the lease's own idle
   threshold** (`leaseIdleMin` 45 with a dead owner pid, `leaseOwnerIdleMin` 90 with a live one,
   `leaseScratchIdleMin` 15) - also past `leaseMaxIdleMin`, where the holder is told once instead
   (`lease-idle-cap` notice). `why` gains `session alive`; `who` and `status -Json` expose `holderAlive` and
   `sessionIdleMin`. Land and pre-gate leases stay bound to their land process.
3. **No involuntary end of a lease agentq judges alive.** Every path honours the one `stale` verdict:
   - a foreign `unlease` (with or without `-Force`) of a lease that is not stale is refused with exit 3
     ("STILL ALIVE"), journalled `lease-break-refused` at most once an hour per lease;
   - `reap -All -Apply` lists but skips it; `lease -Reclaim` only takes a lease kept by nothing but a chat grace;
   - the inline dead-owner takeover in `lease` no longer takes a lease whose slot or session is still active (a land
     lease is still reclaimed at once); a dead owner's lease is reclaimed by the stale path, journalled
     `lease-dead-takeover` with `via=stale`;
   - REAPABLE (`status` text and `reapableLeases`) lists stale leases and only the caller's OWN idle ones;
   - `agentq-reclaim -Apply` releases only what `status -All -Json` calls stale, and passes `-ForceLive` only for a
     provably live owner pid;
   - `-ForceLive -Reason` stays the one deliberate override (journalled `lease-forcelive`; the holder is notified).
4. **The holder is told before its record goes.** The notice is written before the record is removed, so there is no
   moment at which the slot is free and its holder has no word of it.
5. **Slot-writing verbs verify the writer** (`Assert-SlotWriter`: `commit`, `publish`, `run`; `renew` only refreshes a
   heartbeat and stays open to `renew -LeaseId` from anywhere). Refused
   (exit 3, `slot-write-refused`): a slot with no lease, a quarantined slot (B2), and any caller that is not the
   holder - always an ex-holder of that slot. Allowed: a caller that shares the holder's agent host (a subagent,
   ADR 0013), or declares `AGENTQ_SUBAGENT_PARENT=<holder session>`; a process-scoped `nostable-*` key cannot be
   verified and is allowed with `slot-write-unverified`. `AGENTQ_NO_SLOT_WRITER_CHECK=1` is the journalled escape.
6. A call that judges a lease (`unlease`, `sweep`, `reap`, `break`, `quarantine`) no longer renews the lease of the
   slot it runs in.

Rejected: re-anchoring a session's leases to the current host pid. It rewrites live sessions' lease records from
another process, and the session beat gives the same protection without touching them.

### Slots (B2)

7. **A slot holding someone's live work is never handed to a new lease.** A record `<LDir>/<repo>/<slot>.quarantine`
   (not `*.json`, so no lease reader parses it) quarantines a task / pinned / scratch slot when:
   - its lease ends UNDER its holder (`lease-break`, `lease-reap`, `lease-expire` by another session) while the tree
     holds uncommitted work, AND either agentq still judged the holder alive (a `-ForceLive` steal) or the tree was
     written within `slotFreshWorkMin` (a live writer agentq's clocks did not see - WS9 in task-10). Written BEFORE
     the lease record is removed. A holder agentq judged gone (stale) whose tree nobody has written for that long is
     taken over as before: backed up (proven) before the reset, journalled, and told the restore command - the
     AGENTS.md take-over contract, which keeps the pool from shrinking by every abandoned tree;
   - a new lease cannot set it up while its tree holds work or is broken (no valid HEAD, files in it);
   - it has no lease but its tree was written within `slotFreshWorkMin` and its last holder did not give it back
     with `unlease` (the old "try it last" deferral handed it out when nothing else was free).
8. Allocation skips a quarantined slot (`slot-quarantine-skip`); a lease that NAMES it is refused at once (exit 3,
   `lease-refused-quarantine`) instead of waiting out the legacy 60-min bound, and the give-up message of an unnamed
   lease names it. Its HOLDER (same session, or the chat that rented it) gets it back AS IT IS - no backup round-trip,
   no reset, no branch switch - and that lifts the quarantine.
9. The quarantine also lifts (journalled `slot-quarantine-lift`) when the tree is clean or the directory is gone; when
   `agentq recover -Apply` restored one of its backups into another slot (after a fresh backup of the tree, never
   while it is being written); by `agentq quarantine -Repo r -Slot s -Lift -Reason '...'` (backup first; refused
   while the tree is being written unless `-Force`; the holder is notified); and, as the pool's safety valve only,
   after `slotQuarantineMaxHours` (6, 0 = never) with no write in the tree and no beat from the holder session,
   after a proven backup. An unreadable record keeps the quarantine (fail closed).
10. It is visible: `status` (`== SLOT QUARANTINE`, JSON `slotQuarantine`), `who`, `agentq quarantine [-Json]`, and a
    notice to the holder with the command that takes the slot back.
11. `Backup-Slot` of a slot directory that is not a worktree and holds nothing but `node_modules` / `.copilot-tmp`
    returns "nothing to save" instead of throwing, so `Initialize-Slot` rebuilds it (the scratch-1 class).

### Land (B3-B6)

12. **The topic ref is resolved by ancestry** (`Resolve-LandTopic`, after fetching `origin/<topic>`): equal or one
    side contains the other, the descendant lands; a rebase that kept the same patches lands the local tip; a real
    divergence is refused with exit 5 (`land-topic-diverged`), naming both tips and `-Ref`. `land -Ref <ref>` chooses
    explicitly. A land that would pick nothing while `origin/<topic>` still has unlanded commits is refused with exit 5
    (`land-empty-refused`) - never a success.
13. **The land lock is never held for a slot the land cannot get.** The `land` role is exempt from the slot share.
    At `landCapacity` 1 a waiter is not granted `land:<repo>` while a LIVE land process holds the land slot
    (`landSlotAdmission`, journalled `land-slot-wait`); a dead land owner's slot is reclaimed at once (backed up). The
    wait for the slot inside the lock is bounded by `landSlotWaitMin` (30 -> 2) and the ticket heart-beats from its
    acquisition. The memory sample behind the share expires after `memInfoTtlSec` (15), so `status` and enforcement
    judge the same machine, and the share line prints its inputs.
14. **A holder whose gate or push is running is never reaped.** The stall reaper reads the journal by repo NAME, measures
    from `acquired`, and keeps a holder whose own gate ticket is alive (`gateFor` links it, and the in-lock gate ranks
    `high`) or whose own declared window (`land-gate-progress` / `land-push-progress` `until`) has not passed. FUTILE
    counts only the holder's own topic's failures since it acquired the lock - environment failures and absorbed
    members' faults never. A reaped holder notices at its next checkpoint (before the slot, the merge, the gate and the
    push), gives its slot back and exits 3 (`land-ticket-lost`); it never polls without a ticket.
15. **An environment failure is exit 12, never a conflict** (`land-push-env`): a pre-push that could not run its tool
    (`environment, not a budget verdict`, os error 448, `ERR_INVALID_PACKAGE_CONFIG`, `xargs: <tool>: Permission
    denied`, plus `landPushEnvPatterns`). It is not retried as a flake, not quarantined, and not blamed on a member;
    the holder's own topic is retried alone once and absorbed members are requeued. A holder whose process cannot read
    the toolchain (`landToolchainProbe`, default `typescript`) absorbs no topic touching `landHookToolchainPaths`
    (`land-batch-skip-env`), and its own such topic is refused before queueing with exit 12. RedirectionGuard is a host
    mitigation: agentq never bypasses it, it routes around the process that has it.
16. **A stale-base member is refused alone.** The revert guard attributes each reverted path to the members whose own
    commits touched it; only those are refused (exit 7, with their own reason), and the rest of the batch lands.

## Consequences

- An app restart, a fresh tool-call process or a detached task can no longer end a lease whose holder is working.
  A crashed conversation still loses its lease once its session and its slot have both been quiet past the threshold.
- The scheduled reaper keeps calling `agentq unlease`; for a live holder it now gets exit 3 (also with `-Force`). Its
  owner can read `holderAlive` from `status -All -Json` instead of guessing from the pid.
- A live conversation can keep an idle slot past the 6 h cap; it is told so once.
- A slot whose lease was broken with work in it is out of the pool until its holder takes it back or the work is
  saved elsewhere (bounded by `slotQuarantineMaxHours`). Under pressure an operator lifts it explicitly.
- A topic with a diverged local and published tip, or an empty land of a published topic, now fails loudly.
- A conversation that kept writing in a slot after its lease ended gets exit 3 from `commit`, `publish` and `run`
  there until it takes the slot back (`agentq lease -Repo <clone> -Slot <slot> -Branch <its branch>`). A slot
  quarantined for it, or holding its own fresh work, is handed back as it is.
- A suite that points `AGENTQ_HOME` at a throwaway store and runs one of those verbs inside a leased checkout must
  point `CODAI_WT_ROOT` at a throwaway root too, or the check judges the slot against a store where nobody holds it
  (`journal + land priority`, `fair share`). The land gate itself is unaffected: land, pre-gate and release slots are not checked.
- Raw git in another session's slot still cannot be stopped from agentq in Copilot-app sessions: the PreToolUse
  guard does not run there. Wiring the guard into the app is a separate owner decision.

## Contract changes (pinned by suites)

- A dead owner pid with a recently touched slot is no longer taken over inline (`dead takeover` a0/a).
- Fresh unsaved work in the only free slot is no longer handed out (`lease fresh work` B/C).
- `agentq-reclaim` releases only what agentq judges stale (`agentq reclaim` l).
- A commit in a slot nobody leases is refused (exit 3): `shared commit` case 2 now leases its slot to the committing
  session first, so it keeps judging the shared-clone guard on a real leased slot.
- `land precheck` case 4: a diverged rebased local topic is exit 5 until `-Ref` chooses.
- New exit code 12 for `land` (environment push failure); `docs/agent-contract.md`.
- `worktree v2`, last check (not a fix of this ADR; found red while proving it): it asserted that a lease REFUSES an
  unavailable origin - a3436582's `throw "... Cached refs cannot be used for a fresh checkout."` (2026-12-05).
  93f4f507 (2026-12-20) replaced that throw on purpose with a warning and a `lease-fetch-failed` row marked
  `nonFatal`, stating its intent in the code: "the FATAL part was the real defect ... a failure that WARNS and
  continues on cached refs ... what must never happen again is a lease that cannot be taken because the network was
  slow" (measured 2026-12-16: six rc-124 fetch failures in ~15 min across three repos). The check was never updated,
  so the suite was red on main from 2026-12-20 (VERIFIED identical on the unmodified engine). It now pins the 12-20
  contract - exit 0 on cached refs, the warning, the non-fatal journal row - and weakens nothing: the deploy check
  beside it still refuses, because for a deploy freshness IS the work.

## Compatibility and rollout

Every new piece of state is additive: `sessions/*.beat`, `leases/<repo>/<slot>.quarantine`, optional ticket fields
(`landRef`, `gateFor`), optional status/who fields and new journal events. A process still running the previous
install ignores them (it would treat a quarantined slot as free, and back its tree up before resetting it, as before).
So does a rollback: after one, list the `leases/<repo>/*.quarantine` records by hand - the verb that shows them is
part of this change - and tell their holders. Lease, ticket and journal formats are unchanged, so leases, tickets and
queues taken before the install stay valid across it.

Suites (each red on the engine before its fix): `lease session liveness`, `slot quarantine`, `land topic ref`,
`land share lock`, `land holder reap`, `land batch faults`, plus the cases added to `agentq reclaim`.

## Addendum 2026-12-25 (P1): liveness survives an app restart; a stable conversation never adopts a chat

### Context

~22:28Z the Copilot app restarted (`copilotapphost` start time). Every app session kept its conversation id but got a
new agent-host process, so every app lease's owner pid died at once. The B1 session beat only moves when the session
makes a working agentq call, and most sessions had not made one yet: `agentq since` listed almost every live slot as
owner-gone/STALE and "BREAKABLE NOW", and the dead-owner takeover could reset any clean one. Reaping mid-work forced
recover dances and had already hit codai/task-1.

23:03:08Z the old engine's D7 chat hand-back gave WS6's live codai/task-3 (session 73c880b7) to `term-70088`, the
owner's VS Code agent doing WS4 work. Three facts combined:
- The VS Code guard hook writes its chat id (c3996c6b) to the machine-wide `chats/.last.json`.
- Every agentq call adopts that hint as "my chat" while it is under 30 s old (`Get-CurrentChatId`), so app sessions'
  leases were recorded with the VS Code chat, and that chat's binding made WS6's lease look like the VS Code agent's
  own slot.
- D7's only safeguard, "the recorded owner pid is gone", proves nothing after a restart: every app lease had one.

### Decision

7. **The app's own session record is a session clock.** For a stable (GUID) session id, agentq reads
   `<root>\<session id>\events.jsonl`, which the app appends on every turn and tool call whether or not the agent called
   agentq. The roots are every `CopilotCodingHome\*\session-state` and `~\.copilot\session-state`, or the `;` list in
   `AGENTQ_SESSION_STATE_ROOTS` (the suites point it at a fixture). The newer of the B1 beat and that file's mtime is
   the session clock, judged against the lease's own idle threshold exactly like the beat (read once per session per
   process, cached 30 s). `status` labels such a lease `session` instead of owner-gone, and `who`/`status -Json` say
   which signal kept it (`sessionVia`: `beat`, `events` or `restart grace`).
8. **Restart grace.** For `leaseRestartGraceMin` (30) after the newest start of an `appHostProcessNames` process
   (`copilotapphost`), a lease is kept whatever its clocks say if all three hold: its owner pid is dead, it was created
   before that start, and the app still has its session-state directory. Past the grace its own clocks decide again. A
   key the app cannot know (`term-<pid>`, `nostable-*`, any non-GUID id) gets no grace.
9. **A stable conversation is its own chat.**
   - (i) `Get-CurrentChatId` returns nothing for a GUID session, so it never adopts a hint written by another
     conversation's hook. An explicit `AGENTQ_CHAT_ID` still wins.
   - (ii) A lease recorded under a GUID session is never "chat-mine" for another caller (`Test-LeaseChatMine`), so no
     chat hand-back can move it. Only its own session id takes it back (`Test-LeaseMine`).
   - Window and process keys keep the hint exactly as before: a reloaded VS Code window still gets its slot back.

Rejected:
- Rewriting live leases' owner pids after a restart. That means another process editing live records, and the session
  record gives the same protection read-only.
- Disabling fair share as the interim knob (`AGENTQ_NO_FAIRSHARE`). It is a per-process environment variable, so it
  cannot protect other sessions' leases, and it would also switch off the slot and land share it exists for. Not
  applied (coordinator agreed).

### Consequences

- Nothing new is written: the session-state files are only read, and no lease, ticket or journal format changes.
- An app session deleted from the app loses its directory, and with it the grace and the events clock. Its lease then
  ages out like any other.
- A session that is alive but silent past its lease's own threshold (no turn, no tool call) is still not kept. That
  is the same rule as the beat.

### Tests

Suite `restart liveness` (`ps/tests/test-lease-restart-liveness.ps1`, 17 checks; 10 FAILED on the engine before the
change):
- L1-L4 pin the events clock, its control, the restart grace and the no-grace case for an unknown session.
- L1e reproduces the 00:04Z reclaim: an unpinned lease by another session must not take a live app session's slot.
- H1 reproduces the 23:03:08Z hand-back: an app session's lease bound to chat C with a dead owner pid, and a
  `term-<pid>` caller whose chat is C. The caller now gets another slot.
- H2 is the control: a `term-<pid>` lease bound to C is still handed back to C.
- H3 pins that an app session never adopts the machine-wide hint.

Config: `leaseRestartGraceMin` (30; 0 disables the grace) and `appHostProcessNames` (`["copilotapphost"]`).
## Addendum 2026-12-25 (post-install #1): the in-lock gate goes first; a land's source slot is the caller's own

### Context

- **Priority inversion on `verify:<repo>`.** B4 made a land holder's in-lock gate (`gateFor` = its land ticket) rank at
  least `high`. That did not keep it first:
  - ~00:05Z land:codai had been held 54 min while its gate (prio 60) sat behind pre-gates of other topics (prio 65-75).
  - ~00:56Z it sat at wait#7 behind six pre-gates.
  - Only hand `agentq bump`s, and later a journaled watcher doing the same, moved it.
  - Two mechanisms caused it:
    - Starvation promotion lifts every waiter one class per `starvationPromoteMin`, so long-waiting pre-gates reach
      `critical` too, and on a class tie the OLDER ticket wins.
    - With capacity of 2 or more, fair share (ADR 0014 D4) refused or filtered the holder's session at its share, so
      its gate was not ranked at all.
- **A land adopted a foreign source slot.** `Invoke-Land` took as its source lease whichever task lease's path
  contained the cwd, whoever held it. At 00:28:39Z d2fe24a2 ran a land from codai/task-10 after 9c2f8fb3 had taken
  that slot. The land ticket then carried 9c2f8fb3's claims and lease time.

### Decision

10. **A land holder's in-lock gate is admitted before every other waiter of its resource.**
    - `Sort-InLockFirst` moves tickets with `gateFor` to the front, keeping the relative order of the rest. It runs
      after the priority sort and again after the fair-share round robin.
    - The in-lock gate is exempt from the per-session share, both the refusal and the filter.
    - `status` ranks with the same function.
    - `New-Ticket` publishes the gate's ticket with `gateFor` already in it. The class wrapper writes its fields after
      a git call, seconds on a loaded box, and the gate must not rank as a pre-gate for that window.
    - This is safe because there is at most one in-lock gate per repo: `land:<repo>` has one holder, and a batch is
      landed by one holder.
11. **A land's source slot is the caller's own lease.**
    - A cwd lease that is not the caller's (`Test-LeaseOurs`) is reported on stderr and journaled as
      `land-src-foreign` (slot, holder). The caller's own oldest task or pinned lease is used instead.
    - The branch checked out in the cwd stays protected from the post-land reap: it is a live checkout either way.

Rejected:
- A config-only purpose or lane priority map. None exists: both gate kinds use `-Lane gate`, and effective priority is
  class + lane + prio + bump + aging.
- Holding new pre-gates while a land holder waits for its gate (the coordinator's alternative). Pinning the gate first
  gives the same guarantee without idling capacity that the pre-gates could use.

### Consequences

- While its gate runs, a land holder's session can hold one slot over its fair share. That is the slot that unblocks
  every land of the repo.
- No format changes. `gateFor` was already a ticket field (B4); it is now present from the ticket's first write.

### Tests

- Suite `verify in-lock first` (`ps/tests/test-verify-inlock-first.ps1`, 14 checks) judges the journal's `acquired`
  order, never wall clock.
  - S1: capacity 1 with starvation promotion.
  - S2: capacity 2, where the holder's session already holds a slot.
  - On the previous engine it fails 7 checks, with order `s1 holder -> land pregate b -> land pregate c -> land gate a`.
- Suite `claims` case 6: a land run from another session's slot carries the caller's claims and journals
  `land-src-foreign`. It fails both checks on the previous engine.

## Addendum 2026-12-25 (B5'): a restricted land proceeds when the repo's hook accepts an exact-tree verdict

### Context

- B5 shipped with the release installed at 11:03:43Z (30eded03f36e). The install merge put
  `landHookToolchainPaths.codai = ["apps/**","packages/**"]` into the live config, and B5's up-front refusal then
  refused every codai land touching apps/ or packages/ from a restricted-token process (Windows RedirectionGuard,
  os error 448): five lands in three minutes, 11:10-11:13Z (`land-push-env-refused`). Every agent process on this
  host is restricted. The live key was set to `[]` at 11:15:42Z.
- B5's premise was that such a push can never succeed. It was already failing before the release, at the push:
  codai's pre-push ran `build-perf.mjs check --fast` unconditionally and refused its exit 3 ("environment, not a
  budget verdict"), and on 12-23 a land went through only by pushing with HUSKY=0.
- codai 67b9d97d changed the hook: build-perf's exit 3 is accepted only when a cloud gate:land PASS is recorded for
  the EXACT pushed tree, whose own evidence still judges as a pass attesting that tree
  (`node scripts/ci/cloud-gate-verdict.mjs verify --tree T`). Never on an env switch.

### Decision

- Config `landPushVerdictCheck` { repo: "<command with {tree}>" } names the repo's check. It runs in the land slot
  (cmd /c on Windows, sh -c elsewhere, 120 s cap) and exits 0 only when the hook will accept a push of tree {tree}
  from a process that cannot run the local toolchain. codai declares the command above.
- A repo with a check:
  - a restricted caller whose topic touches the toolchain paths is NOT refused up front; the land proceeds and says
    so (`land-push-env-deferred`);
  - a tree that is green in the ledger but has no verdict is gated again instead of skipped
    (`land-gate-green-no-verdict`): a ledger hit (an unrestricted gate, a reused verdict) leaves no exact-tree
    verdict, and skipping would only move the refusal to the push inside the land lock;
  - before the push, the check runs on the land slot's `HEAD^{tree}`. A verdict: the push goes, journaled with the
    tree (`land-push-env-verdict`). None: nothing is pushed, exit 12 (`land-push-env-refused`, `phase: push`),
    nothing quarantined, absorbed topics back to the queue unblamed - the B5 exit-12 path.
- A repo without a check keeps B5 exactly: the up-front refusal (exit 12) and the batch filter.
- Unchanged: the batch filter (a restricted holder does not absorb toolchain topics, check or not), and the
  host mitigation is never bypassed - the hook still makes the decision; agentq only refuses a push the hook would
  refuse.

### Consequences

- Fails closed: a missing check script (a repo whose main predates it), a timeout, a malformed tree or any error is
  "no verdict", i.e. exit 12 without a push. Only a pass is memoized per land process.
- Install order: this needs codai 67b9d97d on codai's main first. The install merge unions arrays, so it restores
  `landHookToolchainPaths.codai`; with the check declared and the script present, codai's restricted lands then
  work end to end.

### Tests

- Suite `land batch faults` E5-E7 (the fixture hook accepts a verdict recorded for the exact pushed tree, the fake
  gate records one on a pass when `FAKE_GATE_VERDICT_DIR` is set):
  - E5: not refused up front; lands on the recorded verdict; `land-push-env-verdict` names the tree;
  - E6: the gate records nothing: refused at the push, exit 12, no push attempted, not quarantined;
  - E7: a green tree with no verdict is gated again and lands on the verdict that run recorded.
- On the previous engine E5-E7 fail 7 checks (all refused up front). With the green-skip guard removed (mutant) E7
  fails: the gate is skipped and the push is refused.
- E4 (no check declared) is unchanged: refused up front, exit 12.

## Addendum 2026-12-25 (BROKEN slots): a tree no lease can set up is quarantined on sight, before any lease fails on it

### Context

- B2 (suite `slot quarantine` Q12) quarantined such a slot only AFTER the first lease handed it had failed: Backup-Slot
  threw "no valid HEAD", or Initialize-Slot threw "not a worktree of <main>". Every broken tree cost one failed lease.
- A slot directory holding its own clone (a `.git` DIRECTORY) was never quarantined at all. It reads as a clean tree,
  so the failure path did not quarantine it, and every lease handed it failed ("directory exists but is not a worktree").
- The coordinator asked (cb77b29d's report): skip invalid slots and report them as BROKEN.

### Decision

- **A broken tree is recognized before any setup, from the file system alone.** `Get-SlotBrokenReason` (no git spawn,
  so the allocator can ask it for every free candidate of every lease) names why a slot directory can never be set up
  as a worktree of the shared clone:
  - it holds entries but no `.git`. What Initialize-Slot discards (node_modules, .copilot-tmp) does not count, and an
    EMPTY directory is still set up as before (Q7);
  - its `.git` is a directory: a separate clone, not a worktree of the shared clone;
  - its `.git` file names no gitdir, a gitdir that is gone, or a gitdir without HEAD.
- **Such a slot (task, pinned, scratch) is quarantined for its last holder, as BROKEN, files kept.** The quarantine cause
  starts with `BROKEN:`; `slot-broken` is journaled once per slot per process. An unnamed lease skips it and takes the
  next slot. A lease that names it is refused at once, exit 3, with the reason. Its holder gets it back AS IT IS only by
  naming it: an unnamed lease asks for a slot it can work in.
- **A BROKEN quarantine is not lifted automatically while the tree is still broken**: not as "clean" (a standalone clone
  reads clean), not by the abandonment valve. It ends when the directory is repaired or removed, or by hand
  (`agentq quarantine -Lift`, backed up first, as before).
- `status` caps the quarantine cause at 110 characters so its column always fits: `Format-Table -AutoSize` drops a
  column that does not, and a long BROKEN reason (a deep path) took the label with it. `agentq quarantine` and `who`
  print the cause whole.

Rejected: a separate BROKEN state recomputed on every read, with no record. The B2 quarantine already gives a
broken tree what it needs - out of allocation, shown by status, `who` and `agentq quarantine`, the holder told,
never lifted blind - and a second mechanism would have to repeat all of it.

### Consequences

- No lease fails on a broken tree any more; the first one handed it used to.
- Contract change: a lease that NAMES a broken tree is refused before setup (exit 3, BROKEN and why) instead of failing
  inside it, and no `lease-failed` row is written for it (Q12a, Q12c).
- Land, pre-gate and release slots are unchanged: they are machinery, reset by design, never quarantined.
- No format change: the record is the B2 quarantine record; `slot-broken` is a new journal event.

### Tests

Suite `slot quarantine`:
- Q12 (contract updated): a lease naming a tree whose `.git` names a gone gitdir is refused before setup (exit 3, BROKEN
  and why) with no `lease-failed`; the slot is quarantined with its files; the next lease is refused as QUARANTINED;
  it is never lifted blind.
- Q14 (new): an unnamed lease skips a tree with files and no `.git` and a standalone clone (both untouched for an hour,
  so the fresh-work rule is not what keeps them out) and gets scratch-3, with no failed lease; both are quarantined as
  BROKEN with their files kept; the clean clone stays quarantined on the next lease; status shows BROKEN.
- On the previous engine 6 checks fail (Q12a, Q12c, Q14a-d): the named lease fails inside setup, and the unnamed leases
  are handed the broken trees and fail - the second one on the standalone clone the release never quarantined. With the
  lift guard removed (mutant) Q14c fails: the clean clone is lifted.

## Addendum 2026-12-25 (release-slot-at-land-queue): a queued land gives back a clean task slot whose topic is on origin

### Context

- A land queues for minutes to hours: behind the land lock, behind the verify queue, behind a wave the coordinator
  orders. Its source slot stayed leased through the whole wait, though the land no longer needs it once the ticket is
  queued: the pre-gate ran before the ticket (post-install #1), and the in-lock gate and the merge run in the `land`
  slot.
- So every queued land held one task slot idle. A lease asked for meanwhile waited for a slot nobody was using.
- The coordinator approved the release (ba444d3f, 2026-12-25) under four conditions:
  - HEAD == origin/<topic> after a one-ref fetch;
  - a clean tree, untracked files included;
  - task leases only, never pinned or scratch;
  - off by default, ON for codai at install.
- Two additions from the coordinator: the install fleet note and the release message must call out stacking
  (`-KeepSlot`), and the releases and any B1 refusals that follow them must be countable.

### Decision

- **Config `landReleaseSlot`**: `true` for every repo, or a per-repo map. Only a JSON boolean `true` turns it on.
  Absent, `false`, a string or a number is off (`Get-LandReleaseSlotOn` fails closed; `[bool]'false'` is `$true` in
  PowerShell). The shipped config sets `{"codai": true}` with its `_why_`; every other repo stays off.
- **When it is on, `agentq land` releases the caller's own source lease right after its ticket is queued** (the `queued`
  journal line), and only when ALL of these hold:
  - no `-KeepSlot`;
  - a TASK lease (Test-LeaseMine) of this session. Pinned is refused by role. Scratch, pre-gate, land and release
    leases are never a land's source lease, so they are never released;
  - the slot is ON `refs/heads/<topic>`;
  - a one-ref fetch (`+refs/heads/<topic>:refs/remotes/origin/<topic>`, 60 s cap) succeeds and HEAD == origin/<topic>,
    so every commit is on origin;
  - the tree is clean, untracked files included (Test-GitClean).
- **The release is the unlease path.**
  - Backup-Slot runs first. There is nothing to save on a clean tree; if it throws, the lease is kept.
  - Then Remove-LeaseRecord: it detaches the slot, writes slot history and journals the unlease.
  - A side file `<slot>.landreleased` {session, at, ticket, branch, sha, leaseId} goes beside the lease file.
  - It is journalled `land-slot-released` {slot, branch, sha, ticket, leaseId}.
  - With the config on, a failed condition is journalled `land-slot-kept` {slot, branch, ticket, why}. With it off,
    nothing is written.
- **The caller gets one line**: the release, the re-lease command (`agentq lease -Repo <repo> -Branch <topic>
  -Purpose '<why>'`) and the hint "Stacking another branch on this one in the same slot? Pass -KeepSlot to agentq land."
- **`-KeepSlot`** (new `land` switch) keeps the lease. It is for an agent that keeps building in the same slot after
  `agentq land`, such as a stacked branch on top of the one it lands (EB2 and EB3 do this).
- The post-land reap reads the working slots' branches AFTER the release. A released slot is detached, so it no longer
  shields the topic, which is on origin and in the land.
- If the land then fails (a conflict, a red gate), the conflict note names the release and the re-lease command instead
  of the released slot's path.
- **B1 counts the cost.** A slot-writing verb that the SAME session tries within 30 min in a slot its land released is
  still refused (exit 3).
  - The message names the release and the `-KeepSlot` hint.
  - `slot-write-refused` carries `afterLandRelease=true` and `releasedMinAgo`.
  - The coordinator counts `land-slot-released` per land window. If more than a handful of such refusals follow a
    release within 30 min, the codai default is revisited.

Rejected:
- Releasing at land success instead of at queue time: the slot would idle through the whole wait, which is the cost
  this removes.
- Releasing without the origin check (trusting the pre-gate's tree): commits only in the slot would then live only in
  a slot the next lease is handed. The coordinator's condition is that nothing can be lost.
- On for every repo: the cost shows only where the land queue is long (codai). Elsewhere a stacking agent would pay for
  it with nothing gained.

### Consequences

- A codai session that lands a published topic from a clean task slot gives the slot back at queue time. If it needs
  the topic again, it re-leases any free slot with `-Branch <topic>`.
- Contract change: with `landReleaseSlot` on, `agentq land` can end the caller's task lease. Agents that stack in the
  same slot must pass `-KeepSlot`; the install fleet note says so.
- No format change.
  - Lease, ticket and quarantine records are unchanged.
  - `.landreleased` is a new side file that older engines ignore.
  - `land-slot-released` and `land-slot-kept` are new journal events.
  - `slot-write-refused` gains two optional fields.
- Hot swap: a land started by the previous engine never releases. The release happens at queue time, in the new engine
  only.

### Tests

Suite `land release slot` (new, R1-R8; one shared clone `rs` with a bare origin, one session per case):
- R1: every condition holds. The land lands, the lease is released, `land-slot-released` carries {slot, branch, sha,
  ticket}, and the one-line message carries the re-lease command and the `-KeepSlot` hint.
- R2: `-KeepSlot` lands and keeps the lease, journalled `land-slot-kept` (KeepSlot).
- R3: HEAD one commit ahead of origin/<topic>. Kept, and the reason is journalled.
- R4: an untracked file in the slot. Kept, and the reason is journalled.
- R5: config off (the default). The land lands, the lease is kept, and no `land-slot-*` line is written.
- R6: a commit that the same session then tries in the released slot is refused by B1 (exit 3). The refusal names the
  release and `-KeepSlot`, and `slot-write-refused` carries `afterLandRelease`/`releasedMinAgo`.
- R7: a pinned slot is kept even though every other condition holds, journalled "task leases only".
- R8: a land started from a scratch slot never releases it.
- Red first: the same suite against the previous engine (53b91b4413, which has no release and no `-KeepSlot`) fails
  11 of its 22 checks: R1 3, R2 2 (`-KeepSlot` is an unknown argument there), R3 1, R4 1, R6 3 (the late commit
  succeeds), R7 1. R5 and R8 pass on both engines by design, because they pin what must NOT change: config off, and a
  scratch slot is never released.
- Mutant (the role check removed, scratch admitted as a source lease): R7 and R8 fail (4 checks), R1-R6 pass.
