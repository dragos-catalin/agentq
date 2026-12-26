# Changelog

All notable changes to `@codai/agentq`. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased] - ps scheduler v3 (ADR 0002)

### Fixed

- **A land hold can be bounded: past `landHoldTimeoutMin` the holder gives the lock up and its re-run re-queues at the
  HEAD - default OFF (2026-12-26, coordinator 56d6cfca, throughput 3, ADR 0029).** A holder whose gate never comes
  back held land:<repo> with no bound: no reaper touches a live holder with a gate in flight.
  - With `landHoldTimeoutMin` > 0, a holder past that many minutes of hold (from the grant) is broken (`land-hold-timeout`,
    then `break`) unless its own push is in flight; it stops at its next checkpoint (exit 3).
  - The re-run of the same topic ranks from its first queue time (`rankFrom`, seq 0, its bump kept; `land-requeue-head`,
    once, within `landHoldRequeueMin` 120). `created` is untouched, so no wait metric is inflated.
  - Shipped OFF (`landHoldTimeoutMin: 0`); switch on only after a day of `land-hold-long` data (proposed 45).
- **A HOLD reads "held Xm, waited Ym", and a hold past 30 min is announced (2026-12-26, coordinator 56d6cfca,
  throughput 1 + 2, ADR 0028).** The status row printed the ticket's AGE as the hold, so a 90-min wait and a 4-min hold read as
  "FLEET has held land:codai for 94 min".
  - `status` (text and `-Json` `heldMin`/`waitedMin`/`hold`) and the waiter's "held by" line now measure the hold from
    the grant (`acquired`) and the wait from the queue.
  - A land holder past `landHoldAlert.minutes` (30) of hold raises ONE `land-hold-long` journal line per `everyMin`
    (15) for the whole queue. A stamp per ticket, under a mutex, keeps it to one. The holder's session and every
    `notify` session (the coordinator) get a notice.
  - It never breaks anything: a long hold may be a long gate.
- **A hollow pnpm slot gets a donor's node_modules, and slot prep never runs in the cloud (2026-12-26, coordinator
  56d6cfca GO request "(2) hollow slots", ADR 0027).** 12 of 28 codai slots had no `node_modules`:
  - slot prep's install ran in the cloud (`cloudDefaultWhere: cloud`): 91 installs that day, all rc 0, all no-ops for
    the local slot;
  - an agent process cannot run pnpm at all (Windows RedirectionGuard, os error 448);
  - the prep record still said ready.

  The first commit then failed, because codai's prettier probe read `missing` and its `pnpm exec` fallback could not
  start. The fixes:
  - **Clone from a donor.** A hollow slot first gets the node_modules of a donor slot: identical `pnpm-lock.yaml` and a
    complete current install. The leasing process does it itself and never reads through a link:
    - files are hard-linked, by 8 workers: 53 s for a real 134k-file codai tree, 479 s single-threaded;
    - links are recreated with the donor's own targets;
    - pnpm's state files and `.bin` shims are rewritten to the slot's path.
  - **All or nothing.** A marker is written first and `.modules.yaml` last, a failed clone is removed with a link-safe
    delete, and a `node_modules` the clone did not start is never touched. Journal: `slot-prep-cloned`.
  - **Prep stays local.** The repo's prep script runs with `AGENTQ_WHERE=local`; the generic install uses
    `-Where local`.
  - **Readiness is truthful.** A pnpm slot with no `node_modules` after prep is never ready, and the record says why.
- **A dead job names its cause: one killed with its agent host reads "re-run it", not a bare `dead` (2026-12-26,
  coordinator 56d6cfca, ADR 0026).** Every tool-call shell of the Copilot app runs in its own kill-on-close Windows job
  object (breakaway not allowed), and a `job-start` runner stays in it. So an app restart, or the app shutting down one
  session, kills every job that session started. The 05:58Z restart killed two KI-36 jobs that way, and both read as
  plain `dead`.
  - `job-start` records the agent host (the nearest ancestor among agentq's `AgentHostNames`, with its pid and start
    time), its job-object scope and the boot time.
  - A dead runner (no `EXIT=` line) is classified `host-reboot`, `host-exit`, `host-exit-inferred` (an older row with
    no host fields, whose every live agent host is newer than its last output) or `unknown`.
  - `jobs list` shows `DEAD[host-exit]`. `jobs show` and `wait-job` print the evidence plus "not a verdict on the work:
    re-run it" for a host cause.
  - The status notice now lists stored `dead` rows with their cause. It is still read-only.
  - The reapers (agentq-sync, `jobs reap`, `jobs orphans -Kill`) store `deadCause`/`deadEvidence` and journal ONE
    `job-dead` line per job.
  - The state stays `dead`: the hub takes exactly six states, and the new fields are not mirrored.
  - Also fixed: a reaped runner whose log HAS the `EXIT=` line is stored `done`/`failed` with that code, not `dead`.
  - test-jobs +15 checks (red on the batch-3 tools: 9 fails, then the missing classifier); test-jobs-since +2 (red: 2
    fails).

- **An install never changes an existing live config key silently: it refuses unless the key is accepted (2026-12-25,
  coordinator ba444d3f, ADR 0025).** `ps/install.ps1` merges the checkout's `agentq-config.json` into the live one, and
  three merge rules CHANGE keys the live copy already has: an array grows, `landGate` is checkout-owned, and a shape
  change propagates. The live copy is where deliberate mitigations live. At the P1 install `landHookToolchainPaths.codai`
  was emptied to `[]` by hand, and the next install's union would have put `apps/**`, `packages/**` straight back,
  printing only one `added ... +=` line.
  - Before anything is copied or gated, the installer now diffs the merged config against the live one. Every existing
    key the merge would drop or change is named by its dotted path. Unless each is named in
    `-AcceptConfigChange <path>[,<path>]` (exact paths; a parent does not cover its children), the install is REFUSED:
    exit 4, nothing written, nothing gated.
  - Accepted changes print `config: ACCEPTED <path>: live -> merged`, and the manifest records them
    (`configAccepted`). `-Check` prints a `CONFIG:` line per change, ahead of `DRIFT:`.
  - Nothing is loosened: new keys are still added freely, local values are still kept, and the merge writes exactly
    what it wrote before. `agentq-install-sync.ps1 -Apply` inherits the refusal, which shows in its log.
  - Install suite 3g: red 9 -> 64/64. The existing merge cases 3c-3f now pass their accept explicitly; their
    assertions are unchanged.
  - The batch-3 install is the first through it: `-Check` lists exactly `gateSuites.agentq` (the batch's 3 new
    suites) and `landHookToolchainPaths.codai` (`[]` -> `apps/**`, `packages/**`, decision (g) = RESTORE).

- **`agentq doctor` says "not judged here" instead of "broken" for a package it cannot read (2026-12-25, ADR 0024
  section 4).** `empty-package-store` used `File.Exists`, which swallows every error. So:
  - a package behind a pnpm link that a restricted process may not traverse (os error 448) read "missing";
  - a store the process could not even list was skipped silently as "no store".
  - Each miss is now read once more. A 448 makes the entry NOT JUDGED, and so does an unlistable store: one `warn`
    row with the count and the slots, plus a summary suffix, never counted as broken.
  - Real misses (file not found) still FAIL.
  - Live, same day: 32 findings real, 1 entry and 1 store (gta-nexus/task-2) not readable. This corrects the earlier
    reading that the post-install FAILs were 448 false positives; only one was.
  - Doctor case 3b uses a real junction.

- **git-publish and git-wip-snapshot run their secret scan with an rg that RUNS here (2026-12-25, ADR 0024 section
  3).** Both called bare `rg`, which on the fleet's host is the WinGet `Links\rg.exe` symlink. A restricted process
  cannot execute it (os error 448), and PowerShell reports the failed start as "StandardOutputEncoding is only
  supported when standard output is redirected". Both tools died in every restricted process; suite `devbox tools`
  was 24/31 in the P1 full run.
  - New `ps/bin/runnable-tool.ps1` `Resolve-RunnableTool` judges each candidate by RUNNING it: every match on PATH,
    then the WinGet package exe, which is the file the link points to.
  - When none runs it throws. A secret scan must never read "could not run" as "nothing found".
  - `devbox tools`: 34/34 in a restricted process with the blocked link first on PATH (31 + 3 resolver checks).

- **The land slot's deps follow main's lockfile, and an install that cannot run here defers to a gate that installs
  (2026-12-25, F3, coordinator ba444d3f, ADR 0024 section 2).** `agentq land` installed the merged lockfile in the
  land slot only when the TOPIC changed a lockfile. EB3's codai land exited 10 in 1 s because pnpm cannot start in a
  restricted process (os error 448). The one-off AGENTQ_NO_LAND_INSTALL=1 that let it through then left the land
  slot's node_modules behind main (apps/hub -> @codai/providers), with nothing to notice.
  - Every successful install writes a stamp, `git rev-parse --git-path agentq-deps.json` in the land slot:
    `{lockfiles: {path: blob}, at, session, cmd}`. A stamp that names other blobs than HEAD's lockfiles installs
    even when the topic changed no lockfile.
  - A repo with no stamp yet keeps the old trigger, unless it declares landInstallInGate. So the change adds no
    install that a restricted process could fail on.
  - AGENTQ_NO_LAND_INSTALL=1 is journalled now (`land-install-skipped`) and leaves the stamp stale.
  - New config `landInstallInGate` (codai: true): the repo's gate installs the exact lockfile itself.
    - An install there that fails with the 448 signature is skipped and journalled (`land-install-envblocked`). The
      stamp is not advanced.
    - The gate's PASS then counts only from a cloud run that attested the exact tree. A local gate run on stale deps
      exits 10 (`land-deps-stale-local-gate`) before the red/infra read, so nothing is quarantined. A green-ledger
      entry not verified by an attest no longer skips the gate.
  - Undeclared repos, and failures without the 448 signature, exit 10 as before.
  - No scheduled resync task (coordinator, F3.3): the first unrestricted land resyncs.
  - Suite `land install` cases 4-10. 10 checks fail on the engine before this change.

- **A gate verdict is credited only to the tree its evidence attests (2026-12-25, P1, coordinator ba444d3f,
  ADR 0023).** The codai pre-gate of `retention-budget-sweeps` credited tree 23f233c2 while its cloud run attested
  main's 31dec912. The lander had checked out a new branch at origin/main in its own slot 7 s after the pre-gate
  detached it. The false credit skipped the in-queue gate and every pre-push gate. Only the 448-restricted push's
  exact-tree verdict lookup stopped it.
  - A pre-gate PASS or FAIL counts for tree X only when the evidence names X:
    - every cloud job of the gate attested X (the first `[devcloud] attest … tree` after each
      `[agentq-cloud] queued <id>` in the gate's own log);
    - the gated slot's HEAD and HEAD reflog did not move while it ran.
  - Otherwise `land-pregate-untrusted`: no green entry, no quarantine, and the queue's land slot gates the real
    tree.
  - The in-lock gate is not pushed when its run attested another tree (`land-gate-untrusted`, exit 6, nothing
    quarantined).
  - The gate command gets `AGENTQ_GATE_TREE` (the tree agentq means it to judge).
  - The restore never moves a slot the lander moved (`land-pregate-slot-moved`), and the exit-64 retry runs before
    the restore.
  - Credits record `verified` (attest | slot-intact | land-slot). Pre-gate green entries and `land-pregate-ok`
    lines without it are no longer trusted, so each tree the old engine pre-gated is gated once more.
  - `agentq land` removes `HUSKY=0`, `HUSKY_SKIP_HOOKS`, `SKIP_HOOKS`, `LEFTHOOK=0` and an injected
    `core.hooksPath` from its own environment and journals `land-env-scrubbed`. EB3's helper had leaked
    `HUSKY=0`, and husky 9 then runs no hook.
  - The coordinator's path rule: new config `landExactTree` (shipped `{"codai": ["docs/**", "plan/**", "*.md"]}`,
    `*` does not cross directories, so only ROOT-level markdown). For a listed repo, a gate PASS that ran no cloud
    job (a local run or an own-tree reuse) is credited only when every changed path matches; otherwise the
    pre-gate re-gates and the in-lock land is not pushed (exit 6), nothing quarantined. codai's wrapper and
    pre-push hook apply the same rule (separate codai commit, landed first).
  - Gate closures work however agentq is invoked: a `GetNewClosure()` block could not see agentq's functions when
    agentq ran as `& agentq.ps1` inside a session, so a queued land died with "Test-LandSlotAdmitGate is not
    recognized" the moment it was admitted (577ce447, 16:29Z) and the wedge-reap hook failed silently. Each
    closure now captures its function (`${function:...}`).
  - New suite `land gate attest` (G1-G11, H1, Q1, S1-S2). 29 of its 42 checks fail on the installed engine 30eded03 (the 13 that pass are fixtures and controls); green 42/42.

- **A hook's infrastructure error no longer reads as a deny (2026-12-25, coordinator ba444d3f, ADR 0020
  addendum).** The Copilot app runtime denies a tool call when a preToolUse hook ERRORS (copilot 1.0.57+), and
  exit 2 is its deny code. hookc returned 3 on its own infrastructure errors, a crashed classic guard came back
  as 1, and the resident answered a crashed script with 2. Registered for app sessions (owner item A18), one
  broken install would have stopped every app session at once.
  - hookc now passes only the guard's own answers, 0 and 2. Anything else becomes exit 0, a stderr warning and
    one `hook-infra-error` journal line. A reply without a decision never reaches stdout.
  - The resident reports a crashed script as exit 1, never the deny code.
  - VS Code is unchanged: those exits were already non-blocking there.
  - New suite `hookc infra` (gcc-built client, classic and resident paths). 12 of its 16 checks fail on the
    previous client; the deny and allow cases pass before and after.

- **In a slot, destructive git belongs to the slot's current lease holder, and every git rule accepts git's global
  options (2026-12-25, coordinator ba444d3f, ADR 0020).** fda77477 reset WS4's freshly re-leased codai/task-2 with
  `git -C <slot> reset --hard origin/main`. No guard rule matched that form: each was written `git\s+<sub>`.
  - D1: one shared prefix, `$script:GitPreG`, for every git rule. It takes `-C`, `-c`, `--git-dir`, `--work-tree`
    (quoted or not), `--no-pager` and the other global options, and a quoted `git.exe` path. `git -C <clone> reset
    --hard` is now HARD-blocked like `git reset --hard`.
  - D2 (HARD) covers reset, clean -f, checkout, switch, restore, stash (push/pop/apply/drop/clear/branch), branch
    -f/-d/-D/-m/-M/-c/-C and update-ref. Aimed at a task, scratch or pinned slot, these are refused unless the payload's
    session id holds the slot's CURRENT lease.
    - The holder is: `lease.session`; or, for a window-keyed lease only, the renting `lease.chat`, or a VS Code chat
      bound to that lease before this call.
    - A stable-id lease's adopted chat never counts (P1).
    - No lease, a quarantined slot, an unreadable lease, no session id, or a path the guard cannot resolve near a slot
      is refused, with the remedy.
    - Each refusal is journalled `slot-git-refused`.
    - Option B: the holder may reset or clean its own slot when the slot is written out (`-C`/`cd`). Each such reset
      or clean is journalled `slot-git-holder`. A VS Code bare cwd never vouches. The stash traps stay for everyone.
    - The owner command-ticket overrides, as for any HARD block.
  - D4: the machine-wide chat hint (`chats\.last.json`) is written for VS Code payloads only. An app or CLI session id
    must never become a VS Code lease's renting chat.
  - App sessions do not run this guard (their runtime reads `<COPILOT_HOME>\hooks`, not `~\.copilot\hooks`). Covering
    them is the owner's item A18.
  - Suites `guard forms` (8 hard forms, 5 soft holes) and `guard` (D2 fixture, the incident replay, journal, hint,
    ticket, two mutants). On the previous guard: 7 hard forms and 5 soft forms get through, and 30 `guard` checks
    fail.

- **A slot tree no lease can set up is skipped and reported as BROKEN before any lease fails on it (2026-12-25,
  coordinator ba444d3f, cb77b29d's report; ADR 0017 addendum).** B2 quarantined such a slot only after the first lease
  handed it had failed, and a slot directory holding its own clone was never quarantined at all: it reads as a clean
  tree, so every lease handed it failed ("not a worktree of <main>").
  - `Get-SlotBrokenReason`, from the file system alone, names a tree with entries but no `.git`, a `.git` DIRECTORY,
    or a `.git` file naming no gitdir, a gone one or one without HEAD. An empty directory is still set up (Q7).
  - The allocator quarantines such a task/pinned/scratch slot for its last holder with the cause `BROKEN: <why>` (files
    kept, journal `slot-broken`). An unnamed lease skips it; a lease that names it is refused at once (exit 3, with
    the reason); its holder gets it back as it is only by naming it.
  - A BROKEN quarantine is not lifted automatically while the tree is still broken (a clean standalone clone used to
    be lifted as "clean"). `status` caps the quarantine cause at 110 characters so the column, and the label, always
    fit.
  - Suite `slot quarantine`: Q12 now pins the refusal before setup (exit 3, no `lease-failed`); Q14 (new) pins the
    unnamed skip of both kinds, the clone staying quarantined and status showing BROKEN. On the previous engine 6
    checks fail; a mutant without the lift guard fails Q14c.

- **A `wait-job -JobIds` fan-out keeps its bound and sees a dead runner (2026-12-25).** Release full run #1
  (9ab1f54b): the `jobs` case "fan-out -All waits for EVERY member" waited 600.6 s under `-MaxSec 40`.
  - The fan-out took its bound from `-MaxMin` only. It now takes the same bound as a single wait: `-MaxSec` when
    given, else `-MaxMin`, with the 30 min cap.
  - It read nothing but each member's registry state, so a member whose runner had died stayed `running` until the
    bound. A member whose runner pid is gone is now terminal, judged like the single-job path: its final registry
    state after a 300 ms grace, else the `EXIT=` line in its log, else `dead` (not clean, the fan-out fails). A pid
    not recorded yet (0) is no evidence either way. The wait also wakes the moment a member's runner exits.
  - Suite `jobs`: three fan-out cases on planted registry rows, each wait under a hard cap. `-MaxSec 2` on a member
    that never ends times out at 2 s; `-All` with a member whose runner is gone without an EXIT line fails (`dead`);
    a runner gone after `EXIT=0` counts as done. The released tool fails all three (killed at the cap). The existing
    `-All` case's `-MaxSec 40`, never applied before, becomes an explicit 120 s hang guard (two pwsh starts per
    member, 10-40 s each on a loaded box). Its checks are unchanged.

- **`agentq run` no longer dies after its command's work when its heartbeat is torn down (pwsh 7.6 #28299,
  2026-12-25).** The run heartbeat - every gate and build holds one - slept in a loop with an inner `Get-Process`
  sweep (the idle-yield watchdog), and its teardown was a raw `Stop-Job`. Stop-Job stops a ThreadJob on a new thread,
  and when that stop meets a pipeline being disposed pwsh dies with an unhandled ObjectDisposedException
  (0xE0434352) after the command has finished. That is the same crash the land heartbeat fixed in the release
  (30eded03f36e); this applies the same fix to the most-used verb.
  - The beat waits on a stop event instead of sleeping, skips the watchdog sweep once the event is set, and
    `Stop-HeartbeatJob` lets it end by itself. It falls back to Stop-Job only if the beat has not ended within 10 s.
    The beat interval (20 s) and the watchdog are unchanged.
  - Suite `land holder reap` T2: the engine's own run beat, found by its parameters, must beat, end on its stop event
    and be left COMPLETED, and no raw `Stop-Job $hb` may remain. On the previous engine 2 checks fail (raw Stop-Job;
    the beat ends Stopped after the 10 s fallback). `agentq v1` (case 9) and `agentq v3` (idle-yield watchdog) are
    green.

- **An explicit `-Where cloud` never runs the work on this machine; a strict refusal says why (2026-12-25,
  coordinator ba444d3f, ADR 0022).** With the workspace marked down, b0b362b5's explicit `-Where cloud` ran LOCALLY
  (11:34-11:36Z) and the cloud script's own `git commit -qm pre` landed in its slot; during the GCP billing outage
  the 15-min down marker also bounced callers between a failed cloud attempt and a local run.
  - `-Where cloud` (or `AGENTQ_WHERE=cloud` without `-Where`) never falls back, whatever cloudStrict says: a down
    workspace fails at once with exit 4 (no tool call, no local run); a run the pool did not execute exits with its
    4/64/65. The default placement and `-Where auto` keep the breaker's local fallback unless cloudStrict is on.
  - Config `cloudStrictReason` is printed with every refusal; journal `cloud-failclosed` (`explicit`, `strict`, `exit`).
  - Suite `agentq cloud` 9c/9d/9e and 12 (red on the previous engine, 8 checks).

- **A cloud run's exit 0 counts only when its log proves it (F1 + F2, 2026-12-25, coordinator ba444d3f).** Run
  20261225-101415-437f97 (EB1, ws-codai-b2) published result.json exit 0 while the log the bucket kept stopped
  INSIDE the build-perf step; 25 of 1711 exit-0 runs in 7 days were cut the same way, and one such pass let a
  land through (codai 73bd9b5df020, 2026-12-25 02:18Z).
  - F2, the cause (cloud/runner-agent.mjs): every flush fired its own log PUT without waiting for the previous
    one, so an older, slower upload could land last, and a failed final PUT was swallowed while result.json was
    published anyway. Uploads now run on one chain (at most one waiting behind the one in flight, each taking the
    log as it is when it starts); the final one - the `[devcloud] exit <n>` trailer - goes after them and is
    retried 4 times; if it never lands, result.json says `logComplete: false`. spec/job.md documents both.
  - F1, the guard (ps/bin/agentq-cloud.ps1): a result.json exit 0 whose log does not END with the runner's
    `[devcloud] exit 0` is re-read 3 x 2 s for a late upload, then the run exits 66 (evidence incomplete, re-run;
    journal `cloud-evidence-incomplete`, the reason on the `cloud-fail` row) - never 0. `Get-GateFailureKind`
    reads 66 as infra, so a lost upload never quarantines a green topic.
  - Tests: suite `cloud evidence` (g): the exact 437f97 tail, the trailer rules, the bounded re-read (a late upload
    that lands, one that never does, a failing read), and the wiring; suite `land failure kind`: 66 is infra.
    test/runner-agent-fs.test.ts "runner-agent log evidence (F2)": a slower, older upload never lands last; a
    failed final upload is retried; one that never lands is `logComplete: false`. On the previous code all of
    them fail; the runner cases were proven red/green on node:test in this process, which cannot load vitest
    (pnpm links, os error 448).

- **A restricted land is no longer refused when the repo's hook accepts an exact-tree verdict (B5', 2026-12-25,
  coordinator ba444d3f, ADR 0017 addendum).** B5, live since the 11:03Z install, refused five codai lands in three
  minutes: every agent process here is restricted (os error 448), and codai's hook now accepts such a push on a
  cloud gate:land PASS recorded for the EXACT pushed tree (codai 67b9d97d).
  - Config `landPushVerdictCheck` { repo: command with `{tree}` } names the repo's check (codai: `node
    scripts/ci/cloud-gate-verdict.mjs verify --tree {tree}`), run in the land slot, failing closed.
  - With a check: no up-front refusal (`land-push-env-deferred`); a green tree with no verdict is gated again, not
    skipped (`land-gate-green-no-verdict`); the push goes only on a verdict for the exact tree
    (`land-push-env-verdict`), else exit 12 with nothing pushed and nobody blamed (`land-push-env-refused`,
    `phase: push`). Without a check, B5 is unchanged.
  - Suite `land batch faults` E5-E7; on the previous engine they fail 7 checks, and with the green-skip guard
    removed E7 fails.

- **The `git-autosync` suite no longer writes into the live journal (2026-12-25).**
  - git-autosync's agentq calls (the -Doctor stale-work `ask`, the move `note`, the -Report `note`) spawned the
    installed agentq, which reads only AGENTQ_HOME. The suite isolates autosync's own coord root through
    GIT_AUTOSYNC_COORD, so case 13b's ask reached the real `~/.codai/coord` journal under the caller's session on
    every run: 10 asks to fixture repos `repo:o<hex>-a` in 20,000 journal lines, 2026-12-24/25.
  - All three calls now go through one helper. It gives the child AGENTQ_HOME = autosync's coord root only when
    GIT_AUTOSYNC_COORD chose that root; otherwise the environment is inherited unchanged, because an explicit
    AGENTQ_HOME also renames agentq's journal mutex. Production behaviour is unchanged.
  - Suite `git-autosync` 13c: the ask lands in the suite's own coord journal and never in the live one.

- **Admission by load requires a real shortage, not only slow process starts (2026-12-25, ADR 0009 addendum,
  coordinator ba444d3f).**
  - At 23:45Z the start probe said SATURATED (median ~985 ms) on a 32-core box with its busiest process at 3.9 % CPU
    and 96.6 GB of RAM free. ~1,100 live processes make every start slow, and the hold blocked slots and gates for
    nothing. The interim fix was `probeMs` 1500.
  - Each sample now also records CPU busy since the previous sample (GetSystemTimes deltas), available RAM and
    available commit (GlobalMemoryStatusEx), through Reflection.Emit stubs.
  - Saturated means slow starts AND, in the same window, CPU >= `admission.cpuBusyPct` (85), RAM <
    `admission.minFreeRamGB` (8) or commit < `admission.minFreeCommitGB` (8).
  - Samples without pressure fields keep the latency-only verdict (fail closed). `admission.requirePressure=false`
    restores the old rule.
  - `status` and `probe` print the pressure and which shortage held admission.
  - Suite `admission` case 9.

- **The shared-clone janitor no longer re-salvages the same bytes every tick (2026-12-25, cb77b29d via coordinator
  ba444d3f).**
  - Under the owner rule (2026-12-16), salvaged paths stay in the tree. So every later pass found the same dirty set
    and salvaged it again: 63 salvages on 2026-12-24 covered only 13 distinct contents, and each one meant a backup
    dir, a publish topic, a `salvage/<repo>/<ts>` ref and a SALVAGE.json.
  - A dirty set now gets a content fingerprint: each path plus the SHA-256 of its working bytes, or `deleted`.
  - If the bytes equal the repo's last good salvage (its ref or topic pushed, its backup still on disk), they are not
    salvaged again. The first repeat journals `salvage-dedup`, naming the salvage that holds the bytes.
  - New bytes are new work and are salvaged as before. `-CleanDirty` is unchanged.
  - The fingerprint is recorded in SALVAGE.json and in `<park>\<repo>\last-salvage.json`.
  - Suite `shared janitor` A3.
  - Operational change, made live and journaled with an XML backup: the `shared-clone-janitor` scheduled task's
    `hidden-run.vbs` now runs with `--wait`. Task Scheduler records the janitor's own exit code; it always read 0
    before.

- **Cloud land gates get their own `verify:<repo>` pool, sized by the live devcloud fleet (2026-12-25, ADR 0021,
  coordinator ba444d3f option (a)).** Every codai land gate, cloud or local, shared `verify:codai` capacity 1. Cloud
  gates ran one at a time while devcloud members idled, pre-gates queued 11-14 deep, and the fleet lived on hand bursts
  and a sticky capacity of 4 that also let local gates run four at once.
  - With `landGateCloud.<repo>` configured (codai: `scripts/ops/cloud-land-gate.ps1`), a land gate whose cmd names the
    wrapper competes in a **cloud pool** of capacity max(sticky, liveCount + 1).
  - liveCount is the wrapper's own `-ListLive -Json`, run from the shared clone. It is cached 60 s and refreshed
    outside the scheduler mutex. A count that is stale (over 15 min), failed or unparseable falls back to the sticky
    capacity.
  - Every other ticket keeps the sticky capacity, so local gates stay at 1.
  - The machine-load-hold exemption for cloud gates (2026-12-17) never matched anything. It enumerated the `landGate`
    hashtable's own properties; it now uses the same classifier.
  - `status` prints `== CLOUD GATES ...` and `status -Json` carries `cloudGates`. The journal gets `cloud-live` on
    every change or failure of the count.
  - Suite `verify cloud pool`, judged by journal replay.
  - Rollback: delete `landGateCloud.codai` from the live config.

- **A land holder's in-lock gate is admitted first on `verify:<repo>` (2026-12-25, coordinator ba444d3f).** It is the
  only waiter whose wait blocks every land of the repo, yet it ranked like any pre-gate: land:codai was held 54 min
  while its gate sat behind pre-gates of other topics, and again at ~00:56Z at wait#7 behind six. Only hand
  `agentq bump`s moved it. Two causes:
  - starvation promotion lifts every long waiter to `critical`, and on a class tie the OLDER ticket wins, so a
    pre-gate did;
  - with capacity 2 or more, fair share left the holder's gate unranked because its session already held a slot.
  - `Sort-InLockFirst` now pins a ticket with `gateFor` ahead of the rest after the priority sort and again after
    the fair-share round robin. The in-lock gate is exempt from the per-session share, both the refusal and the
    filter. `agentq status` ranks the queue the same way. With no in-lock gate waiting, the order is unchanged.
  - `New-Ticket` publishes the gate's ticket WITH `gateFor`. The class wrapper writes its fields only after a git
    call, which takes seconds on a loaded box, and the gate ranked as a pre-gate for that whole window.
  - Suite `verify in-lock first` judges the journal's `acquired` order (S1 cap 1 promotion, S2 cap 2 fair share).
    On the previous engine: `s1 holder -> land pregate b -> land pregate c -> land gate a`.

- **A land takes its source slot from the caller's own lease, never from the slot its cwd is in (2026-12-25).** At
  00:28:39Z d2fe24a2 started a land from codai/task-10 after 9c2f8fb3 had taken that slot, and the land ticket
  carried 9c2f8fb3's claims and lease time as its own.
  - A foreign cwd lease is reported on stderr and journaled (`land-src-foreign`: slot, holder), and the caller's own
    task or pinned lease is used instead.
  - The branch checked out in the cwd is still protected from the post-land reap.
  - Suite `claims` case 6.

- **A land that has landed no longer dies at exit (2026-12-25, PowerShell 7.6 issue #28299).**
  - B4's land heartbeat ends by itself once its ticket is gone, and the land's teardown stopped it with `Stop-Job`,
    which stops a ThreadJob on a new thread.
  - When that stop meets a pipeline being disposed (the beat's own inner pipelines, or the beat ending at that
    moment), PowerShell 7.6.11 throws `ObjectDisposedException` on that thread, unhandled. The whole process then
    dies AFTER the land's work: release full run #7 (box at 100 % CPU) had a land that had landed and pushed exit
    0xE0434352, which a caller reads as a failed land.
  - The beat now waits on a stop event instead of sleeping (no cmdlet, no inner pipeline). `Stop-HeartbeatJob` sets
    the event, waits for the job to complete by itself, and stops it the old way only if it has not ended in 10 s.
    B4's rule is unchanged: a beat still stops within 20 s of its ticket being gone (suite `land holder reap` C1).
  - Suite `land holder reap` T1: the engine's own beat and teardown leave the job Completed, never Stopped, and no
    land heartbeat is torn down with a raw `Stop-Job`. It fails on the release engine before this fix.
  - `agentq run`'s heartbeat has the same teardown and is unchanged by this release; it is on the post-install list.

- **A land pays one gate verdict per content, not three (2026-12-24/25, ADR 0019).** The B1-B6 land ran its gate
  three times for one verdict: the pre-gate (52 min), a second round because origin/main had moved (42 min), then
  the in-queue gate (50 min). main had moved only in `.agentq/state.json`, the tracker mirror that commits every
  ~15 min and that no suite reads. The land engine's in-queue narrowing (`AGENTQ_GATE_BASE_TREE`, 2026-12-16) was
  never read by anything.
  - Only a FULL green `run-all.ps1` records a verdict. "Full" means every suite, or the repo's whole gate list with
    `-RepoSuites`; `-Only`, `-Skip` and `AGENTQ_TEST_SKIP` narrow a run, and the tree must be unchanged from start to
    end. A narrowed run says so and records nothing. `gate.ps1` only reads.
  - The record is keyed by a fingerprint of the WHOLE repo at HEAD: every tracked file's blob id (`ls-tree -r
    --full-tree`), minus the explicit exclusions in `gateCacheExclude.<repo>`, plus the exclusion list itself and
    the pwsh and node versions. For agentq the only exclusion is `.agentq/**`, the tracker mirror. A dirty or
    untracked file anywhere else means no fingerprint, so nothing is read or written.
  - A later gate of the same content (`ps/devcloud/gate.ps1`, pre-gate or in-queue) passes from the record
    without running a suite.
  - Every record and every hit is a journal line (`gate-cache-record`, `gate-cache-hit`: fingerprint, HEAD,
    source), written BEFORE it takes effect. A record the journal cannot take is not written, and a hit that
    cannot be journaled is not used.
  - `gate.ps1 -DryRun` reports that the cache WOULD pass, without journaling. A record lives `gateCacheTtlHours`
    (24). `AGENTQ_GATE_NO_CACHE=1` forces a run. Removing `gateCacheExclude.agentq` turns the cache off.
  - Only agentq's own gate uses it; every other repo's gate is unchanged. It takes effect with the first topic that
    carries it, because a land runs the topic's own gate.
  - Suite `gate cache`: 43 checks, including the real `run-all.ps1` against a fixture repo. 19 fail on the
    previous design, which keyed on `ps`/`tools` only and let the gate record its own narrowed verdict.

- **run-build's watch sees output it was blind to, and finds the process tree in one snapshot (2026-12-25).** The
  wedge watch found a build's process tree with a `.Parent` sweep over every process, and `Process.Parent` looks the
  parent up by enumerating every process again. That is O(N^2): on this 1,100-process box one discovery took 0.26 s at
  best and 3-26 s under churn, and the watch could not read output meanwhile. A WEDGED marker was written after the
  child had printed again, and the hard kill could act on a tree whose output had resumed. `runbuild cloud aware` was
  red even alone, with a different case each run.
  - Discovery now takes ONE kernel snapshot (`CreateToolhelp32Snapshot`, declared through Reflection.Emit, so no
    compiler runs at build start): ~0.2 s. A child must have started after its parent, the rule `.Parent` applies to
    recycled pids. Any failure falls back to the sweep for the rest of the run, and says so once in the build log.
    The log's `tree discovery took` line names the method.
  - The output is re-read after every blind probe and before the WEDGED and WEDGED-HARD verdicts. Output that arrived
    meanwhile clears the marker instead of feeding a kill.
  - `runbuild cloud aware` h1 and h2 now judge what run-build DID, not the harness's wall clock (AGENTS.md: causal,
    never a wider bound). On this box a hidden cmd -> pwsh start or exit intermittently takes 10-40 s, and both were
    red alone with the right behaviour.
    - h1 reads the hard verdict and run-build's own `=== exit 124` from its log; the wall clock only guards a hang.
    - h2 keeps its 3 s `-WedgeMin`. The burner records its own burn window and CPU (it must burn at least 25 % of a
      core). After run-build's own discovery allowance, the marker must never be on inside that window, and no
      WEDGED line may be written there. A CPU-blind mutant of run-build fails it ("the marker was still ON 7 s into
      the burn").
    - h2 and h3 judge only what the child itself proves (release full runs #3 and #4, pooled, the box ~90 % CPU busy).
      run-build runs its child BelowNormal, and a starved child is idle and silent by run-build's own rule.
      - The burner writes `burn-start.json` first and appends its own CPU every ~250 ms. A marker or kill counts
        against run-build only if the burner had at least 50 % of a core in the 3.5 s (marker) or 9.5 s (kill) before.
      - h3's child prints `started` first and logs its own print times. A kill counts against run-build only if the
        child printed inside run-build's own marker window, from 2 s before to 8 s after its last timestamped WEDGED
        line.
      - Any other attempt is not judged and is re-run, 3 attempts, then FAIL saying the precondition never held.
      - No bound moves, and the CPU-blind and no-reset mutants still fail. The suite is serial-only.
  - `agentq v3` case 1 checks its own precondition (the holder holds and both waiters are queued) and waits for each
    run's event or exit, never a clock. Before, its waits were discarded, so a waiter that had not queued yet let the
    release go ahead and the order verdict judged a race.
  - `land reap` F (release full runs #2 and #5, pooled; green alone): the "stalled holder" was this test process, whose
    process tree also holds the waiter that measures it. The verdict rests on ONE 12 s CPU sample (the probe runs at
    most once a minute, the waiter gives up after 1 min). A fresh agentq process sleeping 12 s after its start-up
    work burned 0.31, 0.16 and 1.72 s of CPU (threshold 0.5 s), so the holder was rightly kept. The holder is now
    an idle `ping` outside the waiter's tree, and that it outlived the land is checked, not assumed. No bound moves.
  - `build orphan lock` 3a (run #5 and the first pooled run): "reclaimed without the orphan wait" was `sec < 6` around
    a whole pwsh start (10-40 s at times on this box). It now reads run-build's own account: the dead-pid reclaim
    line names the planted pid, and the orphan branch, the only place the wait exists, never ran (no `ORPHANED`
    line). A run-build that treats a dead holder as alive still fails it.
  - `agentq reclaim`: the "dead pid" fixtures recorded no `procStart`, so a pid Windows reused within seconds read
    as a live pid nobody could date, and the reclaim correctly refused to judge it ("unprovable"). They now record
    the dead process's real start time, as every lease does, and a reused pid reads as `recycled`.
  - `jobs`: the flat-burn fixture burned no CPU. `while($true){1+1}` prints every result and was console-bound at
    ~0.02 core; `$null = 1+1` burns 0.66-0.96 core. The suite is serial-only now: pooled, two runs failed four of
    its second-scale timing checks, and it was 93/93 green alone.
  - `jobs` flat-burn (release full run #6, serial): the case slept 400 ms after starting its burner and judged a tree
    whose pwsh had not reached its loop yet. The tree held only the burner's conhost (0.1 s CPU), so wait-job
    rightly said STALLED. The burner now writes a start marker as its first statement, and the check begins only
    once it exists; that precondition is checked, never assumed. No bound moves (stall 1.5 s, max 6 s).
  - Release full run #7 (b020804a) ran 6421 s on a box at 100 % CPU (a WSL VM alone took ~6 cores). It showed four
    more verdicts that judged the box, not the code. Each is now causal, and no bound moves:
    - `runbuild cloud aware` h2/h3: run-build runs its child BelowNormal. At 100 % the burner got 4.2 s CPU in a
      30.5 s burn, and h3's child overran its own silences. The burner and h3's child now take Normal priority for
      themselves (run-build and its watch keep theirs). "Not a burn" is an unmet precondition like the others: it is
      re-run, 3 attempts. Both mutants still fail.
    - `fair share`: the holders released on a clock, so a waiter still starting (10-40 s) let one session compete
      alone, and the share rightly did not apply. Its "no deadlock" was a 60 s wait that killed a slow `agentq run`.
      Now the holders release on the test's word: the first once both waiters are queued, the second once the freed
      slot is taken. "No deadlock" reads the runs' own exits (a deadlocked waiter ends itself with exit 3 after its
      `-TimeoutMin 3`), and 600 s only bounds a hung process.
    - `commit fast`: "agent-1 reached its push" was a 15 s bound that agent-1's pwsh start alone outlasted, and the
      pushers had 90 s. Both now wait for the event or the process's exit; 600 s bounds only a hang.
    - `land noop guard` B: the land had landed and pushed, then died at exit (the heartbeat fix above).
  - Release full run #8 (e037a440) ran 3932 s, still at 100 % CPU: 154/156, and every fix above held. The two reds
    were verdicts that misread the run:
    - `runbuild cloud aware` h3 read `WEDGED-HARD deferred` (run-build DECLINING a kill on a tree that still burned
      CPU) as a kill, on a run that ended 0. The kill check now reads only the kill line. A hard verdict is also
      judged by run-build's own console order: after `WEDGED cleared`, a correct run-build reaches a hard verdict only
      after a NEW marker. A deferral or kill right after a clear is the missed reset itself, whatever the CPU. The
      no-reset mutant now fails on exactly that line. h2's two "cannot judge" outcomes are unmet preconditions too
      (re-run, 3 attempts).
    - `cloud place` 6: the build:machine holder slept 20 s behind two process starts, and outlasted case 6's own 1 min
      queue bound (rc 3). The holder now holds until the test releases it: once the machine is provably full for
      case 5, and released only once case 6's local run is provably queued.

- **A pooled run no longer idles behind each serial-only suite (2026-12-24, ADR 0019 D2).** Under `-Parallel`,
  every serial-only suite drained the whole pool where it sat in the table: up to n-1 idle workers waiting for the
  slowest running suite, about 13 times in a full run. A long suite that started last also set the finish time.
  - The serial-only suites now run first, alone and in table order, as before.
  - The pool then starts longest-first, by the durations recorded in `~/.codai/coord/suite-seconds.json` (saved as
    each suite finishes, so an interrupted run still informs the next one).
  - Verdicts, isolation and the BARRIER lines are unchanged, and `-Parallel 1` keeps the table order.

- **`worktree.ps1` never deletes a Copilot app session's worktree (2026-12-24, P0, ADR 0018).**
  - 19:58Z the hourly `copilot-worktree-prune` task removed WS10's live checkout
    `...\copilot-worktrees\codai\test-user-special-chainsaw` ("clean, pushed, idle") and its branch. Earlier runs
    took WS3's checkout and six more, and each session lost its working directory mid-task.
  - Why every disposability test passed: a session that works in leased slots leaves its own checkout clean, pushed
    and idle, and its working directory is on no command line.
  - Any worktree under `copilot-worktrees` or `CopilotCodingHome` is now app-managed. `prune`, `migrate`,
    `relocate` and `remove` never delete, move or park it, `remove -Force` included.
  - `git worktree prune` is skipped while an app worktree is missing on disk, and under `-WhatIf`.
  - The task runs `prune` and `migrate` only with `worktreePruneTask: true`. The new key defaults to false, which
    runs both as a logged `-WhatIf` dry run. `agentq sweep`, `jobs prune` and the store sync always run, each step
    in its own process.
  - Suite `worktree app guard`: 14 of its 22 checks were red before the change.

- **A lease follows its holder's conversation, not the owner pid (2026-12-24, ADR 0017).** 03:10Z the scheduled
  dead-lease reaper freed 13 of 15 leases after an app restart ("pid N does not exist"); every holder was working,
  and WS2's `git reset --hard` in task-8 then discarded WS9's edits to 7 files. 07:11Z codai/task-10 was freed six
  minutes after it was touched, because its lease came from a detached task. Every working agentq call of a harness
  conversation now beats `sessions/<session>.beat`, and a lease whose session beats is not stale. A foreign `unlease`
  of it is refused with exit 3, `-Force` or not, and so are `reap`, `-Reclaim`, the inline dead-owner takeover and
  `agentq-reclaim -Apply`, which follows `status -All -Json` now. `-ForceLive -Reason` stays the deliberate key. The
  holder is told before its record goes. `commit`, `publish` and `run` refuse a caller that does not hold
  the slot. `who`/`status -Json` show `holderAlive` and `sessionIdleMin`. Suite `lease session liveness`.

- **A lease survives an app restart; an app session's slot never goes to a chat (2026-12-25, ADR 0017 addendum).**
  ~22:28Z the Copilot app restarted. Every app session kept its id but got a new process, so every app lease's owner
  pid died at once. `since` listed almost every live slot as owner-gone/STALE and "BREAKABLE NOW", and the dead-owner
  takeover could take any clean one. 00:04Z 9c2f8fb3's plain `lease` took d2fe24a2's codai/task-10 that way while
  d2fe24a2 was working. 23:03:08Z the D7 chat hand-back gave WS6's live codai/task-3 to the owner's VS Code agent,
  because every agentq call adopted the VS Code hook's chat id from the machine-wide `chats/.last.json`.
  - The app's own record of a conversation now counts as its session clock: `<session-state>\<id>\events.jsonl`,
    which the app writes on every turn, judged like the B1 beat against the lease's own threshold. `status` labels
    such a lease `session`, and `who`/`status -Json` add `sessionVia` (`beat`, `events`, `restart grace`).
  - For `leaseRestartGraceMin` (30) after the app host (`appHostProcessNames`: `copilotapphost`) starts, a lease
    created before that start whose session the app still has is kept whatever its clocks say.
  - A stable (GUID) session never adopts a chat hint, and its lease is never handed to a chat. Window keys
    (`term-<pid>`) keep the hand-back after a window reload, as before.
  - Suite `restart liveness`, incl. the 23:03:08Z hand-back (H1) and the 00:04Z reclaim (L1e). 10 of its first 16
    checks fail on the engine before the change.

- **A slot holding someone's live work is quarantined, never handed out (2026-12-24, ADR 0017).** 07:15-07:17Z three
  leases died on codai/task-10 ("Your local changes ... translate.ts would be overwritten by checkout") while WS9
  kept writing there, and WS7's lands stalled. Such a slot is now recorded in `leases/<repo>/<slot>.quarantine`.
  That happens when a lease ends under its holder with work in the tree and the holder was forced out alive or the
  tree was written within `slotFreshWorkMin`, when a lease fails on it, or when an unleased slot holds fresh work.
  A stale holder's long-untouched tree is still taken over with a proven backup, as before. Allocation skips a
  quarantined slot, a lease naming it is refused at once (exit 3), and its holder gets it back as it is. It lifts on
  a clean tree, `recover -Apply`, `agentq quarantine -Lift -Reason`, or after `slotQuarantineMaxHours` (6) of
  silence with a proven backup.
  `status`, `who` and the new `agentq quarantine` verb show it. An empty slot directory is rebuilt instead of failing
  every lease with "no valid HEAD": codai/scratch-1 failed 7 leases today. Suites `slot quarantine` and
  `lease fresh work`.

- **`agentq land` resolves the topic by ancestry and never reports an empty land as success (2026-12-24, ADR
  0017).** After `agentq publish` pushed only to origin, a stale local branch made WS9's P7a/P7b lands silent no-ops.
  The land now fetches `origin/<topic>` and lands the descendant. A real divergence is exit 5 with `-Ref` to choose
  a tip, and so is an empty land of a published topic. Suite `land topic ref`.

- **The land lock is never held for a slot the land cannot get (2026-12-24, ADR 0017).** 07:22-07:52Z one land held
  `land:codai` for 30 min while it waited for the land slot, refused by the slot share. The share's machine budget
  swung between 15 and 48 within the same minute. The land slot is exempt from the share now, and a waiter is not
  granted the lock while a live land holds the slot. The in-lock wait is bounded (`landSlotWaitMin` 30 -> 2) and
  heart-beaten, and the memory sample expires after 15 s. The stall reaper reads the journal by repo name and
  measures from `acquired`. It never reaps a holder whose gate or push is running. FUTILE counts only the holder's
  own failures. A reaped holder stops before its push. Suites `land share lock` and `land holder reap`.

- **A push that failed in its own environment is exit 12, not a conflict (2026-12-24, ADR 0017).** WS8's batch push
  failed in a RedirectionGuard-restricted process (os error 448), and its clean topic was reported as exit 5. Such
  a failure is now `land-push-env`, exit 12: never bisected, never quarantined, absorbed members requeued. A holder
  that cannot read the toolchain does not batch `landHookToolchainPaths` topics. agentq never bypasses the
  mitigation. One stale-base member refuses only itself (exit 7), and the rest of the batch lands. Suite
  `land batch faults`.
  - REGRESSION when installed (2026-12-25, release 30eded03f36e, installed 11:03:43Z): the install merge added
    `landHookToolchainPaths.codai = ["apps/**","packages/**"]` to the live config, and the caller's pre-queue
    refusal (exit 12) then refused every codai land touching apps/ or packages/ from a restricted-token process -
    every agent on this host. Five lands were refused 11:10-11:13Z (`land-push-env-refused`). The live key was
    set to `[]` at 11:15:42Z (backup `agentq-config.json.bak-20261225-111541-b5-neutralize`). The push had
    failed in the hook before this release as well (codai's pre-push refused build-perf's exit 3); codai
    67b9d97d accepts it on a cloud gate:land PASS recorded for the exact pushed tree, and B5 is to refuse only
    when no such verdict exists (post-install). Do not reinstall before that: the install merge unions arrays
    and would re-add both globs.

- **Suite `worktree v2` was red on main from 2026-12-20; its last check now pins the current lease contract
  (2026-12-24).** The check asserted that a lease REFUSES an unavailable origin: the `throw` of a3436582
  (2026-12-05). 93f4f507 (2026-12-20) replaced that throw on purpose with a warning plus a `lease-fetch-failed` row
  marked `nonFatal`. Its stated intent: "the FATAL part was the real defect ... a failure that WARNS and continues on
  cached refs ... what must never happen again is a lease that cannot be taken because the network was slow". The
  check now pins that contract: exit 0 on cached refs, the warning and the non-fatal row. Nothing is weakened: the
  deploy check beside it still refuses. VERIFIED red on the unmodified engine before the change (ADR 0017).

- **Suites read their bare fixture repos with `git --git-dir`, and `journal + land priority` uses its own worktree
  root (2026-12-24).** The Copilot app exports `safe.bareRepository=explicit` (through `GIT_CONFIG_*`) to every
  process it starts, the land gate's suites included. Under it `git -C <bare repo>` fails. Measured in such a shell:
  `land noop guard` failed 2 checks and passed a third without reading anything. The same calls in `git-autosync`,
  `land stale base` and `devbox tools` fail their positive checks and pass their negative ones vacuously.
  `land noop guard`, `land stale base`, `git-autosync` and `devbox tools` now name their bare repos
  with `--git-dir`. The assertions are unchanged, and the setting is left as it is. `journal + land priority` and
  `fair share` run `agentq run` in the caller's checkout against a throwaway store. They now also use a throwaway
  worktree root, so the writer check above does not judge a leased slot by a store where nobody holds it.

- **Suite `hook pre` follows axiom 3's gate-profile schema (2026-12-24).** axiom 3.0.0, installed on this machine,
  renamed the blocking gate mode from `deny` to `enforce`. It rejects the old name with ERR_INVALID_PROFILE, and the
  gate turns that into a deny of every write: five checks were red, among them "a write the profile allows is
  allowed". The two fixtures now pin the blocking mode under the name the installed gate accepts: `enforce` from
  axiom 3, `deny` before it. The assertions are unchanged. No shipped code writes a gate mode.

- **Suite `commit fast` measures the queue wait it claims to (2026-12-24).** Check 3 proves that `commit`'s index
  phase does not queue behind another push's 8 s gate (ADR 0014 D1). It measured from the `queued` row to the
  `commit` row, so it also counted the commit's own git work. Under peer load that was 3.6 s, over its 3.5 s bound,
  with no gate wait in it. It now measures `queued` to `acquired`, the grant of the commit ticket, which is the
  queue wait alone. The bound is unchanged, and the old single-ticket behaviour still fails it at 8 s or more.

- **Suite `jobs` waits for the WEDGED verdict instead of racing a 29 s timer (2026-12-24).** The wedge check's
  silent child was `ping -n 30`. Under a loaded pool (`-Parallel 8`, 99 % CPU) three things used up most of that
  window, and every `agentq status` poll cost seconds:
  - the chain's start-up;
  - run-build's first process sweep (5-12 s under load, subtracted from the silence by design);
  - the 3 s verdict.
  Twice today the run ended before a poll saw the marker; the last status read "QUEUES: idle". The child now stays
  silent far longer than a 300 s poll deadline. The poll stops once the verdict is seen or the holder is gone, and
  the test kills the tree itself, matched by this suite's own ping. The assertion is unchanged.
- **Suite `agentq v1` case 9 watches the beater's own heartbeat while it waits (2026-12-24).** It backdated the
  first `.hb` in the `build:<repo>` queue, which need not be the beater's, and demanded a refresh within 5 s. One
  `Wait-All` poll (heartbeat, admission-load probe, scheduler mutex, 1.5 s sleep) ran past 5 s under peer load: the
  full run read age 7205 s, which is the 2 h backdate plus 5 s. The check now backdates the beater's own ticket twice.
  Each time it must be touched again while the beater still waits: alive, with `build:machine` not granted. The
  beater's `-TimeoutMin 1` bounds the wait. The property is unchanged, and it is checked twice instead of once.
- **Suite `post-land hook` case 7 waits for each waiter's own land ticket (2026-12-24).** It counted every `queued`
  row, the blocker's other tickets included, so "w2 queued" could be true while w2's pwsh was still starting. Under
  load w2 then queued after w1 had taken the lock, and the waiters landed singly: three pushes instead of two. That
  failed the B1-B6 land gate on timing alone. The wait now keys on the waiter's `(session, land:<repo>)` row. A new
  precondition check names a waiter that never queued. The assertions are unchanged.

- **The Stop hook's block reasons rendered the prompt fence tag as a backtick, a TAB and "ext", and a DONE
  after an answered askQuestions round was let through (2026-12-19).** Five reasons in `ps/hooks/lib/StopClassifier.psm1` wrote
  the fence inside a double-quoted string, where PowerShell reads a backtick and `` `t `` as a TAB. They are
  single-quoted now. A DONE whose turn answered a `vscode_askQuestions` round and then ran no tool is blocked
  as kind `act`: the answer is the instruction. The prompt beside a DONE is for OTHER subjects. `Stadiu` is a
  status label, `in curs` means IN PROGRESS, and an unknown status value is named in the reason instead of
  "no status line". The Stop suite also stopped half-way under Windows PowerShell 5.1, the engine VS Code
  runs hooks with: `Add-Content -Encoding utf8` threw `Stream was not readable` on a 1,260-event fixture.
  It appends with one .NET write now, and passes 217/0 under both engines.

- **Twelve passing suites ran in no gate, every hook suite among them (2026-12-19).** The Stop classifier
  suite, hook-stop, hook-post, post-edit-verify, guard-ask-closing and the research latch were registered
  nowhere. So were cloud prewake, dead takeover, proposals, breakable liveness, build orphan lock and cloud
  queue report. Each now has a `run-all.ps1` entry, a `gateSuites.agentq` name and declared inputs, plus an
  install-map key where it lacked one. The stale 12-05 copies of the Stop suites under `ps/hooks/` are gone;
  the installer ships the ones in `ps/tests/`.

- **The AXIOM daemon keeper hid a dead gate and could kill an unrelated process (2026-12-19).**
  `hooks/resident/axiom-daemon-ensure.ps1` exited 0 when the AXIOM CLI or node was missing, and never
  checked that the daemon it started answered. On 12-19 the global package was a junction into a pruned
  worktree, and every gated call paid ~1.6 s for nothing. It now exits 3 (no CLI, naming a dangling link),
  4 (no node) or 5 (started, not answering), with the reason in `daemon-ensure.err` beside `daemon.json`.
  It stops only a process that answers as the daemon, or node running `serve --hook`; before, it killed
  whatever held the pid after a crash. The script is in the install map now; until today the copy in
  `~/.copilot` was placed by hand. Suite `axiom ensure`: 21 checks on the real script in a sandbox, 5
  mutants killed.

- **CI's node job failed on every main run since 12-17 (2026-12-19).** `tools/tracker-lint.mjs` looked for
  the installed `@codwen/standard` through `package.json`, which the package's `exports` map hides, so the
  devDependency was never found on a runner with no sibling checkout. It now resolves the exported entry.
  `ps/hooks/README.md` and ADR 0016 pass `prettier --check .` again.

- **`agentq lease -Branch` blamed "another worktree" for every refused checkout (2026-12-19).** A ref D/F
  conflict (a branch `consolidate` makes `consolidate/<x>` impossible) now reports git's own reason.

- **A red agentq land gate was read as "infra" and run a second time in the queue (2026-12-19).**
  `Get-GateFailureKind` recognised only the platform gate's member lines. The summary of agentq's own gate
  (`run-all.ps1`: `FAILED: <suites>`) fell through to the log signatures, and a healthy suite that printed
  "timed out" turned it into infra. The land then repeated the 21-minute gate in the queue on the same
  tree. That summary is now a red verdict.

- **Five suites were red or blind only under the Copilot app's shell (2026-12-19).** That shell sets
  `COPILOT_AGENT_SESSION_ID`, which `session key` did not clear, and `safe.bareRepository=explicit` (through
  `GIT_CONFIG_*`), under which `git -C <bare>` refuses. `shared janitor` then counted 0 refs on its origin:
  section A went red, and its "nothing was published" checks passed without looking. The suites clear every
  session variable and read bare repositories with `--git-dir`. Three more suites had the same bare read:
  `commit fast`, `land changelog` and `land reap`.

- **`agentq recover -Apply` silently reverted upstream work when the target slot sat on a newer base
  (2026-12-19).** A file snapshot (`agentq backup <repo>/<slot>: ...`) is the slot's HEAD at backup time plus
  the unsaved work, and `-Apply` restored it with `git checkout <sha> -- .` - the snapshot's WHOLE tree. On a
  target newer than the snapshot's parent (the normal take-over: a new lease at `origin/main` after main
  moved), every file the work never touched was rewritten to its version at the parent, a revert that a broad
  `publish -Paths` could then commit. Measured on the dead-lease reaper's backups of a crashed session's 9
  codai slots (`refs/backup/wt/codai/<slot>/20261219-143xxx-*`): the safe take-over was `git cherry-pick -n`,
  not `recover -Apply`. `-Apply` now writes ONLY the snapshot's own change (`<parent>..<sha>`), 3-way
  (`git cherry-pick --no-commit`), and leaves the result UNSTAGED like an ordinary edit (its new files are
  untracked again). It needs an index equal to HEAD: a staged path or an unresolved conflict in the target is
  refused with nothing written, and so is a local edit or an untracked file on a path the backup touches (git
  refuses before writing; agentq says `nothing written`). A conflict exits **5** with
  `CONFLICT - <sha> is HALF-APPLIED`, every conflicted path, the count applied cleanly (staged) and
  `git reset --merge` as the exact undo, journalled as `recover-conflict`. The whole-tree write survives as
  `-WholeTree`, refused unless the target is clean and exactly at the snapshot's parent, where both forms give
  the same tree (it is now `--no-overlay`, so a file the work deleted is deleted too). When the parent carries
  commits on no remote that the target lacks (the previous holder's unpushed commits), the dry run and `-Apply`
  name them: the restore holds only the work made on top of them. The take-over note and both dry runs print
  the 3-way form instead of `checkout <sha> -- .`, `agentq help recover` documents it, and the help index lists
  exit 5 as land/recover conflict. Suite `recover` gained 27 checks (section 7 of `test-agentq-recover.ps1`
  and the take-over note's 3-way hint): an exact restore at the parent with an untracked file and a deletion,
  `-WholeTree` parity and refusal, the upstream change kept on a newer base, a conflict (exit 5, path named,
  unmerged with markers, the printed undo restores the slot), the refusals and the unpushed-commit warning.
  Mutation-proven: the old whole-tree checkout, no unstage, an overlay `-WholeTree`, no staged guard, no
  unpushed warning and a take-over note without the 3-way form each turn named checks red.

- **The cloud runner crashed on a cancel that landed between two steps, published a killed job with the
  wrong exit code, and refused every delta that re-adds a file a previous job left under a kept path
  (2026-12-19).** With no step running, the cancel watcher called `killTree(null)`: an unhandled rejection
  that takes the whole agent down mid-job, and the job ran on regardless. `killTree` now ignores a missing
  child and `step()` refuses to start once the job is cancelled. A job killed by a cancel kept the killed
  process's own code - `exit: 1` after SIGKILL or `taskkill /F`, a red suite's code (codai e2e, cloud job
  `20261219-093940-7b7fa3`) - because the runner wrote `exit || 125`; every cancelled job now publishes
  exit 125 with `cancelled: true`, and a marker read still in flight when the job ends can no longer flip
  its outcome. `git clean` keeps the warm-cache paths, so a previous job's copy of a delta-added file (e.g.
  `target/gen.txt`) made `git apply` refuse the whole delta ("already exists in working directory") until
  someone wiped the workspace; the runner now stages the delta on its throwaway view first and removes
  exactly those files - never the rest of the cache, never through a symbolic link. All three pinned in
  `test/runner-agent-fs.test.ts`, each failing on the previous runner.

- **`agentq publish` could silently delete a record a sibling had already landed (2026-12-15).** `publish`
  sends the whole file for each `-Paths` entry, so an agent whose worktree copy of an `*.ledger.jsonl` (the
  union-merged Codwen ledger) predated a sibling's append reverted it - and the existing revert guard could
  not see it, because it compares only the lines added BETWEEN `-Base` and the tip, while the default base is
  taken at publish time (base == tip). Measured: a tracker note landed on main and was then DELETED twice,
  the ledger's LINE COUNT staying equal (a line replaced, which is the tell). A new append-only guard in
  `Invoke-Publish` compares, for every `-Paths` entry matching `\.ledger\.jsonl$`, the LINE SETS of the tip
  and of the result: any line the tip has that the result would drop is refused with
  `publish: REFUSED - the append-only ledger(s) below would LOSE records that origin/<onto> already has ...`
  and **exit 6**. `-Force` skips it and the refusal is journalled as `publish-refused`. Only ledger paths are
  affected, so an ordinary file may still have lines legitimately removed. Case 12 of
  `test-agentq-publish.ps1` (a stale copy refused, a correctly appended copy published), mutation-proven:
  disabling the guard makes the stale publish succeed and the case fail.

- **`agentq status`/`bump` failed fleet-wide on ONE malformed journal `ts` (2026-11-29).** A janitor line
  wrote its stash stamp (`20261123-045110`) as `ts`; `ParseUtc` threw inside `Read-Journal`'s `$since`
  filter and took the verb down. `ParseUtc` is now tolerant (a bad value reads as the unknown/old
  sentinel), journal readers use `ParseUtcOrNull` and SKIP a bad `ts` while counting it, the writers
  reject a non-ISO `ts` at write time (janitor / cloud / sync), and the janitor keeps the raw stamp under
  `stamp`. New `agentq journal-fsck [-Json]` scans the whole journal (exit 1 on any offender); the 88
  historical lines were repaired. Suite `journal ts` pins the reader guard, the writer guard and the rename.

### Added

- **A pre-commit step deferred to the land gate is journalled with the sha it rode in (2026-12-25, F2-agentq,
  coordinator ba444d3f, ADR 0024).** Agent processes on the fleet's Windows host cannot load prettier or start pnpm
  (os error 448, Windows RedirectionGuard on a restricted token), so HUSKY=0 - which skips every step - became the
  routine way to commit. Since codai 1a0ae0bccac4 the repo's pre-commit DEFERS such a step instead, but only one the
  land gate re-runs on the exact tree (prettier, the platform gates, turbo lint/typecheck/test). It appends one JSON
  line per deferral to `git rev-parse --git-path agentq-hook-deferrals.jsonl`.
  - `agentq commit` notes that file's length just before `git commit`. After a successful commit it reads only the
    lines written since and journals `commit-hook-deferred {sha, tree, steps, files, indexTrees, treeMatch}`, and
    prints `agentq: commit <sha> - the pre-commit DEFERRED <steps> to the land gate`.
  - A refused commit journals nothing, and its deferral line is never attributed to a later commit.
  - The record is durable and attached to the sha. It replaces the hand-written `agentq note` of the one-off
    HUSKY=0 commits.
  - New suite `commit hook deferred` (D1-D5). D1 and D5 fail on the engine before this change: no event is written.

- **A queued land gives back a clean task slot whose topic is on origin (2026-12-25, coordinator ba444d3f, ADR 0017
  addendum release-slot-at-land-queue).** A land queues for minutes to hours, and its source slot stayed leased for
  the whole wait. But the pre-gate runs before the ticket, and the in-lock gate and the merge run in the `land` slot.
  - New config `landReleaseSlot` (`true` or a per-repo map). Only a JSON `true` turns it on. It ships `{"codai":
    true}`; every other repo stays off.
  - When it is on, `agentq land` releases the caller's own TASK lease the moment its ticket is queued, only when
    nothing can be lost:
    - no `-KeepSlot`;
    - the slot is on `refs/heads/<topic>`;
    - HEAD == origin/<topic> after a one-ref fetch;
    - the tree is clean, untracked files included.
    - Pinned and scratch leases are never released.
  - The release is the normal unlease path (backup, then the record), and it prints one line: the re-lease command
    and the stacking hint.
  - New `land -KeepSlot` keeps the slot for an agent that keeps building a stacked branch in it after `agentq land`.
  - Journal: `land-slot-released` {slot, branch, sha, ticket}, or `land-slot-kept` {why} when a condition fails.
  - A write the same session then tries in the released slot is still refused by B1 (exit 3). The refusal names the
    release and `-KeepSlot`, and `slot-write-refused` carries `afterLandRelease`/`releasedMinAgo`, so the cost can be
    counted.
  - New suite `land release slot` (R1-R8; in run-all, the install map and gateSuites.agentq). It fails 11 of its 22
    checks on the previous engine (53b91b4413); a mutant without the role check fails R7 and R8.

- **Cloud lane spec v2: every result is bound to the exact work, and a local FS transport runs the real
  runner without GCP (2026-12-19).** `cloud/runner-agent.mjs` now refuses a spec version it does not know
  (exit 64, a result, nothing run), attests every checkout (`sha`, `deltaDigest` = sha256 of the delta
  bytes, `tree` from a throwaway index + object dir that never touches the checkout's own, warm caches
  excluded with the clean's own keep list) and, for v2, REFUSES a delta or tree the client did not send
  (exit 65, the command never runs). `result.json` is create-only (GCS `ifGenerationMatch=0`, FS `'wx'`):
  a duplicate or late writer cannot replace it. Storage goes through a transport - `gcs` (unchanged, the
  VMs' default) or `fs` (`DEVCLOUD_TRANSPORT=fs DEVCLOUD_FS_ROOT=<dir>`), whose claim is an exclusive
  create because a rename is not exclusive on Windows (measured: 8 of 8 concurrent renames of one queue
  file "succeeded"). Importing the module starts nothing (`import.meta.main`, real-path fallback);
  `runOnce(transport, opts)` and `--once` run one pass. `ps/bin/agentq-cloud.ps1` reads HEAD once for the
  bundle (checked with `bundle list-heads`), the patch and the spec, sends v2 (`deltaDigest`,
  `expectTree`), rejects a result whose id/sha/deltaDigest is not its own (`cloud-stale-result`, exit 65),
  journals `attribution` (an old runner's result is `unattributed`), and no longer reads a fractional run
  phase (`48.1`) as "never ran". `agentq run` falls back to local on 65 and the land gate classifies it as
  infra. Per-JOB liveness: `jobs/<id>/alive` = `{at, host, pid, intervalSec}`, written when a spec is
  accepted and every `DEVCLOUD_ALIVE_SEC` / metadata `devcloud-alive-sec` seconds (default 10) until the
  result, then deleted - never for a refused spec - so a client can tell a dead runner from a quiet job
  (stale after 3 x `intervalSec`: resubmit under a new id). No new runner sibling module, so the VM metadata
  keys are unchanged (`devcloud-alive-sec` is optional). Contract: `spec/job.md`; suites
  `test/runner-agent-fs.test.ts` (16, FS end to end on a real git repo), `land failure kind`, `cloud place`.

- **A registry that stopped conforming can no longer enter history.** `agentq commit` validates the
  repo's `.agentq/trackers.json` against `spec/tracker.schema.json` before the commit object exists, so
  the refusal happens BEFORE staging (`git add` never runs) and leaves the index exactly as it was.
  Proven in a throwaway repo, both arms: an unexpected property is refused with
  `REFUSED - .agentq/trackers.json does not match spec/tracker.schema.json (validate-registry exit 1)`
  and the head is unchanged; a conforming registry gets past it and the commit object is created. It runs
  here rather than in each repo's pre-commit hook because codai's and brivio's LAND gates submit to the
  Linux devcloud pool, where this machine's agentq checkout does not exist - a per-repo hook could only
  ever SKIP there. Guarded twice so it can never fail an unrelated commit: a repo with no registry is
  skipped in silence, and a missing tool or node prints a SKIP and proceeds. `SKIP_HOOKS=1` is the
  deliberate bypass.
- The merged tracker index now refreshes itself: `codai-tracker-scan` runs daily at 04:20 (before the
  stray reaper at 04:50) through `ps/bin/tracker-scan-task.ps1`, which runs `track scan --health` and
  appends the full report to `~/.codai/coord/trackers/scan-<date>.log` plus one line to `scan-last.txt`.
  The task is registered by `ps/bin/install-tracker-scan-task.ps1` (a task definition typed once by hand
  is not recoverable from the script it runs) and reaches it through `hidden-run.vbs --wait`, so
  LastTaskResult is the RUNNER's exit code - without `--wait` a scan failing for weeks still reads green.
  Both the runner and the registration are in the install map.
- The registry tooling answers three questions it previously only implied. **`validate-registry.mjs --items`
  validates the ROWS**: the schema's root `$ref` is `#/$defs/trackerItem`, so the document the schema
  describes as a whole had no consumer either - items were only ever checked indirectly, through the
  registry that declares how to read them. Measured on this machine: 14 834 items in 40 repos, all
  conforming. **A declared root that is absent is now a finding** (`MISSING ROOT`, counted in the exit
  code) instead of silence: a root that is renamed or moved used to read exactly like a fleet with nothing
  in it, which is the `--scan --all` failure this whole slice exists to prevent. And **`track scan --health`
  lists STALE CLONES** - repos whose `.agentq/trackers.json` is committed on `origin/main` while the working
  tree has none - which the scan cannot report itself, because a root with no local registry is not adopted
  and so never becomes a card. It costs one `git cat-file` per candidate (50 s for this fleet), which is why
  it is opt-in. Measured today: **1** stale clone (`codai-mcp-src`); an earlier count of 71 came from
  enumerating tooling aliases under `E:\gh` before the hidden-dir/worktree filter existed. `docs/agent-contract.md`
  now carries the verb table, so an agent meets the registry before inventing a parser for the same file.
- The tracker registry gained its **consumer and its walk**. `tools/validate-registry.mjs` validates
  every `.agentq/trackers.json` against `spec/tracker.schema.json`, which until now had no reader at
  all - a schema nobody validates against always "passes". Its first real run rejected **4 of 38**
  registries: `trackerRegistry` set `additionalProperties: false` while four repos (vitals, brivio,
  agentq, gta-nexus) already carried a `$schema` self-reference, so the schema was corrected rather
  than the repos. `track scan` reads `spec/machine-roots.json` (also orphaned) and walks one level
  into each declared parent, then hands the roots to `tracker-lint.mjs --scan` - one index writer,
  no second implementation. The walk accepts only visible main clones: `E:\gh` holds 143 children,
  and without that filter the scan offered 164 candidates instead of 110, the 71 extra being
  `.wt`/`.clones`/`.r5clone` aliases each reported as `mapping-missing-at-root` for a repo that was
  already indexed. The validator **fails closed** on a JSON-Schema keyword it does not implement
  (`anyOf` was added when a sibling extended the schema mid-slice), and its suite runs under BOTH
  runners - listed by name in `vitest.config.ts`, the same dual-runner shim `tracker-lint.test.mjs`
  uses - proven non-vacuous by four arms that must fail: an unexpected property, a missing required
  key, an unmapped status token, and an unimplemented keyword.
  It runs in the agentq gate, not only in vitest: a new suite `tracker schema` in `run-all.ps1`, named
  in `gateSuites.agentq` (both the repo config and the installed one) and carried by the install map
  together with `spec/tracker.schema.json` and `spec/machine-roots.json` - `validate-registry.mjs`
  resolves the schema as `../spec` beside itself and `track.mjs` resolves the roots the same way, so an
  installed gate entry without those two files would die on a missing schema. The name is also added to
  the preamble `test-gate-suites-exist.ps1` replicates from `run-all.ps1`, so the guard can resolve it.
- **New suite `text encoding`** - registered in `run-all.ps1`, `install.ps1` and `gateSuites.agentq`, so it runs in
  every land's pre-gate - decodes every source file in the tree strictly as UTF-8 and fails on a run of two or more
  consecutive non-ASCII characters that contains the CP437 render of a UTF-8 lead byte. That is the shape a
  captured-then-rewritten file takes, and it reached main inside a landed commit and survived a diff review, because
  the terminal renders the mojibake with the shapes of the characters it replaced. The fixtures are built from
  codepoints (an ASCII-only source, so the guard can never be the reason it fails) and the two arms against real
  revisions are mutation controls: `2767d4c:CHANGELOG.md` is RED with 8 findings and their codepoints, this file is
  GREEN. A line may opt out with the escape marker the suite documents; exactly one line in the tree does
  (`agentq-flakes.mjs`, whose patterns are ABOUT the mangled marks) and that count is an assertion. The same slice
  removes a duplicated fragment the round-4 changelog union left in the Unreleased Added section.
- The hook cost ledger names the agentq **verb**, not only the tool: a row is now
  `{ts, ms, startMs, tool, verb, deny, session}` and `sat-report.ps1` sums the day per verb. The question a
  per-verb budget cannot answer today is "what does one `status` cost beside one `land`" - a measured day held
  10 463 `run_in_terminal` rows and no verb, so the round-4 table had to be collected by hand with a `git.cmd`
  shim on PATH. The verb comes from one regex over the raw payload, for the tools that carry a command only (a
  megabyte `apply_patch` payload is not scanned), with no `ConvertFrom-Json` and **no process spawn** - the
  metric of that round IS the spawn count, so instrumentation that spawned would erase its own measurement. The
  field is always present and empty when the command runs no agentq, when the tool runs no command, and when a
  flag precedes the verb (`agentq.ps1 -Purpose x land` records nothing rather than guessing `x`); its value is
  bounded to `[A-Za-z0-9-]{1,24}` and lowercased, so it can never carry a quote or a backslash into the JSON
  line. `sat-report.ps1` prints the per-verb table (calls, served, spawned, avg ms) plus
  `VERB COVERAGE rows=… with-verb=…` from the same single pass over the file; `agentq-slo.mjs` and
  `agentq-prune.ps1` needed no change (`JSON.parse` by name, and a file-NAME match). Guards: `sat-report` 16/16
  with the three `status` fixture rows in three different cost classes, and `hook-pre` gains 11 cases - the six
  shapes that must be recognised (installed path, repo path, quoted path, `-v2`, the node CLI, uppercase) and
  the four that must stay empty (another command, a script named but not run, a flag before the verb, a read
  tool), plus "every line of the run carries the field".
- `agentq land` refuses a topic whose merge resolution would silently revert `origin/<onto>`. The class is real
  and was an inch from landing on 2026-11-27: a branch whose tip is a merge of a base already inside main, hand
  resolved back to the old content - it deleted `ps/tests/test-agentq-gate-machine.ps1` (143 lines) and cut
  `run-all.ps1` by 12, `guard-tooluse.ps1` by 18/-3, `install.ps1` by 4, `CHANGELOG.md` by 13. The precheck that
  existed only sees `merge-tree` CONFLICTS, so a clean merge that drops main's bytes was invisible to it. The
  rule is deliberately **not** "the topic merged a base that is already in main" - merging `origin/main` into
  your branch is a legitimate workflow and that naive rule refuses it (fixture B pins that). It fires only when
  the merged tree loses content `origin/<onto>` still has, on a path whose origin side is unchanged since the
  merge base, where the tip's resolution deviates from the clean auto-merge of its own parents. Bounded to a
  handful of git calls, only when the tip is a merge, and none of them on the `lease`/`status`/`since` paths;
  escape hatch `AGENTQ_LAND_NO_STALEBASE=1`, named in the refusal and journaled as `land-stale-base`. Suite:
  `ps/tests/test-land-stale-base.ps1` - four fixtures (reverting branch refused and naming the path; a
  legitimate merge of main allowed; an intentional deletion allowed; a real two-sided merge allowed), and
  mutation-tested: disabling the check turns fixture A green, so it is not decorative.

- MCP: the whole surface is reachable through the server, not only the daemon. 23 new tools - `agentq_since`/`_status`/`_run`/`_note`/`_break`/`_propose`/`_workspace`, `agentq_lease`/`_unlease`/`_land`/`_publish`/`_sweep`, `job_start`/`job_wait`/`job_list` and `cloud_submit`/`cloud_status`/`cloud_workspaces`/`cloud_suspend`/`cloud_resume`/`cloud_reset`/`cloud_log`/`cloud_result` - each wrapping the script a person would call, with named parameters, the script's own exit codes, and a required reason on the destructive ones. Spawning goes through the new `src/pws.ts` (argv arrays, captured pipes, `pwsh` with a `powershell.exe` fallback, a timeout that reports code 124). 30 tools in total; `buildMcpServer` is exported so a test can register against an in-memory transport.

- `-Lane interactive|quick|gate|heavy|batch` and `-Priority` on `run` / run-build: waiters are ranked by priority with aging instead of strict FIFO.
- `agentq-cloud.ps1 -Status -Json`: one read-only JSON document describing every workspace in the cloud registry - state, heartbeat age, idle seconds and queue depth per workspace, plus the names of any the registry could not reach and why. A value that could not be measured is `null`, never `0`, so a client cannot mistake "not measured" for "idle". This is the machine-readable half of `status`, and what a client reads instead of parsing the human table (Vitals' Projects tab, vitals ADR 0050). The MCP's `cloud_status` can ask for the same document with `json: true` instead of one workspace's table. Read-only `gcloud` reads only: nothing is started, stopped, resumed or queued, and the human `status` output is unchanged.
- Atomic multi-resource grant: a run waiting for `build:machine` no longer holds `build:<repo>`.
- Soft slots: quick-lane burst slots; non-batch jobs run beside batch holders (batch runs at Idle priority).
- Idle-yield watchdog: a holder whose process tree is idle stops counting against the machine cap (`idle-yield` / `idle-resume` events).
- `agentq bump`, `agentq burst`, `agentq propose` overrides — reason required, journaled, rate-limited.
- `agentq metrics` (wait/hold p50/p90 per resource × lane × kind) and `agentq rotate` (journal archive; automatic in sweep).
- Journal: `acquired`, `waitSec`/`holdSec`/`lane`/`kind` on done/fail, `commit-failed`, `land-push-failed`.
- Config knobs in `agentq-config.json` (machineCap, gateMachineCap, quickBurst, agingMin, idleYieldMin, idleCpuSec, bumpMax, burstMax, burstMaxMin, overridesPerHour, journalRotateMB).
- Post-land hook ([ADR 0008](docs/adr/0008-post-land-hook.md)): after `agentq land` has pushed, the pushed tree's `scripts/post-land.ps1` (when it exists) is started detached and hidden, once per push (a batch is one push), with `AGENTQ_POSTLAND_REPO`, `AGENTQ_POSTLAND_BRANCH` and `AGENTQ_POSTLAND_SHA`. It runs the pushed commit's copy, outlives the land's job object, and can neither fail nor delay the land. Journal: `post-land`, `post-land-failed`. `AGENTQ_NO_POSTLAND=1` turns it off.
- Orchestrator stage 0 ([ADR 0009](docs/adr/0009-orchestrator-daemon-tasks-control-plane.md), tracker OQ-001 to OQ-012; details in [docs/orchestrator-stage-0.md](docs/orchestrator-stage-0.md)): chat keep-alive for slot leases, land pre-gate in the slot and a green ledger, admission by load and by owner presence, `agentq probe`, `prune` and `doctor`, more numbers in `agentq slo`, `hook-pre.ps1` installed from this repository, an installer that merges the config, and the suites in CI.
- `git-autosync -ParkConflictingCommits` (fleet config `autosync.parkConflictingCommits`): a local commit
  whose patch conflicts with upstream is parked exactly like a twin - backed up (local ref + a push verified
  with `ls-remote` before anything is dropped), dumped as a `.patch` beside a `MANIFEST.tsv` in the park
  root, then dropped from the branch, so the clone moves instead of refusing until its owner rebases.
  Default off: the refusal is unchanged, and `-WhatIf` reports what would be parked. 2026-11-18: codai's
  shared main sat 15 commits ahead for days with autosync refusing, and no one owned the rebase.
- A repo's own land gate: `landGate.<repo>` in `bin/agentq-config.json` (agentq runs its suite list) and
  `gateSuites.<repo>` for the list itself, resolved by `run-all.ps1 -RepoSuites` (exit 2 on a missing key or a
  name that is not a suite, never a silent run-everything). `install.ps1 -RepoSuites` runs the same list before
  installing, so "the suites we run" has one home instead of an agent's scratch script. The static guard
  `install wiring` compares the suite table with `install.ps1`'s map; it found 8 files a gate suite needs that
  the map never carried (`bin\shared-clone-janitor.ps1` and 7 test files), and its first run proved main was
  broken for every clean checkout: `run-all` registered `release phase honesty` and `install` mapped its file
  while the file itself stayed untracked since 9541a44, so a fresh clone threw
  `install: tests\test-release-phase-honesty.ps1 is in the map but not in this checkout`.

- The pre-gate also runs for a land started from the **shared clone**: with no tree of its own it takes a
  scratch slot for the length of the gate and gives it back (journal `land-pregate-slot-released`), and when no
  scratch slot is free, or the one it got has a failed install, it skips the pre-gate with the reason journaled
  instead of gating an unprepared tree or silently letting the queue pay for the discovery. Config
  `landPregateFromMain` (default true), `landPregateScratchWaitMin` (default 1, 0 = skip at once). Measured the
  day before: a land of the gate slice spent its whole queue-side gate on a defect that came from main, which an
  in-slot pre-gate catches before queueing.
- `agentq slo` counts that released slot per repo (`pregateSlotReleased`, table column `preSlot`): a land that
  took a scratch slot for its pre-gate is visible in the ticket summary instead of only in the journal.
- `install wiring` gained two file-level checks and their mutation: every suite's own `-File` is a map key (a
  suite the installer never carries cannot gate anything - the `test-land-default-gate.ps1` gap, generalised),
  and every map **destination** is unique and resolves inside the install root (a duplicate silently loses a
  file, an escaping one writes outside `~/.copilot`). Measured on today's map: 98 destinations, 52 suites.
- `agentq-cloud.ps1 -Status -Json`: a **read-only** JSON surface for every devcloud workspace in the
  registry (`{"v":1,"at":<ISO>,"workspaces":[{ws,vm,project,zone,state,heartbeatAt,heartbeatAgeSec,
idleSec,queueDepth}],"unavailable":[{ws,why}]}`), on stdout and nothing else - the verb Vitals waits
  for (vitals ADR 0050, `DevcloudPanel.tsx`, docs/codwen-projects-page.md §6.3). `state` folds the VM
  status (`suspended`/`stopped`/`suspending`) with the heartbeat (`idle`/`busy`); a figure that cannot be
  measured is `null`, NEVER `0`, and a workspace with no readable heartbeat is `null` there and named in
  `unavailable` with the reason. Only `gcloud compute instances describe` and `gcloud storage cat|ls` -
  no suspend/resume/reset/submit and no journal write. `-Status` without `-Json` is the human table of
  before, unchanged. New suite `tests/test-agentq-cloud-status.ps1` pins the shape, the null rule (a
  mutation that turns a missing heartbeat into `0` is red) and the `ConvertFrom-Json` round-trip.

- A NETWORK git verb is now bounded by WALL CLOCK. git has no transfer timeout of its own, and on 2026-11-28 a
  `git -C <main> fetch -q origin main` inside `agentq land` sat for 10 minutes with the child alive and ~0 CPU -
  the same command from another shell took 2.9 s at that moment - while an earlier one sat 55 minutes. Both held
  `land:<repo>`, so every other agent waited behind a job whose log was 126 bytes and which could not be told apart
  from a hung one. `Invoke-GitNet` (`agentq-v2.ps1`) runs a `fetch`/`push`/`ls-remote` under `gitNetTimeoutSec`
  (default 180 s), kills the child and its remote helper on expiry, prints the exact command that was killed,
  journals a `git-net-timeout` event and sets `$LASTEXITCODE=124` - so a wedged fetch reads as a FAILED fetch its
  caller already handles, never as an unbounded wait. Every network verb in `agentq.ps1`, `agentq-v2.ps1` and
  `git-autosync.ps1` goes through it; `git-autosync` bounds ONLY the network verbs, so the local verbs whose exact
  bytes its callers parse (`ls-tree`, `diff-tree`, `cat-file`) are untouched. `push` has its own, much larger
  `gitPushTimeoutSec` (default 1800 s) because a pre-push hook is legitimately slow (codai `gate:platform`:
  145-182 s per member) - it is a safety net against a wedged transport, not a performance bound. New suite
  `tests/test-git-net-timeout.ps1` pins all of it with a deterministic wedge (an `ext::` remote whose helper
  sleeps, so it needs no network): the kill happens at the bound, is journaled with the verb it killed, the caller
  carries on, and a healthy fetch is neither killed nor journaled.

- `agentq trackers push` uploads the merged tracker INDEX to the Codwen hub and now **splits the request under
  the gateway body cap** instead of failing as one oversized POST. Measured on today's index: 10,761,304 bytes
  against the gateway's `MAX_BODY_BYTES` of 12,582,912 - 1,821,608 bytes of headroom, so ONE more tracked repo
  would have turned the push into a 413 `payload_too_large` and every repo after it worse. `-BatchBytes <n>`
  (default 9,000,000, floor 1024) caps each POST; the envelope is copied and its `repos` narrowed to the batch,
  so each batch is a complete, idempotent upsert per `(owner, repo)` - the ingest never deletes a row absent from
  a batch, which is exactly what makes a subset safe. Repos are packed greedily in index order against their
  compact per-repo sizes, so the report reads `batch 1/2: 37 repo(s), 8786484 bytes` then
  `batch 2/2: 2 repo(s), 281140 bytes`, and `pushed 39 repo(s) in 2 batches`. New suite
  `tests/test-agentq-trackers.ps1` (61 checks): a 6-repo fixture under a 1024-byte ceiling makes SIX requests,
  a 512-byte ceiling is refused with exit 2, and the mutation that defeats the fast path (`if ($true)`) gives one
  request and no batch report. The second batch's timestamp re-renders as `2026-01-02T00:00:00Z` because
  `ConvertFrom-Json` yields a `[datetime]`: the wrapper is not byte-identical to the sender's envelope, so the
  assertion that compared the literal string was wrong, not the module (the doc comment said byte-parity and was
  corrected with it). The verb is a registered gate (`gateSuites.agentq`, with an input-map entry so it is skipped
  when its own inputs are untouched).

### Fixed

- **A dead-owner lease carrying a CHAT BINDING was taken over by a different chat.** The 2026-11-29 inline
  dead-owner takeover reclaimed any lease whose owner pid looked gone whenever the slot "provably had no unsaved
  work" - and `Test-SlotHasWork` reports _no work_ for a directory it cannot read as a git repo, so a slot bound
  to another chat was taken and reset in the very call that asked for a free slot. That breaks the D7 contract
  (a reloading chat gets its OWN slot back WITH its uncommitted tree) and left `lease chat` red on main, which
  made every land whose inputs touch `agentq-v2.ps1` fail its pre-gate. The takeover now skips a slot whose chat
  binding names a chat other than the caller's - the dead-takeover suite's fixtures carry no binding, so the
  feature itself is untouched there - and `lease chat` check 10d covers the regression.
- **The stale-base guard refused the ordinary "merge main into my topic" workflow.** A land whose tip merges
  `origin/main` into itself was accused of reverting origin whenever the topic legitimately replaced a line of a
  file main also had, while an unrelated line of that same file was in conflict: the guard compared the
  resolution's lines against origin's blob directly, and origin's line survived only inside the clean
  auto-merge's `<<<<<<< ... >>>>>>>` block - a place where the merge decided nothing, since a resolution must
  choose a side. The comparison now runs over the lines the clean auto-merge kept OUTSIDE its conflict hunks,
  and every line set is built with `join`+`split`: measured 2026-11-28, `& git cat-file -p <sha>` can return ONE
  multi-line string rather than an array of lines, which left the sets holding a single bogus key and turned the
  guard into a pure false-positive generator. `test-land-stale-base.ps1` gains fixture **E** (a merge-main topic
  that replaces a line of a file which ALSO conflicted elsewhere) as the regression, mutation-checked: E is RED
  on the pre-fix guard and GREEN after, while fixture A (a real revert) stays refused.
- **The install gate could be held for hours by a wedge, silently.** `ps/install.ps1` took
  `Global\agentq-install-gate` and then printed nothing: on 2026-11-28 a holder left over from a shell whose
  lease had expired 18 h earlier (2 h 40 m of wall-clock, 2.1 s of CPU) blocked three installs at once with no
  line from any of them, and a holder that dies mid-hold leaves the mutex abandoned - every later install then
  waited the full 45-minute cap and failed. The gate now writes `bin/agentq-install-gate.holder.json`
  (`{pid, at, src}`) on acquire and removes it in `finally`, prints
  `install gate: waiting up to N min - held by pid X since Y` BEFORE it waits (or says that no holder
  published a marker), caps the wait at **12 min** instead of 45, reports how long it actually waited, and ACQUIRES an
  abandoned mutex with a named line instead of stalling until the cap. `ps/tests/test-install.ps1` pins the
  protocol in 8a-8g (45 checks, was 38).

- **A change to `ps/install.ps1` widened the land gate to every suite.** The pool's global-input map treated
  every mapped path as machinery, so an edit to the installer - which runs no suite itself - forced the full
  pooled gate instead of selecting the handful of suites that declare it. Each global input is now classified
  **HARNESS** (the runner, the suite table, the pool half, the selection module, this gate caller: a change
  alters which suites exist or how they run, so it still widens to every suite and the refusal NAMES the file)
  or **SCOPED** (`ps/install.ps1`: narrows to its declarers). `ps/tests/test-gate-input-selection.ps1` pins
  both sides with a discriminating pair - the same synthetic change classified the two ways selects
  differently.

- **A fixture that has to spawn before it can write a marker gets a window that clears one spawn.** Three
  `wait-job` checks in the `jobs` suite watch a marker a hidden child appends (`^RB_EXIT=`, `Traceback`), and
  their window was a flat 20 s. On a box at 100 % CPU with 300+ `pwsh` alive the child's own startup exceeded
  it: measured 2026-11-28 the suite reported `log not there yet` and `TIMEOUT after 0.4 min` for a product
  that was correct, and `FAIL wait-job DONE on literal marker with ^ (not a regex anchor) code=3` on a tree CI
  accepted. Those two windows are now one measured spawn + 20 s, from the single calibration at the top of the
  suite. Bounds that do NOT have to clear a spawn - a pre-written log, and the `-MaxSec` override probes that
  assert the bound itself - keep their constants, so a real failure still surfaces in seconds.
- **"job-start returns at once" is proved structurally, because it cannot be a number of seconds.** One `pwsh`
  spawn on this machine measured 1.5 s quiet and 151.2 s saturated, so the `-lt 7` bound on the launcher was a
  load test: measured 2026-11-28 the `jobs` suite red it with `151.2s` while the launcher behaved. The fixture
  job now blocks on a sentinel the suite writes only after the launcher returned, so the job cannot have ended
  early for any other reason - a launcher that waited produces `EXIT=0` in the job's log by the time it
  returns, and that is what the check reads. The sentinel wait is capped (30 s, scaled on the measured spawn
  cost) so a regression fails instead of hanging the suite, and a healthy run pays nothing for it.
  The first version of that check failed on the state it looks for: `Get-Content -Raw` on an EMPTY file returns
  `$null`, and `$null -notmatch <pattern>` evaluates to nothing - falsy, not `$true` - so an empty log read as a
  failed check. A mutation probe against the REAL launcher caught it (`A_real_CHECK_VERDICT=FAIL` with
  `LOG_BYTES=0`, `$null -notmatch` printing an empty line); the read is cast to a string.
- **A fixture that must outlive one spawn is sized on the measured spawn cost, not on a constant.** The `-Pid`
  checks read a process's exit code through a handle opened while it is still alive, and they pinned the
  fixture's life at 5 s: measured 2026-11-28 with a 18.7 s startup baseline, the fixture was dead before
  `wait-job`'s own spawn finished - the log read `waiting on pid 99368` and `DONE: pid 99368 exited` in the
  same second, the code came back unreadable, and the documented fallback left `(exit 0)` absent on a green
  tree. Deterministic A/B with a simulated 20 s spawn: the 5 s fixture / 30 s bound failed to read the code,
  while `max(5 s, 3 x spawn)` / `max(30 s, 4 x spawn)` read it. On a quiet box (spawn 1.5 s) both branches
  reduce to the constants of before, so CI timing is unchanged - verified by running the same probe twice.
- **A spawn cost on a saturated machine is not a constant, so a `wait-job` bound check calibrates its
  startup baseline on the run it judges.** The `jobs` suite proves `wait-job` does not block past its
  `-MaxSec 2.5` by subtracting a measured `pwsh` startup, and it calibrated that baseline with two runs
  taken a moment earlier. Measured 2026-11-28 on a box at 100 % CPU with 300+ `pwsh` alive: baseline 18.7 s
  (min of two), the probe 34.5 s with the bound respected - adjacent invocations cost 19 s and 32 s, so the
  earlier baseline under-estimated the spawn that followed it, and the check went red in a suite whose
  product was green. It now re-measures the baseline immediately before a second probe of the same shape and
  reports both numbers: a real "blocks past its bound" bug fails both attempts, a load spike does not.

- **A `wait-job` fixture bound is a hang guard, not a latency assertion, and 60 s does not clear a saturated
  machine.** The pool that gates every land runs 44 suites under contention, and four cascade checks in the
  `jobs` suite (`wait-job -JobId DONE`, the registry's `state done / exitCode 0 / endedAt`, the log's
  `EXIT=0` + `DONE`, and `jobs list shows done`) all judge ONE fixture job that has to finish inside its wait.
  Measured 2026-11-28 on a box at 100 % CPU with 300+ `pwsh` alive: the suite ran red (`EXIT=1`) with that job
  still `state running, exitCode null` at the 60 s bound, while the CI run of the same tree was green on those
  checks - the bound, not the product. The six fixture waits now use `-MaxSec 180`; a wait returns the instant
  the registry says done, so a healthy run pays nothing and only a genuinely hung job pays the longer ceiling
  (it still fails, just later). The remaining sub-120 s bounds in this suite are log-based or fixture-file
  waits with no process spawn behind them, and are deliberately unchanged.
- **A worker that dies WITHOUT asserting anything no longer reds the land gate.** The cloud pool that gates
  every land is shared, so one flaky suite stops the whole fleet: measured 2026-11-28, `guard format exit=1
pass=53 fail=2 sec=14` where the two failures were the group's own exit code and the coverage ratchet, with
- **A worker that dies WITHOUT asserting anything no longer reds the land gate.** The cloud pool that gates
  every land is shared, so one flaky suite stops the whole fleet: measured 2026-11-28, `guard format exit=1
pass=53 fail=2 sec=14` where the two failures were the group's own exit code and the coverage ratchet, with
  **no output from the worker at all** - a process that was killed or crashed, not one that judged (the two
  pool runs either side of it were `pass=54 fail=0 sec=6`). The shape is not a spawn that never happened: the
  orchestrator re-emits worker stderr and the worker prints `N failure(s)` before exiting 1, so a throw would
  have been visible, and no suite in the pool kills a process it did not start. The orchestrator therefore
  retries a group **once** when it exits non-zero having printed no `FAIL` line, because a failure that was
  ASSERTED always prints one - a real regression can never be retried away, and a second silent death is now
  reported as `# group <name> died with no output twice (exit=N)` instead of a bare exit code. Proven by
  mutation in a copy, with the worker replaced by a stub through the `AGENTQ_GF_WORKER` seam: with the retry
  removed the group dies and **5 checks go red**; with the "no FAIL line" discriminator removed an asserted
  failure IS retried (`attempts=2`) and the check forbidding it goes red. Full suite `checks=61 pass=61 fail=0`
  (7 new checks, `groups=7`), 57 s under load - the same order as the 54-check run before it.

- **A `guard format` worker could die mid-shard and leave the gate red with no failing assertion behind it.**
  Measured in the cloud land-gate pool on 2026-11-28: the run that took `sec=14` (against `sec=6` for the two
  green pool runs either side of it) reported `guard format exit=1 pass=53 fail=2` as `FAIL group block-3
exited non-zero exit=1` plus `FAIL required check not exercised: case prettier --write --config (no cfg)` -
- **A `guard format` worker could die mid-shard and leave the gate red with no failing assertion behind it.**
  Measured in the cloud land-gate pool on 2026-11-28: the run that took `sec=14` (against `sec=6` for the two
  green pool runs either side of it) reported `guard format exit=1 pass=53 fail=2` as `FAIL group block-3
exited non-zero exit=1` plus `FAIL required check not exercised: case prettier --write --config (no cfg)` -
  one check short of 54, and the missing one was the LAST case of the last shard. A worker writes its id file
  from its own `finally`, so a case that never runs is a check the coverage ratchet can never see, and the
  gate goes red for something that was never asserted. The shape is a spawn that never happened: `& $Exe`
  raises a TERMINATING error when the child cannot be started, and the `$ErrorActionPreference = 'Continue'`
  that `Hook` restores for the call does not cover it. Every case now goes through `Hook-Case`: **retry once**
  - a real regression throws on both attempts, a resource hiccup does not - and if it throws twice, **FAIL
    that case with the exception type and message**, reporting BOTH of its ids so a warn case cannot also trip
    the ratchet. Mutation-checked in a copy: forcing both attempts to throw gives 43 FAIL lines naming
    `RuntimeException: synthetic spawn failure` with **zero** `required check not exercised` lines, and forcing
    only the first attempt to throw still gives `checks=54 pass=54 fail=0`.
    that case with the exception type and message**, reporting BOTH of its ids so a warn case cannot also trip
    the ratchet. Mutation-checked in a copy: forcing both attempts to throw gives 43 FAIL lines naming
    `RuntimeException: synthetic spawn failure` with **zero** `required check not exercised` lines, and forcing
    only the first attempt to throw still gives `checks=54 pass=54 fail=0`.

- **The `PowerShell suites` job was red on `main` for four independent reasons, none of them a defect in the
  code it judged.** Baseline run 46080801888 finished `suites=92 failed=4` on a commit whose tooling was fine,
  so every land after it inherited a red it did not cause. (1) **`jobs`** pinned the sync contract at 14
  properties while the contract has carried 15 since 2026-11-25 (`agentq-jobs-lib.ps1:224` names `placement`),
  so the exact-field `Compare-Object` always found a difference; `placement` is now in the list. (2) **`worktree
v2`** read the process table with `-ErrorAction SilentlyContinue`, so a failed or degraded CIM query produced
  an EMPTY list - "no process references this slot" for every slot - and a slot whose process was very much
  alive was parked on the runner. The read is now fail-closed in one place (`Get-ProcLineMap` + `InUseReason`):
  an unreadable table, or zero rows without an exception, means IN USE and the report says which. The fixture
  no longer polls the same facility the guard uses to see its sleeper: the sleeper writes a marker only it can
  write, and the assertion requires both the slot to survive and the output to name it. (3) **`git-autosync`**
  read the doctor's exit code through `pwsh -NoProfile -Command "& '<script>'"`, which maps a legitimate
  `exit 3` to 1 (measured: the same script gives 3 through `-File` and 1 through `-Command`, while an `exit 0`
  script gives 0 both ways), so the assertion was unfalsifiable for the one verdict it exists to accept - on a
  hosted runner, which has no scheduled task, the doctor legitimately reports FAIL. It now uses `-File`, and the
  doctor itself wraps its report so a terminating error becomes `FAIL doctor could not complete: …` and exit 3
  instead of PowerShell's default 1; new control 13g forces exactly that line to throw in a copy and requires
  `DOCTOR:` and an exit code of 0 or 3. (4) **`autosync wip snapshot`** builds its mutation baseline from
  history (`git log -S`), which `actions/checkout`'s default `fetch-depth: 1` hides, and the red blamed a
  missing `*.prefix.bak`; the job now fetches full history (the repo is small) and the message names the shallow
  checkout and its fix. All four are pinned by an `Ok`/`Check` that reports the value it judged, so the next red
  of this kind carries its own diagnosis.
- **`sat-report.ps1`'s classifier suite existed and ran nowhere.** It was in neither `ps/tests/run-all.ps1`'s
  suite map nor `ps/install.ps1`'s, so the `VERB COVERAGE` assertions that came with the per-verb ledger could
  never fail - a guard nobody executes is a comment. Nothing audited the two lists in that direction (the
  README's "each `test-*` file in this folder is one suite" is a description, not a check), and the suite had
  never been reachable by name either. Registering it in one list and not the other is the same defect one step
  over, which is how it was caught: `install wiring` went RED on all three of its checks (`1 missing:
test-sat-report.ps1`, "every suite -File is a map key", "`gateSuites.agentq` is a valid, fully installed gate
  test-sat-report.ps1`, "every suite -File is a map key", "`gateSuites.agentq`is a valid, fully installed gate
list") and GREEN at`pass=19 fail=0`once the file was mapped. The suite resolves its subject as`$PSScriptRoot\..\bin\sat-report.ps1`, which is exactly the installed layout, so `bin\sat-report.ps1` and its
test are mapped together. Proven by running the three suites through the sanctioned runner
(`run-all.ps1 -Only 'hook pre,sat report,install wiring'`): `hook pre`60/60,`sat report`16/16,`install wiring`19/19,`RUNALL_EXIT=0`; before the map edit the same command ended `failed=1`.
list") and GREEN at `pass=19 fail=0`once the file was mapped. The suite resolves its subject as`$PSScriptRoot\..\bin\sat-report.ps1`, which is exactly the installed layout, so `bin\sat-report.ps1` and its
test are mapped together. Proven by running the three suites through the sanctioned runner
(`run-all.ps1 -Only 'hook pre,sat report,install wiring'`): `hook pre`60/60,`sat report`16/16,`install wiring`19/19,`RUNALL_EXIT=0`; before the map edit the same command ended `failed=1`.
- **Nine `gateSuites.agentq` suites could never be SKIPPED, because the pool's input map had no entry for
  them.** `Select-AqSuites` fails open on an unknown name: with no globs it always runs the suite, so every
  gated change paid for `lease spawns`, `land capacity`, `land stale base`, `agentq reclaim`, `agentq approve`,
  `takeover chat`, `args comma`, `gate input selection` and `agentq timings` no matter what had actually
  changed. The map now has **44 entries for the 44 suite names (0 missing, 0 extra)**, each pointing at the
  module its suite actually drives, and the proof run reports `Proved=True run=2 skip=42`: **nine suites moved
  from "always runs" to "skippable"**, measured per name by touching each glob and asserting the suite is
  selected (`pass=18 fail=0`).

- **`since` reaped dead tickets and ate the caller's lease-loss notice, although the brief calls it
  READ-ONLY.** It ends in `Show-Status`, and it was not in the `$script:ReadOnly` set, so it ran as a working
  verb: `Get-Live` dropped every dead ticket before `agentq sweep` could report it, and `Show-LeaseNotices` /
  `Show-MessageNotices` consumed the notice the caller was supposed to see on its next working call. The verb
  is the FIRST call of nearly every task boot, so the loss was fleet-wide and silent - and `Register-Agent`
  already excluded `since`, i.e. the code was half-way to the documented contract. `since` is now in the
  read-only set, which also stops it rewriting the machine capacity, sampling the adaptive cap, dropping an
  expired burst and sampling the load probe. Session liveness is unchanged (line ~2674 renews the session for
  `since` explicitly). Found by the new guard in `ps/tests/test-status-readonly.ps1`, not by reading the code:
  the suite went 3 FAILED with the verb as it was and ALL PASS with it moved, on the same fixture.

- **`agentq since` spawned git twice to do one log.** `rev-parse --abbrev-ref '@{u}'` existed only to pick the
  NEXT spawn's argument, and its output was never printed. The log now asks git for the upstream itself
  (`log '@{u}'`), with the `HEAD` fallback keeping the no-upstream case at the same two spawns as before, so
  the change only ever removes one. Measured with a `git.cmd` shim first on PATH on the same fixture:
  **4 spawns before, 3 after** (`rev-parse` to resolve the repo + `rev-parse --abbrev-ref '@{u}'` + `fetch` +
  `log` -> `rev-parse` + `fetch` + `log`), with
  byte-identical output in both the has-upstream and the no-upstream case.

- A hung child in `ps/tests/test-lease-spawns.ps1` can no longer hang a gate. Every fixture child now has a
  bounded wait (override `AGENTQ_TEST_CHILD_BOUND_SEC`); on timeout the child is KILLED, its stdout, stderr and
  elapsed time are printed, the suite FAILS, and its `%TEMP%\aqspawn-*` tree is still removed (retried, and then
  asserted gone). Before this, the suite produced no verdict for hours while the 15-minute re-lease wait was
  live, so a red test looked like a wedged gate. Proven by pointing a child at `Start-Sleep 600`: 18 s to a red
  verdict with the diagnostic, instead of a hang.

- **Landing into the cloud pool waited the full three-minute staleness window on the first job after a
  suspend.** A resumed VM does not re-run its startup script, so a runner frozen across the suspend looks
  exactly like a healthy-but-busy one and the client only asked after `-StaleClaimMin` (3 min) had passed:
  measured 2026-11-27, land #5 spent 217 s in `queue->claim`, 180 s of it exactly that window and 37 s of
  reset+claim. The base of the heal doubling is now short (~30 s) **only when THIS run performed the
  wake**; a VM this run did not wake keeps the conservative floor, and `Test-CloudPeerBusy` still refuses
  to reset under a peer. New `-WakeFirstHealMin` / `cloudWakeFirstHealMin` (default 0.5 min); the policy
  is the pure `Get-HealFirstIntervalMin`, driven by `ps/tests/test-agentq-cloud-heal.ps1` (behaviour, not
  a text pin - the previous checks passed even with the three-minute window restored). Reachable from the
  MCP as well (`cloud_submit.wakeFirstHealMin`, the sibling of the already-exposed `staleClaimMin`).
- **`agentq` was silently opted OUT of land batching - the one repo whose gate is the entire 43-suite pool
  run (~11 min).** The default list is `codai` + `brivio`, so a repo named nowhere batches nothing, and two
  agents landing `agentq` at the same time run TWO full gates back to back: measured 2026-11-27,
  `fix/lease-reuse-hot-path` and `perf/lease-spawn-stale-base` gated 43 suites twice within four minutes,
  and the second land also paid 412 s waiting for `verify:agentq`. The shipped config now names
  `agentq`, so a holder absorbs up to three waiting land tickets of the same `-Onto` into ONE gate and ONE
  push (bisected if the batch fails, quarantined topics excluded). Pinned by `ps/tests/test-land-batch.ps1`
  - deleting the key returns silently to the two-gates-per-pair behaviour.
- **A half-reverted `poolParallel` knob made every `agentq` land fail at the gate.** The revert removed the
  key from `agentq-config.json` but left the reader in `ps/devcloud/gate.ps1` and the assertions in
  `ps/tests/test-land-gate-pool.ps1`, so the composed tree a land gates on failed with
  `FAIL the repo pins a poolParallel in 4..8 ... value=` and refused the push (land #7: `LAND_EXIT=6`,
  22,7 min and 43 suites spent, nothing pushed). Restored as ONE consistent state: the key is back, pinned at
  **4** - the width measured tonight (`-Parallel 4` vs `8` = 1035,7 s vs 1049,2 s, i.e. noise, so widening the
  pool is not the lever) - the reader keeps its rule-C-safe position AFTER the dot-source re-assert, and the
  assertions pass again (`land gate pool` 52 pass, was 51/1).
- **A re-lease that NAMES a slot my own session already holds waited out the whole scratch staleness bound
  (15 min).** `-Slot scratch-N` skipped D5's reuse-before-renting fast path, which only fired for an UNNAMED
  request: it fell into `New-Lease`, found the slot held by my own still-fresh session and NOT stale, and
  polled until `leaseScratchIdleMin` (15 min) expired it - every poll hand-building a string of every held
  lease. Measured in `ps/tests/test-lease-spawns.ps1`: **905 s** at `-Parallel 4` and **906 s** at `-Parallel 8`
  (constant, so contention is not the cause), while every other suite in the same runs is 2-60 s - that ONE
  wait was **87% of the devcloud pool gate (1044 s)** and of every land pre-gate that rents through it.
  `Get-SlotReuse` now takes the explicit slot, so a named re-lease of my own CLEAN slot returns at once (the
  same reuse, only reached through `-Slot`). `Test-GitClean` still refuses a dirty slot, which keeps the old
  wait-then-take-over path and its backup, and `-Wait` is still excluded, so the pre-gate - which RESETS the
  slot it rents - is unaffected. Verified: the same suite on the same machine, **10 s**, `PASS (11)`
  (906 s -> 10 s), with the reuse leg still resolving the repo in ONE combined `rev-parse` and ZERO
  `worktree list`/`prune` spawns.
- **Nothing bounded a genuinely wedged pool suite.** `devcloud/pool-suites.ps1` called `run-all.ps1` with no
  `-TimeoutMin`, so a hung suite held its pool slot until the job's own infrastructure timeout. It now passes
  `-TimeoutMin 20` - ~10x the honest worst case (slowest suite 60 s, whole 16-suite run < 2 min) - so a wedge
  is reported as a failed suite WITH its log (the `-LogDir` echo) instead of a silent hold. The static ratchet
  in `test-land-gate-pool.ps1` now pins both `-TimeoutMin` and an explicit `-Parallel`, so changing either is
  a deliberate edit rather than an accident.

- **`With-Mutex` capped the wait at 30 s and then threw the answer away.** The `WaitOne(30000)` result was
  discarded, so a caller that LOST the race sat in the wait for the full 30 s of dead time and then ran the
  body anyway - the mutex is not held by then, so the 30 s bought nothing at all. Every `land capacity` pool
  run reported `sec=30` while its own assertions take ~1 s, and a local land that contended twice took
  **64.7 s** = 2x30 + work. The wait is now bounded by `$env:AGENTQ_MUTEX_WAIT_MS` (default 30000, so
  production behaviour is unchanged), a `mutex-timeout` journal event records an exhausted wait, and a test
  can shrink the bound instead of sleeping 30 s to exercise the timeout path.
- **`SLOT SHARE` printed the bare slot name, so the same slot in two repos read as one duplicate lease.**
  Slot names repeat per repo (`codai\scratch-1` beside `marcai\scratch-1`); a 2026-11-27 report of "duplicate
  leases" was two repos with the display as the only defect. It now prints `[<repo>/<slot> <role>]`.
- **`devcloud/gate.ps1` hardcoded the pool suite concurrency in four places** (the `-LocalOnly` run, its
  echo, and both `$inner` argv shapes). There is now a `-PoolParallel` parameter (default 4, the value every
  measurement was taken at) threaded through all four, and a help entry recording that 4 -> 8 is inside the
  noise because the suites are contention-bound on one pool checkout. The parameter also exposed a scoping
  trap worth naming: gate.ps1 dot-sources `ps/bin/agentq-suite-inputs.ps1`, whose OWN `param()` block
  declares `[int]$PoolParallel = 4` - and dot-sourcing does not scope a sourced script's parameters, it
  assigns them into the CALLER's scope. So `-PoolParallel 7` was accepted and then read back as **4**, with
  no assignment anywhere in the file to grep for (the variable printed 7 at the top of the script and 4
  thirty lines later). The knob is re-asserted from `$PSBoundParameters` after the dot-source, and a static
  ratchet fails the suite if that re-assert is ever removed - otherwise the parameter is silently inert.

- **The scheduled terminal reap never finished, so no terminal was ever reaped.** `reap-terminals.ps1` called
  `console-signal.ps1` with no timeout; console-signal wedges inside `AttachConsole`, so the reaper blocked there
  **before** the grace/force steps, and every 30-minute run leaked two processes that never exited (11 stuck pairs,
  +2 per run = 96/day) while the population stayed flat at ~460 shells / ~46 GB. The signal step is now bounded by
  the new `-SignalTimeoutSec` (default 25): `Start-Process -PassThru`, `WaitForExit(ms)`, `taskkill /T /F` on
  timeout, and the reap continues. Verified live: the same command that had run **477 s and produced nothing** now
  finishes in **79 s** with `killed: 278, forced: 278`, freeing **279 processes and 26 GB**.
- `console-signal.ps1`'s Ctrl+C does not actually close an idle shell, so every reap is a force-kill
  (`graceful: 0, forced: 278`). Not fixed - noted so nobody reads `forced` as a defect of the timeout above;
  force-killing is acceptable because chat foreground terminals and terminals younger than `-MinAgeHours` are
  never candidates.

- `agentq land` (and `publish -Land`) now reaps its own auto-generated `publish/*` SOURCE branch after a
  landed push - and only that: a human-named branch, the target itself, and the branch a working slot is on
  are kept. Origin had accumulated **466** `publish/*` branches, **201** provably already merged into `main`
  (every commit's patch-id present); `publish` mints `publish/<session>-<ts>` and nothing ever deleted it
  (one session alone left ~100). A topic absorbed into a batch is reaped by the holder that landed it (the
  waiter returns early on the batch result). A failed delete is journaled (`land-reap-failed`) and never fails
  the land; the delete uses `git push --no-verify` because husky's client pre-push runs a CODE gate
  (`scripts/ci/check-rollout-vm-hardening.mjs`) that cannot apply to deleting a ref. Output: one
  `reaped publish/x (landed into <target>)` or `kept publish/x: <reason>` line.
- Land pre-gate no longer stands aside for a dirty CALLER slot. A land started from the slot its chat is
  still working in has uncommitted files by definition, and the pre-gate used to SKIP there - which pushed
  the whole gate (p50 7 min, p90 20-40 min, max 3 h) back INSIDE the cap-1 `land:<repo>` mutex. Measured:
  171 of the `land-pregate-skipped` journal lines in 48 h said exactly "the slot has uncommitted or untracked
  files" (138 codai + 33 brivio), and the queue holder was seen spending 49 of its 99 minutes running gates
  under the mutex. It now rents the resettable scratch slot for the gate (the same `Get-PregateScratchSlot`
  the shared-clone path uses; reset to `origin/<onto>` so it can never judge files that are not the topic's),
  leaves the caller's tree untouched, and releases it when the gate is done. It skips only when no scratch
  can be had either.
- Shared-clone guard (ADR 0004): `sharedCloneMode: refuse` now **really denies** a source write instead of
  returning `WARNING (allowed)`. The axiom D-40 soft path downgraded the documented refusal, and the journal
  proves the writes went through anyway: 710 `shared-write` events for codai (mode `refuse`) between
  2026-11-12 and 2026-11-18 - which is exactly what kept the shared clone drifting and `git-autosync`
  refusing (2026-11-18: 15 unpushed commits, 174 dirty files behind a "refuse" that did nothing). The
  refusal now uses `Deny-Exit -HardBlock` (skips the D-40 downgrade); an `axiom-override:` no longer lifts
  it, and the journaled `CODAI_SHARED_CLONE_WRITE_OK=1` is the only one-off escape. `warn` and `off` are
  unchanged, and docs/plan/markdown/.copilot-tmp stay writable in the shared clone.

### Changed

- **`landBatchMax` defaults to 3 (was 4): one holder absorbs up to TWO waiters.** With `agentq` in
  `landBatch`, two extra 43-suite land gates (~11 min of pool wall-clock each) now fold into the holder's
  single gate instead of running back to back, and the batch path and `Get-LandBatchSize` finally agree on one
  literal. An explicit `landBatchMax` in `agentq-config.json` still wins (clamped 2..4);
  `ps/tests/test-land-wait.ps1` pins the literal default AND proves both overrides, by loading only that
  function's definition into its own scope with `Get-Config` and `Get-JournalFor` stubbed.

- `agentq lease` resolves its result with one git spawn fewer per arm: `head` is taken from the repo
  resolution's existing combined `rev-parse` (which now also asks for `--short HEAD`) instead of a second
  `rev-parse` of its own. Measured in `ps/tests/test-lease-spawns.ps1` on the same slot in the same session:
  **fresh 8 -> 7, reuse 4 -> 3**. `head` is the short HEAD of the repo the lease was resolved against: it is
  display-only - no machine reader, and not a field of the on-disk lease record - but a caller that leases from
  OUTSIDE a slot it already holds now sees its own HEAD there rather than that slot's. `Get-RepoInfo` also
  decides "is this a repo" by the number of output lines rather than `$LASTEXITCODE`, because an unborn HEAD
  makes the new directive exit 128 while still printing the lines it always printed.

- `agentq status`, `log`, `metrics` and `doctor` only read the state folder; dead tickets are reaped by working verbs and by `sweep`.
- The guard honours `sharedCloneMode` under Windows PowerShell 5.1 (it was ignored in the editor).
- A chat that releases its own slot from a script file is recorded as the releasing chat (`byChat`); before, only an `unlease` typed in the command counted.
- The repository passes `prettier --check .` again (formatting only): four committed files (`ps/tests/README.md`
  and three documents under `docs/`) were not in prettier 3's canonical form, so `pnpm lint` - the first step of
  CI - was red on main. Measurement trap behind the miss: prettier 3 honours `.gitignore`, so a `--check` run on
  a path under `.copilot-tmp/` prints "All matched files use Prettier code style!" for _any_ content; the verdict
  needed `--ignore-path` pointing at an empty file AND a control file that must fail.
- run-build default `-TimeoutMin` 25 → 240; deploy-clean release-slot lease wait follows `QueueTimeoutMin`.
- Lease activity includes git index/HEAD writes in the slot (work from another shell no longer expires).
- agentq-sync publishes v3 holders first so the hub's position model stays correct.
- **One measured budget for task and scratch slots, instead of two independent ones.** `Get-SlotRoom`
  derives the machine-wide room from the live numbers (`(free disk - 20 GB) / 8 GB` and
  `(free commit - minFreeCommitGB) / 2 GB`, whichever is smaller) and `Get-TaskSlotBudget` subtracts the
  machine-wide scratch leases, so a scratch slot and a task slot now cost the same room and cannot
  together exceed the machine. Scratch floor 5 -> 8, ceiling 8 -> 12. A refused scratch lease reports the
  measured offer and room instead of a bare "it is still held", and the refusal is journaled
  (`scratch-alloc-denied`, `slot-admission-denied`) only when the allocation is really refused.
  Measured live 2026-11-26: 26/26 reported slots were in fact 20 scratch + 15 task + 1 land against a
  measured room of 30, i.e. the machine was over-subscribed rather than leaking slots.
- **The lease chat grace is read from config instead of being hardcoded.** `agentq-slo.mjs` fixes
  `TARGETS.liveChatIdleMin` at 30, `agentq-v2.ps1` says in a comment that 30 must match it, and the code
  default had already been raised to 30 - but BOTH config copies still pinned `leaseChatGraceMin: 20`, and a
  key present in the config beats the default, so that raise had never taken effect. A lease whose chat had
  been idle 20-30 min was therefore expired by the reaper and then counted by the SLO as an avoidable loss
  (`slotsLostLiveChat`, target 0, 34 in OQ-001). Both copies are now 30, and the two `status` display sites
  read the same knob (`$chatWin`) instead of a hardcoded 30, so the table can no longer call a lease `chat`
  one moment before the reaper takes it. Suites: `test-agentq-lease-liveness.ps1` (13 checks) ALL PASS,
  `test-lease-chat.ps1` (40 checks) ALL OK.
- **`agentq scale` - one step to see why `N/N` is not a small pool.** The slot budget is derived from the
  machine and re-measured on every call; an agent that reads `26/26` takes it for a fixed, too-small setting
  and asks for more slots. The new READ-ONLY verb prints the formula with the live numbers (disk and commit
  room, the task cap, the scratch offer, what is held) and states the part that is easy to misread: a
  per-repo `N/N` is the LANES, not the machine, because `build:<repo>` tickets are independent and only
  `build:machine` (max 2) is shared. `-Json` returns the same as an object; `agentq help scale` documents it.
- **Six `git` processes fewer per re-lease, and a re-lease no longer pays for a registration check.**
  `Get-RepoInfo` asked `rev-parse` twice (top-level, then common dir); the two directives are independent,
  so one process now prints both lines in argument order - a saving paid at the start of EVERY verb, not
  only `lease`. A slot that is already registered is recognised by reading `gitdir:` out of the slot's own
  `.git` file instead of running `git worktree list --porcelain`, and the unconditional `git worktree prune`
  moved into the branch that actually adds a worktree. Measured with a `git.cmd` shim, same slot, 6 leases:
  10.33 -> 7.5 `git` spawns per lease (-27.4 %), `worktree list` 6 -> 0, `worktree prune` 6 -> 1. Pinned by
  the new `ps/tests/test-lease-spawns.ps1` (11 checks), which fails if the combined directive is split and
  whose mutation arm proves the check is not vacuous.
- **A `lease` no longer hands a repo-info OBJECT to `git` - the reason the message notices degraded in
  silence.** `$repo` and `$Repo` are ONE variable in PowerShell (names ignore case), so a script-scope
  `$repo = Get-RepoInfo $Repo` leaves `$Repo` holding the object; the next `Get-RepoInfo $Repo` stringified
  it into `-C "@{Top=...; Common=...; Name=...}"`, which git rejects, so the caller got `$null` and said
  nothing. `Get-RepoInfo` now returns a repo-info object handed to it, which fixes the class in one place
  rather than the one call site. Found by the shape assertion above, red on the re-lease arm before the fix.
  The same bug cost every READ verb that assigns `$repo` before a callee reads `$Repo`, so the fix is not
  lease-only: measured with the same shim, `git` spawns per run are `status` 2 -> 1 (-50 %), `since` 6 -> 4
  (-33 %, and its `-C "@{...}"` line is gone) and `who` 0 -> 0. The suite also deletes its
  `%TEMP%\aqspawn-<pid>-<hex>` fixture tree in a `finally`, guarded by an exact match on the leaf it minted
  from its own pid, because a killed run used to leave that tree behind for the nightly sweep and a pattern
  guard would have let one of two concurrent runs delete the other's live tree.
- **A machine-wide bound on heavy gates (`gate:machine`), pinned by a suite whose mutation arm goes red.**
  A heavy land pre-gate took only `verify:<repo>` - cap 1 PER REPO - so N repos ran N ~90-fork gates at
  once (13 concurrent gates measured on this machine, 2026-11-26). `Expand-Resources` now adds
  `gate:machine` to any `verify:*` primary in the gate/heavy/batch lanes, and its cap is read from config
  (`gateMachineCap`, default 3, floor 1) rather than from the queue's sticky `capacity` file: a sticky file
  must not be able to raise a machine-wide bound, and a bound that stops all progress is not a bound. A
  plain `build:machine` run is never gated by it. Pinned by the new
  `ps/tests/test-agentq-gate-machine.ps1` (16 checks in 7 cases, ~51 s, deliberately NOT in
  `gateSuites.agentq` because it spawns and waits on holders): blinding the `Get-Capacity` branch turns it
  red on exactly the two checks that state "the cap is config, not a file" - raising `gateMachineCap` to 2
  must admit the same command, and a hand-written `queues\gate_machine\capacity` of 9 must be ignored
  (3 FAILED, exit 1) - while the floor-1 case stays green, so the arm is a semantic mutation, not a syntax
  break.
- `gateMachineCap` is pinned explicitly in the shipped `agentq-config.json` (3, the value that was
  previously only the code default), and `gate:machine` is listed in the README's resource list and in
  `spec/acp-lock.md`'s resource conventions, so the resource is discoverable outside the source tree.

### Security

- `zod` 4.6.7 (GHSA-mrhx-c7xc-m3w5) and the fixed releases of five transitive packages; `pnpm audit` is clean (it reported 14 findings, three of them high).

## [0.2.0] - 2026-10-06

### Added

- `agentq hook <claude|codex|copilot|vscode>`: pre-tool hook that reads the agent's payload on stdin and routes build, install, deploy and commit shell commands through `agentq run` (mode `rewrite`, default) or denies them with the command to run instead (mode `deny`). Frozen or blocked resources are denied in every mode. Fails open: on any error it prints nothing and exits 0.
- `agentq hook-config <agent>`: prints the snippet that registers the hook for Claude Code, Codex, GitHub Copilot CLI or VS Code Copilot.
- Rules file (`$AGENTQ_HOOK_RULES`, `$AGENTQ_HOME/hooks.json`, `<repo>/.agentq/hooks.json`) for extra matches; a repository file can add rules or tighten to `deny`, never switch the guard off.
- Environment: `AGENTQ_HOOK_MODE`, `AGENTQ_HOOK_RULES`, `AGENTQ_HOOK_BIN`.
- Library exports for the pure hook functions (`decideHook`, `classifyCommand`, `buildRewrite`, `hookConfig`, ...).

## [0.1.0] - 2026-10-06

### Added

- ACP-Lock 0.1 daemon: FIFO tickets with capacity, leases, pid liveness, freeze marks and a hash-chained JSONL journal over JSON-RPC on 127.0.0.1 with a bearer token.
- CLI: `daemon`, `run`, `status`, `mark`, `break`, `note`, `log`, `verify-journal`, `mcp`.
- MCP server exposing the same operations as tools.
- Library: `connect`, `hold`, `call`, `startDaemon`, `Coordinator`.
