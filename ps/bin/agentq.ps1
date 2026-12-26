<#
agentq — cross-agent coordination for builds, deploys, installs and commits on this machine.

NEW HERE? RUN `agentq help` FIRST. It prints every verb (one line each, grouped) and `agentq help
<verb>` prints that verb's usage plus a copy-paste example (`agentq help land`). Unknown verbs and
unknown flags print the same index and exit 2, so a guess costs one call, not a search. The list below
is the long form of the same thing; it is not the only way in.

WHY: many agents share one clone (and its worktrees). Before this, every lock was
poll-and-race, per worktree, with no reason field and no shared history, so builds
corrupted each other's .next/.turbo, deploys raced, a commit swept another agent's
staged files, and nobody could see who held what or why (incidents 2026-09-03..27).

MODEL
  * A RESOURCE is a string: build:<repo>, build:machine (capacity 2), install:<repo>,
    commit:<repo>, deploy:<repo>:<target>, or anything you name. <repo> is the name of
    the COMMON git dir's parent, so every worktree of one repo shares its resources.
  * A TICKET is a waiter/holder: one JSON file per ticket in
    ~/.codai/coord/queues/<resource>/<seq>-<id>.json. FIFO order = seq, allocated under a
    named OS mutex (Global\agentq-<resource>) so two processes never get the same seq.
  * The first <capacity> live tickets in seq order HOLD the resource. The rest wait.
  * Liveness: holder pid + its process start time (PID-reuse safe) + a heartbeat file
    touched every 20 s by `run`. A dead pid is reaped at once; a heartbeat older than
    -StaleMin (default 10) marks the ticket STALE (visible in status, reason recorded);
    `agentq break` removes it with a reason.
  * A resource can be MARKED frozen|blocked with a reason (~/.codai/coord/marks/). `run`
    and `acquire` refuse a frozen/blocked resource and print who froze it and why. A
    `land:<repo>` mark older than `landFreezeMaxMin` (30) minutes is EXPIRED: the next
    land breaks it, records why, and proceeds (docs/RELEASE_TRAIN.md: never for a whole
    train). Incident/provider/deploy marks never expire.
  * Everything is appended to ~/.codai/coord/journal.jsonl (one JSON per line):
    queued, start, done(exit,dur), fail, break, mark, unmark, note, commit(sha,paths).
    `status`, `log`, `since` read it — this is how agents learn what others did.

COMMANDS (all accept -Repo <path>; default = current dir's repo. -ExpectRepo <path> or
          env AGENTQ_EXPECT_REPO refuses (exit 3) when the resolved repo differs — X-02)
  agentq run     -Resource build -Purpose "why" -- <command...>   queue, hold, run, release
                  -Resource may be a short kind (build|install|deploy:<target>|commit) —
                  expanded to <kind>:<repo>; build also takes build:machine (cap 2) and
                  waits for >= -MinFreeGB RAM (config key minFreeGB, else 12).
  agentq commit  -Purpose "why" -Message "type(scope): msg" -Paths a,b [-NoPush]
                  under commit:<repo>: add+commit ONLY those paths, trailers
                  Agent-Session / Agent-Purpose, then fetch+merge+push with retry.
  agentq status  [-All] [-Json]    holders, waiters, stale, marks (this repo or all);
                                  -Json/--json prints the SAME data as JSON (see JSON OUTPUT)
  agentq log     [-Last 30] [-All] recent journal entries
  agentq since   [-Hours 12]       what changed in this repo: journal + git log
  agentq mark    -Resource R -State frozen|blocked -Reason "..."   (unmark: -State clear)
  agentq break   -Resource R [-Id <ticket>] -Reason "..."          remove a stale/stuck ticket
  agentq note    -Message "..."    free-form journal entry (handoffs, "don't touch X")
  agentq acquire / release         low-level (scripts): acquire prints the ticket id
  agentq lease   -Purpose "why" [-Slot task-2] [-Branch b] [-Ref r] [-Wait [-MaxMin n]]
                                  take a slot lease (ADR 0001); prints the slot path (exit 0).
                                  -Wait: poll for a free slot, bounded to -MaxMin minutes
                                  (default 5, never unbounded) -> exit 0 leased, 7 bound
                                  expired without a slot, 3 the slot is frozen/blocked.
                                  -Wait also works as a bounded "is a slot free?" probe: with -Wait,
                                  -Purpose may be omitted (a plain lease still requires it).

JSON OUTPUT (-Json / --json; `status --json` is the machine form of the == table. Keys are
  stable; other agents parse them. The plain table output is UNCHANGED when the flag is absent.)
    { agents, leases, releases, marks, tickets, load, bursts, slotQuarantine }
      agents   = the == AGENTS line: { limit, base, state (present|away|night|unknown|off), why,
                 inputIdleSec, sampleAgeSec, night, nightWindow, leased }
      leases   = the == SLOTS rows: { leaseId, repo, slot, role (the kind), state
                 (ok|session|chat|owner-gone|STALE), idleMin, chatIdleMin, branch, session (holder
                 terminal), purpose, path, pid, created, beat, alive, stale, why, holderAlive,
                 sessionIdleMin, sessionVia } - `alive` is the owner PID only; `holderAlive`/`why` are
                 agentq's own verdict on the holder (session beat, the app's session events, the app-restart
                 grace, slot work; ADR 0017); `session` = owner pid gone but the holder session is alive
      slotQuarantine = the == SLOT QUARANTINE rows: { repo, slot, since, holderSession, leaseId,
                 purpose, cause, ref, dirty, path, unreadable } - slots never handed to a new lease
                 until their holder takes them back (ADR 0017)
      releases = the == RELEASES rows: the release record (repo, target, state, sha, phase,
                 committed, follow, session, purpose, supersedeSha, pendingSha, exitCode, ...);
                 `phase` is the LAST checkpoint entered, not the step that failed - `exitCode` (when
                 recorded) is the run's own exit code and does not belong to any phase
      marks    = the == MARKS rows: { resource, state, at, session, reason }
      tickets  = the == QUEUES rows: { resource, role, lane, prio, state, ageMin, session,
                 purpose, id, heldMin, waitedMin, hold } - ageMin is the ticket's age (queue + hold);
                 a HOLD row's heldMin runs from the grant and waitedMin is the queue before it
      load     = the == LOAD line: { enabled, saturated, probeMs, medianMs, samples, ageSec,
                 thresholdMs, src }
      bursts   = the == BURST lines: { resource, by, until, session, reason }

v3 SCHEDULER (devcloud F1, 2026-10-11)
  -Lane interactive|quick|gate|heavy|batch  (build default gate, others quick); -Priority -50..50.
  Waiters are ranked by lane base + priority + bumps + aging (+5 per agingMin waited), not FIFO.
  A land re-run after a hold timeout (landHoldTimeoutMin, default off) ages from its first queue time (ADR 0029).
  All tickets of one run are granted ATOMICALLY: nothing is held while any part still waits, so
  waiting for build:machine no longer blocks build:<repo>. Soft slots on build:machine:
  quick/interactive get `quickBurst` extra slots; non-batch jobs may run beside batch holders
  (batch runs at Idle CPU). Idle-yield: a holder whose process tree burned < idleCpuSec over
  idleYieldMin stops counting against the machine cap until CPU returns.
  agentq bump    [-Id t | -Session s] -By 20 -Reason "..."  raise MY waiting ticket; -Session/-Id target one explicitly (cap bumpMax)
  agentq burst   [-Resource build:machine] -By 1 -Minutes 30 -Reason "..."  temporary extra slot
                  (refused when RAM/commit headroom < 2x the gate; cap burstMax/burstMaxMin)
  agentq propose [-Reason "..."]  diagnose my wait and APPLY safe remedies (break dead/STALE >2x
                  holders, bump my long waits, short burst when RAM allows); prints the rest
  Overrides need -Reason (>= 8 chars), are journaled and limited to overridesPerHour per session.
  agentq metrics [-Hours 24] [-Json]   wait/hold p50/p90 per resource x lane x kind
  agentq rotate                        archive journal now (sweep does it above journalRotateMB)
  Knobs: bin/agentq-config.json (machineCap quickBurst agingMin idleYieldMin idleCpuSec bumpMax
  fairShare burstMax burstMaxMin overridesPerHour journalRotateMB). Plan: E:\gh\vmui\docs\devcloud\PLAN.md
  fairShare: true|false | { enabled, maxPerSession } - when >= 2 sessions compete on a resource with
  cap >= 2, waiters are interleaved by round over sessions and a session may hold ceil(cap/sessions)
  slots (ADR 0014 D4). AGENTQ_NO_FAIRSHARE=1 opts out for one call.

CLOUD PLACEMENT (devcloud F2, DC-037)
  agentq run -Resource build -Where local|cloud|auto [-Ws <name>] -Purpose x -- <cmd>
  cloud = run on the repo's warm workspace through agentq-cloud.ps1 (git delta upload, log stream,
  remote exit code; contract E:\gh\agentq\spec\job.md). No local tickets are taken.
  auto  = cloud when the repo has a workspace (config cloudWorkspaces) AND the command is a
  build/typecheck/test/lint kind AND (local build:machine is full, or free RAM/commit is below
  the gate, or the kind's local p50 hold >= cloudAutoMinSec). Otherwise local.
  Default = env AGENTQ_WHERE, else local. AGENTQ_WHERE=local is the opt-out everywhere.
  Journal: cloud-queued / cloud-done / cloud-fail (resource cloud:<ws>) + placement(where, why).
  Evidence: a run that reached the workspace writes the whole log into the TARGET repo as runs/<jobid>.log
  and appends ONE row to that repo's own run journal (docs/RUNS.md or RUNS.md, following its columns,
  idempotent by job id; a repo without one gets the log only, .gitignore is never edited).

STAGE 0 OF THE ORCHESTRATOR PLAN (ADR 0009, tracker OQ-001..012, 2026-11)
  status / log / metrics / doctor only READ the state folder (no reaping, no capacity rewrite, no notice
  consumed, no registry write). Reaping happens in working verbs and in `agentq sweep`.
  agentq probe [-Force] [-Json]   take a load sample now: start latency of a trivial process + seconds since
                  the last keyboard/mouse input. `status` prints it as == LOAD and == AGENTS.
  Admission by load (config `admission`): while the probe median is above probeMs, no new task lease and no
  second gate/heavy/batch build; quick/interactive are never held; held longer than maxHoldMin = admitted
  anyway (journal admission-hold / admission-override). AGENTQ_NO_ADMISSION=1 opts one call out.
  Agent limit (config `agentLimit`): the machine-wide limit on task leases follows owner presence and a
  night window (present / away / night); a value that is not set = taskSlotsMachine. Never stops a running
  lease. AGENTQ_NO_AGENT_LIMIT=1 opts one call out.
  Chat keep-alive: the per-tool-call hook binds a chat to the lease of a slot it works in and refreshes it on
  every later tool call of that chat; a chat active within leaseDeadIdleMin counts like a live owner shell.
  Land pre-gate: `agentq land` from a leased task slot runs the gate on the rebased result in that slot BEFORE
  taking the land ticket (exit 6 before the queue on failure). From the shared clone it takes a `scratch-N`
  slot for the length of the gate and gives it back; with no free slot - or one whose install is known to have
  failed - it skips the pre-gate and journals why. A tree that already passed a gate command is not gated
  again (green ledger, greenTtlHours). Config `landPregate`, `landPregateFromMain`, `landPregateScratchWaitMin`;
  AGENTQ_LAND_NO_PREGATE=1 off.
  agentq prune [-WhatIf] [-Days n] [-All] [-Json]   remove state nobody needs (also run by sweep).
  agentq doctor [-All] [-Src <checkout>/ps] [-Json] [-Only <check[,check]>] [-Quiet]
                 health report; exit 1 when a check fails. -Only runs just those checks (unknown name =
                 exit 2 listing the valid ones), -Quiet prints the findings only.
  agentq slo [-Hours 168] [-Json]  adds queue time, waits over 10 min, hook cost per day, start-probe buckets
                  and slots lost with a live chat.

EXIT CODES: 0 ok; command's own exit code for `run`; 3 = frozen/blocked or timed out;
2 = usage error; 7 = `lease -Wait` bound expired without a free slot; 12 = `land` environment failure
(the pre-push could not run its tool in this process - not a conflict; ADR 0017).
#>
# Hand-rolled argument parsing: `pwsh -File agentq.ps1 run ... -- cmd -x` passes `--` and
# the command's own dashed flags to the script, which PowerShell's binder rejects
# ("parameter name '' is ambiguous"). Everything after the first `--` is the command.
$Verb = 'status'; $Resource = $null; $Purpose = $null; $Message = $null; $Paths = @()
$Repo = $null; $ExpectRepo = $null; $State = $null; $Reason = $null; $Id = $null
# -Session <id> (2026-11-23): tick the SELECTOR for `bump`. Bare `bump` matches the caller's own
# session; -Session names a session explicitly and -Id names one ticket, so a waiter can bump ONLY its
# own ticket instead of the sibling whose session the bare form happened to resolve to (the reported
# bug: `bump -By 20` from one session raised a land + a perf(gate) land to 105/100). Kept out of
# $script: - the script scope IS the top scope, so a $script: reset after the parse loop would wipe it
# (the 2026-11-22 class that silently dropped -Lane/-Priority/-Capacity).
$PickSession = $null
$Capacity = 1; $TimeoutMin = 60; $StaleMin = 10; $Last = 30; $Hours = 12; $MinFreeGB = 12
$MinFreeGBGiven = $false
$All = $false; $NoPush = $false; $NoWait = $false; $Json = $false; $CapacityGiven = $false
$StaleOnly = $false; $IdleHours = [double]0; $Reclaim = $false; $Track = $false
# -Exclusive (2026-11-29): the caller must OWN the worktree it leases - no D5 reuse of a slot this
# session already holds, and no take-over of a slot whose holder is still ALIVE (idle is not gone).
# deploy-clean passes it: two deploy TARGETS of one repo carry separate tickets (deploy:auth, deploy:pay)
# but lease the SAME release worktree, so a REUSED slot reset to the second deploy's sha killed the
# first with `Deploy refused: checkout is not at <sha> (DEPLOY_SHA)`.
$Exclusive = $false
# timings: a flag this dispatcher does not type itself is forwarded verbatim to agentq-timings.ps1, so a
# knob that module already supports (-LogDir, -Top, -AllSlots, -WorktreeRoot, -NoSlots, -MaxLogsPerDir,
# -NoLastGreen) is reachable
# from `agentq timings` without a second edit here. `-Root` is deliberately NOT one of them: that name is
# prewarm's (it has its own case above) and would be swallowed there.
$TimingsExtra = @()
# bounded slot acquisition for `lease -Wait` (exit 7 on the bound; 0/3 otherwise).
$Wait = $false; $MaxMin = $null; $MaxMinGiven = $false
# v2 (ADR 0001): slots/leases, release runs, landing (implemented in agentq-v2.ps1).
$Slot = $null; $Role = $null; $WtPath = $null; $Branch = $null; $Onto = $null; $Gate = $null
# (c) owner 2026-11-28: `land -WaitShare [-WaitShareMin n]` waits (bounded, 15 min default) for the fair
# share to admit a land slot instead of refusing at once. The refusal itself is unchanged: on the bound it
# is still exit 3, nothing queued and no ticket held. Opt-in, so a land without the flag behaves as before.
$WaitShare = $false; $WaitShareMin = 15
# -RebaseOnConflict (2026-11-23): a land pick conflict normally means "rebase the topic and land again",
# but the merge is computed when the ticket reaches the head of the queue, so that advice cannot be
# followed while the ticket is still queued. With this flag land rebases the topic onto origin/<onto> in
# its own slot and retries the pick once. Off by default: without it the land path is unchanged.
$RebaseOnConflict = $false
# -KeepSlot (2026-12-25, ADR 0017 addendum): with config landReleaseSlot.<repo> on, `land` gives the caller's clean TASK
# slot back to the pool the moment its ticket queues (the topic is on origin). An agent that keeps building in the same
# slot after `agentq land` - a stacked branch on top of the one it lands - passes this to keep the lease.
$KeepSlot = $false
# -Hold [-HoldMin n] (ADR 0012): the holder is running a long job OUTSIDE the slot and asks agentq to keep
# the lease until then (journalled, bounded). Without it a lease is reclaimed when its slot has seen no work
# for leaseIdleMin (45 min) / leaseOwnerIdleMin (90 min, live owner shell) - work, not "the chat is busy".
$Hold = $false; $HoldMin = $null
$FbKind = $null; $EvalSample = $false
# -Code <n> (release-end): the wrapped command's exit code, recorded SEPARATELY from `phase` (see
# Invoke-ReleaseEnd). `phase` is not an attribution of failure, so the code can never be stored on it.
$Code = $null; $Phase = $null; $Unsafe = $false; $Target = $null; $Sha = $null; $Ref = $null; $Follow = $null
$RunId = $null; $OwnerPid = 0; $LeaseId = $null; $Also = @(); $Base = $null; $DoLand = $false; $Force = $false
# -ForceLive (2026-12-16): the SECOND, deliberate key for `unlease`, used only to steal a lease whose owner
# PROCESS is still alive. `-Force` alone is for a holder that is gone (the scheduled dead-lease reaper's
# proof is pid + procStart), and it used to be enough to end a live-but-idle session's lease - which is how
# a force-release handed a slot (with its uncommitted work) to the next lease, and the owner then read the
# reset tree as "a step reverted my files". Two keys because the two situations have different costs.
$ForceLive = $false
# recover (2026-11-21): -To = target worktree for a restore (dry run unless -Apply is also given).
# -WholeTree (2026-12-19): write the snapshot's WHOLE tree instead of the default 3-way apply of its own
# change; honoured only on a clean target exactly at the snapshot's parent (Invoke-Recover).
$To = $null; $Apply = $false; $WholeTree = $false
# quarantine (B2, 2026-12-24): -Lift ends a slot's quarantine by hand (with -Repo -Slot -Reason; backs the tree up first).
$Lift = $false
# v3 (devcloud F1): lanes, priority, overrides, watchdog, metrics.
$Lane = $null; $Priority = 0; $By = 0; $Minutes = 30; $TimeoutGiven = $false
# perf (agentq-perf.ps1): the report's own flags. Every one MUST be initialised here - Show-Perf reads
# them all and Set-StrictMode turns an unset-variable read into a throw (the 2026-11-21 `$script:MmFloors`
# class, which took down every `agentq run`). `-Top` is ALSO a knob of the `timings` module, so its parse
# arm below is verb-aware; see the note there.
$Since = $null; $Top = 0; $Slow = $false; $Trend = $false; $RefreshBaseline = $false; $FailOnRegression = $false
# perf metric-sample filters (2026-11-30, unified store): -Kind/-Gate are ALSO nouns of other verbs
# (feedback -Kind, land -Gate), so their parse arms are verb-aware (below); -Tool/-Verb/-Period are new.
$PerfKind = $null; $PerfTool = $null; $PerfVerb = $null; $PerfGate = $null; $PerfPeriod = $null
# devcloud F2: placement.
$Where = $null; $Ws = $null
# ADR 0005 (W4-2): advisory path claims.
$Claims = @()
# ADR 0007: `agentq workspace take|release|list -Name <ws>` (sub-verb is the first bare word after the verb).
$WsName = $null; $Sub = $null
# ADR 0009 stage 0: prune (-WhatIf, -Days), doctor (-Src <checkout>/ps).
$WhatIf = $false; $Src = $null; $Days = 0
# doctor -Only <check[,check]> -Quiet (2026-11-25): the two questions asked most often before starting
# work ("is this install in sync?" / "would heavy work run LOCAL on this box?") must not pay for the
# whole report, and a caller that only wants the findings should not have to filter a table of `info`
# lines. -Only filters which CHECKS run (unknown name = usage error, never a silent empty report);
# -Quiet keeps the human report's findings and drops its `ok`/`info` lines. Neither touches -Json.
$DoctorOnly = @(); $Quiet = $false
# ADR 0003 W2-5: set by Invoke-Land while an absorbed land waiter waits for its batch result.
$script:WaitAbort = $null; $script:WaitAborted = $false
$script:PreemptNote = ''; $script:WaitSec = 0; $script:CommitDone = $false
# D4: ticket id whose fair-share refusal was already journaled (the wait loop polls every few seconds;
# without this the journal would grow one `fair-share` line per poll).
$script:FsNoted = ''
# D3: cache of the memory floors Get-MachineMemory reads out of the config. It MUST exist: the function
# starts with `if ($null -eq $script:MmFloors)`, and under Set-StrictMode that READ throws
# ("The variable '$script:MmFloors' cannot be retrieved because it has not been set"), which took down
# every `agentq run` (2026-11-21, caught by this repository's own fair-share suite).
$script:MmFloors = $null
# prewarm (2026-11-25): knobs of prewarm-cloud.ps1, forwarded verbatim by `agentq prewarm`. The wait
# is NOT $WaitSec - that name is already the wait loop's, and PowerShell variables ignore case, so the
# two would be ONE slot and a prewarm would silently change the wait loop's bound.
$ActivityMin = $null; $MaxResumesPerDay = $null; $PrewarmWaitSec = $null; $VmState = $null
$GcloudExe = $null; $PrewarmRoot = $null; $PrewarmConfig = $null; $PrewarmTickLog = $null
$MaxTickSec = $null; $ReportDays = $null; $PrewarmReport = $false
$PrewarmOff = $false; $script:PrewarmCfg = $null
$Rest = @()
$RecipeArgs = @()
$argv = @($args)
$dd = [array]::IndexOf($argv, '--')
if ($dd -ge 0) { $Rest = @($argv | Select-Object -Skip ($dd + 1)); $argv = @($argv | Select-Object -First $dd) }
$i = 0
# `agentq help [<verb>]`, `agentq -h|--help|-?`: the discoverability entry point. An agent that does
# not know a verb exists must be able to ask in ONE step. Before this there was no `help` verb at all,
# so `agentq help` fell into `default` (dump the whole comment block, exit 2 = "failed" to an agent)
# and an agent looking for `land` burned 7 turns guessing verb names (2026-11-20).
if ($argv.Count -and "$($argv[0])".ToLowerInvariant() -in @('help', '-h', '--help', '-help', '-?', '/?')) {
  $Verb = 'help'
  if ($argv.Count -gt 1 -and "$($argv[1])" -notlike '-*') { $Sub = "$($argv[1])".ToLowerInvariant() }
  $argv = @()
}
if ($argv.Count -and "$($argv[0])" -notlike '-*') { $Verb = "$($argv[0])"; $i = 1 }
if ($Verb -eq 'workspace' -and $argv.Count -gt 1 -and "$($argv[1])" -notlike '-*') { $Sub = "$($argv[1])".ToLowerInvariant(); $i = 2 }
# `recipe` owns its OWN grammar (sub-verb, a positional name, repeatable -Param k=v, --detach), so it is
# captured WHOLE here and parsed by agentq-recipes.ps1 - the generic flag parser below never sees it.
if ($Verb -eq 'recipe') { $RecipeArgs = @($argv | Select-Object -Skip 1); $argv = @() }
while ($i -lt $argv.Count) {
  $a = "$($argv[$i])"
  $name = $a.TrimStart('-').ToLowerInvariant()
  $next = { if ($i + 1 -ge $argv.Count) { throw "agentq: $a needs a value" }; $script:i++; "$($argv[$script:i])" }
  switch ($name) {
    'resource' { $Resource = & $next }
    'purpose' { $Purpose = & $next }
    'message' { $Message = & $next }
    'paths' {
      # In-process '& agentq.ps1 -Paths $arr' delivers ONE arg "a b c" (or the array itself); a .ps1
      # wrapper with -File delivers "a,b". Accept all: commas first, then whitespace when no comma.
      $raw = @($argv[$i + 1]); if ($i + 1 -ge $argv.Count) { throw "agentq: $a needs a value" }; $script:i++
      $vals = @(); foreach ($r in $raw) { $vals += @("$r") }
      while ($i + 1 -lt $argv.Count -and "$($argv[$i + 1])" -notlike '-*') { $script:i++; $vals += "$($argv[$i])" }
      $Paths = @($vals | ForEach-Object { if ($_ -match ',') { $_ -split ',' } elseif ($_ -match '\s' -and -not (Test-Path -LiteralPath $_)) { $_ -split '\s+' } else { $_ } } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    'repo' { $Repo = & $next }
    'claims' { $Claims = @((& $next) -split ',' | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_ }) }
    'expectrepo' { $ExpectRepo = & $next }
    'state' { $State = & $next }
    'reason' { $Reason = & $next }
    'id' { $Id = & $next }
    'session' { $PickSession = & $next }
    'capacity' { $Capacity = [int](& $next); $CapacityGiven = $true }
    'timeoutmin' { $TimeoutMin = [int](& $next); $TimeoutGiven = $true }
    'stalemin' { $StaleMin = [int](& $next) }
    'last' { $Last = [int](& $next) }
    'limit' { $Last = [int](& $next) }
    'hours' { $Hours = [double](& $next) }
    'minfreegb' { $MinFreeGB = [double](& $next); $MinFreeGBGiven = $true }
    'all' { $All = $true }
    'nopush' { $NoPush = $true }
    'nowait' { $NoWait = $true }
    'wait' { $Wait = $true }
    'maxmin' { $MaxMin = [double](& $next); $MaxMinGiven = $true }
    'json' { $Json = $true }
    'staleonly' { $StaleOnly = $true }
    'idlehours' { $IdleHours = [double](& $next) }
    'stale-only' { $StaleOnly = $true }
    'idle-hours' { $IdleHours = [double](& $next) }
    'reclaim' { $Reclaim = $true }
    'exclusive' { $Exclusive = $true }
    'track' { $Track = $true }
    'slot' { $Slot = & $next }
    'role' { $Role = & $next }
    'hold' { $Hold = $true }
    'holdmin' { $Hold = $true; $HoldMin = & $next }
    # `-Kind`/`-Gate` are nouns of TWO verbs: `feedback -Kind`, `land -Gate` keep their meaning, while
    # `perf -Kind|-Gate` are the metric-sample filters (2026-11-30). Verb-aware, like `-Top` above.
    'kind' { if ("$Verb".ToLowerInvariant() -eq 'perf') { $PerfKind = (& $next).ToLowerInvariant() } else { $FbKind = & $next } }
    'tool' { $PerfTool = & $next }
    'verb' { $PerfVerb = & $next }
    'gate' { if ("$Verb".ToLowerInvariant() -eq 'perf') { $PerfGate = & $next } else { $Gate = & $next } }
    'period' { $PerfPeriod = (& $next).ToLowerInvariant() }
    'sample' { $EvalSample = $true }
    'path' { $WtPath = & $next }
    'branch' { $Branch = & $next }
    'onto' { $Onto = & $next }
    # (c) `land -WaitShare`: wait for the share to admit instead of refusing at once.
    'waitshare' { $WaitShare = $true }
    'waitsharemin' { $WaitShare = $true; $WaitShareMin = [double](& $next) }
    'rebaseonconflict' { $RebaseOnConflict = $true }
    'keepslot' { $KeepSlot = $true }
    'phase' { $Phase = & $next }
    'unsafe' { $Unsafe = $true }
    'code' { $Code = [int](& $next) }
    'target' { $Target = & $next }
    'sha' { $Sha = & $next }
    'ref' { $Ref = & $next }
    'follow' { $Follow = & $next }
    'runid' { $RunId = & $next }
    'ownerpid' { $OwnerPid = [int](& $next) }
    'leaseid' { $LeaseId = & $next }
    'also' { $Also = @((& $next) -split ',' | Where-Object { $_ }) }
    'lane' { $Lane = (& $next).ToLowerInvariant() }
    'priority' { $Priority = [int](& $next) }
    'by' { $By = [int](& $next) }
    'minutes' { $Minutes = [int](& $next) }
    'where' { $Where = (& $next).ToLowerInvariant() }
    'base' { $Base = & $next }
    'land' { $DoLand = $true }
    'force' { $Force = $true }
    'forcelive' { $ForceLive = $true }
    'to' { $To = & $next }
    'apply' { $Apply = $true }
    'lift' { $Lift = $true }
    'wholetree' { $WholeTree = $true }
    'ws' { $Ws = & $next }
    'name' { $WsName = & $next }
    'whatif' { $WhatIf = $true }
    'src' { $Src = & $next }
    'days' { $Days = [double](& $next) }
    # doctor: -Only <check[,check]> (the check keys of Invoke-Doctor), -Quiet = findings only.
    # `-Only a,b` arrives as ONE token in-process but as TWO from a native `pwsh -File` call (PowerShell
    # turns `a,b` into an array before binding) - the same trap `-Paths` documents, so it consumes the
    # following non-flag tokens exactly the same way. Without this, `-Only x,y` is a usage error, which
    # is the one outcome a filter flag must never produce by accident.
    'only' {
      $vals = @($argv[$i + 1]); if ($i + 1 -ge $argv.Count) { throw "agentq: $a needs a value" }
      $script:i++
      while ($i + 1 -lt $argv.Count -and "$($argv[$i + 1])" -notlike '-*') { $script:i++; $vals += "$($argv[$i])" }
      $DoctorOnly = @($vals | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
    }
    # prewarm: the knobs of prewarm-cloud.ps1, forwarded. -VmState/-Gcloud/-Root/-ConfigPath/-TickLog
    # exist so the suite (and a manual probe) can drive a fake gcloud instead of touching a real VM.
    'activitymin' { $ActivityMin = [int](& $next) }
    'maxresumesperday' { $MaxResumesPerDay = [int](& $next) }
    'waitsec' { $PrewarmWaitSec = [int](& $next) }
    'maxticksec' { $MaxTickSec = [int](& $next) }
    'reportdays' { $ReportDays = [int](& $next) }
    'report' { $PrewarmReport = $true }
    'vmstate' { $VmState = & $next }
    'gcloud' { $GcloudExe = & $next }
    'root' { $PrewarmRoot = & $next }
    'configpath' { $PrewarmConfig = & $next }
    'ticklog' { $PrewarmTickLog = & $next }
    'off' { $PrewarmOff = $true }
    'quiet' { $Quiet = $true }
    # perf (agentq-perf.ps1): the report's flags. `-Top` is verb-aware ON PURPOSE - the `timings` module
    # has its OWN `-Top`, which the `default` arm below forwards verbatim (its help advertises it), so a
    # plain `'top'` case would swallow the value and silently change `agentq timings -Top 5`. For any
    # other verb a `-Top` stays a usage error, exactly as before.
    'since' { $Since = & $next }
    'top' {
      # `perf` owns this value, so it validates it here. A bare `[int](& $next)` is NOT a rejection: a
      # failed cast is not fatal under $ErrorActionPreference='Continue' (it writes an error and leaves
      # the variable at 0), so `agentq perf -Top abc` reported the default and exited 0. TryParse makes a
      # typo a usage error, the same as any other bad flag of this verb.
      if ("$Verb".ToLowerInvariant() -eq 'perf') {
        $tv = "$(& $next)".Trim()
        $tn = 0
        if (-not [int]::TryParse($tv, [ref]$tn)) {
          [Console]::Error.WriteLine("agentq: -Top wants a number (got '$tv').")
          [Console]::Error.WriteLine("  flags of 'agentq perf': agentq help perf")
          exit 2
        }
        $Top = $tn
      }
      elseif ("$Verb".ToLowerInvariant() -eq 'timings') { $TimingsExtra += $a; while ($i + 1 -lt $argv.Count -and "$($argv[$i + 1])" -notlike '-*') { $script:i++; $TimingsExtra += "$($argv[$i])" } }
      else {
        [Console]::Error.WriteLine("agentq: unknown argument '$a' (put the command after '--').")
        [Console]::Error.WriteLine("  flags of 'agentq $Verb': agentq help $Verb")
        [Console]::Error.WriteLine("  every verb:             agentq help")
        exit 2
      }
    }
    'slow' { $Slow = $true }
    'trend' { $Trend = $true }
    # baselines: verb-aware ON PURPOSE, for the same reason `-Top` above is. BOTH `agentq perf` and
    # `agentq timings` own a baseline and both modules take `-RefreshBaseline`/`-FailOnRegression`, but
    # matching them as plain cases set ONLY the perf flags - so `agentq timings -FailOnRegression`
    # silently never reached agentq-timings.ps1 and reported nothing (measured 2026-12-16). Neither
    # flag takes a value, so the timings arm just forwards the token.
    'refreshbaseline' {
      if ("$Verb".ToLowerInvariant() -eq 'timings') { $TimingsExtra += $a } else { $RefreshBaseline = $true }
    }
    'failonregression' {
      if ("$Verb".ToLowerInvariant() -eq 'timings') { $TimingsExtra += $a } else { $FailOnRegression = $true }
    }
    # `agentq <verb> -h|-help|--help|-?` is THE habit an agent has ("how do I call this verb?"); it must
    # print that verb's usage + example and exit 0, not the bad-flag error. Owner 2026-12-02: an agent
    # tried `-help`/`--help` on a verb and it did not exist. `-h`/`--help`/`-?` as the FIRST token are
    # already the index (handled above); this covers the flag AFTER a verb. The handler runs at dispatch
    # time, where Show-AgentqHelp exists (defined below, after this parser).
    'h' { $script:VerbHelp = $true }
    'help' { $script:VerbHelp = $true }
    '?' { $script:VerbHelp = $true }
    default {
      # `agentq trackers push [...]` (agentq-trackers.ps1 §push) is the ONE positional a tracker verb
      # takes, and the flags after it (-Hub/-KeyFile/-DryRun/-Repo) belong to push, not to agentq. The
      # whole tail is therefore forwarded verbatim rather than demanding `--`: without this the
      # documented spelling died in the parser with "unknown argument 'push' (put the command after
      # '--')" (measured 2026-11-28). Deliberately scoped to that one word, so a mistyped flag
      # (`agentq trackers -jsn`) is still refused here with the fix instead of at the Node tool.
      if ($Verb -and $Verb.ToLowerInvariant() -eq 'trackers' -and "$a".ToLowerInvariant() -eq 'push') {
        $Rest = @($argv[$i..($argv.Count - 1)]) + @($Rest)
        $i = $argv.Count
        break
      }
      # `agentq cloud autoscale|status [...]` (2026-12-17) forwards the tail VERBATIM, like trackers
      # push: the tool owns its flags (-Ws/-All/-Demand/-Apply/-Json/-Quiet) and none is declared here,
      # so the documented spelling must not die in the parser with "unknown argument".
      if ($Verb -and $Verb.ToLowerInvariant() -eq 'cloud') {
        $Rest = @($argv[$i..($argv.Count - 1)]) + @($Rest)
        $i = $argv.Count
        break
      }
      # timings forwards an untyped flag (with its value) straight to the module instead of refusing it.
      # The usage string is the only place a user learns the flags, so a supported-but-untyped knob is
      # otherwise unreachable from the verb (2026-11-27: `timings -LogDir <dir>` was refused with
      # "unknown argument" while the module accepted exactly that flag and its own error text told the
      # user to pass it).
      if ($Verb -and $Verb.ToLowerInvariant() -eq 'timings' -and $a -like '-*') {
        $TimingsExtra += $a
        while ($i + 1 -lt $argv.Count -and "$($argv[$i + 1])" -notlike '-*') { $script:i++; $TimingsExtra += "$($argv[$i])" }
        break
      }
      if ($Verb -and $Verb.ToLowerInvariant() -eq 'run' -and $a -notlike '-*') {
        [Console]::Error.WriteLine("agentq: unknown argument '$a' - the command must follow '--'. In-process calls (& agentq.ps1 ... -- cmd) lose a bare -- in PowerShell: quote it as '--' or call 'pwsh -NoProfile -File agentq.ps1 ... -- cmd'.")
        exit 2
      }
      [Console]::Error.WriteLine("agentq: unknown argument '$a' (put the command after '--').")
      [Console]::Error.WriteLine("  flags of 'agentq $Verb': agentq help $Verb")
      [Console]::Error.WriteLine("  every verb:             agentq help")
      exit 2
    }
  }
  $i++
}
# The queue memory floor is a CONFIG floor, not a private literal (ADR 0014 D3). The declared floor is
# 12 GB and the other floor in bin\agentq-config.json (minFreeCommitGB) already says 12, while this one
# was a bare `$MinFreeGB = 6` no key could reach: adding a `minFreeGB` key to the config changed nothing
# (verified 2026-11-28), so `agentq doctor`'s machine-memory row printed two floors for one concept.
# `Get-MinFreeGB` is the single reader and it is called at the point of USE, never here: this arg parse
# runs BEFORE the dot-sourced helpers below exist, so an eager call here dies at runtime with
# "The term 'Get-MinFreeGB' is not recognized" - which it did, printing that error on stdout in front of
# `lease -Json`/`status -Json` and breaking every JSON consumer (measured 2026-11-28, suite 'agentq v2').
# Order, as docs/agent-contract.md 3 declares it: the -MinFreeGB flag, then the key, then the default.
# TASK 3: reject a comma-joined value on a parameter that holds ONE value.
# `pwsh -NoProfile -File agentq.ps1 -Repo a,b` does NOT build an array: PowerShell's `-File` binder hands the
# whole `a,b` token to the parameter as ONE string, so the verb quietly looks up a repo literally named
# "a,b" and prints nothing - which reads as "no such work" instead of "your value is nonsense". Two real
# round trips died on this (codai scripts/ops/forensics/README.md: `dead-leases.ps1 -Repo a,b` printed
# `0 lease(s), 0 DEAD`). Commas only expand for `-Command` or an in-session call, so a value for one of
# these parameters can NEVER legitimately contain one: refuse it, with the fix, instead of guessing.
# `-Paths`, `-Claims`, `-Also` and `-Only` accept a comma list ON PURPOSE (they split it themselves) and are
# deliberately absent here. `-Gate`, `-Message`, `-Purpose`, `-Reason` and the path flags are absent too:
# those are free text or real filesystem paths, where a comma is legal.
$script:CommaSingles = [ordered]@{
  Repo = 'Repo'; ExpectRepo = 'ExpectRepo'; Slot = 'Slot'; Role = 'Role'; Branch = 'Branch'; Onto = 'Onto'
  Target = 'Target'; Sha = 'Sha'; Ref = 'Ref'; Base = 'Base'; Ws = 'Ws'; Name = 'WsName'; State = 'State'
  Kind = 'FbKind'; Lane = 'Lane'; Where = 'Where'; Session = 'PickSession'; Id = 'Id'; LeaseId = 'LeaseId'
  Follow = 'Follow'; RunId = 'RunId'; Phase = 'Phase'
}
foreach ($cn in $script:CommaSingles.Keys) {
  $cv = Get-Variable -Name $script:CommaSingles[$cn] -ValueOnly -ErrorAction SilentlyContinue
  if ($null -eq $cv -or "$cv" -notmatch ',') { continue }
  [Console]::Error.WriteLine("agentq: -$cn got ONE value containing a comma: '$cv'")
  [Console]::Error.WriteLine("  -$cn holds a SINGLE value, so '$cv' can never match anything.")
  [Console]::Error.WriteLine("  'pwsh -File agentq.ps1 -$cn a,b' binds the whole 'a,b' as ONE string: a comma list only")
  [Console]::Error.WriteLine("  expands for -Command or an in-session call, and the run then filters on 'a,b' in silence.")
  [Console]::Error.WriteLine("  Pass it once per value (-$cn a -$cn b), or use the verb's list flag (-Paths/-Claims/-Also/-Only).")
  exit 2
}
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
# Pre-initialised so a read-before-assignment cannot throw under StrictMode 3 (2026-11-22). Only the two
# exit codes need it; every other name here has its default in the initialiser block ABOVE the argument loop.
# DO NOT re-add `$script:Lane` / `$script:Priority` / `$script:Capacity` / `$script:CapacityGiven` to this
# block: in a script file the top-level scope IS the script scope, so `$script:Lane = $null` and
# `$Lane = $null` are the SAME slot - written after the parse loop they wiped the flags just read, so every
# `-Lane`, `-Priority` and `-Capacity` was silently ignored (all tickets got lane `gate` + priority 0 and
# the v3 scheduler's soft slots and priority order never fired; the three red cases of test-agentq-v3.ps1,
# 2026-11-22). The same slot aliasing is why `$script:i = $null` went too - it clobbered the arg index.
$script:LandExit = $null
$script:DoctorExit = $null

# ADR 0009 stage 0 (OQ-007): these verbs only READ the state folder. Before, `status` reaped dead
# tickets, rewrote the machine capacity, sampled the adaptive cap, marked dead releases failed and
# consumed lease notices, so every reader was also a writer (and `status -All` cost 4 s). Reaping now
# happens where work happens (run/commit/lease/land) and in `sweep`.
# `since` belongs in this set (agentq round 4). Its help line already advertises it as READ-ONLY and
# Register-Agent already excludes it, but it was NOT here: it ends in `Show-Status` and ran as a working
# verb, so the first call of nearly every task boot silently REAPED the dead tickets `sweep` exists to
# report (Get-Live drops them when the flag is off) and CONSUMED the caller's own lease-loss notice. The
# brief lists `since` under "READ-ONLY (never queue, never reap)" - this makes the code say what the docs
# promise. Session liveness is unaffected: line ~2674 renews the session for `since` explicitly.
# `perf` belongs here too: reading a lane's history must not reap, renew or register anything. The ONE
# writing form is `agentq perf -RefreshBaseline`, which deliberately clears the flag in its dispatch arm.
$script:ReadOnly = $Verb.ToLowerInvariant() -in 'status', 'log', 'since', 'lessons', 'metrics', 'doctor', 'help', 'timings', 'perf', 'journal-fsck', 'identity'
# $script:JrnlBad counts journal lines skipped for a malformed `ts`. It MUST be defined here, before any
# verb runs: Read-Journal sets it, but it returns EARLY when there is no journal file, and under
# StrictMode 3 a later `if ($script:JrnlBad)` in Show-Status/Show-Since then throws (broke 4a/4b of the
# status suite, caught by the land pre-gate 2026-11-29).
$script:AdmCfg = $null; $script:LoadHoldSince = $null; $script:LoadOverride = $false; $script:JrnlBad = 0

# Two stores (ADR 0007, devbox teams). $Root = the USER store (~/.codai/coord, or AGENTQ_HOME): jobs,
# notices, agent registry, prep state - private to the person. $SysRoot = the SYSTEM store shared by every
# user of a multi-user machine (devbox: /var/lib/agentq, root-provisioned, group agentq, default ACL g:rw):
# queues, marks, leases, releases, workspaces and the journal live there, so build:machine and slot caps
# are machine-wide across people. Repo-scoped queue dirs and per-repo journals (journal.d/<repo>.jsonl)
# are owned by the repo's Unix group r-<repo> (2770): a user outside the group cannot read or join them.
# No system store (Windows workstation, tests) -> $SysRoot = $Root, exactly the old single-store layout.
$Root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path (Join-Path $HOME '.codai') 'coord' }
$SysRoot = if ($env:AGENTQ_SYSTEM_HOME) { $env:AGENTQ_SYSTEM_HOME } elseif (-not $IsWindows -and -not $env:AGENTQ_HOME -and (Test-Path -LiteralPath '/var/lib/agentq/system.json')) { '/var/lib/agentq' } else { $Root }
$SystemMode = ($SysRoot -ne $Root)
$QDir = Join-Path $SysRoot 'queues'
$MDir = Join-Path $SysRoot 'marks'
$Journal = Join-Path $SysRoot 'journal.jsonl'
$JournalD = Join-Path $SysRoot 'journal.d'
foreach ($d in $Root, $QDir, $MDir) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force $d | Out-Null } }
# Optional state Wait-All reads/writes. This file runs under Set-StrictMode, where READING an unset
# script-scope variable is an error - so both exist from the start. agentq-v2.ps1 sets WaitPoll (a
# per-poll hook, currently Invoke-LandWedgeReap) while a land waiter polls; LandRequeue counts the
# land requeues tried in this process (one land per process).
$script:WaitPoll = $null
# B4 (2026-12-24): why an admission GATE (Wait-All's per-ticket scriptblock) is holding a waiter back. The
# gate scriptblock sets it; the waiting line prints it instead of the generic RAM text. $null = the old text.
$script:AdmitGateWhy = $null
$script:LandRequeue = 0
# Journal file for one event: in system mode a repo's events go to journal.d/<repo>.jsonl (group r-<repo>)
# when that file's directory exists, so their purposes/commands stay inside the repo's group.
function Get-JournalFor([hashtable]$e) {
  if ($SystemMode -and (Test-Path -LiteralPath $JournalD)) {
    $rn = if ($e.ContainsKey('repo') -and $e.repo) { "$($e.repo)" } else { $null }
    if (-not $rn -and $e.ContainsKey('resource') -and $e.resource) {
      # 'build:codai,build:machine' / 'deploy:codai:gateway' / 'slot:codai:task-1' -> codai
      $p = @(("$($e.resource)" -split ',')[0] -split ':'); if ($p.Count -ge 2 -and $p[1] -ne 'machine') { $rn = $p[1] }
    }
    if ($rn) {
      $f = Join-Path $JournalD (($rn.ToLowerInvariant() -replace '[^a-z0-9._-]', '_') + '.jsonl')
      if (Test-Path -LiteralPath $f) { return $f }
    }
  }
  $Journal
}
# Every journal file this user may read (system journal + readable repo journals).
function Get-JournalFiles {
  $out = @(); if (Test-Path -LiteralPath $Journal) { $out += $Journal }
  if ($SystemMode -and (Test-Path -LiteralPath $JournalD)) {
    foreach ($f in @(Get-ChildItem -LiteralPath $JournalD -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
      try { $s = [IO.File]::OpenRead($f.FullName); $s.Dispose(); $out += $f.FullName } catch {}
    }
  }
  $out
}

# Machine-wide capacities for named resources (override with -Capacity on first use).
# 'push:*' (ADR 0014 D1): pushing only contends on the remote ref, so two pushes may overlap; the
# pre-push gates are the slow part and they must not hold the commit:<repo> index lock (see Invoke-Commit).
$DefaultCapacity = @{ 'build:machine' = 2; 'push:*' = 2 }

function Now { [DateTime]::UtcNow }
function Iso([datetime]$d) { $d.ToUniversalTime().ToString('o') }
# ISO strings from our own files are UTC; a bare [datetime] cast converts them to LOCAL time
# (3 h off here), which made every holder look dead/stale. Always parse through this.
# TOLERANT (2026-11-29): a value that is not a date - a stash stamp, a truncated time, a missing field -
# returns the "unknown/old" sentinel (UTC 0001-01-01) instead of THROWING. A single bad `ts` in the
# shared journal used to abort `status`/`since`/`bump` fleet-wide; now it reads as very old, and the
# journal's `$since` filter drops it. `ParseUtcOrNull` is the explicit-$null form for read paths that
# must SKIP (not age) an unparseable timestamp - the shape journal readers use.
function ParseUtc($s) {
  if ($s -is [datetime]) { return $s.ToUniversalTime() }
  try { [DateTimeOffset]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { [datetime]::new(1, 1, 1, 0, 0, 0, [DateTimeKind]::Utc) }
}
function ParseUtcOrNull($s) { $t = ParseUtc $s; if ($t.Year -eq 1 -and $t.Month -eq 1 -and $t.Day -eq 1) { $null } else { $t } }

# The LONG-LIVED process that owns this agentq call. Incident 2026-11-22: the owner was the PARENT pid,
# which in agent harnesses (Copilot CLI/app, Claude Code, Codex) is the throw-away shell of ONE tool call.
# Every lease looked "owner alive=False" seconds after it was taken and was expired + reset at 45 min
# (63 of 82 expiries on 2026-11-21/22, most with 10-42 dirty files) - agents saw it as lost work.
# Walk up to the first agent host; a plain terminal keeps the old answer (the interactive parent shell).
$script:AgentHostNames = @('copilot', 'claude', 'codex', 'Code', 'Code - Insiders', 'cursor', 'windsurf', 'copilotapphost')
$script:AgentHostPidCache = $null
# Set when the ancestor walk found no agent host (see Get-AgentHostPid): journalled ONCE per process,
# after the journal helper exists, so an unstable session is visible in the coordination record.
$script:SessionUnstable = $false
$script:SessionUnstableLogged = $false
function Get-AgentHostPid {
  if ($null -ne $script:AgentHostPidCache) { return $script:AgentHostPidCache }
  $parent = 0
  try {
    $p = (Get-Process -Id $PID).Parent
    if ($p) { $parent = $p.Id }
    for ($i = 0; $p -and $i -lt 8; $i++) {
      if ($script:AgentHostNames -contains $p.ProcessName) { $script:AgentHostPidCache = $p.Id; return $p.Id }
      $p = $p.Parent
    }
  } catch {}
  # 2026-11-30 (identity program): NO recognised agent host in the ancestor chain -- the old fallback
  # returned the DIRECT PARENT pid, i.e. a throw-away shell, so the session became `term-<that pid>` and
  # EVERY call from such a process invented a NEW session. Measured live before this fix:
  # coord/agents/term-184624.json had shellPid == its own session number, and a scheduled task minted
  # term-137708. The cost is not cosmetic: a lease, its notices and its fair-share charge end up under an
  # id nobody can find again, and `unlease`/`recover` refuse with "do not write into another session's
  # slot". The key is now SELF-DESCRIBING and stable for the life of this process, and the first
  # occurrence is journalled once (`session-unstable`, see the note below the journal helper) so the shape
  # is visible instead of silently distinct.
  $script:SessionUnstable = $true
  # The CONTRACT of this function is a PID and callers rely on it: Get-DefaultOwner feeds `New-Lease`'s
  # `[int]$owner` (agentq-v2.ps1:1160). Returning the session TOKEN here was a real regression (2026-11-30):
  # `agentq lease` threw "Cannot convert value "nostable-<pid>-<start>" to type "System.Int32"" for every
  # process with no agent host in its ancestry (job-start, a scheduled task, a cloud runner, a plain
  # console) -- caught by `worktree v2`, which fails in 3 s under job-start and passes interactively.
  # So: keep the DIRTY-shell pid as the numeric answer and let the SESSION decide how to name itself.
  $script:AgentHostPidCache = $(if ($parent -gt 0) { $parent } else { $PID })
  $script:AgentHostPidCache
}
# 'nostable-<pid>-<procStart>' -- grep for `nostable-` and every session of this kind is visible at once.
# The process start time is what makes it STABLE across calls from one process (a bare pid is not enough:
# pids are recycled, and the same process must keep one identity for its whole life).
function Get-UnstableSessionToken {
  $start = 0
  try { $start = [int]([DateTimeOffset](Get-Process -Id $PID).StartTime).ToUnixTimeSeconds() } catch { $start = 0 }
  "nostable-$PID-$start"
}
# B1 (2026-12-24, ADR 0017): WHERE the session key came from. Only a harness CONVERSATION id (Copilot, Claude
# Code, Codex) is stable across the agent's tool calls AND its host restarts, so only that kind of session gets
# a heartbeat a lease's liveness may follow (Touch-SessionBeat). Declared before the first Get-SessionId call.
$script:SessionSource = $null
function Get-SessionId {
  # COPILOT_AGENT_SESSION_ID: the Copilot CLI/app session (stable across tool calls and CLI restarts).
  if ($env:AGENTQ_SESSION) { $script:SessionSource = 'AGENTQ_SESSION'; return $env:AGENTQ_SESSION }
  foreach ($n in 'COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID') {
    $v = [Environment]::GetEnvironmentVariable($n)
    if ($v) { $script:SessionSource = $n; return $v }
  }
  # Stable per terminal/agent host. Get-Process .Parent costs ~20 ms; the CIM query it replaced cost
  # ~570 ms on EVERY agentq call (measured 2026-10-06).
  $hostPid = Get-AgentHostPid
  # The walk sets this when it found no agent host: the pid it returns is then a THROW-AWAY shell (one tool
  # call old), and naming the session after it invented a new id on every single call. Name it after the
  # PROCESS instead -- self-describing and stable for this process's whole life.
  if ($script:SessionUnstable) { return Get-UnstableSessionToken }
  "term-$hostPid"
}
$Session = Get-SessionId

# Declared here, not first-assigned in the function: Set-StrictMode -Version 3 makes READING an unset
# variable a terminating error, and Get-RepoInfo can be called before anything else writes it.
$script:RepoInfoCache = $null
# Same reason, same shape: one Win32_OperatingSystem query costs ~100 ms on this machine and a single
# `status` asks for it twice (its own headroom line, then Get-MachineBudget for slot admission).
$script:MemInfoCache = $null
# B4 (2026-12-24): the sample's time and its TTL (Get-MemInfo). Declared for StrictMode, like the cache.
$script:MemInfoAt = $null
$script:MemInfoTtl = $null

function Get-RepoInfo($path) {
  # A repo-info OBJECT is a valid input and comes straight back. `$repo` and `$Repo` are ONE variable in
  # PowerShell (names ignore case), so a script-scope `$repo = Get-RepoInfo $Repo` - the dispatcher does
  # exactly that before the verb switch - leaves $Repo holding the OBJECT. A later `Get-RepoInfo $Repo`
  # then stringified it into `-C "@{Top=...; Common=...; Name=...}"`, which git rejects: the caller got
  # $null and degraded in silence (measured 2026-11-27 on the `lease` reuse arm - two combined rev-parse
  # spawns, the second one carrying the object as -C). Accepting the object fixes the whole class in one
  # place rather than the one call site, and costs nothing: the answer is already computed.
  if ($null -ne $path -and $path -isnot [string] -and (@($path.PSObject.Properties.Name) -contains 'Top')) { return $path }
  $p = if ($path) { "$path" } else { (Get-Location).Path }
  # PERF (2026-11-26). Two `git` spawns, ~105 ms each on this machine, and one verb asks several times
  # (status has its own get-repoinfo phase, Renew-ForSession, the message notices, Register-Agent).
  # The identity of a path cannot change inside one CLI invocation, so the answer is memoized per path -
  # including the "not a repo" answer, which is why ContainsKey is the test, not truthiness.
  if ($null -eq $script:RepoInfoCache) { $script:RepoInfoCache = @{} }
  $key = $p.ToLowerInvariant()
  if ($script:RepoInfoCache.ContainsKey($key)) { return $script:RepoInfoCache[$key] }
  # PERF (2026-11-27). ONE spawn, not two: `rev-parse` prints one line per directive in ARGUMENT order,
  # so both answers come out of a single process. This runs at the start of EVERY verb (status, commit,
  # run, slo, lease), so the saving is not lease-only. A non-repo fails the whole call (exit 128, stderr
  # suppressed) -> zero lines -> the cached "not a repo" answer, exactly as before.
  # 2026-11-27: the SHORT HEAD rides along as a THIRD directive, so `lease` reads the sha off THIS
  # process instead of spawning `rev-parse --short HEAD` again (measured: -1 spawn on BOTH the fresh and
  # the re-lease arm). An UNBORN HEAD fails the directive (exit 128) while the first two lines are still
  # printed, so "is this a repo" is the LINE COUNT, not $LASTEXITCODE - keying on the exit code would
  # turn a fresh `git init` (no commit) into "not a repo" for every verb. Line 3 is absent when HEAD does
  # not resolve, which is exactly the '' the old separate spawn produced.
  $out = @((& git -C $p rev-parse --show-toplevel --path-format=absolute --git-common-dir --short HEAD 2>$null) | Where-Object { "$_" -ne '' })
  if ($out.Count -lt 2) { $script:RepoInfoCache[$key] = $null; return $null }
  $top = $out[0]; $common = $out[1]
  $sha = if ($out.Count -ge 3) { "$($out[2])" } else { '' }
  $name = Split-Path (Split-Path $common -Parent) -Leaf
  $ds = [IO.Path]::DirectorySeparatorChar
  $info = [pscustomobject]@{ Top = ($top -replace '/', $ds); Common = ($common -replace '/', $ds); Name = $name.ToLowerInvariant(); Sha = $sha }
  $script:RepoInfoCache[$key] = $info
  $info
}

# A commit or a land made IN the SHARED clone of a repo the owner marked read-only
# (agentq-config.json `sharedCloneModeRepos: { "<repo>": "refuse" }`, with the global `sharedCloneMode`
# as the default) is what makes git-autosync refuse. Measured 2026-11-18: codai's shared main carried 15
# unpushed local commits - 7 already upstream by patch-id, 8 parked on a WIP ref - and autosync refused
# for days with "its owner must rebase", while nothing was actually at risk except the readable state of
# the clone. The PreToolUse guard covers editor writes; this covers the agentq verbs that create the
# commits and the landings. Work belongs in a leased slot. Deliberate one-off (say why in the purpose):
# AGENTQ_SHARED_CLONE_COMMIT_OK=1.
#
# The refusal must fire ONLY for the repo's MAIN working tree. A leased slot is a LINKED worktree, and a
# slot is exactly where `agentq commit` / `agentq land` are supposed to run (2026-11-19: every commit in
# a slot was refused as "E:\gh\codai is the SHARED clone" because the decision rested on path arithmetic
# over `--git-common-dir`, whose parent is the main clone for EVERY worktree of the repo).
# Production tells the two apart: a linked worktree has its own git dir (<common>/worktrees/<name>), so
# only the main worktree has git-dir == git-common-dir. Test-IsMainWorktree asks git that question; the
# path comparison stays as a second, independent witness and a refusal needs BOTH to say "main tree".
function Test-IsMainWorktree([object]$repo) {
  if (-not $repo -or -not $repo.Top) { return $false }
  $gd = "$(& git -C $repo.Top rev-parse --path-format=absolute --git-dir 2>$null)".Trim()
  $cd = "$($repo.Common)".Trim()
  if (-not $gd -or -not $cd) { return $false }   # cannot prove it is the main tree -> do not refuse
  $norm = { param($p) ([IO.Path]::GetFullPath("$p")).TrimEnd('\', '/').ToLowerInvariant() }
  ((& $norm $gd) -eq (& $norm $cd))
}
function Assert-SharedCloneWriteAllowed([object]$repo, [string]$verb) {
  if (-not $repo -or -not $repo.Top -or -not $repo.Common) { return }
  if (-not (Test-IsMainWorktree $repo)) { return }               # a linked worktree (leased slot): fine
  $norm = { param($p) ([IO.Path]::GetFullPath("$p")).TrimEnd('\', '/').ToLowerInvariant() }
  # Top is the worktree path, Common the shared .git: they are equal only in the shared clone itself.
  $commonRoot = Split-Path $repo.Common -Parent
  if ((& $norm $repo.Top) -ne (& $norm $commonRoot)) { return }   # a leased slot (linked worktree): fine
  $cfg = Get-Config
  $mode = if ($cfg.ContainsKey('sharedCloneMode')) { "$($cfg['sharedCloneMode'])" } else { 'warn' }
  $map = if ($cfg.ContainsKey('sharedCloneModeRepos')) { $cfg['sharedCloneModeRepos'] } else { $null }
  if ($map -and $map.ContainsKey($repo.Name)) { $mode = "$($map[$repo.Name])" }
  if ($mode -ne 'refuse') { return }
  # Where this repo's slots live. The MANAGED root is Get-WtRoot (agentq-v2.ps1: CODAI_WT_ROOT, else
  # E:\gh\.wt) and does not depend on where the clone sits; the legacy sibling `<clone>\.wt\<repo>` is
  # only right for a clone directly under the fleet root. 2026-11-25: checking the sibling alone made
  # the policy armed and inert for every NESTED clone (E:\gh\frontiers\<repo>), because a directory that
  # never exists reads as "this repo has no slots" - ADR 0009 stage 0 (OQ-008: protect only the repos
  # that HAVE slots, so an unprovisioned repo keeps the advisory and its agent is never left with
  # nowhere to work). Both roots are honoured, per repo, in the same shape the editor guard uses.
  $wtRoot = if (Get-Command Get-WtRoot -ErrorAction SilentlyContinue) { Get-WtRoot }
    elseif ($env:CODAI_WT_ROOT) { $env:CODAI_WT_ROOT }
    elseif ($IsWindows) { 'E:\gh\.wt' } else { '/work/.wt' }
  $siblingSlots = Join-Path (Split-Path $repo.Top -Parent) ('.wt' + [IO.Path]::DirectorySeparatorChar + $repo.Name)
  $managedSlots = Join-Path $wtRoot $repo.Name
  if (-not (Test-Path -LiteralPath $siblingSlots) -and -not (Test-Path -LiteralPath $managedSlots)) { return }   # repo without slots: nothing to protect
  # Owner-only override, journaled and with a reason (2026-11-22: agents copied the bypass from the
  # refusal text itself and left unpushed commits on shared main again, so it is no longer advertised).
  if ($env:AGENTQ_SHARED_CLONE_COMMIT_OK -eq '1' -and $env:AGENTQ_SHARED_CLONE_REASON) {
    Write-Journal @{ event = 'shared-clone-override'; repo = $repo.Name; verb = $verb; reason = "$env:AGENTQ_SHARED_CLONE_REASON" }
    return
  }
  [Console]::Error.WriteLine("agentq: REFUSED - $($repo.Top) is the SHARED clone of $($repo.Name) (sharedCloneMode=refuse). Agents never $verb here: it leaves the clone dirty, blocks git-autosync and collides with other agents. Lease a slot: agentq lease -Purpose <why> [-Branch <topic>] (the slot directory is created on demand, there is nothing to set up), work there, commit + land, then unlease. Do NOT look for a bypass.")
  Write-Journal @{ event = 'shared-clone-refused'; repo = $repo.Name; verb = $verb; note = 'shared clone of a repo marked read-only' }
  exit 3
}

# X-02 (2026-10-05): run_in_terminal sometimes DROPS a leading Set-Location, so a commit/build
# meant for a worktree ran in the shared clone (twice: brivio SW-0302, codai). -ExpectRepo <dir>
# (or env AGENTQ_EXPECT_REPO) refuses unless the resolved repo top equals it.
function Assert-ExpectedRepo($repo) {
  $want = if ($ExpectRepo) { $ExpectRepo } elseif ($env:AGENTQ_EXPECT_REPO) { $env:AGENTQ_EXPECT_REPO } else { $null }
  if (-not $want) { return }
  $w = (Get-RepoInfo $want)
  $wTop = if ($w) { $w.Top } else { $want }
  $norm = { param($p) $n = [IO.Path]::GetFullPath("$p").TrimEnd('\', '/'); if ($IsWindows) { $n.ToLowerInvariant() } else { $n } }
  if (-not $repo -or (& $norm $repo.Top) -ne (& $norm $wTop)) {
    $got = if ($repo) { $repo.Top } else { '(no repo)' }
    [Console]::Error.WriteLine("agentq: REFUSED - expected repo '$wTop' but this runs in '$got' (cwd $((Get-Location).Path)). A dropped Set-Location? Pass -Repo '$wTop'.")
    exit 3
  }
}

function Resolve-Resource([string]$r, $repo) {
  if (-not $r) { throw 'agentq: -Resource is required' }
  if ($r -match ':') {
    # deploy:<target> (no repo) -> deploy:<repo>:<target>; anything with 2+ colons is literal.
    if ($r -match '^(deploy):([^:]+)$' -and $repo) { return "deploy:$($repo.Name):$($Matches[2])" }
    return $r.ToLowerInvariant()
  }
  if (-not $repo) { throw "agentq: '$r' needs a repo (run inside a git repo or pass -Repo)" }
  "$($r.ToLowerInvariant()):$($repo.Name)"
}

function Safe([string]$s) { ($s -replace '[^A-Za-z0-9._-]', '_') }
function QPath([string]$res) { Join-Path $QDir (Safe $res) }
# System mode: a repo-scoped dir created on demand (deploy:<repo>:<target>, a new slot dir) gets the repo's
# group r-<repo> and mode 2770, like the ones devbox-teams pre-creates. The creator is in that group
# (else the repo was unreadable to begin with), so chgrp is allowed. Best effort; no-op elsewhere.
function Set-RepoGroupDir([string]$dir, [string]$repoName) {
  if (-not $SystemMode -or $IsWindows -or -not $repoName -or $repoName -eq 'machine') { return }
  $g = 'r-' + ($repoName.ToLowerInvariant() -replace '[^a-z0-9._-]', '-')
  if ($g.Length -gt 32) { $g = $g.Substring(0, 32) }
  try { & chgrp $g $dir 2>$null; & chmod 2770 $dir 2>$null } catch {}
}
function Get-ResourceRepo([string]$res) { $p = @($res -split ':'); if ($p.Count -ge 2) { $p[1] } else { $null } }

# Append one line to a journal file, retrying while any other writer holds it. The journal is
# DIAGNOSTICS: not being able to write it must never abort the operation it describes. 2026-11-25: a
# sharing violation on journal.jsonl threw straight out of Write-Journal and killed a land pre-gate
# before its gate had run at all ("land: gate failed (1) ... nothing queued, nothing pushed") - while
# several chats held tickets on this box. The mutex below only serialises the writers that take it;
# the heartbeat job's idle-yield lines take none, so it can always lose the race.
# 25 attempts, a 25 ms delay growing to a 200 ms cap - about 4.3 s of patience: long enough to
# outlast a sibling writer that holds the file for a couple of seconds, short enough never to stall
# the operation long.  Out of patience the LINE is lost, the operation continues (see above).
function Append-JournalLine([string]$path, [string]$line) {
  $enc = [Text.UTF8Encoding]::new($false)
  for ($i = 1; $i -le 25; $i++) {
    try { [IO.File]::AppendAllText($path, $line + "`n", $enc); return $true } catch { Start-Sleep -Milliseconds ([Math]::Min(25 * $i, 200)) }
  }
  $false
}
function Write-Journal([hashtable]$e) {
  $e.ts = Iso (Now); if (-not $e.ContainsKey('session')) { $e.session = $Session }
  # Identity program 2026-11-30: stamp the CHAT on EVERY line, not only on takeover/expire. Two chats of
  # one VS Code window share `session`, so without this the record answers "which window" and never "which
  # chat" -- exactly the confusion the owner reported (a sibling chat's lease or lane attributed to nobody
  # in particular). Absent when no chat is known (a scheduled task, the CLI, a test without AGENTQ_CHAT_ID):
  # never a guess, because a WRONG chat is worse than no chat.
  if (-not $e.ContainsKey('chat')) {
    $chatStamp = $null
    if (Get-Command Get-CurrentChatId -ErrorAction SilentlyContinue) { try { $chatStamp = Get-CurrentChatId } catch { $chatStamp = $null } }
    if ($chatStamp) { $e.chat = $chatStamp }
  }
  $line = ($e | ConvertTo-Json -Compress -Depth 6)
  $m = $null
  try { $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })") } catch {}
  if ($m) { try { [void]$m.WaitOne(5000) } catch {} }
  try { [void](Append-JournalLine (Get-JournalFor $e) $line) }
  finally { if ($m) { try { $m.ReleaseMutex() } catch {} ; $m.Dispose() } }
}

function Get-ProcStart([int]$procId) {
  try { (Get-Process -Id $procId -ErrorAction Stop).StartTime.ToUniversalTime() } catch { $null }
}

function Test-Alive($t) {
  $st = Get-ProcStart ([int]$t.pid)
  if (-not $st) { return $false }
  if ($t.procStart) { return ([math]::Abs(($st - (ParseUtc $t.procStart)).TotalSeconds) -lt 3) }
  $true
}

function Read-Tickets([string]$res) {
  $dir = QPath $res
  if (-not (Test-Path $dir)) { return @() }
  @(Get-ChildItem $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object Name -ne 'adaptive.json' | Sort-Object Name | ForEach-Object {
      try {
        $raw = $null
        for ($r = 0; $r -lt 5; $r++) {
          try { $raw = Get-Content $_.FullName -Raw -ErrorAction Stop; if ($raw) { $raw | ConvertFrom-Json | Out-Null; break } } catch { $raw = $null }
          Start-Sleep -Milliseconds 50
        }
        if (-not $raw) {
          if (-not (Test-Path $_.FullName)) { return }  # released meanwhile
          # Fail closed: hold the slot with a placeholder that looks alive (pid = us).
          [pscustomobject]@{ id = "unreadable-$($_.BaseName)"; resource = $res; pid = $PID; procStart = $null; session = '?'; purpose = 'unreadable ticket'; created = (Iso (Now)); file = $_.FullName; beat = (Now) }
          return
        }
        $t = $raw | ConvertFrom-Json -DateKind String
        $t | Add-Member -NotePropertyName file -NotePropertyValue $_.FullName -Force
        $hb = "$($_.FullName).hb"
        $beat = if (Test-Path $hb) { (Get-Item $hb).LastWriteTimeUtc } else { (ParseUtc $t.created) }
        $t | Add-Member -NotePropertyName beat -NotePropertyValue $beat -Force
        $t
      } catch { $null }
    } | Where-Object { $_ })
}

function Remove-Ticket($t, [string]$why, [string]$kind = 'reap') {
  # perf (agentq-perf.ps1): every reap / break / timeout / giveup ends its run HERE, and the ticket file
  # is the recorder's input - so record BEFORE it goes. `$kind` IS the outcome (all four are abnormal
  # ends, so the record is honest as a failure) and a ticket that was removed rather than finished has
  # no exit code: -999 is the documented sentinel. The call cannot fail a run - the recorder swallows
  # everything and journals one `perf-write-failed` line, once per process.
  Complete-TicketRun $t $kind $script:PerfNoExit $why
  Remove-Item -LiteralPath $t.file, "$($t.file).hb", "$($t.file).wedged" -Force -ErrorAction SilentlyContinue
  Write-Journal @{ event = $kind; resource = $t.resource; ticket = $t.id; holderSession = $t.session; purpose = $t.purpose; reason = $why }
}

# Reap dead holders; flag stale ones. Returns live tickets in FIFO order.
function Get-Live([string]$res) {
  $out = @()
  foreach ($t in Read-Tickets $res) {
    if (-not (Test-Alive $t)) { if (-not $script:ReadOnly) { Remove-Ticket $t "holder pid $($t.pid) is gone" }; continue }
    $age = ((Now) - (ParseUtc $t.beat)).TotalMinutes
    $t | Add-Member -NotePropertyName stale -NotePropertyValue ($age -gt $StaleMin) -Force
    $t | Add-Member -NotePropertyName beatAgeMin -NotePropertyValue ([math]::Round($age, 1)) -Force
    $out += $t
  }
  $out
}

# TASK 1: how many `land:<repo>` tickets may be live at once. `land` was capacity-1 because the merge to
# origin/<onto> is a single per-repo operation - but the ticket was ALSO the only place a pre-gate could
# run, so a land that waited 13 min (p90) held the whole lock while its own gate ran, and land was 60 % of
# all fleet queue time (7 days to 2026-11-26: 83.6 h, p90 13.3 min, max 6.4 h). Config `landCapacity`
# (default 1 = today's behaviour) may raise it to 2 - two lands then pre-gate and queue in parallel, and
# the merge/push phase takes a bounded per-repo mutex (Enter-LandMergeMutex), so only ONE land is ever
# merging/pushing. Clamped to 1..2: there is one `land` worktree per repo, and a third waiter would only
# lengthen the mutex queue without buying a second merge.
# `-Capacity` on `land:` is deliberately NOT honoured - the config flag is the switch, so a stray
# `-Capacity 2` cannot silently enable the concurrent path.
function Get-LandCapacity {
  $c = Get-Config
  $v = if ($c -and $c.ContainsKey('landCapacity')) { [int]$c['landCapacity'] } else { 1 }
  if ($v -lt 1) { 1 } elseif ($v -gt 2) { 2 } else { $v }
}
function Get-Capacity([string]$res) {
  # build:machine: config machineCap (+ an active, unexpired burst) wins over the sticky capacity
  # file, which is rewritten so the hub/sync readers see the effective value (DC-014).
  if ($res -eq 'build:machine') {
    $cap = (Get-AdaptiveMachineCap) + (Get-BurstExtra $res)
    if ($script:ReadOnly) { return $cap }
    $f = Join-Path (QPath $res) 'capacity'
    try { if (-not (Test-Path $f) -or [int](Get-Content $f -Raw) -ne $cap) { New-Item -ItemType Directory -Force (QPath $res) | Out-Null; [IO.File]::WriteAllText($f, "$cap") } } catch {}
    return $cap
  }
  if ($res -eq 'gate:machine') {
    # The MACHINE-WIDE bound on heavy gate/verify runs. A heavy land pre-gate takes only verify:<repo>
    # (cap 1 PER REPO), so before this existed N repos ran N ~90-fork gates at once - 13 concurrent
    # measured on this machine, 2026-11-26. The cap is FIXED; the load hold below is the part that
    # follows real load, and it narrows this to ONE heavy run while the machine is saturated. Never
    # below 1 - that is the progress guarantee. Read from config on purpose: a sticky capacity file
    # must not be able to raise a machine-wide bound.
    $gc = Get-Config
    $gateCap = if ($gc.ContainsKey('gateMachineCap')) { [int]$gc['gateMachineCap'] } else { 3 }
    if ($gateCap -lt 1) { $gateCap = 1 }
    return $gateCap + (Get-BurstExtra $res)
  }
  # land:<repo> (TASK 1): the config flag wins over the sticky file, for the same reason build:machine
  # does - a sticky `1` written before the flag was turned on must not pin a repo at capacity 1, and a
  # sticky `2` left behind must not keep the concurrent path alive after the flag was turned off. The
  # file is rewritten so the hub/sync readers and the queue display show the effective value.
  if ($res -like 'land:*') {
    $cap = Get-LandCapacity
    if ($script:ReadOnly) { return $cap }
    $f = Join-Path (QPath $res) 'capacity'
    try { if (-not (Test-Path $f) -or [int](Get-Content $f -Raw) -ne $cap) { New-Item -ItemType Directory -Force (QPath $res) | Out-Null; [IO.File]::WriteAllText($f, "$cap") } } catch {}
    return $cap
  }
  $f = Join-Path (QPath $res) 'capacity'
  $base = if (Test-Path $f) { [int](Get-Content $f -Raw) } elseif ($DefaultCapacity.ContainsKey($res)) { $DefaultCapacity[$res] } elseif ($DefaultCapacity.ContainsKey(($res -split ':')[0] + ':*')) { $DefaultCapacity[($res -split ':')[0] + ':*'] } else { 1 }
  $base + (Get-BurstExtra $res)
}

# Adaptive machine cap (S18-08, 2026-10-17). A fixed 2 left the i9 idle at night and saturated it
# during the day. Config `machineCapAdaptive` = { min, max, cpuHigh, cpuLow, minFreeRamGB,
# minFreeCommitGB, everySec }; absent -> the fixed machineCap. The decision is shared by every agentq
# process through queues/build_machine/adaptive.json and refreshed at most every `everySec`, because
# Get-Capacity runs on every 1.5 s poll. CPU is the AVERAGE since the previous refresh
# (raw perf-counter deltas), so a one-second spike cannot flap the cap. One step per refresh.
# Raw counter, not Add-Type GetSystemTimes: compiling the P/Invoke cost ~730 ms per agentq process
# and PerfFormattedData ~14 s under load (measured 2026-10-17); PerfRawData answers in ~33 ms.
# Raw PercentProcessorTime for _Total is cumulative IDLE time in 100 ns units.
function Get-SysTimes {
  if (-not $IsWindows) {
    # /proc/stat first line: cpu user nice system idle iowait irq softirq steal ... (USER_HZ ticks)
    $f = @((Get-Content -LiteralPath '/proc/stat' -TotalCount 1) -split '\s+' | Select-Object -Skip 1 | Where-Object { $_ } | ForEach-Object { [long]$_ })
    $tot = [long]0; foreach ($x in $f) { $tot += $x }
    return @{ idle = [long]($f[3] + $f[4]); total = $tot }
  }
  $r = Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'" -Property PercentProcessorTime, Timestamp_Sys100NS
  @{ idle = [long]$r.PercentProcessorTime; total = [long]$r.Timestamp_Sys100NS }
}
# Free RAM / commit headroom in KB, same fields as Win32_OperatingSystem. Linux: MemAvailable, and
# CommitLimit - Committed_AS as the commit headroom (overcommit makes it advisory, like Windows' pagefile).
function Get-MemInfo {
  # B4 (2026-12-24): the sample lives `memInfoTtlSec` (default 15 s; 0 = the life of the process, the old
  # behaviour), not the life of the process. A land that waited 30 min inside one process kept the commit-charge
  # sample of its first poll, so the fair-share divisor it enforced (machine task cap 15) disagreed with the one
  # every fresh `status` measured at the same instant (48) - measured 2026-12-24 07:22-07:52Z. The same frozen
  # sample also decided Test-FreeRam in every long Wait-All poll. The TTL is read once per process.
  if ($null -eq $script:MemInfoTtl) {
    $ttl = 15.0
    try {
      if (Get-Command Get-Config -ErrorAction SilentlyContinue) {
        $mc = Get-Config
        if ($mc -and $mc.ContainsKey('memInfoTtlSec') -and $null -ne $mc['memInfoTtlSec']) { $ttl = [double]$mc['memInfoTtlSec'] }
      }
    } catch {}
    $script:MemInfoTtl = $ttl
  }
  if ($null -ne $script:MemInfoCache) {
    if ($script:MemInfoTtl -le 0) { return $script:MemInfoCache }
    if ($script:MemInfoAt -and ((Now) - $script:MemInfoAt).TotalSeconds -lt $script:MemInfoTtl) { return $script:MemInfoCache }
  }
  if (-not $IsWindows) {
    $m = @{}; foreach ($l in Get-Content -LiteralPath '/proc/meminfo') { if ($l -match '^(\w+):\s+(\d+)') { $m[$Matches[1]] = [double]$Matches[2] } }
    $commit = if ($m.ContainsKey('CommitLimit') -and $m.ContainsKey('Committed_AS')) { [math]::Max(0, $m['CommitLimit'] - $m['Committed_AS']) } else { $m['MemAvailable'] }
    # vm.overcommit_memory=0 (Ubuntu default) never refuses on CommitLimit: report MemAvailable+swap as headroom
    $mode = try { [int](Get-Content -LiteralPath '/proc/sys/vm/overcommit_memory' -Raw) } catch { 0 }
    if ($mode -ne 2) { $commit = $m['MemAvailable'] + $(if ($m.ContainsKey('SwapFree')) { $m['SwapFree'] } else { 0 }) }
    $script:MemInfoCache = [pscustomobject]@{ FreePhysicalMemory = $m['MemAvailable']; FreeVirtualMemory = $commit }
    $script:MemInfoAt = Now
    return $script:MemInfoCache
  }
  $script:MemInfoCache = Get-CimInstance Win32_OperatingSystem -Property FreePhysicalMemory, FreeVirtualMemory
  $script:MemInfoAt = Now
  $script:MemInfoCache
}
function Get-AdaptiveMachineCap {
  $cfg = Get-Config
  $fixed = [int]$cfg.machineCap
  $a = if ($cfg.ContainsKey('machineCapAdaptive')) { $cfg['machineCapAdaptive'] } else { $null }
  if (-not $a) { return $fixed }
  # config is read -AsHashtable, and P() only sees object properties
  $H = { param($k, $d) if ($a.ContainsKey($k) -and $null -ne $a[$k]) { $a[$k] } else { $d } }
  function P($o, $k, $d) { & $H $k $d }
  $min = [int](P $a 'min' $fixed); $max = [int](P $a 'max' $fixed)
  if ($max -le $min) { return $min }
  $every = [double](P $a 'everySec' 15)
  $f = Join-Path (QPath 'build:machine') 'adaptive.json'
  $prev = $null
  try { if (Test-Path -LiteralPath $f) { $prev = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable } } catch {}
  $now = Now
  $prevAt = $null
  if ($prev -and $prev.at) {
    $prevAt = if ($prev.at -is [datetime]) { $prev.at.ToUniversalTime() } else { try { [DateTime]::Parse("$($prev.at)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() } catch { $null } }
  }
  # A read-only verb reports the last shared decision; it never samples or writes one.
  if ($script:ReadOnly) { return $(if ($prev -and $prev.cap) { [math]::Max($min, [math]::Min($max, [int]$prev.cap)) } else { $min }) }
  if ($prevAt -and ($now - $prevAt).TotalSeconds -lt $every) {
    return [math]::Max($min, [math]::Min($max, [int]$prev.cap))
  }
  $m = [Threading.Mutex]::new($false, "Global\agentq-adaptive$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  $got = $false
  try {
    try { $got = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { return $(if ($prev) { [math]::Max($min, [math]::Min($max, [int]$prev.cap)) } else { $min }) }
    $t = Get-SysTimes
    $cpu = $null
    if ($prev -and $prev.total -and ([long]$t.total - [long]$prev.total) -gt 0) {
      $dt = [double]([long]$t.total - [long]$prev.total); $di = [double]([long]$t.idle - [long]$prev.idle)
      $cpu = [math]::Round(100 * (1 - $di / $dt), 1)
    }
    $mm = Get-MachineMemory (Get-MinFreeGB)
    $ram = $mm.ramGB; $commit = $mm.commitGB
    $cap = if ($prev -and $prev.cap) { [int]$prev.cap } else { $min }
    $why = 'hold'
    $memLow = ($ram -lt $mm.ramFloorGB) -or ($commit -lt $mm.commitFloorGB)
    if ($memLow) { $cap--; $why = "memory low (ram ${ram} GB, commit ${commit} GB)" }
    elseif ($null -ne $cpu -and $cpu -ge [double](P $a 'cpuHigh' 85)) { $cap--; $why = "cpu ${cpu}% >= high" }
    elseif ($null -ne $cpu -and $cpu -le [double](P $a 'cpuLow' 55)) { $cap++; $why = "cpu ${cpu}% <= low" }
    $cap = [math]::Max($min, [math]::Min($max, $cap))
    $rec = [ordered]@{ at = Iso $now; cap = $cap; cpu = $cpu; freeRamGB = $ram; freeCommitGB = $commit; why = $why; idle = $t.idle; total = $t.total; min = $min; max = $max }
    New-Item -ItemType Directory -Force (QPath 'build:machine') | Out-Null
    [IO.File]::WriteAllText("$f.tmp", ($rec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)); Move-Item -Force "$f.tmp" $f
    if ($prev -and [int]$prev.cap -ne $cap) { Write-Journal @{ event = 'cap'; resource = 'build:machine'; from = [int]$prev.cap; to = $cap; reason = $why; cpu = $cpu; freeRamGB = $ram; freeCommitGB = $commit } }
    return $cap
  } catch { return $(if ($prev -and $prev.cap) { [int]$prev.cap } else { $fixed }) }
  finally { if ($got) { try { $m.ReleaseMutex() } catch {} }; $m.Dispose() }
}

# ---- v3 scheduling helpers (devcloud F1, DC-010..013) -----------------------------------
# P (property-or-default) is defined in agentq-v2.ps1, dot-sourced before any of this runs.
$LaneBase = [ordered]@{ interactive = 100; quick = 80; gate = 50; heavy = 30; batch = 10 }
function Resolve-Lane([string]$res, [string]$lane) {
  if ($lane) {
    if (-not $LaneBase.Contains($lane)) { throw "agentq: -Lane must be one of $($LaneBase.Keys -join '|')" }
    return $lane
  }
  if ($res -like 'build:*') { return 'gate' }
  'quick'
}
function BurstFile([string]$res) { Join-Path (QPath $res) 'burst.json' }
function Get-BurstExtra([string]$res) {
  $f = BurstFile $res
  if (-not (Test-Path $f)) { return 0 }
  try {
    $b = Get-Content $f -Raw | ConvertFrom-Json -DateKind String
    if ((ParseUtc $b.until) -gt (Now)) { return [int]$b.by }
    if ($script:ReadOnly) { return 0 }
    Remove-Item $f -Force -ErrorAction SilentlyContinue
    Write-Journal @{ event = 'burst-expired'; resource = $res; reason = "$($b.reason)" }
  } catch {}
  0
}
# Effective priority = lane base + explicit -Priority + bumps + aging (+5 per AgingMin waited).
function Get-EffPrio($t) {
  $lane = "$(P $t 'lane' 'gate')"
  $base = if ($LaneBase.Contains($lane)) { $LaneBase[$lane] } else { 50 }
  $aging = [int](Get-Config).agingMin
  $waited = ((Now) - (ParseUtc $t.created)).TotalMinutes
  $age = if ($aging -gt 0) { 5 * [math]::Floor($waited / $aging) } else { 0 }
  $base + [int](P $t 'prio' 0) + [int](P $t 'bump' 0) + $age
}
# D4 (ADR 0014): per-session fair share. The order above is priority-only, so one agent that fans out
# N parallel jobs could take EVERY slot of a resource (build:machine cap 2-4) and every other session
# waited behind the whole block. Two changes, both active only while at least two sessions compete:
# the rank order is round-robin over sessions (priority order INSIDE a session), and a session may
# hold at most ceil(cap / sessions) slots. With one session this is exactly the old behaviour.
# Config `fairShare`: true|false | { enabled, maxPerSession } (default enabled, maxPerSession 0 =
# derived). AGENTQ_NO_FAIRSHARE=1 turns it off for one call.
function Get-FairShare {
  $d = @{ enabled = $true; maxPerSession = 0; slotsPerSession = 0 }
  $c = Get-Config
  if ($c.ContainsKey('fairShare')) {
    $v = $c['fairShare']
    if ($v -is [Collections.IDictionary]) {
      if ($v.ContainsKey('enabled')) { $d.enabled = [bool]$v['enabled'] }
      if ($v.ContainsKey('maxPerSession') -and $null -ne $v['maxPerSession']) { $d.maxPerSession = [int]$v['maxPerSession'] }
      # D5: the SLOT-side twin of maxPerSession. 0 = derive it from the machine task cap (ceil(cap / sessions)).
      if ($v.ContainsKey('slotsPerSession') -and $null -ne $v['slotsPerSession']) { $d.slotsPerSession = [int]$v['slotsPerSession'] }
    } elseif ($null -ne $v -and "$v" -ne '') { $d.enabled = [bool]$v }
  }
  if ($env:AGENTQ_NO_FAIRSHARE -eq '1') { $d.enabled = $false }
  $d
}
# D5 (owner 2026-11-23, ADR 0014) - the slot-side twin of the queue's fair share. ONE VS Code window is ONE
# agentq session, so every terminal AND every subagent of that window shares one session id; measured
# 2026-11-26: ONE live process held 12 slot leases while other windows starved. The scratch pool offers far
# fewer than one session held, so the land PRE-GATE found no scratch slot, was SKIPPED, and ran a 5-40 min
# repo gate inside the cap-1 land mutex. Two behaviours, both inert for a lone session (no regression):
#   (1) REUSE BEFORE RENTING - a session that already holds a CLEAN slot of the requested role in this repo
#       gets that slot back instead of renting a second one ("subagents work in the lead's slot", ADR 0012).
#   (2) PER-SESSION SHARE - at most `fairShare.slotsPerSession` slots when > 0, else ceil(machine task cap /
#       competing sessions) floored at 1. Over it: a bounded wait, then a refusal naming the held slots and
#       both recipes.
# D6/D7: each lease RECORD with its chat binding attached (`chats`), read from the sidecar the guard hook
# writes (<lease>.json.chat). ONE definition, so the lease path and `status` cannot drift on WHICH store the
# chat key comes from: both hand Get-SlotShare the RAW `Read-Leases $null` view and it attaches the bindings
# here. A lease with no record file (the helper suite builds hashtables by hand) is passed through untouched,
# and Add-LeaseChats is never invoked for a batch that has none - so it need not even be defined then.
function Add-LeaseChats($leases) {
  # Idempotent: an item that already carries `chats` (Add-LeaseChats output, e.g. `status`'s $all, handed on
  # to Get-SlotShare) is returned as is - `Select-Object *, @{ n = 'chats' ... }` THROWS when the property
  # already exists (measured 2026-11-28: passing the enriched list to Get-SlotShare broke `status`).
  @($leases | ForEach-Object {
      if (-not $_ -or -not "$(P $_ 'file' '')") { $_ }
      elseif (@($_.PSObject.Properties.Name) -contains 'chats') { $_ }
      else { $chb = @(); try { $chb = @((Read-LeaseChat (P $_ 'file' '')).chats) } catch { }; $_ | Select-Object *, @{ n = 'chats'; e = { $chb } } }
    })
}
# $leases is a lease array (a RAW Read-Leases view: the chat binding is attached HERE, the one store), $sess a
# session id, $taskCap the machine task-slot cap, $chat the caller's chat id ('' keys the share by session).
function Get-SlotShare($leases, [string]$sess, [int]$taskCap, [string]$chat, [string]$repoFilter = '') {
  $fs = Get-FairShare
  # D6/D7: the chat binding is attached in ONE place, so the lease path and `status` read the SAME store. The
  # guard keeps the helper suite (part A: hand-built hashtables, no Read-LeaseChat in scope) working: no lease
  # has a record file, so Add-LeaseChats is not called at all and those leases key by session exactly as before.
  if (@($leases | Where-Object { $_ -and "$(P $_ 'file' '')" }).Count) { $leases = @(Add-LeaseChats $leases) }
  $live = @($leases | Where-Object { $_ -and -not [bool](P $_ 'stale' $false) })
  # (e) owner 2026-11-28 "charge lands per REPO, not across repos": WHAT IS CHARGED is not the same question as
  # WHAT COMPETES. The divisor stays machine-wide ($units -> share, unchanged, so the machine task-slot budget
  # is respected exactly as before); only the numerator ($held) narrows to one repo when the caller passes
  # $repoFilter, and ONLY the land path does (a land can only ever take a slot of its own repo). Measured
  # 2026-11-28: this window's chats held 12 leases across agentq/brivio/marcai/codai against a share of 4, so a
  # land OF codai - which needed ONE codai scratch - was refused, billed for other repos' work. The task/scratch
  # rental path passes '' and is byte-identical to before (no behaviour change for a lone session either way).
  $charged = if ($repoFilter) { @($live | Where-Object { "$(P $_ 'repo' '')" -ceq "$repoFilter" }) } else { $live }
  # D6 (owner 2026-11-28, proposal SHAREPERCHAT): the share KEY is the CHAT when the caller's chat id is
  # known AND at least one live lease carries a chat binding, else the session (one VS Code window) exactly
  # as before. The window key charged every chat of a window as ONE holder: measured 2026-11-28 this
  # window's chats held 14 -> 17 slots against a share of 6 while each chat's own work was 1-2 slots, so a
  # window with several chats could not land at all, and each attempt burned the cap-1 land ticket for
  # 10 min before the refusal. A lease with NO chat binding is its own unit keyed by session: it still
  # competes (it cannot be free), it simply cannot be charged to me. Chat mode is never entered on a guess -
  # an unknown chat id falls back to the session, so a lone session keeps the old behaviour byte for byte.
  $chat = "$chat"
  $bound = @($live | Where-Object { @(P $_ 'chats' @()).Count -gt 0 }).Count
  $chatMode = [bool]($chat -and $bound -gt 0)
  $units = @()
  foreach ($l in $live) {
    if ($chatMode) {
      $cs = @(P $l 'chats' @())
      if ($cs.Count) { $units += @($cs) } else { $units += ('session:' + [string](P $l 'session' '')) }
    } else { $units += [string](P $l 'session' '') }
  }
  $units = @(@($units | Where-Object { $_ }) | Sort-Object -Unique)
  $held = if ($chatMode) { @($charged | Where-Object { @(P $_ 'chats' @()) -contains $chat }).Count } else { @($charged | Where-Object { "$(P $_ 'session' '')" -eq "$sess" }).Count }
  $pin = [int](P $fs 'slotsPerSession' 0)
  $derived = [int][math]::Ceiling([double][math]::Max(0, [int]$taskCap) / [double][math]::Max(1, $units.Count))
  $share = if ($pin -gt 0) { $pin } else { [math]::Max(1, $derived) }
  [pscustomobject]@{
    enabled = [bool]$fs.enabled; competing = ($units.Count -gt 1); sessions = $units.Count
    held = [int]$held; share = [int]$share; slotsPerSession = $pin; taskCap = [int]$taskCap
    mode = $(if ($chatMode) { 'chat' } else { 'session' }); chat = $chat
    chargedIn = $repoFilter; chargedCount = @($charged).Count
  }
}
# D8 (owner 2026-11-28): the CHAT behind a lease, for DISPLAY. D6/D7 made the CHAT the accounting unit, but
# `status` and `who` still showed the SESSION, so one window's 18 leases under a single `term-<pid>` could
# not be told apart - which lease belongs to which chat was unreadable. These helpers turn a lease into
# "which chat, how old". The id is the lease's FIRST chat binding: the guard hook writes it to the
# <lease>.json.chat sidecar, attached as `.chats` by Add-LeaseChats (status) or read here for a RAW
# Read-Leases view (`who`); a lease with no binding falls back to its session. The AGE is the per-chat
# registry file's CREATION time (<Root>\chats\<id>.json, the same file Get-ShareChatId confirms against),
# i.e. how long that chat has been working here - $null (shown '-') when the registry file is gone.
function Get-ChatAgeMin([string]$chatId) {
  if (-not $chatId) { return $null }
  try {
    $cf = Join-Path (Join-Path $Root 'chats') (($chatId -replace '[^A-Za-z0-9._-]', '_') + '.json')
    if (-not [IO.File]::Exists($cf)) { return $null }
    [math]::Round(((Now) - [IO.File]::GetCreationTimeUtc($cf)).TotalMinutes, 1)
  } catch { $null }
}
# The lease's chat (id + age + idle), or its session when no chat is bound. ONE helper, so `status`, `who`
# and the doctor rows cannot drift on which chat a lease belongs to. The `chats` key is tested on an
# IDictionary and on a PSObject: the helper suite builds hashtables by hand, the real path passes objects.
function Get-LeaseChatInfo($l) {
  $idleMin = $null; $ids = @()
  if ($l) {
    try {
      $isDict = $l -is [System.Collections.IDictionary]
      $hasChats = if ($isDict) { $l.Contains('chats') } else { @($l.PSObject.Properties.Name) -contains 'chats' }
      if ($hasChats) { $ids = @(P $l 'chats' @()) }
      elseif ("$(P $l 'file' '')") { $ch = Read-LeaseChat "$(P $l 'file')"; $ids = @($ch.chats); if ($ch.at) { $idleMin = [math]::Round(((Now) - $ch.at).TotalMinutes, 1) } }
    } catch {}
  }
  $ids = @($ids | ForEach-Object { "$_" } | Where-Object { $_ })
  if (-not $ids.Count) { return [pscustomobject]@{ key = 'session'; id = "$(P $l 'session' '')"; ageMin = $null; idleMin = $idleMin } }
  $id = "$($ids[0])"
  [pscustomobject]@{ key = 'chat'; id = $id; ageMin = (Get-ChatAgeMin $id); idleMin = $idleMin }
}
# "chat <id> (age 12m, idle 3m)" for the SLOT SHARE held list, or "session <id>" when no chat is bound.
function Format-LeaseChatTag($l) {
  $ci = Get-LeaseChatInfo $l
  if ($ci.key -ne 'chat') { return "session $($ci.id)" }
  $age = if ($null -ne $ci.ageMin) { "$($ci.ageMin)m" } else { '-' }
  $idle = if ($null -ne $ci.idleMin) { "$($ci.idleMin)m" } else { '-' }
  "chat $($ci.id) (age $age, idle $idle)"
}
# "<id> (age 12m, idle 3m)" for the `who` chat column, or '-' when the lease has no chat binding.
function Format-LeaseChatCell($l) {
  $ci = Get-LeaseChatInfo $l
  if ($ci.key -ne 'chat') { return '-' }
  $age = if ($null -ne $ci.ageMin) { "$($ci.ageMin)m" } else { '-' }
  $idle = if ($null -ne $ci.idleMin) { "$($ci.idleMin)m" } else { '-' }
  "$($ci.id) (age $age, idle $idle)"
}
# (1) REUSE BEFORE RENTING: the CLEAN slot of $role this session already holds in $repoName, else $null.
# The dirty test is the SAME one the pre-gate uses (tracked OR non-ignored untracked changes disqualify):
# handing a slot back while the caller is still writing in it would silently lose that work.
function Get-SlotReuse([string]$repoName, [string]$role, [string]$slot) {
  if (-not (Get-FairShare).enabled) { return $null }
  foreach ($l in @(Read-Leases $repoName)) {
    if (-not $l -or $l.stale) { continue }
    # 2026-11-27: an EXPLICIT -Slot reuses too - the named-slot twin of D5. Without it `-Slot scratch-N`
    # on a lease MY session already holds skipped D5, fell into New-Lease, found the slot held and NOT
    # stale (scratch staleness is leaseScratchIdleMin = 15 min) and waited the full 15 min: measured
    # 905-906 s in ps/tests/test-lease-spawns.ps1, i.e. 87% of the whole devcloud pool gate (1044 s) and
    # of every land pre-gate that rents through it. Test-GitClean still gates the reuse, so a DIRTY own
    # slot keeps the old wait-then-take-over path (nothing is lost).
    if ($slot -and "$(P $l 'slot' '')" -cne "$slot") { continue }
    if ("$(P $l 'role' '')" -ne "$role") { continue }
    # D7 (owner 2026-11-28): OURS, not "the same session" - the whole point of the reuse is that a chat gets
    # its OWN slot back, and its session id is NEW after a window reload. Test-LeaseOurs is the recovery
    # predicate (my session, or my chat with the recorded owner host gone): a chat id is one conversation,
    # and a lease another LIVE session holds is never ours.
    if (-not (Test-LeaseOurs $l)) { continue }
    $p = Norm-Dir "$(P $l 'path' '')"
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
    # D7: a slot my CHAT was working in (recorded owner host gone) is handed back AS IT IS, dirty tree
    # included - that tree IS this conversation's own work, and a recovery that reset or refused it would be
    # worse than renting a new slot. The cleanliness rule stays for every other reuse: handing a slot back
    # while its holder is still writing in it would silently lose that work.
    $recover = Test-LeaseChatMine $l
    if (-not $recover -and -not (Test-GitClean $p)) { continue }
    # Owner 2026-12-02: do NOT hand back a slot bound to ANOTHER chat of my session that is still FRESH.
    # D5 reuse is by SESSION, so without this a sibling chat silently inherits another chat's slot - its
    # base, its branch and its committed-but-unpushed work (measured: codai/scratch-1 reused for two
    # unrelated purposes by two chat ids). `chatIdleMin` is the bound chat's last call; FRESH means it may
    # still be on the slot. Escape hatch: `reuseFreshChatGuard: false` restores the old session-only
    # matching, needed if a fan-out of SUBAGENTS carries chat ids distinct from the lead's - which is the
    # exact case D5 exists for, so it must stay switchable.
    if (-not $recover -and [bool](P (Get-Config) 'reuseFreshChatGuard' $true)) {
      $meChat = "$(Get-CurrentChatId)"
      if ($meChat) {
        $bound = @(); try { $bound = @((Read-LeaseChat "$(P $l 'file' '')").chats) } catch {}
        $cAge = P $l 'chatIdleMin' $null
        $cWin = [double](P (Get-Config) 'leaseChatGraceMin' 30)
        if ($bound.Count -gt 0 -and -not ($bound -contains $meChat) -and $null -ne $cAge -and [double]$cAge -le $cWin) { continue }
      }
    }
    $jr = @{ event = 'slot-reuse'; resource = "slot:${repoName}:$($l.slot)"; ticket = "$(P $l 'leaseId' '')"; session = $Session; role = $role; slot = "$($l.slot)"; repo = $repoName; purpose = "$(P $l 'purpose' '')" }
    if ($recover) { $jr.recovery = $true }
    Write-Journal $jr
    return $l
  }
  $null
}
# (2) PER-SESSION SHARE: $null while this session may still rent, else the refusal text (journaled ONCE).
function Test-SlotShareRefusal([string]$repoName, [string]$role, [switch]$PerRepo) {
  $fs = Get-FairShare
  if (-not (Get-Variable -Name SlotShareSaid -Scope Script -ErrorAction SilentlyContinue)) { $script:SlotShareSaid = $false }
  # The land PRE-GATE is machinery, not a worker slot (2026-11-30). Fair share exists to stop ONE window
  # taking the pool from the others; refusing the pre-gate does the opposite - it makes that window's land run
  # its whole 5-40 min gate inside the cap-1 land lock, so EVERY other agent waits longer. It is bounded by
  # construction (one slot per repo, released by Release-PregateSlot when the gate ends, and stamped with a
  # deadline so a killed land cannot leak it - landPregateLeaseMin), so it is exempt from the session share.
  # Measured 7 days: 39 of 349 `land-pregate-skipped` were exactly this refusal (lease exit 3, "my session is
  # at its slot share").
  if ($role -eq 'pregate') { return $null }
  # NOTE the $cap local: the literal call below is pinned by test-agentq-slotshare.ps1 (A9), that IS the shape.
  $cap = [int](Get-TaskSlotBudget).cap
  # D6: ONE read of the all-repos view for the chat-id derivation and the "mine" list below, each lease
  # carrying its chat binding (Add-LeaseChats reads the sidecars only, and copies - never Add-Member: the
  # Read-Leases records are memoized in-process, so writing to them would leak a `chats` key into every other
  # view that reads the same list - status -Json, the SLO report). The chat id is best effort - Get-ShareChatId
  # returns $null for a call that is not under a live hook payload (a script, a scheduled task) and whenever
  # the hook's candidate cannot be CONFIRMED against the per-chat registry (see its D6 note); '' then keys the
  # share by session, exactly as before.
  $all = @(Add-LeaseChats (Read-Leases $null))
  $chat = "$(Get-ShareChatId $all)"
  # The ENRICHED all-repos view ($all, chat bindings attached above) goes in: Get-SlotShare's Add-LeaseChats
  # is idempotent, so the lease path and `status` share ONE store (the sidecars) without a second read.
  # test-agentq-slotshare.ps1 A9 pins this literal call shape.
  $sh = Get-SlotShare $all $Session $cap $chat $(if ($PerRepo) { $repoName } else { '' })
  # (a) owner 2026-11-28: an override that CHANGED THE OUTCOME is journaled - once per invocation, with the
  # numbers it overrode. Without this AGENTQ_NO_FAIRSHARE leaves no trace anywhere, and a fleet where every
  # caller quietly opts out looks exactly like a fleet with no contention. An override UNDER the share journals
  # nothing (it overrode nothing), and the read above is the price of knowing which of the two happened: it is
  # paid only while the override is set.
  if (-not $fs.enabled) {
    if (-not $script:SlotShareSaid -and $sh.competing -and $sh.held -ge $sh.share) {
      $script:SlotShareSaid = $true
      Write-Journal @{ event = 'fair-share-override'; resource = "slot:${repoName}:$(if ($role) { $role } else { 'slot' })"; session = $Session; keyBy = $sh.mode; chat = $sh.chat; held = [int]$sh.held; cap = [int]$sh.share; slotsPerSession = [int]$sh.slotsPerSession; sessions = [int]$sh.sessions; taskCap = [int]$sh.taskCap; perRepo = [bool]$PerRepo; repo = $repoName; reason = "AGENTQ_NO_FAIRSHARE=1 admitted a call the share refused ($($sh.held)/$($sh.share) slot(s), $($sh.sessions) unit(s) competing)" }
    }
    return $null
  }
  if (-not $sh.competing -or $sh.held -lt $sh.share) { return $null }
  # Who is "mine" follows the SAME key as `held`, or the message would name slots the refusal never counted.
  $isMine = { param($l) if ($sh.mode -eq 'chat') { @(P $l 'chats' @()) -contains $chat } else { "$(P $l 'session' '')" -eq "$Session" } }
  $mine = @($all | Where-Object { $_ -and -not $_.stale -and (& $isMine $_) })
  # the message lists what was CHARGED, or it would name slots the refusal never counted
  if ($PerRepo) { $mine = @($mine | Where-Object { "$(P $_ 'repo' '')" -ceq "$repoName" }) }
  # repo/slot, not the bare slot: this list is built from Read-Leases $null (EVERY repo), and the same
  # slot NAME lives in each repo (`codai/scratch-1` beside `marcai/scratch-1`), so a bare name read as one
  # duplicate lease held twice (the same 2026-11-27 display defect fixed in Show-SlotShare).
  $heldTxt = ($mine | ForEach-Object { "$($_.repo)/$($_.slot) ($($_.leaseId), idle $($_.idleMin)m, '$($_.purpose)')" }) -join '; '
  $keyTxt = if ($sh.mode -eq 'chat') { "chat $chat" } else { "session $Session" }
  $unitTxt = if ($sh.mode -eq 'chat') { 'chats' } else { 'sessions' }
  if (-not $script:SlotShareSaid) {
    $script:SlotShareSaid = $true
    Write-Journal @{ event = 'slot-fair-share'; resource = "slot:${repoName}:$(if ($role) { $role } else { 'slot' })"; session = $Session; keyBy = $sh.mode; chat = $sh.chat; held = [int]$sh.held; cap = [int]$sh.share; slotsPerSession = [int]$sh.slotsPerSession; sessions = [int]$sh.sessions; taskCap = [int]$sh.taskCap; slots = @($mine | ForEach-Object { "$($_.slot)" }); repo = $repoName; reason = "this $keyTxt already holds $($sh.held) slot(s); its share of the machine task cap $($sh.taskCap) is $($sh.share) while $($sh.sessions) $unitTxt compete" }
  }
  $capIn = if (Get-Command Format-TaskCapInputs -ErrorAction SilentlyContinue) { "$(Format-TaskCapInputs)" } else { '' }
  "this $keyTxt already holds $($sh.held) of the $($sh.sessions) competing $unitTxt' share of $($sh.share) slot(s) (machine task cap $($sh.taskCap)$(if ($capIn) { " [$capIn]" }), slotsPerSession $($sh.slotsPerSession), keyed by $($sh.mode)): $heldTxt`n  Subagents work in the LEAD's slot - pass them its path. You may reuse a slot this session already holds; or give one back first: agentq unlease -Repo <path> -LeaseId <id>; or wait for another $unitTxt to finish."
}
# The `SLOT SHARE` line of `status`. It answers three questions in one line (D8, owner 2026-11-28):
#   (a) how many slots MY chat holds vs its fair share - printed ALWAYS, so a lone holder still reads "3/3"
#       and never a bare "15 (nothing else competes)" (the number that started this);
#   (b) how many chats (or sessions, when no chat key applies) compete for the machine task cap;
#   (c) for EVERY held slot, the CHAT it belongs to and that chat's age - not just the session.
function Show-SlotShare {
  $fs = Get-FairShare
  if (-not $fs.enabled) { Write-Output 'SLOT SHARE off (fairShare.enabled = false)'; return }
  # D6: the status line shows the SAME key the refusal uses, or the two would disagree (the reader would see
  # 17 held by the window while the refusal charged 1 to the chat). The "mine" list below needs the enriched
  # view; Get-SlotShare attaches the bindings itself, so the enriched list is handed in as-is (one store -
  # see Test-SlotShareRefusal; Add-LeaseChats is idempotent). Copies, never Add-Member: the Read-Leases
  # records are memoized in-process.
  $leases = @(Add-LeaseChats (Read-Leases $null))
  $cap = [int](Get-TaskSlotBudget).cap
  $chat = "$(Get-ShareChatId $leases)"
  $sh = Get-SlotShare $leases $Session $cap $chat
  $isMine = { param($l) if ($sh.mode -eq 'chat') { @(P $l 'chats' @()) -contains $chat } else { "$(P $l 'session' '')" -eq "$Session" } }
  $mine = @($leases | Where-Object { $_ -and -not $_.stale -and (& $isMine $_) })
  # repo/slot, not the bare slot: the same slot NAME lives in every repo (`codai\scratch-1` next to
  # `marcai\scratch-1`), so a bare name made two sessions in different repos read as one duplicate lease
  # (2026-11-27). D8 adds the CHAT + its AGE to each entry, so a window's many chats are a readable list.
  $held = ($mine | ForEach-Object { " [$($_.repo)/$($_.slot) $(P $_ 'role' '') $(Format-LeaseChatTag $_)]" }) -join ''
  $unitTxt = if ($sh.mode -eq 'chat') { 'chats' } else { 'sessions' }
  $keyId = if ($sh.mode -eq 'chat') { $chat } else { $Session }
  $keyTxt = if ($sh.mode -eq 'chat') { "my chat $keyId" } else { "my session $keyId" }
  # (a) held vs share ALWAYS; (b) the competing count; both derivation numbers last.
  $compete = if ($sh.competing) { "$($sh.sessions) $unitTxt compete" } else { 'nothing else competes' }
  $capIn = if (Get-Command Format-TaskCapInputs -ErrorAction SilentlyContinue) { "$(Format-TaskCapInputs)" } else { '' }
  Write-Output ("SLOT SHARE {0}/{1} held by {2} - {3} (machine task cap {4}{6}, slotsPerSession $($sh.slotsPerSession)){5}" -f $sh.held, $sh.share, $keyTxt, $compete, $sh.taskCap, $held, $(if ($capIn) { " [$capIn]" } else { '' }))
}
# Interleave by round: round 1 takes each session's first waiter, round 2 its second, ... so one
# session's block of five waiters cannot sit in front of another session's single waiter. Grouping
# them (round-robin by session, not by round) would NOT fix the starvation it was written for
# (caught by this repository's own suite, 2026-11-21). Order inside a session is preserved.
function Sort-BySession($waiting, [string[]]$sessions) {
  $rest = [Collections.ArrayList]::new()
  foreach ($x in @($waiting)) { [void]$rest.Add($x) }
  $out = @()
  while ($rest.Count -gt 0) {
    $took = $false
    foreach ($s in $sessions) {
      $i = -1
      for ($k = 0; $k -lt $rest.Count; $k++) { if ("$(P $rest[$k] 'session' '?')" -eq $s) { $i = $k; break } }
      if ($i -ge 0) { $out += $rest[$i]; $rest.RemoveAt($i); $took = $true }
    }
    if (-not $took) { foreach ($x in $rest) { $out += $x }; break }
  }
  $out
}
# IN-LOCK GATES FIRST (2026-12-25, coordinator ba444d3f). A land holder's own gate (`gateFor` = its land ticket; set
# by Invoke-GateRun only for the one `agentq run` it makes INSIDE the cap-1 land lock) is the only waiter whose wait
# blocks every land of the repo - a pre-gate holds no lock. Class `high` (ADR 0017 B4) was not enough: a pre-gate that
# waited `starvationPromoteMin` is promoted to `high` too and then wins on age, and fair share dropped the gate outright
# when the holder's session already held a slot. Measured 2026-12-25: an in-lock gate at wait#7 behind six pre-gates
# while land:codai sat held, lifted only by hand (`bump`). Stable: the order WITHIN each group is kept.
function Sort-InLockFirst($waiting) {
  $first = @($waiting | Where-Object { "$(P $_ 'gateFor' '')" })
  if (-not $first.Count) { return @($waiting) }
  @($first) + @($waiting | Where-Object { -not "$(P $_ 'gateFor' '')" })
}
# Legacy tickets (no `v`, written by agentq <= 0.2 during an install transition) hold by position.
function Test-Held($t, [object[]]$live, [int]$cap) {
  if (P $t 'v') { return [bool](P $t 'held' $false) }
  $legacy = @($live | Where-Object { -not (P $_ 'v') })
  [array]::IndexOf(@($legacy | ForEach-Object id), $t.id) -lt $cap
}
function Update-Ticket($t, [hashtable]$set) {
  $raw = Get-Content -LiteralPath $t.file -Raw | ConvertFrom-Json -AsHashtable
  foreach ($k in $set.Keys) { $raw[$k] = $set[$k] }
  [IO.File]::WriteAllText("$($t.file).tmp", ($raw | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move("$($t.file).tmp", $t.file, $true)
}

# ---- admission by load (ADR 0009 stage 0, OQ-004) -----------------------------------------------
# The caps count builds and slots, not how the machine feels. The load probe (agentq-probe.ps1) is the
# start latency of a trivial process; when its recent median is above `admission.probeMs` the machine
# is saturated and agentq stops ADDING load: a gate/heavy/batch build is not granted while another
# build already holds build:machine, and a new task lease waits. Progress is guaranteed: with no
# holder a build still starts, quick/interactive lanes are never gated, and a waiter held back only by
# load for `admission.maxHoldMin` is admitted anyway (journal `admission-override`).
# Config `admission`: { enabled, probeMs 400, window 5, everySec 20, staleSec 300, maxHoldMin 20, requirePressure true,
# cpuBusyPct 85, minFreeRamGB 8, minFreeCommitGB 8 }: saturated = a slow start AND a real shortage (2026-12-25).
# AGENTQ_NO_ADMISSION=1 turns it off for one call.
. (Join-Path $PSScriptRoot 'agentq-probe.ps1')
function Get-AdmissionConfig {
  if ($script:AdmCfg) { return $script:AdmCfg }
  # requirePressure + the three floors (2026-12-25, coordinator ba444d3f): a slow process start alone no longer
  # saturates admission; see Get-LoadVerdict in agentq-probe.ps1. requirePressure=false restores the latency-only rule.
  $d = @{ enabled = $true; probeMs = 400; window = 5; everySec = 20; staleSec = 300; maxHoldMin = 20; requirePressure = $true; cpuBusyPct = 85; minFreeRamGB = 8; minFreeCommitGB = 8 }
  $c = Get-Config
  if ($c.ContainsKey('admission') -and $c['admission'] -is [Collections.IDictionary]) { foreach ($k in @($c['admission'].Keys)) { $d["$k"] = $c['admission'][$k] } }
  if ($env:AGENTQ_NO_ADMISSION -eq '1') { $d.enabled = $false }
  $script:AdmCfg = $d
  $d
}
function Get-AdmissionPressureCfg($a) { @{ require = [bool]$a.requirePressure; cpuBusyPct = [double]$a.cpuBusyPct; minFreeRamGB = [double]$a.minFreeRamGB; minFreeCommitGB = [double]$a.minFreeCommitGB } }
# -NoSample (and every read-only verb): judge the shared record, never take a sample.
function Get-AdmissionLoad([switch]$NoSample) {
  $a = Get-AdmissionConfig
  if (-not $a.enabled) { return @{ enabled = $false; saturated = $false; median = $null; last = $null; ageSec = $null; n = 0; thresholdMs = [double]$a.probeMs; src = '' } }
  $p = if ($NoSample -or $script:ReadOnly) { Read-LoadProbe $Root } else { Invoke-LoadProbe $Root ([double]$a.everySec) 12 'agentq' }
  $v = Get-LoadVerdict $p ([double]$a.probeMs) ([int]$a.window) ([double]$a.staleSec) (Get-AdmissionPressureCfg $a)
  $v.enabled = $true
  $v
}
# Called each time a waiter is held back by load. Journals the hold once and returns $true when the
# waiter has been held long enough to be admitted anyway.
function Test-AdmissionOverride([string]$res, [string]$purpose, $load) {
  if ($script:LoadOverride) { return $true }
  if (-not $script:LoadHoldSince) {
    $script:LoadHoldSince = Now
    Write-Journal @{ event = 'admission-hold'; resource = $res; purpose = $purpose; probeMs = $load.median; thresholdMs = $load.thresholdMs; reason = "machine saturated: start probe median $($load.median) ms > $($load.thresholdMs) ms" }
  }
  $max = [double](Get-AdmissionConfig).maxHoldMin
  if (((Now) - $script:LoadHoldSince).TotalMinutes -ge $max) {
    $script:LoadOverride = $true
    Write-Journal @{ event = 'admission-override'; resource = $res; purpose = $purpose; probeMs = $load.median; thresholdMs = $load.thresholdMs; reason = "held $max min by load; admitted anyway" }
    return $true
  }
  $false
}
function Get-LoadWaitSec { if ($script:LoadHoldSince) { [int][math]::Round(((Now) - $script:LoadHoldSince).TotalSeconds) } else { 0 } }
# ---- cloud land gates (ADR 0021, coordinator ba444d3f 2026-12-25: option (a)) ---------------------------------
# Config `landGateCloud.<repo>` = { wrapper, listLive, extra, cacheSec, maxAgeMin, timeoutSec } names the repo's
# CLOUD gate wrapper. A ticket is a cloud gate when its purpose is `land gate`/`land pregate` (only a land produces
# them) AND its cmd names that wrapper: its work runs on a devcloud member, not on this machine. Two consequences:
#   - it is exempt from the machine-wide load hold (2026-12-17: pre-gates sat `machine saturated` while their real
#     work ran on ws-codai, 212 s cloud vs 2117 s local);
#   - verify:<repo> holds TWO pools. The cloud pool's capacity follows the live fleet: the wrapper's own count
#     (`<shared clone>\<wrapper> -ListLive -Json`: RUNNING, heartbeat <= 900 s, no cloud-down marker, primary
#     included) + `extra` (1: the gate past the fleet queues on the least-loaded member, so the autoscaler sees the
#     demand). Every other ticket of the queue is LOCAL and keeps the sticky capacity (+ burst): local gates stay at 1.
# The count is cached in <queue>\cloud-live.json for `cacheSec` and refreshed by a waiter BEFORE the scheduler mutex,
# one refresher at a time. FAIL CLOSED: a count older than `maxAgeMin`, or a failed/unparseable -ListLive, gives the
# cloud pool the sticky capacity - today's behaviour; a broken probe can never raise a cap.
# Replaces the 2026-12-17 matcher, which enumerated the `landGate` HASHTABLE's own properties (Keys, Values,
# SyncRoot) instead of its gate commands, so it never matched a ticket: the exemption was dead code.
$script:CloudGateCfgs = $null
$script:CloudGateExemptNoted = $false
function Get-CloudGateConfigs {
  if ($null -ne $script:CloudGateCfgs) { return $script:CloudGateCfgs }
  $out = @{}
  try {
    $c = Get-Config
    $m = if ($c.ContainsKey('landGateCloud')) { $c['landGateCloud'] } else { $null }
    if ($m -is [Collections.IDictionary]) {
      foreach ($k in @($m.Keys)) {
        $v = $m[$k]
        if (-not ($v -is [Collections.IDictionary]) -or -not "$($v['wrapper'])".Trim()) { continue }
        $n = @{ extra = 1.0; cacheSec = 60.0; maxAgeMin = 15.0; timeoutSec = 90.0 }
        foreach ($nk in @($n.Keys)) { if ($v.Contains($nk) -and "$($v[$nk])" -ne '') { $n[$nk] = [double]$v[$nk] } }
        $out["$k"] = @{
          repo = "$k"; wrapper = ("$($v['wrapper'])" -replace '\\', '/').Trim()
          listLive = $(if ($v.Contains('listLive') -and "$($v['listLive'])".Trim()) { "$($v['listLive'])".Trim() } else { '-ListLive -Json' })
          extra = [math]::Max(0, [int]$n.extra); cacheSec = [math]::Max(1, $n.cacheSec); maxAgeMin = [math]::Max(1, $n.maxAgeMin); timeoutSec = [math]::Max(5, [int]$n.timeoutSec)
        }
      }
    }
  } catch { }
  $script:CloudGateCfgs = $out
  $out
}
function Test-CloudGateFor($t, $cfg) {
  if (-not $cfg) { return $false }
  if ("$(P $t 'purpose' '')" -notmatch '^land (pre)?gate\b') { return $false }
  ("$(P $t 'cmd' '')" -replace '\\', '/').Contains($cfg.wrapper)
}
function Test-CloudGateWrapper($t) {
  foreach ($cfg in @((Get-CloudGateConfigs).Values)) { if (Test-CloudGateFor $t $cfg) { return $true } }
  $false
}
function Get-CloudLiveFile([string]$repoName) { Join-Path (QPath "verify:$repoName") 'cloud-live.json' }
function Read-CloudLive([string]$repoName) {
  $f = Get-CloudLiveFile $repoName
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String } catch { $null }
}
function Get-CloudLiveAgeSec($rec) { if (-not $rec -or -not "$(P $rec 'at' '')") { return $null }; try { ((Now) - (ParseUtc $rec.at)).TotalSeconds } catch { $null } }
# Refresh the cached live count when it is older than cacheSec. Never under the scheduler mutex (Wait-All calls it
# before taking it); a waiter that cannot take the refresher's mutex at once keeps the cached value.
function Update-CloudLive([string]$repoName) {
  if ($script:ReadOnly) { return }
  $cfg = (Get-CloudGateConfigs)[$repoName]
  if (-not $cfg) { return }
  $age = Get-CloudLiveAgeSec (Read-CloudLive $repoName)
  if ($null -ne $age -and $age -ge 0 -and $age -lt $cfg.cacheSec) { return }
  $m = [Threading.Mutex]::new($false, "Global\agentq-cloudlive-$(Safe $repoName)$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  $got = $false
  try { $got = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
  if (-not $got) { $m.Dispose(); return }
  try {
    $prev = Read-CloudLive $repoName
    $age = Get-CloudLiveAgeSec $prev
    if ($null -ne $age -and $age -ge 0 -and $age -lt $cfg.cacheSec) { return }
    $rec = [ordered]@{ repo = $repoName; at = (Iso (Now)); ok = $false; liveCount = $null; members = @(); ms = 0; error = '' }
    $clone = $null
    if (Get-Command Get-RepoMainFor -ErrorAction SilentlyContinue) { $clone = Get-RepoMainFor $repoName }
    $wrapperPath = if ($clone) { Join-Path $clone ($cfg.wrapper -replace '/', '\') } else { $null }
    if (-not $wrapperPath -or -not (Test-Path -LiteralPath $wrapperPath)) { $rec.error = "no shared clone or wrapper for $repoName ($wrapperPath)" }
    else {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
      foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $wrapperPath) + @($cfg.listLive -split '\s+' | Where-Object { $_ })) { $psi.ArgumentList.Add($a) }
      $psi.WorkingDirectory = $clone; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
      $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
      try {
        $p = [Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit([int]($cfg.timeoutSec * 1000))) { try { $p.Kill($true) } catch { }; $rec.error = "-ListLive timed out after $($cfg.timeoutSec) s" }
        else {
          $raw = "$($outTask.Result)"
          $j = $null; try { $j = ($raw.Trim() -split "`r?`n" | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
          if ($p.ExitCode -ne 0) { $rec.error = "-ListLive exited $($p.ExitCode)" }
          elseif (-not $j -or $null -eq (P $j 'liveCount' $null)) { $rec.error = '-ListLive printed no liveCount' }
          else { $rec.ok = $true; $rec.liveCount = [math]::Max(0, [int]$j.liveCount); $rec.members = @(@(P $j 'members' @()) | ForEach-Object { "$(P $_ 'ws' '')" } | Where-Object { $_ }) }
        }
      } catch { $rec.error = "-ListLive could not run: $($_.Exception.Message)" }
      $rec.ms = [int]$sw.ElapsedMilliseconds
    }
    if (-not $rec.ok -and $prev -and (P $prev 'ok' $false)) { $rec.lastGood = [ordered]@{ at = "$($prev.at)"; liveCount = $prev.liveCount } }
    elseif (-not $rec.ok -and $prev -and (P $prev 'lastGood' $null)) { $rec.lastGood = $prev.lastGood }
    $f = Get-CloudLiveFile $repoName
    New-Item -ItemType Directory -Force (Split-Path -Parent $f) | Out-Null
    [IO.File]::WriteAllText("$f.$PID.tmp", ($rec | ConvertTo-Json -Depth 4 -Compress), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move("$f.$PID.tmp", $f, $true)
    $prevCount = if ($prev -and (P $prev 'ok' $false)) { "$($prev.liveCount)" } else { '' }
    $nowCount = if ($rec.ok) { "$($rec.liveCount)" } else { '' }
    if ($prevCount -ne $nowCount -or [bool](P $prev 'ok' $false) -ne $rec.ok) {
      Write-Journal @{ event = 'cloud-live'; resource = "verify:$repoName"; repo = $repoName; liveCount = $rec.liveCount; prev = $prevCount; ok = $rec.ok; members = @($rec.members); reason = $(if ($rec.ok) { "cloud gate pool: $($rec.liveCount) live + $($cfg.extra)" } else { "$($rec.error); the cloud pool falls back to the sticky capacity" }) }
    }
  } finally { try { $m.ReleaseMutex() } catch { }; $m.Dispose() }
}
# The cloud pool's capacity from the cache (never refreshes): live + extra, or $null when there is no fresh count.
function Get-CloudGateCap([string]$repoName) {
  $cfg = (Get-CloudGateConfigs)[$repoName]
  if (-not $cfg) { return $null }
  $rec = Read-CloudLive $repoName
  if (-not $rec -or -not (P $rec 'ok' $false)) { return $null }
  $age = Get-CloudLiveAgeSec $rec
  if ($null -eq $age -or $age -lt -60 -or $age -gt ($cfg.maxAgeMin * 60)) { return $null }
  [int]$rec.liveCount + [int]$cfg.extra
}
# The pool a verify:<repo> ticket belongs to, or $null for a queue with one pool: its live tickets and its capacity.
function Get-VerifyPool($t, [object[]]$live, [int]$cap) {
  if ("$($t.resource)" -notlike 'verify:*') { return $null }
  $repoName = "$($t.resource)".Substring(7)
  $cfg = (Get-CloudGateConfigs)[$repoName]
  if (-not $cfg) { return $null }
  $isCloud = Test-CloudGateFor $t $cfg
  $pool = @($live | Where-Object { (Test-CloudGateFor $_ $cfg) -eq $isCloud })
  $pcap = $cap
  if ($isCloud) { $cc = Get-CloudGateCap $repoName; if ($null -ne $cc) { $pcap = [math]::Max($cap, $cc) } }
  @{ cloud = $isCloud; live = $pool; cap = $pcap; repo = $repoName }
}
# One row per configured repo for `status` (text and -Json), from the cache only: status never runs -ListLive.
function Get-CloudGatePoolRows {
  foreach ($cg in @((Get-CloudGateConfigs).Values | Sort-Object { $_.repo })) {
    $rec = Read-CloudLive $cg.repo
    $cc = Get-CloudGateCap $cg.repo
    $lc = Get-Capacity "verify:$($cg.repo)"
    $age = Get-CloudLiveAgeSec $rec
    $src = if ($null -ne $cc) { "live $($rec.liveCount) + $($cg.extra), -ListLive $([int]$age) s ago" }
      elseif ($rec -and -not (P $rec 'ok' $false)) { "NO fresh count: $(P $rec 'error' ''); the cloud pool falls back to the local capacity" }
      elseif ($rec) { "the count is older than $($cg.maxAgeMin) min; the cloud pool falls back to the local capacity" }
      else { 'no count yet (the first cloud gate waiter reads it); the cloud pool falls back to the local capacity' }
    [ordered]@{ resource = "verify:$($cg.repo)"; cloudCap = $(if ($null -ne $cc) { [math]::Max($lc, $cc) } else { $lc }); localCap = $lc; liveCount = $(if ($rec) { $rec.liveCount } else { $null }); members = @(if ($rec) { @(P $rec 'members' @()) }); ageSec = $(if ($null -ne $age) { [int]$age } else { $null }); fresh = ($null -ne $cc); source = $src; wrapper = $cg.wrapper }
  }
}

# ---- agent limit by owner presence and schedule (ADR 0009 stage 0, OQ-005) ----------------------
# taskSlotsMachine is one number for every hour of the day. `agentLimit` lets the machine-wide limit on
# task leases follow the owner:
#   present   while the last keyboard or mouse input is younger than awayAfterMin (default 15)
#   night     owner away and the local time is inside night.from..night.to (may wrap midnight)
#   away      owner away, outside the night window
# A value that is not set means taskSlotsMachine, so a config without numbers changes nothing. Presence is
# read from the shared load record (agentq-probe.ps1; the resident sync loop samples once a minute); a
# record older than admission.staleSec, or one without an idle value, is "unknown" = taskSlotsMachine.
# The limit only gates NEW task leases; nothing that runs is ever stopped. Release, land and pinned slots
# are not counted. AGENTQ_NO_AGENT_LIMIT=1 turns it off for one call.
function Get-AgentLimit {
  $c = Get-Config
  $base = [int]$c.taskSlotsMachine
  $r = @{ limit = $base; base = $base; state = 'off'; idleSec = $null; ageSec = $null; night = $false; nightWindow = ''; why = 'agentLimit is off' }
  $al = if ($c.ContainsKey('agentLimit') -and $c['agentLimit'] -is [Collections.IDictionary]) { $c['agentLimit'] } else { $null }
  if (-not $al -or -not $al['enabled'] -or $env:AGENTQ_NO_AGENT_LIMIT -eq '1') { return $r }
  $num = { param($v) if ($null -ne $v -and "$v" -ne '') { [math]::Max(1, [int]$v) } else { $base } }
  $awayAfterSec = 60 * $(if ($null -ne $al['awayAfterMin'] -and "$($al['awayAfterMin'])" -ne '') { [double]$al['awayAfterMin'] } else { 15.0 })
  $n = $al['night']
  $nightLimit = $base
  if ($n -is [Collections.IDictionary] -and $n['from'] -and $n['to']) {
    try {
      $from = [TimeSpan]::Parse("$($n['from'])", [Globalization.CultureInfo]::InvariantCulture); $to = [TimeSpan]::Parse("$($n['to'])", [Globalization.CultureInfo]::InvariantCulture)
      $nowT = if ($env:AGENTQ_FAKE_LOCALTIME) { [TimeSpan]::Parse($env:AGENTQ_FAKE_LOCALTIME, [Globalization.CultureInfo]::InvariantCulture) } else { (Get-Date).TimeOfDay }
      $r.night = if ($from -le $to) { $nowT -ge $from -and $nowT -lt $to } else { $nowT -ge $from -or $nowT -lt $to }
      $r.nightWindow = "$($n['from'])-$($n['to'])"
      $nightLimit = & $num $n['limit']
    } catch { $r.night = $false }
  }
  $p = Read-LoadProbe $Root
  $at = if ($p) { ConvertTo-ProbeUtc $p['at'] } else { $null }
  if ($at) { $r.ageSec = [math]::Round(((Now) - $at).TotalSeconds) }
  $known = $p -and $at -and $null -ne $p['idleSec'] -and $r.ageSec -le [double](Get-AdmissionConfig).staleSec
  if (-not $known) { $r.state = 'unknown'; $r.why = 'owner presence unknown (no fresh sample)'; return $r }
  $r.idleSec = [double]$p['idleSec']
  if ($r.idleSec -lt $awayAfterSec) { $r.state = 'present'; $r.limit = & $num $al['present']; $r.why = "owner present (last input $([int]$r.idleSec) s ago)" }
  elseif ($r.night) { $r.state = 'night'; $r.limit = $nightLimit; $r.why = "owner away, night schedule $($r.nightWindow)" }
  else { $r.state = 'away'; $r.limit = & $num $al['away']; $r.why = "owner away (no input for $([int][math]::Floor($r.idleSec / 60)) min)" }
  $r
}
# Can ticket $t take a slot on its resource NOW? Returns @{ ok; why }.
function Test-Admissible($t, [scriptblock]$gate) {
  $live = @(Get-Live $t.resource)
  if (-not ($live | Where-Object id -eq $t.id)) { throw "agentq: ticket $($t.id) vanished from $($t.resource) (broken by another agent? see agentq log)" }
  $cap = Get-Capacity $t.resource
  # ADR 0021: a verify:<repo> queue with `landGateCloud.<repo>` holds a cloud pool and a local pool; a ticket competes
  # only inside its own pool, at that pool's capacity.
  $vp = Get-VerifyPool $t $live $cap
  if ($vp) { $live = @($vp.live); $cap = [int]$vp.cap }
  # A holder whose process tree has been idle (idle-yield, DC-012) does not occupy a machine slot.
  $held = @($live | Where-Object { (Test-Held $_ $live $cap) -and -not ($t.resource -eq 'build:machine' -and (P $_ 'yielded' $false)) })
  $heldIds = @($live | Where-Object { Test-Held $_ $live $cap } | ForEach-Object { $_.id })
  # Waiters that cannot start anyway (blocked on another resource of the same run: ready=false)
  # do not reserve a slot here — backfill lets the next ready waiter use it (DC-013).
  $waiting = @($live | Where-Object { ($heldIds -notcontains $_.id) -and ($_.id -eq $t.id -or (P $_ 'ready' $true)) } |
      Sort-Object @{ e = { Get-EffPrio $_ }; Descending = $true }, @{ e = { [long]$_.seq } })
  if ($t.resource -like 'land:*' -and $waiting.Count -gt 1) { $waiting = @(Sort-ByClaims $waiting) }
  $waiting = @(Sort-InLockFirst $waiting)
  $tInLock = [bool]"$(P $t 'gateFor' '')"
  $lane = "$(P $t 'lane' 'gate')"
  # D4 (ADR 0014): round-robin the rank order over sessions while >= 2 sessions compete, so one
  # agent's fan-out does not sit as a block in front of another session's single waiter.
  $fs = Get-FairShare
  $fsRefused = $false
  if ($fs.enabled -and $cap -ge 2 -and $waiting.Count -gt 1) {
    $sess = @()
    foreach ($x in @($held + $waiting)) { $s = "$(P $x 'session' '?')"; if ($sess -notcontains $s) { $sess += $s } }
    if ($sess.Count -ge 2) {
      if ($fs.maxPerSession -le 0) { $fs.maxPerSession = [int][math]::Ceiling($cap / $sess.Count) }
      $bySess = @{}
      foreach ($h in $held) { $hs = "$(P $h 'session' '?')"; $bySess[$hs] = [int]$bySess[$hs] + 1 }
      # A session already at its share is NOT ranked at all: the slot a holder just freed goes to the
      # other session instead of idling under a ticket that would be refused anyway. The filter is the
      # same for every caller, so two tickets never disagree about who is in front.
      # An in-lock gate is exempt (Sort-InLockFirst): the share is fairness between waiters, and every land of the
      # repo is waiting on this one.
      $mineShared = (-not $tInLock) -and (([int]$bySess["$(P $t 'session' '?')"]) -ge $fs.maxPerSession)
      if ($mineShared) {
        $fsRefused = $true
        if ($script:FsNoted -ne $t.id) {
          $script:FsNoted = $t.id
          Write-Journal @{ event = 'fair-share'; resource = $t.resource; ticket = $t.id; session = "$(P $t 'session' '?')"; held = [int]$bySess["$(P $t 'session' '?')"]; cap = $cap; maxPerSession = $fs.maxPerSession; reason = 'another session is waiting: my session is at its share' }
        }
        $script:PreemptNote = "fair share: my session holds $([int]$bySess["$(P $t 'session' '?')"]) of $cap (share $($fs.maxPerSession))"
      }
      $waiting = @($waiting | Where-Object { "$(P $_ 'gateFor' '')" -or ([int]$bySess["$(P $_ 'session' '?')"]) -lt $fs.maxPerSession })
      $waiting = @(Sort-InLockFirst (Sort-BySession $waiting $sess))
    }
  }
  $rank = [array]::IndexOf(@($waiting | ForEach-Object id), $t.id)
  $ok = ($rank -ge 0 -and $rank -lt ($cap - $held.Count))
  if (-not $ok -and $t.resource -eq 'build:machine') {
    # Soft slots (DC-011): quick/interactive jobs get `quickBurst` extra slots so a 5 s lint never
    # waits behind two 30 min gates; any non-batch job may run beside a batch holder (batch runs at
    # Idle CPU priority, so it yields — that is the preemption). Ranked only among their peers.
    $c = Get-Config
    $heldBatch = @($held | Where-Object { "$(P $_ 'lane' 'gate')" -eq 'batch' }).Count
    if ($lane -in 'interactive', 'quick') {
      $peers = @($waiting | Where-Object { "$(P $_ 'lane' 'gate')" -in 'interactive', 'quick' })
      $r = [array]::IndexOf(@($peers | ForEach-Object id), $t.id)
      $burstUsed = [math]::Max(0, $held.Count - $cap)
      $ok = ($r -ge 0 -and $r -lt ([int]$c.quickBurst - $burstUsed))
      if ($ok) { $script:PreemptNote = 'quick burst slot' }
    }
    if (-not $ok -and $lane -ne 'batch' -and $heldBatch -gt 0) {
      $peers = @($waiting | Where-Object { "$(P $_ 'lane' 'gate')" -ne 'batch' })
      $r = [array]::IndexOf(@($peers | ForEach-Object id), $t.id)
      $ok = ($r -ge 0 -and ($held.Count - $heldBatch + $r) -lt $cap)
      if ($ok) { $script:PreemptNote = "beside $heldBatch batch holder(s)" }
    }
  }
  # OQ-004: a saturated machine does not get a second gate/heavy/batch run - a build (build:machine) or a
  # heavy gate (gate:machine) alike. One such run always starts, and it is the FIRST in rank: without the
  # rank test a lower-priority waiter that polled right after the holder ended started first and the
  # higher-priority one was then held by load behind it.
  if ($ok -and $t.resource -in 'build:machine', 'gate:machine' -and $lane -notin 'interactive', 'quick' -and ($held.Count -ge 1 -or $rank -ge 1)) {
    # -NoSample: this runs under the scheduler mutex; Wait-All refreshes the sample before taking it.
    $ld = Get-AdmissionLoad -NoSample
    if ($ld.saturated -and (Test-CloudGateWrapper $t)) {
      if (-not $script:CloudGateExemptNoted) {
        $script:CloudGateExemptNoted = $true
        Write-Journal @{ event = 'admission-exempt'; resource = $t.resource; ticket = $t.id; purpose = "$(P $t 'purpose' '')"; reason = 'cloud gate wrapper: the work runs on a workspace, not on this machine' }
      }
    } elseif ($ld.saturated -and -not (Test-AdmissionOverride $t.resource "$(P $t 'purpose' '')" $ld)) {
      return @{ ok = $false; why = 'load'; load = $ld; live = $live; held = $held; cap = $cap; rank = $rank }
    }
  }
  if (-not $ok) { return @{ ok = $false; why = 'queue'; live = $live; held = $held; cap = $cap; rank = $rank; fairShare = $fsRefused } }
  if ($gate -and -not (& $gate)) { return @{ ok = $false; why = 'ram'; live = $live; held = $held; cap = $cap; rank = $rank } }
  @{ ok = $true; why = ''; live = $live; held = $held; cap = $cap; rank = $rank }
}

function Get-Mark([string]$res) {
  $f = Join-Path $MDir ((Safe $res) + '.json')
  if (Test-Path $f) { Get-Content $f -Raw | ConvertFrom-Json -DateKind String } else { $null }
}

# Policy (docs/RELEASE_TRAIN.md): a `land:<repo>` freeze is at most `landFreezeMaxMin` (30) minutes and is
# never held for a whole train; an older mark with no fresh note is expired and may be broken by any land,
# which records why. Other marks (incident/provider/deploy/slot) never expire: they are cleared by hand.
# 2026-11-24: an ad-hoc release orchestrator held `land:brivio` frozen ~3 h across its own nightly retry
# loop, so two lanes queued for hours behind a freeze the policy already called breakable. Config `-1`
# disables the expiry for a repo that genuinely needs a long pin (and must then clear it by hand).
function Get-LandFreezeMaxMin {
  $c = Get-Config
  if ($c.ContainsKey('landFreezeMaxMin') -and $null -ne $c['landFreezeMaxMin']) { return [double]$c['landFreezeMaxMin'] }
  30.0
}
# 2026-11-28 (ADR 0014 D3): the queue memory floor reads the config key, the same shape as
# Get-LandFreezeMaxMin. A floor that exists only as a code literal cannot be tuned by the config that
# claims to own it, and `agentq doctor` had to print it as a second number for one concept.
# Called at the point of use (never during the top-level arg parse, where this function does not exist yet);
# the -MinFreeGB flag still wins for that one invocation (docs/agent-contract.md 3).
function Get-MinFreeGB {
  if ($script:MinFreeGBGiven) { return [double]$script:MinFreeGB }
  $c = Get-Config
  if ($c.ContainsKey('minFreeGB') -and $null -ne $c['minFreeGB'] -and [double]$c['minFreeGB'] -gt 0) { return [double]$c['minFreeGB'] }
  12.0
}
function Test-MarkExpired($m) {
  if (-not $m -or "$($m.resource)" -notmatch '^land:') { return $false }
  $max = Get-LandFreezeMaxMin
  if ($max -lt 0 -or -not $m.at) { return $false }
  try { ((Now) - (ParseUtc $m.at)).TotalMinutes -ge $max } catch { $false }
}
function Assert-NotMarked([string]$res) {
  $m = Get-Mark $res
  if ($m) {
    if (Test-MarkExpired $m) {
      $age = try { [int][math]::Round(((Now) - (ParseUtc $m.at)).TotalMinutes) } catch { 0 }
      [Console]::Error.WriteLine("agentq: $res was $($m.state.ToUpper()) since $($m.at) by $($m.session) - EXPIRED after $age min (max $([int](Get-LandFreezeMaxMin)) min, docs/RELEASE_TRAIN.md); breaking it and proceeding")
      Remove-Item (Join-Path $MDir ((Safe $res) + '.json')) -Force -ErrorAction SilentlyContinue
      Write-Journal @{ event = 'freeze-expired'; resource = $res; session = $m.session; ageMin = $age; reason = $m.reason }
      return
    }
    [Console]::Error.WriteLine("agentq: $res is $($m.state.ToUpper()) since $($m.at) by $($m.session): $($m.reason)")
    [Console]::Error.WriteLine("        clear it (only if the reason no longer holds): agentq mark -Resource $res -State clear -Reason '<why>'")
    exit 3
  }
}

function New-Ticket([string]$res, [string]$purpose, [string]$cmd, [string]$repoTop) {
  $dir = QPath $res
  $m = [Threading.Mutex]::new($false, "Global\agentq-$(Safe $res)$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  try {
    try { [void]$m.WaitOne(10000) } catch [Threading.AbandonedMutexException] {}
    # The folder is created UNDER the queue mutex: `agentq prune` removes an idle, ticket-less queue
    # folder while holding the same mutex, so a folder can no longer vanish between this check and
    # the seq write below (reproduced 2026-11-11: "Could not find a part of the path ...\seq").
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null; Set-RepoGroupDir $dir (Get-ResourceRepo $res) }
    if ($script:CapacityGiven -or -not (Test-Path (Join-Path $dir 'capacity'))) {
      $cap = if ($script:Capacity -gt 1) { $script:Capacity } else { Get-Capacity $res }
      [IO.File]::WriteAllText((Join-Path $dir 'capacity'), "$cap")
    }
    $seqFile = Join-Path $dir 'seq'
    $seq = if (Test-Path $seqFile) { [long](Get-Content $seqFile -Raw) + 1 } else { 1 }
    # NOT `Set-Content -NoNewline <path> <v>`: in pwsh 7.6 that positional form writes NOTHING,
    # so seq never advanced, every ticket got seq 1 and two holders ran at once.
    [IO.File]::WriteAllText($seqFile, "$seq")
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    # The holder is the long-lived process: this pwsh running `agentq run` (it spawns and
    # waits for the command). For acquire/release from a script, pass the owning PID via
    # $env:AGENTQ_OWNER_PID.
    $owner = if ($env:AGENTQ_OWNER_PID) { [int]$env:AGENTQ_OWNER_PID } else { $PID }
    $t = [ordered]@{
      id = $id; seq = $seq; resource = $res; pid = $owner; procStart = (Iso (Get-ProcStart $owner))
      session = $Session; purpose = $purpose; cmd = $cmd; repo = $repoTop; host = [Environment]::MachineName; user = [Environment]::UserName
      # Identity program, 2026-11-30: the session is the WINDOW and is shared by every chat of it, so a
      # holder row that names only the session cannot say WHICH conversation is waiting in this lane. The
      # chat id comes from the per-tool-call hook (chats/.last.json, written immediately before the call)
      # or from AGENTQ_CHAT_ID. `subagent`/`parent` are recorded when the environment declares them (the
      # harness does not set CODAI_SUBAGENT yet; agentq-v2.ps1:1174 already acts on it).
      chat = "$(Get-CurrentChatId)"; subagent = ($env:CODAI_SUBAGENT -eq '1'); parent = "$($env:AGENTQ_SUBAGENT_PARENT)"
      created = (Iso (Now))
      # v3: priority scheduling. held flips true when the scheduler grants the slot; ready=false
      # while the same run is still blocked on another resource (backfill skips it).
      v = 3; lane = (Resolve-Lane $res $script:Lane); prio = [math]::Max(-50, [math]::Min(50, $script:Priority)); bump = 0
      held = $false; ready = $true
    }
    # A land holder's in-lock gate is published WITH its link (2026-12-25): the class wrapper in agentq-v2.ps1 adds its
    # fields only after a git call (Get-TicketBranch), seconds on a loaded box, and Sort-InLockFirst pins a waiter by
    # `gateFor` - without it from the first read, the gate ranked as an ordinary pre-gate for that whole window.
    if ($env:AGENTQ_GATE_FOR) { $t.gateFor = "$env:AGENTQ_GATE_FOR" }
    $file = Join-Path $dir ('{0:D8}-{1}.json' -f $seq, $id)
    # Atomic publish: a reader must never see a half-written ticket (it would parse-fail,
    # be skipped, and the next waiter would think it is first — observed as an overlap).
    [IO.File]::WriteAllText("$file.hb", '', [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText("$file.tmp", ($t | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move("$file.tmp", $file)
    [pscustomobject]$t | Add-Member -NotePropertyName file -NotePropertyValue $file -PassThru
  } finally { try { $m.ReleaseMutex() } catch {} ; $m.Dispose() }
}

# Give a ticket back early (idempotent with the `finally` that removes it). Used by Invoke-Commit to end
# the index lock BEFORE the pre-push gates run, so the next agent's `git add` starts immediately.
function Drop-Ticket($t) {
  if (-not $t) { return }
  $f = (P $t 'file'); if (-not $f) { return }
  # perf (agentq-perf.ps1): the early giveback of commit:<repo> (the index lock ends before the pre-push
  # gates, ADR 0014 D1) and the push:<repo> ticket in Invoke-Commit's finally. No outcome is passed on
  # purpose: the default derives it from the ticket (`ok` only when the resource was ACQUIRED, which is
  # the sole way to reach the early drop; `giveup` otherwise). A commit that FAILED never reaches the
  # early drop, so this call cannot dress it up as ok - Invoke-Commit's finally records it first.
  Complete-TicketRun $t
  Remove-Item -LiteralPath $f, "$f.hb" -Force -ErrorAction SilentlyContinue
}

# Acquire ALL tickets of one run atomically (DC-013): nothing is held while any part waits, so a
# run waiting for build:machine no longer blocks build:<repo> (96.5 h measured in 15 days).
# Check+grant happens under one machine-wide mutex so two runs never both take the last slot.
function Wait-All([object[]]$tickets, [hashtable]$gates, [int]$timeoutMin) {
  $deadline = (Now).AddMinutes($timeoutMin)
  $announced = [DateTime]::MinValue
  $ready = @{}; foreach ($t in $tickets) { $ready[$t.id] = $true }
  while ($true) {
    # ADR 0003 W2-5: a land waiter absorbed into another holder's batch stops waiting once its result exists.
    if ($script:WaitAbort -and (& $script:WaitAbort)) { $script:WaitAborted = $true; return }
    foreach ($t in $tickets) { Assert-NotMarked $t.resource; [IO.File]::SetLastWriteTimeUtc("$($t.file).hb", (Now)) }
    # A land waiter installs a per-poll hook (Invoke-LandWedgeReap in agentq-v2.ps1): it reaps a WEDGED
    # land HOLDER (heartbeat stale, gate green, no land event) so the freed cap-1 lock goes to this waiter
    # instead of needing a manual `agentq break -Id` (2026-11-23: 85.9 min on one topic, gate already green).
    # `$null =`: the hook RETURNS a bool, and an emitted value from here would land on agentq's STDOUT.
    if ($script:WaitPoll) { try { $null = & $script:WaitPoll } catch {} }
    # 2026-11-29 (crash recovery): EVERY waiter also reaps a STALLED holder of a resource it waits for -
    # not only a land waiter (the WaitPoll hook above) and not only when somebody happens to run `sweep`.
    # Nothing scheduled calls sweep (the 1-minute task is the LEASE reaper), so without this caller the
    # fix would wait for a human. Context: a VS Code Insiders crash left an agent's pnpm child parked on a
    # console write with its Java child already gone, so the gate never returned and land:codai stayed
    # held 195 min while origin/main froze. Both older branches miss a parked-but-ALIVE holder (its pid is
    # alive and it journals no failure). The flag is set in agentq-v2.ps1, which is dot-sourced at the
    # bottom of this file, so it is set long before any waiter polls; the Get-Variable guard is this
    # file's existing idiom for a helper that may not be loaded. Fail closed - the reaper re-checks
    # liveness, the step-event whitelist and the CPU of the whole process tree before it breaks anything.
    if ((Get-Variable -Name HasStalledReap -Scope Script -ErrorAction SilentlyContinue) -and $script:HasStalledReap) {
      try { $null = Invoke-StalledHolderReap $tickets } catch {}
    }
    # OQ-004: refresh the load sample (at most every admission.everySec, one sampler at a time) BEFORE
    # the scheduler mutex, so a slow process start on a saturated machine never holds the scheduler.
    if (@($tickets | Where-Object { $_.resource -eq 'build:machine' }).Count) { $null = Get-AdmissionLoad }
    # ADR 0021: a cloud gate's pool capacity reads the cached live count; refresh it here, outside the mutex.
    foreach ($t in $tickets) {
      if ("$($t.resource)" -notlike 'verify:*') { continue }
      $cgc = (Get-CloudGateConfigs)["$($t.resource)".Substring(7)]
      if ($cgc -and (Test-CloudGateFor $t $cgc)) { try { Update-CloudLive $cgc.repo } catch { } }
    }
    $m = [Threading.Mutex]::new($false, "Global\agentq-sched$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
    $granted = $false; $res = @{}
    try {
      try { [void]$m.WaitOne(15000) } catch [Threading.AbandonedMutexException] {}
      foreach ($t in $tickets) { $res[$t.id] = Test-Admissible $t $gates[$t.id] }
      $allOk = -not ($tickets | Where-Object { -not $res[$_.id].ok })
      if ($allOk) {
        foreach ($t in $tickets) { Update-Ticket $t @{ held = $true; ready = $true; acquired = (Iso (Now)) } }
        $granted = $true
      } else {
        # A ticket whose sibling is blocked is not ready: let others backfill past it.
        foreach ($t in $tickets) {
          $sib = @($tickets | Where-Object { $_.id -ne $t.id -and -not $res[$_.id].ok })
          $r = ($sib.Count -eq 0)
          if ($ready[$t.id] -ne $r) { Update-Ticket $t @{ ready = $r }; $ready[$t.id] = $r }
        }
      }
    } finally { try { $m.ReleaseMutex() } catch {}; $m.Dispose() }
    if ($granted) {
      $wait = [math]::Round(((Now) - (ParseUtc $tickets[0].created)).TotalSeconds)
      Write-Journal @{ event = 'acquired'; resource = (($tickets | ForEach-Object resource) -join ','); tickets = @($tickets | ForEach-Object id); lane = $tickets[0].lane; waitSec = $wait; loadWaitSec = (Get-LoadWaitSec); purpose = $tickets[0].purpose; note = "$script:PreemptNote" }
      $script:WaitSec = $wait
      return
    }
    if (((Now) - $announced).TotalSeconds -ge 30) {
      $msgs = foreach ($t in $tickets) {
        $r = $res[$t.id]; if ($r.ok) { continue }
        $who = ($r.held | ForEach-Object { "$($_.session) '$($_.purpose)' [$(P $_ 'lane' '?')] $(Format-HoldText $_)$(if ($_.stale) { ' STALE' })" }) -join '; '
        $why = if ($r.why -eq 'ram') { if ($script:AdmitGateWhy) { "$($script:AdmitGateWhy)" } else { 'waiting for free RAM/commit' } } elseif ($r.why -eq 'load') { "machine saturated (start probe median $($r.load.median) ms > $($r.load.thresholdMs) ms): no second build until it recovers or $([double](Get-AdmissionConfig).maxHoldMin) min pass" } elseif ($r.fairShare) { "session fair share: my session already holds its slots of cap $($r.cap) and another session is waiting (ADR 0014 D4)" } else { "rank $($r.rank + 1) by priority, cap $($r.cap)" }
        "$($t.resource) [$($t.lane)] $why; held by: $who"
      }
      [Console]::Error.WriteLine("agentq: waiting — $($msgs -join ' | ')")
      [Console]::Error.WriteLine("        stuck? agentq propose -Reason '...' | agentq bump [-Id <hash>] -By 20 -Reason '...' | agentq burst -Resource build:machine -Reason '...'")
      $announced = Now
    }
    if ((Now) -gt $deadline) {
      # 2026-11-23: a LAND that hit its window used to LEAVE the queue (exit 3) - with 8+ waiters ahead the
      # attempts "evaporated" (measured 10 x "timed out after 60 min" in 90 min, each re-queued by hand at
      # the BACK), so a deep land queue never advanced. Instead the SAME ticket goes back to the HEAD of its
      # queue (seq 0, below every live seq; prio/bump = its ORIGINAL priority kept) and waits one more window,
      # bounded by `landRequeueMax` (default 3). Journaled `land-requeue`. Only after the cap does it give up,
      # so it can never loop forever. A non-land resource keeps the old give-up behaviour.
      $isLand = @($tickets | Where-Object { "$($_.resource)".StartsWith('land:') }).Count -gt 0
      if ($isLand -and -not $script:ReadOnly) {
        $maxRequeue = 3
        try { $lc = Get-Config; if ($lc.ContainsKey('landRequeueMax') -and $null -ne $lc['landRequeueMax']) { $maxRequeue = [math]::Max(0, [int]$lc['landRequeueMax']) } } catch {}
        if ($script:LandRequeue -lt $maxRequeue) {
          $script:LandRequeue++
          foreach ($t in $tickets) {
            $waitedSec = [int][math]::Round(((Now) - (ParseUtc $t.created)).TotalSeconds)
            Update-Ticket $t @{ seq = [long]0 }
            Write-Journal @{ event = 'land-requeue'; resource = $t.resource; ticket = $t.id; waitedSec = $waitedSec; attempts = [int]$script:LandRequeue; max = $maxRequeue; seq = [long]0; purpose = $t.purpose }
          }
          [Console]::Error.WriteLine("agentq: land wait expired after $timeoutMin min - put back at the HEAD of the queue (attempt $($script:LandRequeue)/$maxRequeue); nothing lost")
          $deadline = (Now).AddMinutes($timeoutMin)
          continue
        }
      }
      foreach ($t in $tickets) { Remove-Ticket $t "timed out after $timeoutMin min" 'timeout' }
      [Console]::Error.WriteLine("agentq: gave up waiting for $(($tickets | ForEach-Object resource) -join ',') after $timeoutMin min")
      exit 3
    }
    Start-Sleep -Milliseconds 1500
  }
}

function Wait-Turn($ticket, [int]$timeoutMin, [scriptblock]$extraGate, [object[]]$heldTickets = @()) {
  # Kept for single-resource callers (commit, land, acquire): now priority-aware via Wait-All.
  Wait-All @($ticket) @{ $ticket.id = $extraGate } $timeoutMin
}

# ---- one machine-memory authority (D3, ADR 0014) -------------------------------------------------
# "How much memory must be free before work starts" was answered in three places with three numbers:
#   * the queue gate     -MinFreeGB, config key minFreeGB (12), handed to Test-FreeRam;
#   * the burst gate     -MinFreeGB * 2 = 24, an inline x2 that named no config key;
#   * the adaptive cap   machineCapAdaptive.minFreeRamGB / minFreeCommitGB = 24 / 24.
# Get-MachineMemory is the ONE place that reads them, next to the live numbers, so they can be shown
# side by side (`agentq doctor` row `machine-memory`) and `unified` says whether they still agree.
# The config-derived part is cached per process: Test-FreeRam runs inside every poll's gate scriptblock.
# The VALUES are unchanged on purpose - collapsing them to one number decides which builds start, and
# that is a scheduling policy (pick one, then set the config), not a refactor.
function Get-MachineMemory([double]$queueGB) {
  if ($null -eq $script:MmFloors) {
    $cfg = Get-Config
    $a = if ($cfg.ContainsKey('machineCapAdaptive')) { $cfg['machineCapAdaptive'] } else { $null }
    $ramA = if ($a -and $a.ContainsKey('minFreeRamGB') -and $null -ne $a['minFreeRamGB']) { [double]$a['minFreeRamGB'] } else { 24.0 }
    $comA = if ($a -and $a.ContainsKey('minFreeCommitGB') -and $null -ne $a['minFreeCommitGB']) { [double]$a['minFreeCommitGB'] } else { 24.0 }
    $comG = if ($cfg.ContainsKey('minFreeCommitGB') -and $null -ne $cfg['minFreeCommitGB']) { [double]$cfg['minFreeCommitGB'] } else { 12.0 }
    $script:MmFloors = @{ ram = $ramA; commitAdaptive = $comA; commitGuard = $comG }
  }
  $f = $script:MmFloors
  $os = Get-MemInfo
  $ram = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
  $commit = [math]::Round($os.FreeVirtualMemory / 1MB, 1)
  # The multiplication MUST be parenthesised: inside @(...) the comma binds TIGHTER than *, so
  # `@($q, $q * 2, ...)` is `($q, $q, ...) * 2` - the whole list repeated twice, every value doubled
  # in significance and `unified` never true (2026-11-21: the doctor row printed "N different floors"
  # for a machine whose three numbers were identical).
  # Only REAL floors count: a 0 means that gate is not configured, and listing it would report a
  # disagreement between a number and an absence of one (doctor noise, not a finding).
  $floors = @(@($queueGB, ($queueGB * 2), $f.commitGuard, $f.ram, $f.commitAdaptive) | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
  [pscustomobject]@{
    ramGB = $ram; commitGB = $commit
    queueFloorGB = $queueGB; burstFloorGB = $queueGB * 2
    commitGuardGB = $f.commitGuard; ramFloorGB = $f.ram; commitFloorGB = $f.commitAdaptive
    floors = $floors; unified = ($floors.Count -eq 1)
  }
}
function Test-FreeRam([double]$gb) {
  # Commit charge too: 2026-09-30 "memory allocation failed" with 50 GB RAM free because the commit
  # limit was exhausted (vmmemWSL). FreeVirtualMemory = commit limit - committed (KB).
  $mm = Get-MachineMemory (Get-MinFreeGB)
  ($mm.ramGB -ge $gb) -and ($gb -le 0 -or $mm.commitGuardGB -le 0 -or ($mm.commitGB -ge $mm.commitGuardGB))
}

function Expand-Resources([string]$kind, $repo) {
  $primary = Resolve-Resource $kind $repo
  $list = @($primary)
  if ($primary -like 'build:*' -and $primary -ne 'build:machine') { $list += 'build:machine' }
  # A HEAVY gate (gate/heavy/batch) on a verify:* resource takes the machine-wide gate ticket too, so N
  # repos cannot run N heavy gates at once. verify:* ONLY: a build already takes build:machine, and
  # coupling the two would queue an ordinary build behind the gate cap.
  if ($primary -like 'verify:*' -and (Resolve-Lane $primary $script:Lane) -in 'gate', 'heavy', 'batch') { $list += 'gate:machine' }
  foreach ($a in $Also) { $list += (Resolve-Resource $a $repo) }
  $list
}

function Get-SignalUrl { 'http://127.0.0.1:3737/api/copilot/event' }

function Get-CmdKind([string]$c) {
  $s = "$c".ToLowerInvariant()
  switch -Regex ($s) {
    'playwright|e2e' { return 'e2e' }
    'gradle' { return 'gradle' }
    'cargo|rustc|clippy' { return 'cargo' }
    'next build' { return 'next-build' }
    'vitest|jest|pytest|\btest\b' { return 'test' }
    'typecheck|\btsc\b|tsgo' { return 'typecheck' }
    'lint|eslint|oxlint|biome|knip' { return 'lint' }
    '\.ps1' { return 'gate-script' }
    'build|tsdown|vite' { return 'build' }
    default { return 'other' }
  }
}

# ---- overrides (DC-011): every one needs -Reason, is journaled, capped and rate-limited ----
function Assert-OverrideBudget([string]$verb) {
  if (-not $Reason -or $Reason.Trim().Length -lt 8) { throw "agentq ${verb}: -Reason '<why, >= 8 chars>' is required (journaled; other agents read it)" }
  $limit = [int](Get-Config).overridesPerHour
  $mine = @(Read-Journal 400 ((Now).AddHours(-1)) $null | Where-Object { (JProp $_ 'event') -in 'bump', 'burst', 'propose-applied' -and (JProp $_ 'session') -eq $Session })
  if ($limit -gt 0 -and $mine.Count -ge $limit) { [Console]::Error.WriteLine("agentq: override budget spent ($($mine.Count)/$limit per hour for $Session). Ask the user, or wait."); exit 3 }
}
function Find-MyTickets {
  $out = @()
  foreach ($d in @(Get-ChildItem $QDir -Directory -ErrorAction SilentlyContinue)) {
    $sample = Get-ChildItem $d.FullName -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object Name -ne 'adaptive.json' | Select-Object -First 1
    if (-not $sample) { continue }
    $res = (Get-Content $sample.FullName -Raw | ConvertFrom-Json -DateKind String).resource
    # Selector, in order of preference (2026-11-23): -Id names ONE ticket; -Session names a session;
    # bare matches the CALLER's own session. Before this there was no -Session, and the bare form
    # silently matched whichever session the env resolved to - so a waiter could bump a SIBLING's ticket.
    $out += @(Get-Live $res | Where-Object {
        if ($Id) { "$($_.id)" -eq "$Id" }
        elseif ($PickSession) { "$($_.session)" -eq "$PickSession" }
        else { "$($_.session)" -eq $Session }
      })
  }
  $out
}
# Every live ticket of ONE session, across EVERY repo (Find-MyTickets honours -Id/-Session and the
# caller's own session only); with $OnlyWaiting it drops the held ones. `status` uses it to print a
# session's OWN waiting ticket ids - the other half of the bump bug: the id was never visible, so a
# waiter could not target `bump -Id <hash>` even though -Id existed.
# PERF (2026-11-26). `status` enumerates the ~120 resource directories TWICE (the queue table and the
# `== MINE` line) and every per-directory Get-ChildItem costs 2-5 ms even when the directory is empty,
# which almost all of them are (measured: 120 dirs, 4 with a JSON file). ONE recursive walk of the whole
# queue tree costs 53 ms. The map is directory -> its JSON files, so a directory with no file is absent -
# exactly the set the old loops skipped after a wasted enumeration.
function Get-QueueIndex {
  $map = @{}
  foreach ($f in @(Get-ChildItem $QDir -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
    if ($f.Name -eq 'adaptive.json') { continue }
    $k = $f.DirectoryName
    if (-not $map.ContainsKey($k)) { $map[$k] = [System.Collections.ArrayList]::new() }
    [void]$map[$k].Add($f)
  }
  $map
}
function Get-QueueSample($files) {
  # burst.json is a BURST record, not a ticket: `status` (and the burst read below) keeps it in the same
  # directory, so a resource whose only *.json is a burst record must not be represented by one.
  foreach ($f in $files) { if ($f.Name -notin 'adaptive.json', 'burst.json') { return $f } }
  $null
}
function Get-SessionTickets([string]$sess, [bool]$OnlyWaiting, $qidx = $null) {
  $out = @()
  if (-not $qidx) { $qidx = Get-QueueIndex }
  foreach ($k in @($qidx.Keys)) {
    $files = @($qidx[$k])
    $sample = Get-QueueSample $files
    if (-not $sample) { continue }
    # Only a resource that HAS a ticket naming this session can produce a row for it, and the loop below
    # calls Get-Live on every resource. One raw read per ticket file (~0.1 ms) settles it; a false positive
    # only costs the pass it would have paid anyway.
    $maybe = $false
    foreach ($f in $files) {
      try { if ([IO.File]::ReadAllText($f.FullName).Contains("`"$sess`"")) { $maybe = $true; break } } catch { }
    }
    if (-not $maybe) { continue }
    $res = ([IO.File]::ReadAllText($sample.FullName) | ConvertFrom-Json -DateKind String).resource
    $live = @(Get-Live $res); $cap = Get-Capacity $res
    foreach ($t in $live) {
      if ("$($t.session)" -ne "$sess") { continue }
      $held = Test-Held $t $live $cap
      if ($OnlyWaiting -and $held) { continue }
      $t | Add-Member -NotePropertyName heldState -NotePropertyValue $held -Force
      $out += $t
    }
  }
  $out
}
function Invoke-Bump {
  if ($Id -and $PickSession) { [Console]::Error.WriteLine('agentq bump: -Id and -Session are mutually exclusive - name ONE target'); exit 2 }
  Assert-OverrideBudget 'bump'
  $by = if ($By) { $By } else { 20 }
  $max = [int](Get-Config).bumpMax
  # Name the selector in the output and in the error, so nothing is ever silent about WHICH ticket moved.
  $selector = if ($Id) { "id $Id" } elseif ($PickSession) { "session $PickSession" } else { "session $Session (mine)" }
  $mine = @(Find-MyTickets | Where-Object { -not (P $_ 'held' $false) })
  if (-not $mine) { [Console]::Error.WriteLine("agentq bump: no waiting ticket for $selector - list them with 'agentq status' (the == MINE line), then target one: 'agentq bump -Id <hash>' or 'agentq bump -Session <id>'"); exit 2 }
  # ALWAYS print which ticket(s) it bumped (id + session): the bare form used to bump silently and,
  # when its session resolved to another session, bumped a SIBLING's ticket ahead of mine (2026-11-23).
  foreach ($t in $mine) {
    $nb = [math]::Min($max, [int](P $t 'bump' 0) + $by)
    Update-Ticket $t @{ bump = $nb; bumpReason = $Reason }
    Write-Journal @{ event = 'bump'; resource = $t.resource; ticket = $t.id; holderSession = $t.session; by = $by; bump = $nb; reason = $Reason; purpose = $t.purpose }
    Write-Output "bumped ticket $($t.id) [session $($t.session)] on $($t.resource) to +$nb ($Reason)"
  }
}
function Invoke-Burst {
  Assert-OverrideBudget 'burst'
  if (-not $Resource) { $Resource = 'build:machine' }
  $res = Resolve-Resource $Resource (Get-RepoInfo $Repo)
  $c = Get-Config
  $by = [math]::Max(1, [math]::Min([int]$c.burstMax, $(if ($By) { $By } else { 1 })))
  $min = [math]::Max(1, [math]::Min([int]$c.burstMaxMin, $Minutes))
  $mm = Get-MachineMemory (Get-MinFreeGB)
  if ($res -eq 'build:machine' -and -not (Test-FreeRam $mm.burstFloorGB)) {
    [Console]::Error.WriteLine("agentq burst: refused - less than $($mm.burstFloorGB) GB RAM (or commit headroom) free; a burst would OOM the machine. Use -Where cloud when available."); exit 3
  }
  New-Item -ItemType Directory -Force (QPath $res) | Out-Null
  $b = [ordered]@{ resource = $res; by = $by; until = (Iso ((Now).AddMinutes($min))); reason = $Reason; session = $Session; at = (Iso (Now)) }
  [IO.File]::WriteAllText((BurstFile $res), ($b | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
  Write-Journal @{ event = 'burst'; resource = $res; by = $by; minutes = $min; reason = $Reason }
  Write-Output "burst $res +$by for $min min ($Reason)"
}
# propose: diagnose why the caller waits and APPLY the safe remedy (break a dead/hung holder,
# bump a long waiter, or open a short burst when RAM allows). Unsafe remedies are printed only.
function Invoke-Propose {
  if (-not $Reason) { $Reason = 'propose: auto-remedy for a long wait' }
  $repo = Get-RepoInfo $Repo
  $c = Get-Config
  $actions = @()
  foreach ($res in @('build:machine', 'gate:machine') + @(if ($repo) { "build:$($repo.Name)", "commit:$($repo.Name)", "install:$($repo.Name)" })) {
    $live = @(Get-Live $res); if (-not $live) { continue }
    $cap = Get-Capacity $res
    foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
      if ($h.stale -and $h.beatAgeMin -gt (2 * $StaleMin)) {
        Remove-Ticket $h "propose: heartbeat stale $($h.beatAgeMin) min ($Reason)" 'break'
        $actions += "broke STALE holder $($h.id) on $res ($($h.beatAgeMin) min)"
      }
    }
    $waiters = @($live | Where-Object { -not (Test-Held $_ $live $cap) })
    $mine = @($waiters | Where-Object session -eq $Session)
    foreach ($w in $mine) {
      $waitedMin = ((Now) - (ParseUtc $w.created)).TotalMinutes
      if ($waitedMin -ge 10 -and [int](P $w 'bump' 0) -lt 20) {
        Update-Ticket $w @{ bump = 20; bumpReason = "propose: waited $([math]::Round($waitedMin)) min" }
        $actions += "bumped own ticket $($w.id) on $res (+20, waited $([math]::Round($waitedMin)) min)"
      }
    }
    $ld = Get-AdmissionLoad -NoSample
    $mm = Get-MachineMemory (Get-MinFreeGB)
    # A burst only raises capacity, and admission's load hold is applied AFTER the rank test
    # (Test-Admissible) - so while the machine is saturated (OQ-004) a burst produces a slot nobody
    # can use. Offering it as a remedy made `propose` report an action that changes nothing; say why
    # and name the escape instead. Test-AdmissionOverride is deliberately not consulted: it is
    # per-process state, not a property of the queue.
    if ($res -eq 'build:machine' -and $mine -and $ld.saturated -and -not (Test-Path (BurstFile $res))) {
      Write-Output ("skip: burst cannot admit anything while admission is saturated (start probe median {0} ms > {1} ms) - extra capacity is not the blocker. Use -Where cloud (or AGENTQ_WHERE=auto) for a repo with a cloudWorkspaces entry, or wait for the load hold to lift." -f $ld.median, $ld.thresholdMs)
    }
    elseif ($res -eq 'build:machine' -and $mine -and -not (Test-Path (BurstFile $res)) -and (Test-FreeRam $mm.burstFloorGB)) {
      $b = [ordered]@{ resource = $res; by = 1; until = (Iso ((Now).AddMinutes(20))); reason = "propose: $Reason"; session = $Session; at = (Iso (Now)) }
      [IO.File]::WriteAllText((BurstFile $res), ($b | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
      $actions += 'opened burst build:machine +1 for 20 min (RAM headroom >= 2x gate)'
    }
  }
  if ($actions) {
    Write-Journal @{ event = 'propose-applied'; resource = 'agentq'; reason = $Reason; message = ($actions -join '; ') }
    $actions | ForEach-Object { Write-Output "applied: $_" }
  } else { Write-Output 'propose: nothing safe to apply (holders healthy, RAM below 2x gate, or no long wait). Consider -Where cloud or agentq bump -Reason.' }
}

# ---- metrics (DC-017): wait/hold distributions from the journal --------------------------
# ---- can-preempt verdict (ADR 0013, 2026-11-19): ONE instant answer ----------------------
# An agent blocked on a resource used to spend minutes discovering whether the holder can be stopped:
# read status, find the pid, sample CPU, guess, maybe break the wrong ticket. This answers in one call
# with a verdict AND the exact command. READ-ONLY: it never breaks, never renews, never writes state.
function Invoke-Eval {
  if (-not $Resource) { [Console]::Error.WriteLine('agentq eval -Resource <build:repo|install:repo|commit:repo|deploy:repo:target|slot:repo:slot> [-Sample]'); exit 2 }
  $res = Resolve-Resource $Resource (Get-RepoInfo $Repo)
  $sample = [bool]$EvalSample
  $line = { param($k, $v) "{0,-9}: {1}" -f $k, $v }

  # --- a slot: answer is about the lease, not a queue -----------------------------------------
  if ("$res" -like 'slot:*') {
    $p = "$res" -split ':'
    $l = @(Read-Leases $p[1] | Where-Object { $_.slot -eq $p[2] } | Select-Object -First 1)
    if (-not $l) { & $line 'verdict' 'FREE'; & $line 'why' "no lease on $($p[1])/$($p[2])"; return }
    $idle = [math]::Round([double](P $l 'idleMin' 0))
    $why = @("lease $($l.leaseId) held by $($l.session) since $((P $l 'created' '')): '$((P $l 'purpose' ''))'", "work clock: slot idle $idle min; owner pid alive=$($l.alive); chat idle=$(if ($null -ne (P $l 'chatIdleMin' $null)) { (P $l 'chatIdleMin') } else { '-' }) min")
    if ($l.stale) {
      & $line 'verdict' 'STALE-RECLAIM'
      & $line 'why' ($why -join '; ')
      & $line 'how' "agentq unlease -Repo `"$(P $l 'path')`" -LeaseId $($l.leaseId) -Reason 'stale, reclaiming'  (backs up unsaved state to refs/backup/wt/... first)"
    } else {
      & $line 'verdict' 'WAIT'
      & $line 'why' ($why -join '; ')
      & $line 'how' "not stale yet. If the work is real but runs OUTSIDE the slot, the holder must renew it (agentq renew -LeaseId $($l.leaseId)); do not break a live lease - coordinate with $($l.session)."
    }
    return
  }

  # --- a queue resource: answer is about the holder ticket -------------------------------------
  $cap = Get-Capacity $res
  $live = @(Get-Live $res)
  $holders = @($live | Where-Object { Test-Held $_ $live $cap })
  $waiting = @($live | Where-Object { -not (Test-Held $_ $live $cap) })
  if (-not $holders.Count) {
    & $line 'verdict' 'FREE'
    & $line 'why' "$res has no holder ($($waiting.Count) waiter(s)); your ticket is next"
    return
  }
  $rows = @()
  $worst = 'FREE'
  foreach ($h in $holders) {
    $pid0 = [int](P $h 'pid' 0)
    $alive = Test-Alive $h
    $beat = [double](P $h 'beatAgeMin' 999)
    $kids = 0; $cpu = $null
    if ($alive -and $pid0 -gt 0) {
      try { $kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$pid0" -ErrorAction SilentlyContinue).Count } catch { }
      try { $cpu = (Get-Process -Id $pid0 -ErrorAction SilentlyContinue).CPU } catch { }
    }
    if ($sample -and $alive -and $pid0 -gt 0) {
      Start-Sleep -Milliseconds 900
      try { $c2 = (Get-Process -Id $pid0 -ErrorAction SilentlyContinue).CPU; if ($null -ne $cpu -and $null -ne $c2) { $cpu = [math]::Round(($c2 - $cpu), 2) } } catch { $cpu = $null }
    }
    $cmd = "$(P $h 'cmd' '') `"$(P $h 'purpose' '')`""
    $isDeploy = $cmd -match '(?i)deploy|release|land|pulumi|terraform apply|gcloud run (replace|update)|vercel'
    $v = 'WAIT'; $whyH = @()
    if (-not $alive) { $v = 'PREEMPT-OK'; $whyH += 'holder pid is GONE (crashed)' }
    elseif ($isDeploy) { $v = 'NEVER'; $whyH += 'this is a deploy/release: stopping it mid-flight can leave a half-shipped service' }
    elseif ($kids -eq 0 -and ($null -eq $cpu -or $cpu -lt 0.5) -and $beat -gt 5) { $v = 'PREEMPT-OK'; $whyH += "no child processes and ~no CPU (${cpu}s/0.9s) for $([math]::Round($beat)) min: the holder looks wedged" }
    elseif ($beat -gt (2 * $StaleMin)) { $v = 'PREEMPT-OK'; $whyH += "heartbeat stale $([math]::Round($beat)) min (> 2x stale $StaleMin) even though the pid lives" }
    else { $whyH += "holder is alive and working (children=$kids, cpu=${cpu}s): let it finish" }
    $whyH += "holder $($h.id) on ${res}: pid $pid0, beat $([math]::Round($beat)) min, '$((P $h 'purpose' ''))'"
    $rows += [pscustomobject]@{ verdict = $v; ticket = $h.id; pid = $pid0; kids = $kids; cpuSec = $cpu; beatMin = [math]::Round($beat); why = ($whyH -join '; ') }
    if ($v -eq 'NEVER') { $worst = 'NEVER' } elseif ($v -eq 'PREEMPT-OK' -and $worst -ne 'NEVER') { $worst = 'PREEMPT-OK' }
  }
  if ($Json) { @{ resource = $res; verdict = $worst; holders = $rows; waiting = $waiting.Count } | ConvertTo-Json -Depth 4; return }
  foreach ($r in $rows) {
    & $line 'verdict' $r.verdict
    & $line 'holder' "ticket $($r.ticket) pid $($r.pid) children $($r.kids) cpu $($r.cpuSec)s beat $($r.beatMin)m"
    & $line 'why' $r.why
    if ($r.verdict -eq 'PREEMPT-OK') { & $line 'how' "agentq break -Resource '$res' -Id $($r.ticket) -Reason 'wedged: no child/CPU for $($r.beatMin) min'   (then re-run your command; the queue slot is yours)" }
    elseif ($r.verdict -eq 'NEVER') { & $line 'how' 'wait, or ask the owner; a release must not be broken mid-flight' }
    else { & $line 'how' "wait. If it exceeds 2x its usual hold, agentq propose -Reason '...' breaks a STALE holder automatically." }
  }
  & $line 'queue' "$($holders.Count) holder(s), $($waiting.Count) waiter(s), capacity $cap"
}

# ---- feedback for future agents (ADR 0013) -------------------------------------------------
# Anomalies, ideas and "next time do X" notes about agentq itself, from agents that had to work around
# it. They belong to the TOOL, not to a task, so they live next to the coordinator and show up in
# `agentq since`/the hub, not in a repo tracker. One JSON file per note; the journal gets the event.
function Invoke-Feedback {
  $dir = Join-Path $Root 'feedback'
  if ($Message) {
    $kind = if ($FbKind) { "$FbKind".ToLowerInvariant() } else { 'note' }
    if ($kind -notin 'note', 'idea', 'bug', 'anomaly', 'praise') { [Console]::Error.WriteLine("agentq feedback: -Kind must be note|idea|bug|anomaly|praise (got '$kind')"); exit 2 }
    New-Item -ItemType Directory -Force $dir | Out-Null
    $ts = (Now).ToString('yyyyMMdd-HHmmss')
    $id = "$ts-$((Get-Random -Minimum 1000 -Maximum 9999))"
    $f = Join-Path $dir "$id.json"
    $o = [ordered]@{ id = $id; ts = (Iso (Now)); kind = $kind; session = $Session; host = $env:COMPUTERNAME; repo = $(if ($RepoArg) { Split-Path $RepoArg -Leaf } else { '' }); resource = "$Resource"; message = $Message }
    [IO.File]::WriteAllText($f, ($o | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    Write-Journal @{ event = 'feedback'; resource = 'agentq'; kind = $kind; message = $Message; id = $id; session = $Session }
    Write-Output "recorded $kind feedback $id -> $dir"
    Write-Output "the next agent working on agentq sees it with: agentq feedback"
    return
  }
  if (-not (Test-Path $dir)) { Write-Output 'no feedback yet (agentq feedback -Kind idea|bug|anomaly|note -Message "...")'; return }
  $items = @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First $Last | ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
  if (-not $items.Count) { Write-Output 'no feedback yet'; return }
  if ($Json) { @{ feedback = @($items) } | ConvertTo-Json -Depth 4; return }
  foreach ($i in $items) { "{0}  {1,-7}  {2,-12}  {3}" -f $i.ts, $i.kind, $i.session, $i.message | Write-Output }
  Write-Output ""
  Write-Output "$(@($items).Count) note(s), newest first. Add yours: agentq feedback -Kind bug|idea|anomaly -Message '...'"
}

function Show-Metrics {
  $from = (Now).AddHours(-$Hours)
  $items = @(Read-Journal 0 $from $null | Where-Object { (JProp $_ 'event') -in 'done', 'fail', 'cloud-done', 'cloud-fail' -and $_.PSObject.Properties['holdSec'] })
  $q = { param($a, [double]$p) if (-not $a) { return 0 }; $s = @($a | Sort-Object); $s[[math]::Min($s.Count - 1, [math]::Floor($p * $s.Count))] }
  $rows = $items | Group-Object { "{0}|{1}|{2}" -f ("$($_.resource)" -replace ',build:machine', ''), "$(P $_ 'lane' '?')", "$(P $_ 'kind' '?')" } | ForEach-Object {
    $w = @($_.Group | ForEach-Object { [double](P $_ 'waitSec' 0) }); $h = @($_.Group | ForEach-Object { [double]$_.holdSec })
    $k = $_.Name -split '\|'
    [pscustomobject]@{ resource = $k[0]; lane = $k[1]; kind = $k[2]; runs = $_.Count; fail = @($_.Group | Where-Object event -in 'fail', 'cloud-fail').Count
      waitP50 = (& $q $w 0.5); waitP90 = (& $q $w 0.9); holdP50 = (& $q $h 0.5); holdP90 = (& $q $h 0.9); holdMin = [math]::Round(($h | Measure-Object -Sum).Sum / 60, 1) }
  } | Sort-Object holdMin -Descending
  $ev = @(Read-Journal 0 $from $null | Where-Object { (JProp $_ 'event') -in 'idle-yield', 'bump', 'burst', 'propose-applied', 'timeout', 'reap', 'break' } | Group-Object event | ForEach-Object { "$($_.Name)=$($_.Count)" })
  $res = @($items | Where-Object { $_.event -like 'cloud-*' -and $_.PSObject.Properties['resumeSec'] } | ForEach-Object { [double]$_.resumeSec })
  $cloud = if ($res) { "resumes=$($res.Count) resumeP50=$(& $q $res 0.5)s resumeMax=$(($res | Measure-Object -Maximum).Maximum)s" } else { 'resumes=0' }
  if ($Json) { @{ hours = $Hours; rows = @($rows); events = $ev; cloud = $cloud } | ConvertTo-Json -Depth 4; return }
  Write-Output "== agentq metrics, last $Hours h (seconds; v3 runs only)"
  if ($rows) { $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Output } else { Write-Output '(no v3 runs yet)' }
  Write-Output "== scheduler events: $(if ($ev) { $ev -join ' ' } else { 'none' })"
  Write-Output "== cloud: $cloud"
}

# ---- journal rotation (DC-016): archive when > journalRotateMB; agentq-sync resets its offset
# when the file shrinks (Get-NewLines: offset > length -> 0) and dedupes on line hash server-side.
function Invoke-RotateJournal([switch]$Force) {
  if (-not (Test-Path $Journal)) { return }
  $mb = (Get-Item $Journal).Length / 1MB
  if (-not $Force -and $mb -lt [double](Get-Config).journalRotateMB) { return }
  $arch = Join-Path $Root 'journal-archive'; New-Item -ItemType Directory -Force $arch | Out-Null
  $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  try {
    try { [void]$m.WaitOne(10000) } catch [Threading.AbandonedMutexException] {}
    $dst = Join-Path $arch ("journal-{0}.jsonl" -f (Now).ToString('yyyyMMdd-HHmmss'))
    [IO.File]::Move($Journal, $dst)
    [IO.File]::WriteAllText($Journal, '', [Text.UTF8Encoding]::new($false))
  } finally { try { $m.ReleaseMutex() } catch {}; $m.Dispose() }
  Write-Journal @{ event = 'rotate'; resource = 'agentq'; reason = "archived $([math]::Round($mb,1)) MB -> $(Split-Path $dst -Leaf)" }
  Write-Output "rotated journal ($([math]::Round($mb,1)) MB) -> $dst"
}
function Send-Signal([string]$ev, [string]$text) {
  if ($env:AGENTQ_NO_SIGNAL) { return }
  try {
    $body = @{ event = $ev; source = 'agentq'; message = $text } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri (Get-SignalUrl) -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 1 | Out-Null
  } catch {}
}

# ---------------------------------------------------------------------------------------
# devcloud F2 (DC-037): decide local vs cloud. Returns @{ where; ws; why }.
# One repo may name ONE cloud workspace (a string, the original shape) or several (an array).
# Several exist so two lanes that must not share a machine can run at once: vitals' rust and
# android lanes are both concurrency:1 dedicated in .devcloud/profile.json, yet they serialised
# behind the single vitals-win VM (vitals tracker row S26-12). With an array the lane comes from
# `-Lane <name>` on the command line, then from the optional cloudLaneWorkspaces pin, then
# round-robin by session, so two concurrent lanes of one session diverge instead of colliding.
# A workspace with no cloudRegistry entry is never picked: a name nothing can place is a typo,
# and choosing it would fail the run at submit time instead of here. A STRING value is returned
# unchanged, so no other repo's placement moves.
function Resolve-WorkspaceForLane($cfg, [string]$repoName, $value, [string]$cmdLine) {
  if ($value -is [string] -or $value -isnot [System.Collections.IEnumerable]) { return $value }
  $list = @($value | Where-Object { $_ })
  if ($list.Count -eq 0) { return $null }
  if ($list.Count -eq 1) { return $list[0] }
  $reg = if ($cfg.ContainsKey('cloudRegistry') -and $cfg['cloudRegistry']) { $cfg['cloudRegistry'] } else { @{} }
  $known = @($list | Where-Object { $reg.ContainsKey("$_") })
  if ($known.Count) { $list = $known }
  if ($list.Count -eq 1) { return $list[0] }
  # 2026-12-15: drop candidates the cloud-down breaker has parked BEFORE choosing. Without this the hash can
  # land on the down workspace and Resolve-Placement then falls back to LOCAL - so a repo that HAS a live
  # fallback lane (cloudWorkspaces "<repo>": ["<own>", "codai"]) silently runs its gate on this laptop while
  # the healthy workspace sits idle. Get-CloudDown reads a LOCAL file, so this costs nothing.
  $up = @($list | Where-Object { -not (Get-CloudDown "$_") })
  if ($up.Count) { $list = $up }
  if ($list.Count -eq 1) { return $list[0] }
  $lane = $null
  if ($cmdLine -and $cmdLine -match '(?:^|\s)-Lane\s+([A-Za-z0-9._-]+)') { $lane = $Matches[1].ToLowerInvariant() }
  if ($lane -and $cfg.ContainsKey('cloudLaneWorkspaces') -and $cfg['cloudLaneWorkspaces']) {
    $pins = $cfg['cloudLaneWorkspaces']
    if ($pins.ContainsKey($repoName)) {
      $pin = $pins[$repoName]
      if ($pin -and $pin.ContainsKey($lane) -and $pin[$lane]) { return $pin[$lane] }
    }
  }
  # LOAD-AWARE pick (2026-12-17, cloud autoscaler): the autoscaler publishes per-node load at
  # ~/.codai/coord/autoscale/loadmap.json on every tick (5-min cadence + on every cloud submit). When
  # the map is fresh it wins over the hash: the least-loaded candidate takes the job, so a node that
  # just woke takes work instead of it queueing behind a saturated sibling. A stale/absent map, or a
  # candidate the map never measured, falls back to the exact previous behaviour - nothing depends on
  # the autoscaler being alive.
  try {
    $lmPath = Join-Path $Root 'autoscale\_map\loadmap.json'
    if (Test-Path -LiteralPath $lmPath) {
      $lm = Get-Content -LiteralPath $lmPath -Raw | ConvertFrom-Json
      $ageMin = if ($lm.updatedAt) { ((Now) - ([DateTime]$lm.updatedAt).ToUniversalTime()).TotalMinutes } else { [double]::MaxValue }
      $maxAge = if ($cfg.ContainsKey('cloudLoadMapMaxAgeMin')) { [double]$cfg['cloudLoadMapMaxAgeMin'] } else { 15.0 }
      if ($ageMin -le $maxAge) {
        $scored = @()
        foreach ($w in $list) {
          $e = $lm.ws.PSObject.Properties[$w]
          if (-not $e) { continue }
          $load = [int]$e.Value.depth
          if ($e.Value.busy) { $load++ }
          if ("$($e.Value.state)" -in 'SUSPENDED', 'TERMINATED') { $load += 2 }   # a wake costs ~75 s: prefer a live node
          $scored += [pscustomobject]@{ ws = $w; load = $load }
        }
        if ($scored.Count) { return @($scored | Sort-Object load, ws)[0].ws }
      }
    }
  } catch {}
  # Round-robin by session + lane. Stated as a hash rather than a counter because the two lanes
  # are separate processes: a shared counter would need a lock to be correct and a hash costs
  # nothing. Two lanes of one session differ because the lane name is in the key.
  $key = if ($lane) { "$Session|$lane" } else { "$Session" }
  $h = 0
  foreach ($ch in $key.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 1000003 }
  $list[$h % $list.Count]
}
function Resolve-Placement($repo, [string]$res, [string]$cmdLine) {
  $cfg = Get-Config
  # The default target when the caller says nothing. `cloudDefaultWhere` (2026-11-30) lets a machine prefer
  # cloud without touching every call site; absent -> 'local' = today's behaviour. A config default of
  # 'cloud' is NOT the same as an explicit `-Where cloud`: with no workspace for the repo it falls back to
  # local (below) instead of throwing, so an unmapped repo is never broken by the machine default.
  $explicit = [bool]($Where -or $env:AGENTQ_WHERE)
  $want = if ($Where) { $Where }
    elseif ($env:AGENTQ_WHERE) { $env:AGENTQ_WHERE.ToLowerInvariant() }
    else {
      $def = if ($cfg.ContainsKey('cloudDefaultWhere') -and $cfg['cloudDefaultWhere']) { "$($cfg['cloudDefaultWhere'])".ToLowerInvariant() } else { 'local' }
      if ($def -in 'local', 'cloud', 'auto') { $def } else { 'local' }
    }
  if ($want -notin 'local', 'cloud', 'auto') { throw "agentq: -Where must be local|cloud|auto (got '$want')" }
  $map = if ($cfg.ContainsKey('cloudWorkspaces') -and $cfg['cloudWorkspaces']) { $cfg['cloudWorkspaces'] } else { @{} }
  $ws = if ($Ws) { $Ws } elseif ($repo -and $map.ContainsKey($repo.Name)) { Resolve-WorkspaceForLane $cfg $repo.Name $map[$repo.Name] $cmdLine } else { $null }
  if ($want -eq 'local') { return @{ where = 'local'; ws = $ws; why = $(if ($Where) { '-Where local' } elseif ($env:AGENTQ_WHERE) { 'AGENTQ_WHERE=local' } else { 'default' }) } }
  if (-not $ws) {
    if ($want -eq 'cloud' -and $explicit) { throw "agentq: no cloud workspace for repo '$($repo.Name)' (config cloudWorkspaces or -Ws)" }
    return @{ where = 'local'; ws = $null; why = "auto: no workspace for $($repo.Name)" }
  }
  $down = Get-CloudDown $ws
  $strict = Test-CloudStrict $cfg
  # A down workspace whose work may not run here (an explicit -Where cloud, or cloudStrict) fails at once: no tool call,
  # no local run, and no bounce between cloud and local while the record lasts (coordinator ba444d3f, 2026-12-25).
  # Only a placement that WANTS cloud: `auto` may still choose local on its own merits below.
  if ($down -and $want -eq 'cloud' -and ($strict -or $explicit)) { return @{ where = 'refused'; ws = $ws; why = "cloud:$ws down until $($down.until) ($($down.reason))" } }
  if ($down -and -not $strict) { return @{ where = 'local'; ws = $ws; why = "cloud:$ws down until $($down.until) ($($down.reason))" } }
  # The pool is LINUX; a Windows-only command can never run there and the runner answers 64 in ~10 s
  # having executed nothing (measured 2026-12-01: a `cargo tauri build` of the Windows NSIS bundle was
  # sent to ws-codai and died with exit 64). Keep it local WITHOUT the round-trip. An EXPLICIT -Where
  # cloud / AGENTQ_WHERE=cloud still wins (the guard is skipped when $explicit): only the machine
  # default and `auto` are protected from a placement that cannot possibly work.
  if (-not $explicit -and $cmdLine -match '(?i)\b(tauri|msbuild|msiexec|makensis|signtool|nuget|wix)\b') {
    return @{ where = 'local'; ws = $ws; why = 'windows-only command stays local (the pool is Linux)' }
  }
  # Same rule for a command that NAMES this Windows machine: a drive-absolute path (`C:\Users\...\deploy-clean.ps1`,
  # `-Root 'E:\gh\...'`) or a .exe/.bat/.cmd. Root cause of the 2026-12-05 9.4 s `exit 64` tax: with
  # `cloudDefaultWhere: cloud` every codai run went to ws-codai, the Linux runner's pwsh answered "The argument
  # 'C:\Users\vladu\.copilot\hooks\deploy-clean.ps1' is not recognized as the name of a script file" -> 64,
  # and the run fell back locally after uploading the repo (63 such events in the journal, all deploy/run-build
  # wrappers). `(?<![A-Za-z0-9])` keeps `https://` and `scheme:/` out. Explicit cloud still wins.
  if (-not $explicit -and $cmdLine -match '(?<![A-Za-z0-9])[A-Za-z]:[\\/]|(?i)\.(exe|bat|cmd)(?![A-Za-z0-9])') {
    return @{ where = 'local'; ws = $ws; why = 'command names a Windows path/executable, stays local (the pool is Linux)' }
  }
  # And anything the pool already refused (exit 64) recently: the fallback records the command line, so the
  # next identical run skips the upload instead of paying the round-trip again. Only the machine default /
  # auto honour it; an explicit -Where cloud always tries (and so re-validates) the cloud.
  if (-not $explicit) {
    $ref = Get-CloudRefused $ws $repo $cmdLine
    if ($ref) { return @{ where = 'local'; ws = $ws; why = "cloud:$ws refused this command (exit $($ref.rc)) at $($ref.at), stays local until $($ref.until)" } }
  }
  if ($want -eq 'cloud') { return @{ where = 'cloud'; ws = $ws; why = '-Where cloud' } }
  # auto: which kinds/resources are cloud-eligible, from config (defaults = today's values)
  $kind = Get-CmdKind $cmdLine
  $kinds = if ($cfg.ContainsKey('cloudPreferKinds') -and $cfg['cloudPreferKinds']) { @($cfg['cloudPreferKinds'] | ForEach-Object { "$_" }) } else { @('typecheck', 'test', 'lint', 'build', 'next-build', 'gate-script') }
  $resList = if ($cfg.ContainsKey('cloudEligibleResources') -and $cfg['cloudEligibleResources']) { @($cfg['cloudEligibleResources'] | ForEach-Object { "$_" }) } else { @('build') }
  $resOk = @($resList | Where-Object { $res -like "${_}:*" }).Count -gt 0
  if (-not $resOk -or $kind -notin $kinds) { return @{ where = 'local'; ws = $ws; why = "auto: kind $kind / $res stays local" } }
  $live = @(Get-Live 'build:machine' | Where-Object { (P $_ 'held' $false) -and -not (P $_ 'yielded' $false) })
  if ($live.Count -ge (Get-Capacity 'build:machine')) { return @{ where = 'cloud'; ws = $ws; why = "auto: build:machine full ($($live.Count) held)" } }
  if (-not (Test-FreeRam (Get-MinFreeGB))) { return @{ where = 'cloud'; ws = $ws; why = 'auto: local RAM/commit below the gate' } }
  # The machine can be SATURATED without `build:machine` being full: admission holds a new gate back
  # when the start probe is over its limit (OQ-004), and a cloud-eligible run then waits for a LOCAL
  # slot it does not need. Measured 2026-11-25: a codai land pre-gate sat in `waiting - build:machine
  # [gate] machine saturated (start probe median 864.5 ms > 400 ms)` while its real work ran on
  # ws-codai. The shared record is READ (-NoSample), never sampled, so this costs no probe; and the
  # branch is reached only on the auto path (an explicit -Where local is honoured above).
  $ld = Get-AdmissionLoad -NoSample
  if ($ld.enabled -and $ld.saturated) { return @{ where = 'cloud'; ws = $ws; why = "auto: machine saturated (start probe median $($ld.median) ms > $($ld.thresholdMs) ms)" } }
  $minSec = if ($cfg.ContainsKey('cloudAutoMinSec')) { [double]$cfg['cloudAutoMinSec'] } else { 240.0 }
  $holds = @(Read-Journal 0 ((Now).AddDays(-7)) $repo.Name | Where-Object { (JProp $_ 'event') -in 'done', 'fail' -and $_.PSObject.Properties['holdSec'] -and (P $_ 'kind' '') -eq $kind } | ForEach-Object { [double]$_.holdSec } | Sort-Object)
  if ($holds.Count -ge 3) {
    $p50 = $holds[[math]::Floor($holds.Count / 2)]
    if ($p50 -ge $minSec) { return @{ where = 'cloud'; ws = $ws; why = "auto: local $kind p50 ${p50}s >= ${minSec}s" } }
    return @{ where = 'local'; ws = $ws; why = "auto: local $kind p50 ${p50}s < ${minSec}s, machine free" }
  }
  @{ where = 'local'; ws = $ws; why = 'auto: machine free, no history' }
}

# Cloud strictness (2026-11-30): when on, a cloud placement must NOT silently fall back to the local
# machine - a down/dead workspace or an unsubmitted job is an error, not a quiet local run. Env wins over
# config; absent everywhere = today's fallback behaviour.
function Test-CloudStrict($cfg) {
  if ($env:AGENTQ_CLOUD_STRICT -eq '1') { return $true }
  if ($null -eq $cfg) { $cfg = Get-Config }
  [bool]($cfg.ContainsKey('cloudStrict') -and $cfg['cloudStrict'])
}
# The one line a strict refusal prints (config `cloudStrictReason`): during the 2026-12-25 GCP billing outage, "GCP
# billing account closed - no cloud runs; do not run locally". '' when none is set.
function Get-CloudStrictReason($cfg) {
  if ($null -eq $cfg) { $cfg = Get-Config }
  if ($cfg.ContainsKey('cloudStrictReason') -and "$($cfg['cloudStrictReason'])".Trim()) { return "$($cfg['cloudStrictReason'])".Trim() }
  ''
}
# An EXPLICIT cloud placement (-Where cloud, or AGENTQ_WHERE=cloud when -Where is not given) never runs the work on this
# machine, whatever cloudStrict says (coordinator ba444d3f, 2026-12-25): b0b362b5's explicit -Where cloud ran LOCALLY
# while the workspace was marked down, and the cloud script's own `git commit -qm pre` landed in its slot. -Where auto
# and the config default (cloudDefaultWhere) keep the local fallback unless cloudStrict is on.
function Test-ExplicitCloud { ("$Where" -eq 'cloud') -or (-not $Where -and "$env:AGENTQ_WHERE".ToLowerInvariant() -eq 'cloud') }
# A cloud run that may not fall back: say why on stderr (with the configured reason) and journal it, once.
function Write-CloudFailClosed([string]$ws, [int]$rc, [bool]$explicit, [bool]$strict, [string]$what) {
  $why = if ($explicit) { 'an explicit -Where cloud never runs locally' } else { 'cloudStrict is on' }
  $reason = Get-CloudStrictReason $null
  [Console]::Error.WriteLine("agentq: cloud:$ws $what (exit $rc) - NOT run locally: $why$(if ($reason) { ". $reason" })")
  Write-Journal @{ event = 'cloud-failclosed'; resource = "cloud:$ws"; repo = $(if ($repo) { "$($repo.Name)" } else { '' }); ws = $ws; exit = $rc; explicit = $explicit; strict = $strict; reason = "$what$(if ($reason) { " - $reason" })"; purpose = $Purpose }
}

# cloud-down/<ws>.json is written by agentq-cloud when a run could not even be submitted (VM gone,
# auth, quota). Returns the record while it is unexpired, else $null (and removes a stale file).
function Get-CloudDown([string]$ws) {
  $f = Join-Path (Join-Path $Root 'cloud-down') "$ws.json"
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try {
    $d = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
    # pwsh 7 ConvertFrom-Json already turns ISO strings into DateTime; re-parsing its culture
    # string (ro-RO here) threw and silently disabled the breaker.
    $until = if ($d.until -is [datetime]) { $d.until } else { [DateTime]::Parse("$($d.until)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
    if ($until.ToUniversalTime() -gt (Now)) { return $d }
    Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue
  } catch {}
  $null
}

# cloud-refused/<key>.json: a negative cache of "the pool answered 64 (could not execute) to this exact
# command line for this repo + workspace". Written by Invoke-CloudRun's fallback, read by Resolve-Placement,
# expires after `cloudRefusedTtlHours` (config, default 12). Only 64 is cached: 4 (not submitted) is the
# cloud-down breaker's job, and a real verdict about the work is never a refusal.
function Get-CloudRefusedFile([string]$ws, $repo, [string]$cmdLine) {
  $rn = if ($repo) { "$($repo.Name)" } else { '' }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$ws|$rn|$cmdLine"))[0..11] | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
  Join-Path (Join-Path $Root 'cloud-refused') "$h.json"
}
function Get-CloudRefused([string]$ws, $repo, [string]$cmdLine) {
  $f = Get-CloudRefusedFile $ws $repo $cmdLine
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try {
    $d = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String
    if ((ParseUtc $d.until) -gt (Now)) { return $d }
    Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue
  } catch {}
  $null
}
function Set-CloudRefused([string]$ws, $repo, [string]$cmdLine, [int]$rc) {
  try {
    $cfg = Get-Config
    $ttl = if ($cfg.ContainsKey('cloudRefusedTtlHours')) { [double]$cfg['cloudRefusedTtlHours'] } else { 12.0 }
    if ($ttl -le 0) { return }
    $f = Get-CloudRefusedFile $ws $repo $cmdLine
    $d = Split-Path -Parent $f; if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force $d | Out-Null }
    $now = Now
    $rec = [ordered]@{ ws = $ws; repo = $(if ($repo) { "$($repo.Name)" } else { '' }); rc = $rc; at = (Iso $now); until = (Iso $now.AddHours($ttl)); cmd = $cmdLine }
    [IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress))
  } catch {}
}

function Invoke-CloudRun($repo, [string[]]$cmdArgs, $placement) {
  $tool = if ($env:AGENTQ_CLOUD_TOOL) { $env:AGENTQ_CLOUD_TOOL } else { Join-Path $PSScriptRoot 'agentq-cloud.ps1' }
  if (-not (Test-Path $tool)) { throw "agentq: $tool missing (install agentq cloud)" }
  $a = @('-Ws', $placement.ws, '-Purpose', $Purpose, '-Repo', $repo.Top, '-Lane', $(if ($Lane) { $Lane } else { 'gate' }))
  if ($TimeoutGiven) { $a += @('-TimeoutMin', "$TimeoutMin") }
  $all = @($a) + @('--') + @($cmdArgs)
  & $tool @all
  $rc = $LASTEXITCODE
  # 4 = nothing was submitted; 64 = the runner COULD NOT execute the work at all (EX_USAGE - e.g. a
  # Windows-only build handed to the Linux pool answered 64 in ~10 s having built nothing, 2026-12-01).
  # 65 = the lane could not attest the submitted work (spec v2: the runner refused a checkout that was not
  # the submitted sha/delta/tree, or agentq-cloud rejected a result that was not this submission's).
  # None is a verdict about the WORK, so run it here instead of failing the caller's hook/commit.
  # 64 is the same family the land already treats as INFRA (agentq-v2 `$infraCodes[64]`, and 65 beside it).
  # Only 64 is remembered (Set-CloudRefused): it is about the COMMAND; a 65 is about that one submission.
  if ($rc -in 4, 64, 65) {
    $explicitCloud = Test-ExplicitCloud
    $strictCloud = Test-CloudStrict $null
    if (-not $strictCloud -and -not $explicitCloud) {
      [Console]::Error.WriteLine("agentq: cloud:$($placement.ws) did not run the work (exit $rc), running locally")
      if ($rc -eq 64) { Set-CloudRefused "$($placement.ws)" $repo ($cmdArgs -join ' ') $rc }
      Write-Journal @{ event = 'placement'; resource = 'cloud-fallback'; repo = $(if ($repo) { $repo.Name } else { '' }); where = 'local'; ws = "$($placement.ws)"; reason = "cloud did not run the work (exit $rc), fell back to local"; purpose = $Purpose }
      return
    }
    # 64 is about the COMMAND (the pool cannot execute it): remembered for the default placement either way.
    if ($rc -eq 64) { Set-CloudRefused "$($placement.ws)" $repo ($cmdArgs -join ' ') $rc }
    Write-CloudFailClosed "$($placement.ws)" $rc $explicitCloud $strictCloud 'did not run the work'
  }
  exit $rc
}

function Invoke-Run {
  $repo = Get-RepoInfo $Repo
  Assert-ExpectedRepo $repo
  # B1 (2026-12-24): a command run in a slot writes to it - only its lease holder may run one (Assert-SlotWriter).
  if ($repo) { Assert-SlotWriter $repo.Top 'run' }
  if (-not $Resource) { throw 'agentq run: -Resource build|install|commit|deploy:<target>|<literal> is required' }
  if (-not $Purpose) { throw 'agentq run: -Purpose "<why>" is required (other agents read it)' }
  # only agentq's own separator is consumed (line ~94); a later '--' belongs to the command (turbo/pnpm/vitest)
  $cmdArgs = @($Rest)
  if (-not $cmdArgs) { throw 'agentq run: nothing to run (agentq run -Resource build -Purpose x -- <command>)' }
  $cmdLine = ($cmdArgs -join ' ')
  $resList = @(Expand-Resources $Resource $repo)
  foreach ($r in $resList) { Assert-NotMarked $r }
  $pl = Resolve-Placement $repo $resList[0] $cmdLine
  # Additive (2026-11-26): expose the RESOLVED placement to the child, so a wrapper that must not
  # mistake a cloud wait for a local wedge (run-build.ps1's wedge watch) reads the engine's decision
  # instead of re-deriving it. local for every ordinary run; cloud only when cloud was chosen.
  $env:AGENTQ_PLACEMENT = "$($pl.where)"
  if ($Where -or $env:AGENTQ_WHERE) { Write-Journal @{ event = 'placement'; resource = $resList[0]; repo = $(if ($repo) { $repo.Name } else { '' }); where = $pl.where; ws = "$($pl.ws)"; reason = $pl.why; purpose = $Purpose; cmd = $cmdLine } }
  if ($pl.where -eq 'cloud') { [Console]::Error.WriteLine("agentq: placement cloud:$($pl.ws) ($($pl.why))"); Invoke-CloudRun $repo $cmdArgs $pl }
  if ($pl.where -eq 'refused') { Write-CloudFailClosed "$($pl.ws)" 4 (Test-ExplicitCloud) (Test-CloudStrict $null) "is down ($($pl.why)), nothing submitted"; exit 4 }
  $tickets = @()
  $started = Now
  try {
    # v3 (DC-013): all tickets exist from the start but NONE is held until every one is
    # admissible; the grant is atomic (Wait-All). Held is an explicit flag, so the 2026-09-30
    # phantom-hold (position = hold) cannot recur.
    $gates = @{}
    foreach ($r in $resList) {
      $t = New-Ticket $r $Purpose $cmdLine ($repo.Top)
      $tickets += $t   # before waiting, so the finally below removes it on Ctrl+C or an exception
      Write-Journal @{ event = 'queued'; resource = $r; ticket = $t.id; purpose = $Purpose; cmd = $cmdLine; repo = $repo.Name; lane = $t.lane }
      $gates[$t.id] = if ($t.resource -eq 'build:machine' -and (Get-MinFreeGB) -gt 0) { { Test-FreeRam (Get-MinFreeGB) } } else { $null }
    }
    # B4 (2026-12-24): AGENTQ_GATE_FOR / AGENTQ_GATE_CLASS are ONE-HOP: a land holder sets them for the
    # `agentq run` of its in-lock gate, its tickets have recorded them (New-Ticket), and the COMMAND must not
    # inherit them - the gate's own suites and nested runs are not the land's gate tickets.
    Remove-Item Env:\AGENTQ_GATE_FOR, Env:\AGENTQ_GATE_CLASS -ErrorAction SilentlyContinue
    if ($NoWait) {
      if ($resList -contains 'build:machine' -or $resList -contains 'gate:machine') { $null = Get-AdmissionLoad }
      foreach ($t in $tickets) {
        if ("$($t.resource)" -notlike 'verify:*') { continue }
        $cgc = (Get-CloudGateConfigs)["$($t.resource)".Substring(7)]
        if ($cgc -and (Test-CloudGateFor $t $cgc)) { try { Update-CloudLive $cgc.repo } catch { } }
      }
      $busy = @($tickets | Where-Object { -not (Test-Admissible $_ $gates[$_.id]).ok })
      if ($busy) {
        $h = @(Get-Live $busy[0].resource)[0]
        foreach ($t in $tickets) { Remove-Ticket $t 'busy (-NoWait)' 'giveup' }
        [Console]::Error.WriteLine("agentq: $($busy[0].resource) is busy: $($h.session) '$($h.purpose)' since $($h.created)")
        [Console]::Error.WriteLine("  next: agentq eval -Resource '$($busy[0].resource)' -Purpose '<what you want to do>' says whether the holder can be preempted, and the exact command; agentq status lists every holder.")
        [Console]::Error.WriteLine("        Or drop -NoWait: the run queues and starts the moment the holder releases (agentq help run).")
        exit 3
      }
      foreach ($t in $tickets) { Update-Ticket $t @{ held = $true; acquired = (Iso (Now)) } }
      $script:WaitSec = 0
    } else { Wait-All $tickets $gates $TimeoutMin }
    $acquiredAt = Now
    $held = ($resList -join ',')
    Write-Journal @{ event = 'start'; resource = $held; tickets = @($tickets | ForEach-Object id); purpose = $Purpose; cmd = $cmdLine; repo = $repo.Name; lane = $tickets[0].lane; waitSec = $script:WaitSec }
    Send-Signal 'agentq-start' "$held — $Purpose"
    $env:AGENTQ_HELD = (@($env:AGENTQ_HELD, $held) | Where-Object { $_ }) -join ','
    $env:AGENTQ_PURPOSE = $Purpose
    $env:AGENTQ_SESSION = $Session
    $env:AGENTQ_LANE = "$($tickets[0].lane)"
    # run-build writes <ticket>.wedged beside these when its build log stops growing (WEDGED in status).
    $env:AGENTQ_TICKET_FILES = (@($env:AGENTQ_TICKET_FILES) + @($tickets | ForEach-Object file) | Where-Object { $_ }) -join ';'

    # Heartbeat: a background job touches every ticket's .hb file every 20 s.
    # Idle watchdog (DC-012): every 60 s it sums the CPU time of this run's process tree. A tree
    # that burned < idleCpuSec over idleYieldMin minutes is doing nothing locally (waiting on a
    # cloud VM, network, a hung child): its build:machine ticket YIELDS (does not count against
    # the machine cap) until CPU comes back. The repo ticket stays held (correctness).
    $hbFiles = @($tickets | ForEach-Object { "$($_.file).hb" })
    $machineFile = @($tickets | Where-Object resource -eq 'build:machine' | ForEach-Object file) | Select-Object -First 1
    $cfg = Get-Config
    # pwsh 7.6 #28299: Stop-Job stops a ThreadJob on a new thread, and when that stop meets a pipeline being disposed
    # (this beat's own Get-Process sweep) the process dies with an unhandled ObjectDisposedException after the
    # command's work. The beat waits on this event instead of sleeping and ends by itself (Stop-HeartbeatJob).
    $runHbStop = [Threading.ManualResetEventSlim]::new($false)
    $hb = Start-ThreadJob -ArgumentList $hbFiles, $machineFile, $PID, ([int]$cfg.idleYieldMin), ([double]$cfg.idleCpuSec), $Journal, $Session, $runHbStop -ScriptBlock {
      param($files, $mfile, $rootPid, $yieldMin, $cpuSec, $journal, $session, $stop)
      $samples = [Collections.Generic.List[object]]::new(); $tick = 0; $yielded = $false
      function TreeCpu([int]$root) {
        # Get-Process + .Parent, NOT Get-CimInstance Win32_Process: each WMI enumeration cost
        # WmiPrvSE ~6.7 s of CPU with ~1200 processes (measured elevated 2026-10-19), and every
        # agentq run holder did one per minute -> ~1 core of WmiPrvSE with 10 holders. This
        # path takes ~0.25 s in-process and touches no WMI provider.
        $kids = @{}
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
          $k = try { [int]$p.Parent.Id } catch { -1 }
          if ($k -le 0) { continue }
          if (-not $kids[$k]) { $kids[$k] = [Collections.Generic.List[object]]::new() }; $kids[$k].Add($p)
        }
        $sum = 0.0; $stack = [Collections.Generic.Stack[int]]::new(); $stack.Push($root); $seen = @{}
        while ($stack.Count) { $id = $stack.Pop(); if ($seen[$id]) { continue }; $seen[$id] = 1
          foreach ($c in @($kids[$id])) { if ($c) { $cpu = try { $c.TotalProcessorTime.TotalSeconds } catch { 0 }; $sum += [double]$cpu; $stack.Push([int]$c.Id) } } }
        $sum
      }
      function SetFlag([string]$f, [bool]$v) {
        try { $raw = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable; $raw['yielded'] = $v; $raw['yieldAt'] = [DateTime]::UtcNow.ToString('o')
          [IO.File]::WriteAllText("$f.tmp", ($raw | ConvertTo-Json -Depth 4)); [IO.File]::Move("$f.tmp", $f, $true) } catch {}
      }
        # A thread job runs in a FRESH session state: the parent's Append-JournalLine is not visible
        # here (CommandNotFoundException, swallowed by the catch below), so the watchdog flipped the
        # flag but journaled nothing. Same retry contract, defined locally (2026-11-25: suite check
        # 'idle-yield journaled' failed while 'idle watchdog marks sleeping holder yielded' passed).
        function Append-Line([string]$path, [string]$line) {
          $enc = [Text.UTF8Encoding]::new($false)
          for ($i = 1; $i -le 25; $i++) {
            try { [IO.File]::AppendAllText($path, $line, $enc); return $true } catch { Start-Sleep -Milliseconds ([Math]::Min(25 * $i, 200)) }
          }
          $false
        }
      while (-not ($stop -and $stop.IsSet)) {
        foreach ($f in $files) { try { [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow) } catch {} }
        if ($mfile -and $yieldMin -gt 0 -and ($tick % 3) -eq 0 -and -not ($stop -and $stop.IsSet)) {
          try {
            $samples.Add(@{ t = [DateTime]::UtcNow; cpu = (TreeCpu $rootPid) })
            # Drop the oldest only while the NEXT one still covers the whole window.
            while ($samples.Count -gt 2 -and ([DateTime]::UtcNow - $samples[1].t).TotalMinutes -ge $yieldMin) { $samples.RemoveAt(0) }
            $span = ([DateTime]::UtcNow - $samples[0].t).TotalMinutes
            $burn = $samples[$samples.Count - 1].cpu - $samples[0].cpu
            $idle = ($span -ge ($yieldMin - 0.5)) -and ($burn -lt $cpuSec)
            $busyAgain = $yielded -and $samples.Count -ge 2 -and (($samples[$samples.Count - 1].cpu - $samples[$samples.Count - 2].cpu) -ge $cpuSec)
            if ($idle -and -not $yielded) { $yielded = $true; SetFlag $mfile $true
              [void](Append-Line $journal ((@{ ts = [DateTime]::UtcNow.ToString('o'); event = 'idle-yield'; resource = 'build:machine'; session = $session; reason = "cpu $([math]::Round($burn,1))s in $([math]::Round($span,1)) min" } | ConvertTo-Json -Compress) + "`n")) }
            elseif ($busyAgain) { $yielded = $false; SetFlag $mfile $false
              [void](Append-Line $journal ((@{ ts = [DateTime]::UtcNow.ToString('o'); event = 'idle-resume'; resource = 'build:machine'; session = $session } | ConvertTo-Json -Compress) + "`n")) }
          } catch {}
        }
        $tick++
        if ($stop) { if ($stop.Wait(20000)) { break } } else { Start-Sleep -Seconds 20 }
      }
    }
    # ADR 0003 W2-4: this process (and every child it starts) runs in a job object: leftover children die
    # with the holder (kill-on-close) and CPU is shared by lane weight when the machine is saturated.
    # Best effort: any failure runs the command exactly as before. AGENTQ_NO_JOBOBJ=1 disables it.
    $jobInfo = $null
    if ($env:AGENTQ_NO_JOBOBJ -ne '1' -and $IsWindows) {
      $libJ = Join-Path $PSScriptRoot 'agentq-jobobject-lib.ps1'
      if (Test-Path -LiteralPath $libJ) {
        . $libJ
        $wByLane = @{ interactive = 9; quick = 8; gate = 7; heavy = 4; batch = 2 }
        $lw = "$($tickets[0].lane)"; $wt = if ($wByLane.ContainsKey($lw)) { $wByLane[$lw] } else { 5 }
        # 'land pregate' is the SAME gate, only run before the ticket - it must not be starved either
        # (2026-11-25: a pre-gate at BelowNormal lost the box to sibling gates and was reaped as dead).
        if ($held -like 'land:*' -or $Purpose -match '^land (pre)?gate') { $wt = 9 }
        $jobInfo = Enter-AgentqJob $wt
        if ($jobInfo.error) { Write-Journal @{ event = 'jobobj-failed'; resource = $held; reason = $jobInfo.error; repo = $repo.Name } }
        else { $jobInfo.weight = $wt }
      }
    }
    # Job-object weight only arbitrates BETWEEN jobs; VS Code, its terminals and the agents' shells are in
    # no job, so a saturating build still starved them (terminals 2-7 s, up to tens of s to start, 32/32
    # cores busy, 2026-10-19). A priority class does compete with them, and children inherit it.
    # interactive/land stay Normal; quick/gate/heavy BelowNormal; batch Idle. AGENTQ_RUN_PRIORITY overrides.
    $pcByLane = @{ interactive = 'Normal'; quick = 'BelowNormal'; gate = 'BelowNormal'; heavy = 'BelowNormal'; batch = 'Idle' }
    # 'land pregate' matches with 'land gate' on purpose: the owner's rule is the land gate runs Normal
    # while ordinary builds stay BelowNormal, and the pre-gate IS the land gate.
    $pc = if ($env:AGENTQ_RUN_PRIORITY) { $env:AGENTQ_RUN_PRIORITY } elseif ($held -like 'land:*' -or $Purpose -match '^land (pre)?gate') { 'Normal' } elseif ($pcByLane.ContainsKey("$($tickets[0].lane)")) { $pcByLane["$($tickets[0].lane)"] } else { 'BelowNormal' }
    try { (Get-Process -Id $PID).PriorityClass = [Diagnostics.ProcessPriorityClass]$pc; if ($jobInfo) { $jobInfo.priority = $pc } } catch {}
    try {
      $exe = $cmdArgs[0]; $argv = @($cmdArgs | Select-Object -Skip 1)
      # Run at the repo root, like Invoke-Commit does. Prepare-Slot launches the slot-prep install as
      # `agentq run -Repo <slot> -- pnpm install` from the CALLER's directory, so without this the
      # install filled the caller's tree, returned 0, and the prep recorded ready=true for a slot that
      # still had no node_modules (2026-11-21, reported as "the next brand-new slot starts hollow").
      # Only when the current directory is OUTSIDE the repo, so an ordinary in-repo invocation keeps
      # its own (possibly nested) cwd exactly as before.
      $pushed = $false
      if ($repo -and $repo.Top) {
        $here = (Get-Location).ProviderPath
        $top = "$($repo.Top)".TrimEnd('\')
        $inside = $here.Equals($top, [StringComparison]::OrdinalIgnoreCase) -or $here.StartsWith($top + '\', [StringComparison]::OrdinalIgnoreCase)
        if (-not $inside) { Push-Location $repo.Top; $pushed = $true }
      }
      try { & $exe @argv } finally { if ($pushed) { Pop-Location } }
      $code = if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } elseif ($?) { 0 } else { 1 }
    } finally { Stop-HeartbeatJob $hb $runHbStop }
    $jstat = if ($jobInfo -and $jobInfo.job -ne [IntPtr]::Zero) { Get-AgentqJobStats $jobInfo.job } else { $null }
    $dur = [math]::Round(((Now) - $started).TotalSeconds)
    $holdSec = [math]::Round(((Now) - $acquiredAt).TotalSeconds)
    $je = @{ event = $(if ($code -eq 0) { 'done' } else { 'fail' }); resource = $held; exit = $code; durSec = $dur; holdSec = $holdSec; waitSec = $script:WaitSec; lane = $tickets[0].lane; kind = (Get-CmdKind $cmdLine); purpose = $Purpose; cmd = $cmdLine; repo = $repo.Name }
    if ($jstat) { $je.cpuSec = $jstat.cpuSec; $je.peakMB = $jstat.peakMB; $je.procs = $jstat.procs; $je.cpuWeight = $jobInfo.weight }
    if ($pc) { $je.priority = $pc }
    Write-Journal $je
    if ($code -ne 0) { Send-Signal 'agentq-fail' "$held failed ($code) — $Purpose" }
    exit $code
  } finally {
    # perf (agentq-perf.ps1): every `run` lane ends here - build / install / deploy, local and -Where
    # cloud. `$code` is read GUARDED on purpose: it is assigned inside the try, so an exception thrown
    # before the command ran leaves it unset, and a bare read under StrictMode 3 would throw from inside
    # a finally - the one failure mode a recorder must never cause. Unset = the -999 sentinel, and the
    # outcome is then `ended`, not `fail`: a run that was interrupted is not a command that failed.
    # (Locals are prefixed `pf`, never `script:Perf*`: in a script file a TOP-LEVEL `$x` IS `$script:x`,
    # and that aliasing silently wiped flags on 2026-11-22.)
    $pfExit = $script:PerfNoExit
    if (Get-Variable -Name code -Scope Local -ErrorAction SilentlyContinue) { try { $pfExit = [int]$code } catch { $pfExit = $script:PerfNoExit } }
    $pfOc = if ($pfExit -eq 0) { 'ok' } elseif ($pfExit -eq $script:PerfNoExit) { 'ended' } else { 'fail' }
    foreach ($t in $tickets) {
      Complete-TicketRun $t $pfOc $pfExit
      Remove-Item -LiteralPath $t.file, "$($t.file).hb", "$($t.file).wedged" -Force -ErrorAction SilentlyContinue
    }
  }
}

# F2-agentq (2026-12-25, coordinator ba444d3f; ADR 0024). A repo's pre-commit may DEFER a step it cannot run in this
# process (os error 448) to the land gate, which re-runs it on the exact tree; the hook appends one JSON line per
# deferral ({at, step, reason, indexTree, files}) to `git rev-parse --git-path agentq-hook-deferrals.jsonl`. The commit
# reads only the bytes past the length it noted just before `git commit`, so a line from an earlier, refused attempt is
# never attributed to it. Returns $null when this commit deferred nothing.
function Get-HookDeferralFile {
  $rel = "$(& git rev-parse --git-path agentq-hook-deferrals.jsonl 2>$null)".Trim()
  if (-not $rel) { return '' }
  if ([IO.Path]::IsPathRooted($rel)) { return $rel }
  Join-Path (Get-Location).Path $rel
}
function Read-HookDeferrals([string]$file, [long]$from) {
  if (-not $file -or -not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
  $len = (Get-Item -LiteralPath $file).Length
  if ($len -lt $from) { $from = 0 }   # rewritten since the commit started: everything in it is this commit's
  if ($len -eq $from) { return $null }
  $fs = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try {
    $null = $fs.Seek($from, [IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ($len - $from)
    $n = $fs.Read($buf, 0, $buf.Length)
  } finally { $fs.Dispose() }
  $steps = [Collections.Generic.List[string]]::new(); $files = [Collections.Generic.List[string]]::new(); $trees = [Collections.Generic.List[string]]::new()
  foreach ($l in ([Text.Encoding]::UTF8.GetString($buf, 0, $n) -split "`r?`n")) {
    if (-not $l.Trim()) { continue }
    try { $d = $l | ConvertFrom-Json -DateKind String } catch { continue }
    $s = "$($d.step)".Trim(); if (-not $s) { continue }
    if (-not $steps.Contains($s)) { $steps.Add($s) }
    foreach ($f in @($d.files)) { if ("$f" -and -not $files.Contains("$f")) { $files.Add("$f") } }
    if ("$($d.indexTree)" -and -not $trees.Contains("$($d.indexTree)")) { $trees.Add("$($d.indexTree)") }
  }
  if (-not $steps.Count) { return $null }
  [pscustomobject]@{ steps = @($steps); files = @($files); trees = @($trees) }
}

function Invoke-Commit {
  $repo = Get-RepoInfo $Repo
  Assert-ExpectedRepo $repo
  if (-not $repo) { throw 'agentq commit: not in a git repo' }
  # B1 (2026-12-24): a commit into a slot is a write - only its lease holder may make it (Assert-SlotWriter).
  Assert-SlotWriter $repo.Top 'commit'
  if (-not $Purpose) { throw 'agentq commit: -Purpose is required' }
  if (-not $Message) { throw 'agentq commit: -Message is required' }
  $plist = @($Paths | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if (-not $plist) { throw 'agentq commit: -Paths a,b,c is required (explicit paths only — never the whole index)' }
  $outside = @($plist | Where-Object { [IO.Path]::IsPathRooted($_) -and -not ([IO.Path]::GetFullPath($_).ToLowerInvariant().StartsWith($repo.Top.ToLowerInvariant() + [IO.Path]::DirectorySeparatorChar)) })
  if ($outside) { [Console]::Error.WriteLine("agentq: REFUSED - paths outside $($repo.Top): $($outside -join ', ')"); exit 3 }
  Assert-SharedCloneWriteAllowed $repo 'commit'
  $res = "commit:$($repo.Name)"
  Assert-NotMarked $res
  $t = New-Ticket $res $Purpose "commit $($plist -join ' ')" $repo.Top
  Write-Journal @{ event = 'queued'; resource = $res; ticket = $t.id; purpose = $Purpose; paths = $plist; repo = $repo.Name }
  $script:CommitDone = $false
  $tPush = $null
  try {
    Wait-Turn $t $TimeoutMin $null
    $env:AGENTQ_HELD = (@($env:AGENTQ_HELD, $res) | Where-Object { $_ }) -join ','
    $env:AGENTQ_PURPOSE = $Purpose; $env:AGENTQ_SESSION = $Session
    Push-Location $repo.Top
    try {
      # A worktree installed with `pnpm install --ignore-scripts` has core.hooksPath=.husky/_ but no
      # .husky/_/pre-commit: git then runs NO hook, silently (brivio 2026-09-29, three times). Refuse
      # instead of committing ungated; the fix is one command.
      $hp = (& git config --get core.hooksPath 2>$null)
      if ($hp -and -not $env:SKIP_HOOKS -and -not $env:FAST_COMMIT) {
        $hookDir = if ([IO.Path]::IsPathRooted($hp)) { $hp } else { Join-Path $repo.Top $hp }
        $hpParent = Split-Path $hp -Parent
        # Single-segment hooksPath (e.g. '.githooks'): parent is '' and Join-Path would throw.
        $declared = if ($hpParent) { Join-Path $repo.Top (Join-Path $hpParent 'pre-commit') } else { Join-Path $repo.Top 'pre-commit' }
        if ((Test-Path -LiteralPath $declared) -and -not (Test-Path -LiteralPath (Join-Path $hookDir 'pre-commit'))) {
          throw "agentq commit: core.hooksPath='$hp' has no pre-commit (hooks would be skipped silently). Run 'pnpm exec husky' in $($repo.Top) first."
        }
      }
      # CHANGE 1 (2026-11-29): the WORKING TREE can differ from HEAD on a path nobody in THIS session
      # edited - a SIBLING's uncommitted hunk then rides into the commit and reads as the caller's.
      # Measured: `agentq commit -Paths ps/bin/agentq.ps1` carried a sibling's dot-source of an untracked
      # file into the commit, and that hunk killed a fresh clone. The information is here BEFORE staging.
      # ONE `git diff --numstat` for every path (never one spawn per path); this is a WARNING, never a
      # refusal and never a prompt. `who-owns-file.ps1` answers "who owns it" only through a sqlite3 spawn
      # over every session-store.db, so the diffstat is reported WITHOUT naming the owner (2026-11-29).
      $numstat = @(& git diff --numstat -- @plist 2>$null)
      $topSlash = ($repo.Top -replace '\\', '/')
      foreach ($p in $plist) {
        $pn = if ([IO.Path]::IsPathRooted($p)) { ([IO.Path]::GetFullPath($p) -replace '\\', '/') } else { ($p -replace '\\', '/') }
        if ($pn.StartsWith("$topSlash/", [StringComparison]::OrdinalIgnoreCase)) { $pn = $pn.Substring($topSlash.Length + 1) }
        $pn = ($pn -replace '^/+', '').TrimEnd('/')
        $addCnt = 0; $delCnt = 0; $binSeen = $false; $rows = 0
        foreach ($line in $numstat) {
          $f = "$line" -split "`t"
          if ($f.Count -lt 3) { continue }
          if ($f[2] -eq $pn -or $f[2].StartsWith("$pn/")) {
            $rows++
            if ($f[0] -eq '-') { $binSeen = $true } else { $addCnt += [int]$f[0]; $delCnt += [int]$f[1] }
          }
        }
        if (-not $rows) { continue }
        $sz = if ($binSeen -and -not ($addCnt -or $delCnt)) { 'binary' } else { "+$addCnt/-$delCnt" }
        [Console]::Error.WriteLine("agentq: WARNING -Paths $p carries UNCOMMITTED changes ($sz) that will ride into this commit even if a sibling made them")
      }
      # CHANGE 2 (2026-11-29): validate the repo's tracker REGISTRY before the commit object exists,
      # so a registry that stopped conforming cannot enter history.
      # WHY HERE and not in each repo's pre-commit hook: codai's and brivio's LAND gates submit to the
      # Linux devcloud pool, where this machine's agentq checkout does not exist - a per-repo hook can
      # only ever SKIP there. agentq's commit path runs on the machine that OWNS the tool and the
      # schema, and it covers every repo at once for one ~0.1 s node run.
      # Guarded twice, and it is never the reason an UNRELATED commit fails: a repo with no
      # `.agentq/trackers.json` is skipped in silence, and a missing tool or node is a printed SKIP.
      $registry = Join-Path $repo.Top '.agentq\trackers.json'
      if (Test-Path -LiteralPath $registry) {
        $trackerTool = Join-Path $PSScriptRoot 'validate-registry.mjs'
        if (-not (Test-Path -LiteralPath $trackerTool)) { $trackerTool = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'tools\validate-registry.mjs' }
        if (-not (Test-Path -LiteralPath $trackerTool)) {
          [Console]::Error.WriteLine("agentq: SKIP registry validation - '$trackerTool' not found (a checkout keeps it in tools\); the commit proceeds untouched")
        } elseif (-not (Get-Command node -ErrorAction SilentlyContinue)) {
          [Console]::Error.WriteLine('agentq: SKIP registry validation - node is not on PATH; the commit proceeds untouched')
        } else {
          $vr = @(& node $trackerTool --root $repo.Top 2>&1)
          if ($LASTEXITCODE -ne 0) {
            foreach ($l in $vr) { [Console]::Error.WriteLine("  $l") }
            throw "agentq commit: REFUSED - .agentq/trackers.json does not match spec/tracker.schema.json (validate-registry exit $LASTEXITCODE). Fix the registry, or set SKIP_HOOKS=1 to bypass deliberately."
          }
        }
      }
      # Stage and commit in ONE critical section, pathspec-limited: a commit without a
      # pathspec takes EVERYTHING staged, including other agents' files (7cc672f7).
      # Deleted paths cannot be `git add`-ed ("pathspec did not match", 2026-09-28):
      # stage those with `git rm --cached`, still limited to @plist.
      # X-03 (2026-10-05): remember what was staged BEFORE we touch the index, so a rejected
      # commit can unstage exactly the paths we added (a later amend swallowed them, 2026-10-02).
      $preStaged = @(& git diff --cached --name-only -- @plist)
      $gone = @($plist | Where-Object { -not (Test-Path -LiteralPath $_) })
      $live = @($plist | Where-Object { Test-Path -LiteralPath $_ })
      if ($live.Count) { & git add -- @live; if ($LASTEXITCODE) { throw "git add failed ($LASTEXITCODE)" } }
      if ($gone.Count) { & git rm -q --cached --ignore-unmatch -- @gone; if ($LASTEXITCODE) { throw "git rm failed ($LASTEXITCODE)" } }
      $msg = "$Message`n`nAgent-Session: $Session`nAgent-Purpose: $Purpose"
      $tmp = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($tmp, $msg, [Text.UTF8Encoding]::new($false))
      $defFile = Get-HookDeferralFile
      $defFrom = if ($defFile -and (Test-Path -LiteralPath $defFile -PathType Leaf)) { (Get-Item -LiteralPath $defFile).Length } else { 0 }
      & git commit -q -F $tmp -- @plist
      $cc = $LASTEXITCODE; Remove-Item $tmp -Force
      if ($cc) {
        $ours = @(& git diff --cached --name-only -- @plist | Where-Object { $preStaged -notcontains $_ })
        if ($ours.Count) { & git reset -q -- @ours 2>$null }
        throw "git commit failed ($cc) — nothing committed; unstaged $($ours.Count) path(s) agentq had staged"
      }
      $sha = (& git rev-parse --short HEAD).Trim()
      $script:CommitDone = $true
      $files = @(& git show --name-only --format= HEAD)
      $foreign = @($files | Where-Object { $f = $_; -not ($plist | Where-Object { $f -like "$($_ -replace '\\','/')*" }) })
      Write-Journal @{ event = 'commit'; resource = $res; sha = $sha; purpose = $Purpose; message = $Message; paths = $files; foreign = $foreign; repo = $repo.Name }
      if ($foreign) { [Console]::Error.WriteLine("agentq: WARNING commit $sha also contains files outside -Paths: $($foreign -join ', ')") }
      Write-Output "committed $sha ($($files.Count) files)"
      $def = Read-HookDeferrals $defFile $defFrom
      if ($def) {
        $tree = "$(& git rev-parse 'HEAD^{tree}')".Trim()
        Write-Journal @{ event = 'commit-hook-deferred'; resource = $res; sha = $sha; tree = $tree; steps = $def.steps; files = $def.files; indexTrees = $def.trees; treeMatch = ($def.trees -contains $tree); purpose = $Purpose; repo = $repo.Name }
        Write-Output "agentq: commit $sha - the pre-commit DEFERRED $($def.steps -join ', ') to the land gate (could not run in this process); journalled as commit-hook-deferred"
      }
    } finally { Pop-Location }
    # ---- push phase (ADR 0014 D1) ----------------------------------------------------------------
    # The index lock ENDS here. Holding `commit:<repo>` across the pre-push gates (husky lint/typecheck,
    # minutes) queued every other agent's `git add` behind it - commit:codai was held 9.2 h over 7 days,
    # and an agent that only wants to commit waited for the length of someone else's gates. A push has its
    # own ticket (push:<repo>, capacity 2) because it contends on the remote ref only, and the retry loop
    # below already DEFERS when an incoming change overlaps another agent's uncommitted edits.
    Drop-Ticket $t
    # A repository with no 'origin' (frontiers-index and most of the research repos have none) can only fail
    # the push, and the failure looked exactly like a refused gate while the commit HAD landed. Detect it
    # first, say so, and leave the commit local (2026-11-25).
    $hasOrigin = $false
    Push-Location $repo.Top
    try { $hasOrigin = (@(& git remote) -contains 'origin') } finally { Pop-Location }
    if (-not $NoPush -and -not $hasOrigin) {
      [Console]::Error.WriteLine("agentq: no 'origin' remote in $($repo.Top) - commit $sha stays LOCAL (nothing pushed)")
    }
    if (-not $NoPush -and $hasOrigin) {
      $resPush = "push:$($repo.Name)"
      Assert-NotMarked $resPush
      $tPush = New-Ticket $resPush $Purpose "push $($repo.Name)" $repo.Top
      Write-Journal @{ event = 'queued'; resource = $resPush; ticket = $tPush.id; purpose = $Purpose; repo = $repo.Name }
      Wait-Turn $tPush $TimeoutMin $null
      $env:AGENTQ_HELD = (@($env:AGENTQ_HELD, $resPush) | Where-Object { $_ }) -join ','
      Push-Location $repo.Top
      try {
        $branch = (& git rev-parse --abbrev-ref HEAD).Trim()
        # A DETACHED worktree (the state `agentq land` can leave a slot in) answers `HEAD` here, and the
        # refspec below then became `HEAD:HEAD` - git refused it with "The destination you provided is not a
        # full refname" and the commit stayed LOCAL while the error read like a remote refusal (measured
        # 2026-12-01: two commits in a row, `cfc7d8e` and `0f1057a`, needed a manual `git push
        # HEAD:refs/heads/<branch>`). Recover the branch from the worktree's upstream when it tracks one;
        # otherwise say exactly what to do instead of printing git's refspec error.
        if ($branch -eq 'HEAD') {
          $up = (& git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>$null)
          if ($LASTEXITCODE -eq 0 -and "$up".Trim() -match '^origin/(.+)$') {
            $branch = $Matches[1]
            Write-Output "agentq: worktree is DETACHED; pushing to its upstream branch origin/$branch"
          } else {
            throw "push failed: this worktree is DETACHED and tracks no upstream, so there is no branch to push. Run `git -C `"$($repo.Top)`" checkout <branch>` first. Commit $sha is local."
          }
        }
        $pushed = $false
        for ($i = 1; $i -le 4 -and -not $pushed; $i++) {
          $pushOut = @(Invoke-GitNet @('-C', $repo.Top, 'push', '-q', 'origin', "HEAD:$branch") -TimeoutSec (Get-GitPushTimeoutSec))
          if ($LASTEXITCODE -eq 0) { $pushed = $true; break }
          # Only a lost race (remote moved) is worth fetch+merge+retry. A pre-push hook
          # rejection (failing gates) would re-run the gates 4x in silence and look frozen.
          # A LOST RACE, not a refusal. Two pushes to the same branch may now overlap (push:<repo>, cap 2),
          # and a bare/remote repo answers the loser with `! [remote rejected] HEAD -> main (failed to
          # update ref)` - which the old pattern (non-fast-forward|fetch first|rejected .*(stale|Updates
          # were rejected) did NOT match, so the loser threw and its commit stayed local (caught by
          # test-agentq-commit-fast, 2026-11-21). "cannot lock ref" is the same race seen by a second pusher.
          if (-not ($pushOut -match 'non-fast-forward|fetch first|rejected .*\(stale|Updates were rejected|failed to update ref|cannot lock ref')) {
            $pushOut | Select-Object -Last 25 | ForEach-Object { [Console]::Error.WriteLine($_) }
            Write-Journal @{ event = 'push-failed'; resource = $res; sha = $sha; branch = $branch; repo = $repo.Name }
            throw "push failed (not a race: pre-push hook or remote refused; output above). Commit $sha is local - fix and push again."
          }
          Invoke-GitNet @('-C', $repo.Top, 'fetch', '-q', 'origin', $branch) | Out-Null
          # A merge in a shared clone must never touch another agent's uncommitted files.
          # Distinguish a real content conflict from "incoming change overlaps a dirty file".
          $incoming = @(& git diff --name-only "HEAD...origin/$branch")
          $dirtyNow = @(& git status --porcelain | ForEach-Object { $_.Substring(3).Trim('"') })
          $overlap = @($incoming | Where-Object { $dirtyNow -contains $_ })
          if ($overlap) {
            Write-Journal @{ event = 'push-deferred'; resource = $res; sha = $sha; branch = $branch; overlap = $overlap; repo = $repo.Name }
            throw "push deferred: origin/$branch changes files with UNCOMMITTED local edits (other agents'): $($overlap -join ', '). Commit $sha stays local and rides the next push from this clone; do NOT stash/reset them."
          }
          & git merge-tree --write-tree HEAD "origin/$branch" *> $null
          if ($LASTEXITCODE) { throw "push rejected: merge of origin/$branch has content conflicts — resolve by hand (commit $sha is local)" }
          $mergeOut = @(& git merge -q --no-edit "origin/$branch" 2>&1 | ForEach-Object { "$_" })
          $mergeCode = $LASTEXITCODE
          if ($mergeCode) {
            if (Test-Path (Join-Path (& git rev-parse --git-dir) 'MERGE_HEAD')) { & git merge --abort 2>$null }
            $mergeOut | Select-Object -Last 15 | ForEach-Object { [Console]::Error.WriteLine($_) }
            throw "push rejected: git merge origin/$branch failed ($mergeCode) — commit $sha is local"
          }
        }
        if (-not $pushed) { throw "push failed after 4 attempts (commit $sha is local)" }
        $head = (& git rev-parse --short HEAD).Trim()
        Write-Journal @{ event = 'push'; resource = $res; sha = $head; branch = $branch; repo = $repo.Name }
        Write-Output "pushed $head -> origin/$branch"
        $acts = @(Notify-Landing $repo.Name $branch "$(& git rev-parse HEAD)".Trim() '')
        if ($acts) { Write-Output "releases following origin/${branch}: $($acts -join ', ')" }
      } finally { Pop-Location }
    }
  } catch {
    # DC-015: ~30 % of commit tickets ended with no commit and no journaled reason. Record it.
    $msg = "$($_.Exception.Message)"
    Write-Journal @{ event = $(if ($script:CommitDone) { 'push-failed' } else { 'commit-failed' }); resource = $res; purpose = $Purpose; reason = $msg.Substring(0, [math]::Min(400, $msg.Length)); paths = $plist; repo = $repo.Name }
    throw
  } finally {
    # perf (agentq-perf.ps1): a commit that FAILED threw before the early `Drop-Ticket $t` above, so its
    # ticket file is still here and this is the only site that can record its real verdict. It must run
    # BEFORE Drop-Ticket, which would otherwise see an acquired ticket and record it as `ok`. On the
    # success path the early drop already wrote the record and this call finds no file - first call wins.
    # The push ticket is read the same guarded way: `$pushed` is assigned inside the push phase's own try,
    # so it is unset whenever that phase never ran - an unguarded read would throw under StrictMode.
    if ($t) { Complete-TicketRun $t $(if ($script:CommitDone) { 'ok' } else { 'fail' }) }
    if ($tPush) {
      $pfPushed = $false
      if (Get-Variable -Name pushed -Scope Local -ErrorAction SilentlyContinue) { try { $pfPushed = [bool]$pushed } catch { $pfPushed = $false } }
      Complete-TicketRun $tPush $(if ($pfPushed) { 'ok' } else { 'fail' })
    }
    Drop-Ticket $t; Drop-Ticket $tPush
  }
}

# r7 (land ETA): an honest wait estimate for a land:<repo> waiter, from data the journal already has.
# land:<repo> is capacity-1, so a hold ends with the next `acquired` or with the holder's own
# `land`/`land-gate-failed`/`land-push-failed`/`land-conflict` event. Read-only; returns $null when
# there is less than 3 holds of history, so the caller prints `unknown (no history)` instead of a number.
function Get-LandHoldStats([string]$repoName, [int]$days = 3) {
  $res = "land:$repoName"; $since = (Now).AddDays(-$days)
  # Each event's ts/event/session is read and parsed ONCE into a row (2026-12-05): the old form called
  # ParseUtcOrNull inside Where-Object, again inside Sort-Object, and again for every j of the pair loop -
  # ~6 s of `agentq status` in codai. Same rows, same stable order, same pairing.
  $rows = [System.Collections.Generic.List[object]]::new()
  foreach ($e in @(Read-Journal 2000 $since $repoName)) {
    if ("$(JProp $e 'resource')" -ne $res) { continue }
    $t = ParseUtcOrNull (JProp $e 'ts'); if (-not $t) { continue }
    $rows.Add([pscustomobject]@{ t = $t; ev = "$(JProp $e 'event')"; sess = "$(JProp $e 'session')" })
  }
  $evs = @($rows | Sort-Object -Property t -Stable)
  $terminal = @('land', 'land-gate-failed', 'land-push-failed', 'land-conflict', 'land-ungated', 'land-batch')
  $holds = [System.Collections.Generic.List[double]]::new(); $lastAcq = $null
  for ($i = 0; $i -lt $evs.Count; $i++) {
    if ($evs[$i].ev -ne 'acquired') { continue }
    $at = $evs[$i].t; $sess = $evs[$i].sess; $lastAcq = $at
    for ($j = $i + 1; $j -lt $evs.Count; $j++) {
      $ev = $evs[$j].ev; $et = $evs[$j].t
      if ($et -le $at) { continue }
      if ($ev -eq 'acquired' -or (($terminal -contains $ev) -and $evs[$j].sess -eq $sess)) { $holds.Add(($et - $at).TotalSeconds); break }
    }
  }
  if ($holds.Count -lt 3) { return $null }
  $s = @($holds | Sort-Object); $n = $s.Count
  [pscustomobject]@{ n = $n; p50 = [int]$s[[math]::Floor(($n - 1) * 0.5)]; p90 = [int]$s[[math]::Floor(($n - 1) * 0.9)]; lastAcq = $lastAcq }
}

function Show-Status {
  $repo = Get-RepoInfo $Repo
  $qidx = Get-QueueIndex
  $dirs = @($qidx.Keys)
  $rows = @()
  $landEta = @{}
  # (b) owner 2026-11-28: a read verb must NEVER throw on ticket churn. A live `agentq status` died with
  # "Could not find file '...\queues\gate_machine\00000119-*.json'" because the sample Get-QueueSample picked
  # was claimed/reaped by another agent before the read - i.e. the ordinary, healthy case, not corruption.
  # Re-pick a FRESH sample (up to 3 picks) and read through Read-JsonFile (retrying, returns $null instead of
  # throwing); a resource that still fails is SKIPPED and COUNTED, and the count is printed below - never
  # swallowed, because a silent skip is how a queue quietly disappears from the reader's view.
  $churn = @()
  foreach ($k in $dirs) {
    $raw = $null
    for ($a = 1; $a -le 3 -and -not $raw; $a++) {
      $sample = Get-QueueSample @($qidx[$k])
      if (-not $sample) { break }
      $raw = Read-JsonFile $sample.FullName
      if ($raw -is [string]) { $raw = $null }
    }
    if (-not $raw) { if ("$k") { $churn += "$k" }; continue }
    $res = $raw.resource
    if (-not $All -and $repo -and $res -notmatch "(^|:)$([regex]::Escape($repo.Name))(:|$)" -and $res -notin 'build:machine', 'gate:machine') { continue }
    # B) the negative ledger for this land queue (branch -> {at,tree,reason}), read once per resource.
    $qmap = if ($res -like 'land:*') { Get-LandQuarantine (Get-ResourceRepo $res) } else { $null }
    # r7: hold-time history for this land queue (null when the journal has too little history).
    $hs = if ($res -like 'land:*') { Get-LandHoldStats (Get-ResourceRepo $res) 3 } else { $null }
    if ($res -like 'land:*') { $landEta[$res] = $hs }
    $live = @(Get-Live $res)
    $cap = Get-Capacity $res
    $wq = @(Sort-InLockFirst @($live | Where-Object { -not (Test-Held $_ $live $cap) } | Sort-Object @{ e = { Get-EffPrio $_ }; Descending = $true }, @{ e = { [long]$_.seq } }))
    foreach ($t in $live) {
      $isHeld = Test-Held $t $live $cap
      $role = if ($isHeld) { if (P $t 'yielded' $false) { 'HOLD(idle)' } else { 'HOLD' } } else { "wait#$([array]::IndexOf(@($wq | ForEach-Object id), $t.id) + 1)$(if (-not (P $t 'ready' $true)) { '~' })" }
      # r7: an ETA for a waiter, from the hold history of THIS queue - always a range, never a promise,
      # and never a number when the journal has too little history to support one.
      $etaTxt = $null
      if (-not $isHeld -and $res -like 'land:*') {
        $pos = [array]::IndexOf(@($wq | ForEach-Object id), $t.id) + 1
        $etaTxt = if (-not $hs) { 'unknown (no history)' }
          elseif (($pos * $hs.p50) -ge 3600) { '>60m TIMEOUT' }
          else { "~$([math]::Round($pos * $hs.p50 / 60))-$([math]::Round([math]::Min($pos * $hs.p90, 3600) / 60))m" + $(if (($pos * $hs.p90) -ge 3600) { '+' } else { '' }) }
      }
      # WEDGED: run-build saw its build log silent for -WedgeMin (sidecar <ticket>.wedged, JSON {since,quietMin,log,pid}).
      $wedgeTxt = $null
      if (Test-Path -LiteralPath "$($t.file).wedged") {
        $wm = '?'
        try {
          $w = Get-Content -LiteralPath "$($t.file).wedged" -Raw | ConvertFrom-Json -DateKind String
          if ($w.PSObject.Properties['since'] -and $w.since) { $q = if ($w.PSObject.Properties['quietMin']) { [double]$w.quietMin } else { 0 }; $wm = [math]::Round(((Now) - (ParseUtc $w.since)).TotalMinutes + $q, 0) }
        } catch { }
        $wedgeTxt = "WEDGED(${wm}m)"
      }
      # B) a ticket whose topic is quarantined shows the reason right in the row, so a waiter can see WHY
      # its land is not being absorbed by the holder instead of only noticing that it never moves.
      $qtxt = $null
      if ($qmap -and $qmap.Count) {
        $qb = "$(P $t 'landBranch' '')"
        if ($qb -and $qmap.ContainsKey($qb)) { $qtxt = "$(P $qmap[$qb] 'reason') (at $(P $qmap[$qb] 'at' ''), tree $(Short "$(P $qmap[$qb] 'tree' '')") )" }
      }
      # Throughput 1 (2026-12-26): a HOLD row says how long it has HELD (from the grant) and how long it waited before;
      # ageMin stays the ticket's age (queue + hold) for every row.
      $heldMin = $null; $waitedMin = $null; $holdTxt = ''
      if ($isHeld) {
        $since = Get-HolderSince $t
        if ($since) {
          $heldMin = [math]::Round(((Now) - $since).TotalMinutes, 1)
          $cr = ParseUtcOrNull "$(P $t 'created' '')"
          $waitedMin = if ($cr) { [math]::Round([math]::Max(0, ($since - $cr).TotalMinutes), 1) } else { $null }
          $holdTxt = Format-HoldText $t
        }
      }
      $rows += [pscustomobject]@{
        resource = $res; role = $role; lane = "$(P $t 'lane' '-')"; prio = $(if (P $t 'v') { Get-EffPrio $t } else { '-' })
        state = $(if ($t.stale -and $wedgeTxt) { "STALE($($t.beatAgeMin)m),$wedgeTxt" } elseif ($t.stale) { "STALE($($t.beatAgeMin)m)" } elseif ($wedgeTxt) { $wedgeTxt } elseif ($qtxt) { 'QUARANTINED' } else { 'ok' })
        ageMin = [math]::Round(((Now) - (ParseUtc $t.created)).TotalMinutes, 1)
        heldMin = $heldMin; waitedMin = $waitedMin; hold = $holdTxt
        session = $t.session; purpose = $t.purpose; id = $t.id
        landBranch = "$(P $t 'landBranch' '')"; quarantine = $qtxt; eta = $etaTxt
        pid = [int](P $t 'pid' 0); file = "$(P $t 'file' '')"
      }
    }
  }
  $marks = @(Get-ChildItem $MDir -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json -DateKind String })
  $v2 = Get-V2Status $(if (-not $All -and $repo) { $repo.Name } else { $null })
  # OQ-004: the load probe and what admission does with it (read from the shared record, never sampled here).
  $ld = Get-AdmissionLoad -NoSample
  # OQ-005: the agent limit in force and why (owner presence + schedule, from the same shared record).
  $agl = Get-AgentLimit
  # machine-wide count; with -All (or outside a repo) the leases were just read, so they are not read twice
  $leasedTasks = if ($All -or -not $repo) { @($v2.leases | Where-Object { "$($_.role)" -eq 'task' }).Count } else { Get-TaskLeaseCount }
  # PERF (2026-11-26). The burst records sit next to the tickets, so the queue index that was built for
  # the ticket scan already knows where they are - the recursive walk this replaces was a SECOND pass
  # over the same 120 directories.
  $bursts = @(foreach ($k in @($qidx.Keys)) {
      foreach ($bf in @($qidx[$k])) {
        if ($bf.Name -ne 'burst.json') { continue }
        $b = try { Get-Content $bf.FullName -Raw | ConvertFrom-Json -DateKind String } catch { $null }
        if ($b -and (ParseUtc $b.until) -gt (Now)) { $b }
      }
    })
  if ($Json) {
    $o = ConvertTo-V2Json $v2; $o.tickets = $rows; $o.marks = $marks; $o.bursts = $bursts
    $o.load = [ordered]@{ enabled = [bool]$ld.enabled; saturated = [bool]$ld.saturated; probeMs = $ld.last; medianMs = $ld.median; samples = $ld.n; ageSec = $ld.ageSec; thresholdMs = $ld.thresholdMs; src = "$($ld.src)" }
    $o.agents = [ordered]@{ limit = [int]$agl.limit; base = [int]$agl.base; state = "$($agl.state)"; why = "$($agl.why)"; inputIdleSec = $agl.idleSec; sampleAgeSec = $agl.ageSec; night = [bool]$agl.night; nightWindow = "$($agl.nightWindow)"; leased = [int]$leasedTasks }
    $o.landQuarantine = @($rows | Where-Object { $_.quarantine } | ForEach-Object { [ordered]@{ resource = $_.resource; branch = $_.landBranch; reason = $_.quarantine } })
    # Owner (2026-12-01): the two ACTIONABLE lists, as data - a STALE holder (the queue is provably not
    # advancing) and an IDLE lease (freed backup-first). Same content the text status prints, so a consumer
    # (hub/ops) can offer the break/unlease without a second pass.
    # (2026-12-15) FAIL CLOSED on liveness: a STALE row means the HEARTBEAT is old, not that the process is
    # gone, so a row is "breakable" only once its pid is provably dead. An ALIVE stale holder is reported
    # SEPARATELY (a staleAliveTickets row carries NO break command) - a cloud pre-gate parks the heartbeat
    # while the holder's pwsh lives, and acting on a break there applies NOTHING.
    $staleRows = @($rows | Where-Object { "$($_.state)" -match '^STALE' })
    $o.breakableTickets = @($staleRows | Where-Object { -not (Test-HolderPidAlive $_) } | ForEach-Object { [ordered]@{ resource = $_.resource; id = $_.id; purpose = $_.purpose; ageMin = $_.ageMin; command = "agentq break -Resource $($_.resource) -Id $($_.id) -Reason 'stale, reclaiming'" } })
    $o.staleAliveTickets = @($staleRows | Where-Object { Test-HolderPidAlive $_ } | ForEach-Object { [ordered]@{ resource = $_.resource; id = $_.id; purpose = $_.purpose; ageMin = $_.ageMin; pid = $_.pid } })
    $o.reapableLeases = @($v2.leases | Where-Object { $_.stale -or (([double]$_.idleMin -ge [double](P (Get-Config) 'leaseIdleMin' 45)) -and (Test-LeaseMine $_)) } | ForEach-Object { [ordered]@{ repo = $_.repo; slot = $_.slot; leaseId = $_.leaseId; idleMin = $_.idleMin; ownerAlive = [bool]$_.alive; holderAlive = [bool](P $_ 'holderAlive' $false); command = "agentq unlease -Repo `"$(P $_ 'path' '')`" -LeaseId $($_.leaseId) -Reason 'idle, reclaiming'" } })
    $o.cloudGates = @(Get-CloudGatePoolRows)
    $o | ConvertTo-Json -Depth 5; return
  }
  if ($marks) {
    Write-Output '== MARKS'
    $marks | ForEach-Object { $x = if (Test-MarkExpired $_) { "  [EXPIRED after $([int](Get-LandFreezeMaxMin)) min - the next land breaks it]" } else { '' }; Write-Output ("{0,-34} {1,-8} since {2} by {3}: {4}{5}" -f $_.resource, $_.state.ToUpper(), $_.at, $_.session, $_.reason, $x) }
  }
  if (-not $ld.enabled) { Write-Output '== LOAD admission by load is off (config admission.enabled / AGENTQ_NO_ADMISSION)' }
  elseif ($null -eq $ld.last) { Write-Output "== LOAD no start probe yet (a sample is taken by agentq run/lease and by the sync loop); admission OPEN" }
  else {
    $pr = $ld['pressure']
    $prTxt = if ($pr -and $pr.known) { "; pressure: CPU {0} % busy, RAM {1} GB free, commit {2} GB free" -f $(if ($null -ne $pr.cpuBusyPct) { $pr.cpuBusyPct } else { '-' }), $(if ($null -ne $pr.availPhysGB) { $pr.availPhysGB } else { '-' }), $(if ($null -ne $pr.availCommitGB) { $pr.availCommitGB } else { '-' }) } else { '' }
    $verdict = if ($ld.saturated) { "SATURATED$(if ($pr -and @($pr.reasons).Count) { " ($(@($pr.reasons) -join ', '))" }): no new task slot and no second gate/heavy/batch build until it recovers" }
      elseif ($ld['latencyHigh'] -and $pr -and $pr.known) { 'OPEN (process starts are slow, but the machine is short of nothing - admission.requirePressure)' }
      elseif ($ld.n -lt 3) { 'OPEN (fewer than 3 fresh samples)' } else { 'OPEN' }
    Write-Output ("== LOAD start probe {0} ms ({1} s ago, by {2}); median of last {3}: {4} ms; limit {5} ms{6} -> admission {7}" -f $ld.last, $ld.ageSec, $(if ($ld.src) { $ld.src } else { '?' }), $ld.n, $(if ($null -ne $ld.median) { $ld.median } else { '-' }), $ld.thresholdMs, $prTxt, $verdict)
  }
  foreach ($cgr in @(Get-CloudGatePoolRows)) { Write-Output ("== CLOUD GATES {0}: cloud pool cap {1} ({2}); local pool cap {3}" -f $cgr.resource, $cgr.cloudCap, $cgr.source, $cgr.localCap) }
  $nightTxt = if ($agl.nightWindow) { "; night $($agl.nightWindow): $(if ($agl.night) { 'now' } else { 'not now' })" } else { '' }
  Write-Output ("== AGENTS limit {0} of {1} task slots ({2}{3}); {4} leased" -f $agl.limit, $agl.base, $agl.why, $(if ($agl.state -eq 'off') { '' } else { $nightTxt }), $leasedTasks)
  # D5 (ADR 0014): my session's slot share, so an agent that only reads `status` sees why its next lease
  # would be refused and what it already holds. One line, never in -Json (that path returned above).
  Show-SlotShare
  # Discoverability for the read-only `timings` verb: reading codai's 2.4k gate logs costs ~18 s, so it
  # must never run HERE - one line naming it is the only cheap way an agent learns it exists. Never -Json.
  Write-Output 'tip: agentq timings -Limit 5 -> per-suite gate wall times from the build logs (slowest last run first)'
  Format-V2Status $v2
  if ($rows) {
    Write-Output '== QUEUES'
    $rows | Format-Table resource, role, lane, prio, state, hold, ageMin, session, purpose, id, eta -AutoSize | Out-String -Width 260 | Write-Output
    # r7: the queue's own numbers behind the ETA, so the range can be judged instead of trusted.
    foreach ($rn in @($landEta.Keys)) {
      $h = $landEta[$rn]; $waiting = @($rows | Where-Object { $_.resource -eq $rn -and "$($_.role)" -like 'wait#*' }).Count
      $dist = if ($h) { "p50 $([math]::Round($h.p50 / 60, 1))m / p90 $([math]::Round($h.p90 / 60, 1))m (n=$($h.n), 3d)" } else { 'no history - ETA unknown' }
      $held = if ($h -and $h.lastAcq) { [math]::Round(((Now) - $h.lastAcq).TotalMinutes, 0) } else { '?' }
      Write-Output "== LAND ETA $rn`: depth $($waiting + 1) ($waiting waiting); holder ${held}m in; hold $dist; queue timeout 60m (estimate from history, not a promise)"
    }
  } else { Write-Output "== QUEUES: idle$(if (-not $All -and $repo) { " for $($repo.Name) (use -All for every repo)" })" }
  # == BREAKABLE NOW / REAPABLE NOW (owner, 2026-12-01). A holder whose heartbeat is STALE, or a lease
  # that has sat IDLE past its bound, will NOT make progress on its own - the queue's only blocker is that
  # holder. Until now an agent had to `status` -> read a journal -> decide -> `break`; the owner's ask is
  # that the FIRST listing already names each one WITH the exact command, so it is released at once and
  # WITHOUT a second verification pass. Both commands are safe by construction: `break` on a STALE ticket
  # reclaims a queue that is provably not advancing, and `unlease` backs unsaved state up to
  # refs/backup/wt/<repo>/<slot>/<ts> BEFORE it resets (nothing is lost). The dead-owner subset is ALSO
  # freed automatically by the reaper; the line is printed regardless so an agent never has to wait for it.
  # (2026-12-15) FAIL CLOSED on liveness. A STALE row is only a HEARTBEAT verdict - a cloud pre-gate parks
  # the heartbeat for many minutes while the holder's pwsh is ALIVE (measured: status read STALE(13.6m) on
  # pid 118268, alive, 51.9 s CPU, its pre-gate in the cloud, and a sibling ran the printed break, so a
  # CORRECT land applied NOTHING). A break is advised ONLY once the pid is provably dead; an alive holder is
  # reported as ALIVE and is never described as breakable.
  $staleRows = @($rows | Where-Object { "$($_.state)" -match '^STALE' })
  $breakable = @($staleRows | Where-Object { -not (Test-HolderPidAlive $_) })
  $staleAlive = @($staleRows | Where-Object { Test-HolderPidAlive $_ })
  # REAPABLE = stale (owner provably gone) OR simply IDLE past leaseIdleMin (owner alive but the slot has
  # not been touched for hours - the owner's exact case: 20 lease rows under one session, none advancing).
  # `unlease` backs the worktree up first, so freeing it loses nothing.
  # B1 (2026-12-24, ADR 0017): an idle lease of ANOTHER session whose holder agentq still judges alive (not stale -
  # its session beat, slot work or unsaved work) is not reapable: a foreign unlease of it is refused. Only the
  # caller's OWN idle leases are offered beside the stale ones.
  $reapable = @($v2.leases | Where-Object { $_.stale -or (([double]$_.idleMin -ge [double](P (Get-Config) 'leaseIdleMin' 45)) -and (Test-LeaseMine $_)) })
  if ($breakable.Count -or $staleAlive.Count -or $reapable.Count) {
    Write-Output '== BREAKABLE NOW (provably not advancing - break at once, no further check needed)'
    foreach ($b in $breakable) {
      Write-Output ("  {0,-26} {1,-9} {2,-24} idle {3}m -> agentq break -Resource {4} -Id {5} -Reason 'stale {3}m, reclaiming'" -f $b.resource, $b.id, $b.purpose, $b.ageMin, $b.resource, $b.id)
    }
    if ($staleAlive.Count) {
      Write-Output '== HOLDER ALIVE (heartbeat stale but the pid lives - a pre-gate may be running in the cloud; DO NOT break)'
      foreach ($b in $staleAlive) {
        Write-Output ("  {0,-26} {1,-9} {2,-24} age {3}m -> holder ALIVE (pid {4}); the wait is expected, let it finish" -f $b.resource, $b.id, $b.purpose, $b.ageMin, $b.pid)
      }
    }
    foreach ($l in $reapable) {
      $own = if ($l.alive) { 'owner ALIVE but idle' } else { 'owner dead' }
      Write-Output ("  {0,-26} {1,-9} {2,-24} idle {3}m ({4}) -> agentq unlease -Repo `"{5}`" -LeaseId {1} -Reason 'idle {3}m' (backs up first)" -f "$($l.repo)/$($l.slot)", "$($l.leaseId)", "$(P $l 'purpose' '')", "$($l.idleMin)", $own, "$(P $l 'path' '')")
    }
    Write-Output '  (dead-owner rows are ALSO freed automatically by the reaper; a live-but-idle holder is only freed by the command above)'
  }
  # B) the quarantined topics of the land queues in scope, with the reason and its stamp: a red topic is
  # skipped by the batch picker (journal land-topic-quarantined) and gates on its own turn.
  $qrows = @($rows | Where-Object { $_.quarantine })
  if ($qrows) {
    Write-Output '== LAND QUARANTINE previous pre-gate failed; the batch picker skips these until a fresh pre-gate passes (explicit land -Branch <b>; TTL landQuarantineHours)'
    $qrows | ForEach-Object { Write-Output ("{0,-16} {1,-28} {2}" -f $_.resource, $_.landBranch, $_.quarantine) }
  }
  # == MINE (2026-11-23): the other half of the bump bug. The QUEUES table is repo-scoped unless -All,
  # and it never said WHICH row was the caller's, so a waiter could not read the id of its own ticket.
  # Print the caller's own waiting tickets (all repos) with the id, so `bump -Id <hash>` / `-Session <s>`
  # has a target. Read-only: Get-Live/Get-Capacity never write on a read-only verb.
  $mine = @(Get-SessionTickets $Session $true $qidx)
  if ($mine) { Write-Output ("== MINE session {0}: {1}" -f $Session, (($mine | ForEach-Object { "$($_.id) on $($_.resource)" }) -join '; ')) }
  else { Write-Output ("== MINE session {0}: no waiting ticket" -f $Session) }
  foreach ($b in $bursts) { Write-Output ("== BURST {0} +{1} until {2} by {3}: {4}" -f $b.resource, $b.by, $b.until, $b.session, $b.reason) }
  # (b) 2026-11-28: a skipped resource is a fact about the fleet, not noise. One line, only when it happened.
  if ($churn.Count) { Write-Output ("== QUEUE CHURN {0} resource(s) skipped: a sample vanished mid-read (re-picked up to 3x): {1}" -f $churn.Count, ($churn -join ', ')) }
  # "jobs finished recently" (2026-12-17): a background job that ended while the agent was not looking
  # is reported at the next read the agent makes anyway. `since` inherits it (it calls Show-Status at
  # its tail). LAZY on purpose - agentq.ps1 does not load the jobs lib for every verb - and silent when
  # nothing ended inside the window; never under -Json (that path returned above). READ-ONLY by
  # design: it prints only, it never writes a cursor (test-status-readonly pins every read verb).
  $jobsLib = Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1'
  if (Test-Path -LiteralPath $jobsLib) { . $jobsLib; Write-JobsFinishedNotice }
  # Discoverability (2026-11-20): an agent that only ever reads `status` must still learn where the rest
  # of the tool is. One line, always last, never in -Json (that path returned above, parsers).
  if ($script:JrnlBad) { Write-Output ("== NOTE {0} journal line(s) carry a malformed ``ts`` and were skipped (see: agentq journal-fsck)" -f $script:JrnlBad) }
  Write-Output '== HELP every verb + group: agentq help | usage + example for one: agentq help <verb> (e.g. agentq help land)'
}

# Journal lines come from several writers (agentq, guard hook: tool/paths/repo, no resource); StrictMode 3
# throws on a missing property, so read journal fields through JProp.
function JProp($o, [string]$k) { $p = $o.PSObject.Properties[$k]; if ($p) { $p.Value } else { $null } }

# Every line of a journal file, opened the way Get-Content opens it (shared read/write, so a concurrent
# appender never makes the reader fail) but enumerated by .NET: Get-Content cost ~670 ms for the 22 MB
# journal of 2026-12-05 where this costs ~80 ms. StreamReader.ReadLine splits exactly like Get-Content.
function Read-JournalLines([string]$path) {
  $fs = [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  $sr = [IO.StreamReader]::new($fs, [Text.UTF8Encoding]::new($false), $true)
  try { , (Split-JournalText $sr.ReadToEnd()) } finally { $sr.Dispose() }
}

# Lines exactly as TextReader.ReadLine yields them (\r\n, \r or \n ends a line; a final terminator adds
# no empty line) but split natively: a PowerShell ReadLine loop cost ~5 s for 56 000 lines (2026-12-05)
# where String.Split costs ~50 ms.
function Split-JournalText([string]$text) {
  $out = [System.Collections.Generic.List[string]]::new()
  if (-not $text) { return , $out }
  $out.AddRange($text.Split([string[]]@("`r`n", "`r", "`n"), [StringSplitOptions]::None))
  if ($text.EndsWith("`n") -or $text.EndsWith("`r")) { $out.RemoveAt($out.Count - 1) }
  , $out
}

# The last $n lines of a file without reading the whole of it. `Get-Content -Tail 16000` scanned the 22 MB
# journal for ~750 ms (2026-12-05); this seeks from the end in 1 MB chunks until it holds more than $n
# newlines, then decodes only that suffix. The suffix starts right after a '\n' byte, which is always a
# UTF-8 character boundary, and StringReader.ReadLine splits it exactly like Get-Content does.
function Read-JournalTail([string]$path, [int]$n) {
  $fs = [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    $len = $fs.Length; $out = [System.Collections.Generic.List[string]]::new()
    if ($len -le 0 -or $n -lt 1) { return , $out }
    $chunk = 1MB; $pos = $len; $nl = 0
    while ($pos -gt 0 -and $nl -le $n) {
      $take = [int][math]::Min([long]$chunk, $pos); $pos -= $take
      $buf = [byte[]]::new($take); $fs.Position = $pos; $got = 0
      while ($got -lt $take) { $r = $fs.Read($buf, $got, $take - $got); if ($r -le 0) { break }; $got += $r }
      # Native IndexOf hops newline to newline; a PowerShell loop over every byte cost ~1 s per MB.
      $k = [Array]::IndexOf($buf, [byte]10, 0, $got)
      while ($k -ge 0) { $nl++; $k = if ($k + 1 -lt $got) { [Array]::IndexOf($buf, [byte]10, $k + 1, $got - $k - 1) } else { -1 } }
    }
    $size = [int]($len - $pos); $all = [byte[]]::new($size); $fs.Position = $pos; $got = 0
    while ($got -lt $size) { $r = $fs.Read($all, $got, $size - $got); if ($r -le 0) { break }; $got += $r }
    $from = 0
    if ($pos -gt 0) { $from = [Array]::IndexOf($all, [byte]10) + 1 }
    elseif ($got -ge 3 -and $all[0] -eq 0xEF -and $all[1] -eq 0xBB -and $all[2] -eq 0xBF) { $from = 3 }
    $out = Split-JournalText ([Text.Encoding]::UTF8.GetString($all, $from, $got - $from))
    if ($out.Count -gt $n) { $out.RemoveRange(0, $out.Count - $n) }
    , $out
  } finally { $fs.Dispose() }
}

# Parse journal lines. ONE ConvertFrom-Json over a JSON array of every line is ~2x cheaper than one call
# per line (16 000 lines: 1.06 s vs 2.19 s, 2026-12-05) and yields the identical objects. A malformed line
# breaks the array parse, and a line that is not exactly one object would shift the count - either case
# falls back to the old per-line parse, which skips just the bad line(s), so the result never changes.
function ConvertFrom-JournalLines($lines) {
  $keep = [System.Collections.Generic.List[string]]::new()
  foreach ($s in $lines) { if ($s -and $s.Trim()) { $keep.Add($s) } }
  if ($keep.Count -eq 0) { return @() }
  $arr = $null
  try { $arr = ('[' + [string]::Join(',', $keep) + ']') | ConvertFrom-Json -DateKind String -NoEnumerate -ErrorAction Stop } catch { $arr = $null }
  $ok = ($null -ne $arr) -and ($arr -is [array]) -and ($arr.Count -eq $keep.Count)
  if ($ok) { foreach ($x in $arr) { if ($x -isnot [pscustomobject]) { $ok = $false; break } } }
  if (-not $ok) { $arr = @(foreach ($s in $keep) { try { $s | ConvertFrom-Json -DateKind String } catch { $null } }) }
  $out = [System.Collections.Generic.List[object]]::new()
  foreach ($x in $arr) { if ($x) { $out.Add($x) } }
  $out.ToArray()
}

# A repo name is matched against the RAW line before any JSON is parsed. Every item Read-Journal keeps
# for a repo has `repo -eq <name>` or <name> inside `resource`, so its line contains the name (both
# comparisons ignore case, so does this one) - a superset, and the exact filter still runs afterwards.
# Only plain names qualify: anything JSON might escape is left to the exact filter alone.
function Get-JournalRepoNeedle([string]$repoName) {
  if ($repoName -and $repoName -match '^[A-Za-z0-9._-]+$') { $repoName } else { $null }
}

function Read-Journal([int]$n, $since, [string]$repoName) {
  $files = @(Get-JournalFiles)
  $script:JrnlBad = 0
  if (-not $files) { return @() }
  $needle = Get-JournalRepoNeedle $repoName
  if ($n -gt 0) {
    # The tail is what almost every caller wants, and the same tail is asked for several times per command.
    # With a repo, only the tail lines naming it are parsed (2026-12-05: 4 311 of 16 000 for codai) - the
    # exact repo filter and the `-Last $n` below then see the very same items as before.
    $items = @(Get-JournalTailItems ([math]::Max($n * 8, 400)) $(if ($needle) { @($needle) } else { $null }))
  } else {
    # PERF (2026-11-26). The journal is one append-only file that reached 42 MB / 97 000 lines, and a
    # `since` query used to ConvertFrom-Json EVERY line and then ParseUtc each one to compare (measured
    # 6.1 s + 9.8 s on this machine for a 12 h window - the single biggest cost in `agentq since`, which
    # agents run at the start of every task). Every line carries exactly one "ts":"..." key, verified on
    # all 97 107 lines, and the timestamps are ISO-8601 UTC, which compares correctly as a STRING. So the
    # cheap native IndexOf/Substring below cuts the set to the window BEFORE any JSON is parsed; the exact
    # filter still runs afterwards, and the cheap one was proved to select the identical set
    # (4211 = 4211 for a 12 h window). Keep the exact filter: this is a pre-filter, never a substitute.
    # 2026-12-05: the same prefilter as a plain loop (a Where-Object scriptblock cost 2.0 s for 55 000
    # lines), plus the repo-name needle, so `since` parses only its own repo's lines.
    $cutStr = if ($since) { ([datetime]$since).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') } else { $null }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($jf in $files) {
      foreach ($s in (Read-JournalLines $jf)) {
        if ($cutStr) {
          $i = $s.IndexOf('"ts":"')
          if (-not (($i -ge 0) -and ($i + 25 -le $s.Length) -and ($s.Substring($i + 6, 19) -ge $cutStr))) { continue }
        }
        if ($needle -and $s.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $lines.Add($s)
      }
    }
    $items = @(ConvertFrom-JournalLines $lines)
    if ($files.Count -gt 1) { $items = @($items | Sort-Object { "$(JProp $_ 'ts')" }) }
  }
  # A malformed/disguised `ts` (a stamp, a truncated value) must be treated as unknown, never throw:
  # one bad line killed `status`/`since` fleet-wide (2026-11-29). ParseUtcOrNull yields $null for it, so
  # the comparison DROPS it instead of aborting the whole filter.
  # A SILENT skip is a hole nobody sees, so the count is exposed for the calling verb to print.
  $script:JrnlBad = 0
  if ($since) {
    $items = @(foreach ($it in $items) {
        $t = ParseUtcOrNull (JProp $it 'ts')
        if (-not $t) { if ((JProp $it 'ts')) { $script:JrnlBad++ }; continue }
        if ($t -ge $since) { $it }
      })
  }
  # The regex is constant, so build it ONCE: the old form compiled it again for every item.
  if ($repoName) {
    $rxRepo = "(^|:)$([regex]::Escape($repoName))(:|$)"
    $items = @(foreach ($it in $items) {
        $rp = $it.PSObject.Properties['repo']
        if (($rp -and $rp.Value -eq $repoName) -or ("$(JProp $it 'resource')" -match $rxRepo)) { $it }
      })
  }
  if ($n -gt 0 -and $items.Count -gt $n) { $items = @($items[($items.Count - $n)..($items.Count - 1)]) }
  $items
}

# One read+parse of the journal TAIL per process. `status`, `since` and `jobs` each read this tail
# several times (Get-LandHoldStats once per land:* resource, Get-RecentLeaseLosses once more), and a
# read+parse of 16 000 lines cost 0.5-1.5 s EVERY time on the machine of 2026-11-26. The tail is a
# suffix, so a deeper read serves every shallower request: cache the parsed items of the deepest tail
# asked for and slice the end for anything smaller. Read-only verbs exit after one command, so nothing
# outlives the call and a stale cache cannot cross two commands.
function Get-JournalTailItems([int]$nLines, [string[]]$only = $null) {
  if ($nLines -lt 1) { $nLines = 400 }
  $key = "$nLines|$(if ($only) { $only -join ',' } else { '' })"
  $items = @()
  $c = $script:JTail
  if ($c -and $c.ContainsKey($key)) {
    $it = @($c[$key])
    if ($it.Count -le $nLines) { $items = $it } else { $items = @($it[($it.Count - $nLines)..($it.Count - 1)]) }
  } else {
    $files = @(Get-JournalFiles)
    if ($files) {
      $lines = [System.Collections.Generic.List[string]]::new()
      foreach ($jf in $files) { $lines.AddRange((Read-JournalTail $jf $nLines)) }
      # `only`: parse nothing that cannot match, the same trick the `since` prefilter uses. A caller that
      # wants one event kind used to ConvertFrom-Json all 4 000 tail lines to keep 25 of them (measured
      # 2026-11-26: 629 ms per call, and it is called on every `status`). A false positive only costs a
      # parse - the caller's own exact filter still runs on the parsed item. Case-insensitive, so a
      # repo needle also keeps the lines whose `repo` differs from it only in case (`-eq` ignores case).
      if ($only) {
        $keep = [System.Collections.Generic.List[string]]::new()
        foreach ($s in $lines) { foreach ($m in $only) { if ($s.IndexOf($m, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $keep.Add($s); break } } }
        $lines = $keep
      }
      $items = @(ConvertFrom-JournalLines $lines)
      if ($files.Count -gt 1) { $items = @($items | Sort-Object { "$(JProp $_ 'ts')" }) }
      if (-not $script:JTail) { $script:JTail = @{} }
      $script:JTail[$key] = $items
    }
  }
  return $items
}

function Format-Entry($e) {
  $extra = @()
  foreach ($k in 'exit', 'durSec', 'sha', 'reason', 'state') { if ($e.PSObject.Properties.Name -contains $k -and "$($e.$k)") { $extra += "$k=$($e.$k)" } }
  $what = if ($e.PSObject.Properties.Name -contains 'purpose' -and $e.purpose) { $e.purpose } elseif ($e.PSObject.Properties.Name -contains 'message') { $e.message } else { '' }
  $sess = "$(JProp $e 'session')"
  $ts = JProp $e 'ts'; $when = if ($ts) { (ParseUtc $ts).ToLocalTime().ToString('MM-dd HH:mm') } else { '?' }
  '{0} {1,-8} {2,-30} {3,-14} {4} {5}' -f $when, "$(JProp $e 'event')", "$(JProp $e 'resource')", $sess.Substring(0, [math]::Min(14, $sess.Length)), $what, ($extra -join ' ')
}

function Show-Log {
  $repo = Get-RepoInfo $Repo
  $name = if ($All -or -not $repo) { $null } else { $repo.Name }
  $items = @(Read-Journal $Last $null $name)
  if ($Json) { $items | ConvertTo-Json -Depth 5; return }
  $items | ForEach-Object { Format-Entry $_ }
}

# agentq journal-fsck [-Json]  (read-only)
# The journal is one append-only file several tools write. A malformed `ts` used to take whole verbs
# down (2026-11-29); this scans EVERY line, groups the offenders by event/tool, and prints the repair
# rule. Exit 1 when any line is malformed, so a cron or a gate can watch it.
function Show-JournalFsck {
  $bad = [Collections.Generic.List[object]]::new()
  $tot = 0
  foreach ($jf in @(Get-JournalFiles)) {
    if (-not (Test-Path -LiteralPath $jf)) { continue }
    foreach ($ln in [IO.File]::ReadLines($jf)) {
      $tot++
      $i = $ln.IndexOf('"ts":"')
      if ($i -lt 0) { continue }
      $v = $ln.Substring($i + 6, [math]::Min(19, $ln.Length - $i - 6))
      if ($v -match '^\d{4}-\d{2}-\d{2}T') { continue }
      $o = try { $ln | ConvertFrom-Json -DateKind String } catch { $null }
      $bad.Add([pscustomobject]@{ ts = $v.TrimEnd('"'); event = "$(JProp $o 'event')"; tool = "$(JProp $o 'tool')"; repo = "$(JProp $o 'repo')" })
    }
  }
  if ($Json) {
    [pscustomobject]@{
      lines = $tot; malformed = $bad.Count
      byEvent = @($bad | Group-Object event | Sort-Object Count -Descending | ForEach-Object { @{ event = $_.Name; n = $_.Count } })
      byTool = @($bad | Group-Object tool | Sort-Object Count -Descending | ForEach-Object { @{ tool = $_.Name; n = $_.Count } })
      samples = @($bad | Select-Object -First 10)
    } | ConvertTo-Json -Depth 5
    if ($bad.Count) { exit 1 } else { exit 0 }
  }
  Write-Output ("== journal-fsck: {0} line(s), {1} with a malformed ``ts``" -f $tot, $bad.Count)
  foreach ($g in @($bad | Group-Object event | Sort-Object Count -Descending)) { Write-Output ("   {0} x{1}" -f $g.Name, $g.Count) }
  if ($bad.Count) {
    Write-Output '   repair: set `ts` to the ISO time the stamp encodes (yyyyMMdd-HHmmss -> ISO) and keep the raw stamp under `stamp`; the writers now reject a non-ISO `ts` at write time.'
    exit 1
  }
  exit 0
}

function Show-Since {
  $repo = Get-RepoInfo $Repo
  if (-not $repo) { throw 'agentq since: not in a git repo' }
  $from = (Now).AddHours(-$Hours)
  Write-Output "== agentq journal for $($repo.Name), last $Hours h"
  $items = @(Read-Journal 0 $from $repo.Name) | Where-Object { (JProp $_ 'event') -notin 'queued', 'reap' }
  if ($script:JrnlBad) { Write-Output ("== NOTE {0} journal line(s) in this repo's window carry a malformed ``ts`` and were skipped (see: agentq journal-fsck)" -f $script:JrnlBad) }
  if ($items) { $items | ForEach-Object { Format-Entry $_ } } else { Write-Output '(no entries)' }
  # The NAME, not $Repo: `$repo = Get-RepoInfo $Repo` above overwrote $Repo itself (PowerShell variable
  # names ignore case), so by here $Repo is the repo OBJECT and Get-RepoInfo would be handed a
  # PSCustomObject, fail its `git -C` and return $null - which is how the hint first shipped silent
  # (test-agentq-prewarm-verb.ps1, 2026-11-25).
  Show-PrewarmHint $repo.Name
  Write-Output "== git log origin (last $Hours h)"
  Invoke-GitNet @('-C', $repo.Top, 'fetch', '-q') | Out-Null
  # ONE log spawn, not two: `@{u}` asks git for the upstream itself and the separate
  # `rev-parse --abbrev-ref '@{u}'` existed only to choose the NEXT spawn's argument -- a whole process
  # whose output was never printed. The fallback keeps the no-upstream case at the same two spawns as
  # before (log fails, log HEAD succeeds), so this only ever removes one. `since` is the first call of
  # nearly every task boot, so the saving is paid fleet-wide (agentq round 4).
  $sinceArg = "--since=$([int]($Hours * 60)) minutes ago"
  $fmtArg = '--format=%h %ad %an %s'
  $dtArg = "--date=format:%m-%d %H:%M"
  & git -C $repo.Top log '@{u}' $sinceArg $fmtArg $dtArg -n 60 2>$null
  if ($LASTEXITCODE) { & git -C $repo.Top log HEAD $sinceArg $fmtArg $dtArg -n 60 }
  Write-Output '== live queues'
  Show-Status
}

# ---- prewarm (2026-11-25) -----------------------------------------------------------------------
# A suspended cloud workspace pays ~41 s of resume on the FIRST job that needs it (measured), and
# nothing in the queue announces that cost beforehand. prewarm-cloud.ps1 removes it by resuming a
# workspace while the journal shows the repos it serves are working; this verb is the agent-facing way
# in, so an agent does not have to know the script exists.
function Invoke-Prewarm {
  $tool = Join-Path $PSScriptRoot 'prewarm-cloud.ps1'
  if (-not (Test-Path -LiteralPath $tool)) { [Console]::Error.WriteLine("agentq prewarm: $tool is missing (install drift - ps/install.ps1 mirrors it)"); exit 2 }
  $named = @{}
  if ($Ws) { $named['Ws'] = "$Ws" }
  # No -Ws: name the repo we are in, so a bare `agentq prewarm` acts for this workspace instead of
  # falling back to the tool's own default repo.
  if (-not $Ws) { $here = Get-RepoInfo $Repo; if ($here) { $named['Repo'] = $here.Name } }
  if ($All) { $named['All'] = $true }
  if ($PrewarmReport) { $named['Report'] = $true }
  if ($PrewarmOff) { $named['Off'] = $true }
  if ($Quiet) { $named['Quiet'] = $true }
  $pairs = @{ ActivityMin = $ActivityMin; MaxResumesPerDay = $MaxResumesPerDay; WaitSec = $PrewarmWaitSec; MaxTickSec = $MaxTickSec; ReportDays = $ReportDays; VmState = $VmState; Gcloud = $GcloudExe; Root = $PrewarmRoot; ConfigPath = $PrewarmConfig; TickLog = $PrewarmTickLog }
  foreach ($k in @($pairs.Keys | Sort-Object)) { if ($null -ne $pairs[$k] -and "$($pairs[$k])" -ne '') { $named[$k] = "$($pairs[$k])" } }
  # In-process on purpose: this runs on a schedule where the common outcome is "nothing to do", so a
  # second pwsh start (~400 ms) would be most of the tick. Splatted as a HASHTABLE: an array splat is
  # positional, and `'-ActivityMin','42'` then binds "-ActivityMin" to the third parameter's int
  # (measured by test-agentq-prewarm-verb.ps1, which the array form failed).
  & $tool @named
  if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

# Where a repo runs in the cloud, and whether that workspace is asleep. Read from agentq-config.json
# (cloudWorkspaces + cloudRegistry) rather than duplicated, so a moved workspace is moved once.
function Get-PrewarmConfig {
  if ($script:PrewarmCfg) { return $script:PrewarmCfg }
  $path = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
  $wsmap = @{}; $reg = @{}
  try {
    if (Test-Path -LiteralPath $path) {
      $c = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
      $m = $c.PSObject.Properties['cloudWorkspaces']
      if ($m -and $m.Value) { foreach ($x in $m.Value.PSObject.Properties) { $wsmap[$x.Name] = "$($x.Value)" } }
      $r = $c.PSObject.Properties['cloudRegistry']
      if ($r -and $r.Value) { foreach ($x in $r.Value.PSObject.Properties) { $reg[$x.Name] = @{ project = "$($x.Value.project)"; zone = "$($x.Value.zone)" } } }
    }
  } catch { }
  $script:PrewarmCfg = @{ workspaces = $wsmap; registry = $reg }
  $script:PrewarmCfg
}

# The state of one workspace, cached for five minutes. `since` is the first call of nearly every task,
# so an uncached describe would add a gcloud round-trip to all of them for a fact that changes on the
# order of minutes. The cache stores EPOCH SECONDS, not the ISO string: ConvertFrom-Json returns a
# [DateTime] whose printed form is culture-shaped, and comparing those silently failed once already
# (prewarm-cloud.ps1, 2026-11-25).
function Get-PrewarmVmStatus([string]$ws) {
  $cfg = Get-PrewarmConfig
  $reg = $cfg.registry[$ws]
  if (-not $reg) { return '' }
  $f = Join-Path (Join-Path $Root 'prewarm') "vmstate-$ws.json"
  $nowSec = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  # CACHE ONLY - never a live call. This function runs inside `agentq since`, `jobs` and `wait-job`, the
  # first commands of a task, and an unbounded `gcloud instances describe` there turns a hint into a hang:
  # measured 2026-11-25, one suite run took 6 minutes instead of 52 seconds because every hint call paid a
  # real gcloud. prewarm-cloud.ps1 -All rewrites this file for every workspace on each 20-minute tick, so
  # the worst case is a recommendation a later measure proves unnecessary - and `agentq prewarm` measures
  # again before it acts, so a stale SUSPENDED can only waste one command. Anything older than 30 minutes
  # is unknown, and unknown is silent: a hint that fires on the healthy path is noise, and noise is how
  # agents learn to skip a block of output.
  try {
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    $c = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
    if ($null -eq $c.atSec) { return '' }
    if (($nowSec - [int64]$c.atSec) -gt 1800) { return '' }
    "$($c.status)"
  } catch { '' }
}

# One line, and only when the workspace is actually SUSPENDED. A hint that fires on the healthy path is
# noise, and noise is how agents learn to skip a section of the output.
function Show-PrewarmHint([string]$repoName) {
  if (-not $repoName) { return }
  $cfg = Get-PrewarmConfig
  $ws = "$($cfg.workspaces[$repoName])"
  if ($env:AGENTQ_PREWARM_DEBUG) { [Console]::Error.WriteLine("prewarm-hint: repo='$repoName' ws='$ws' cfgPath='$(if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' })' maps=$($cfg.workspaces.Count) regs=$($cfg.registry.Count) root='$Root'") }
  if (-not $ws) { return }
  if ((Get-PrewarmVmStatus $ws) -ne 'SUSPENDED') { return }
  Write-Output '== workspace'
  Write-Output "note: ws-$ws is SUSPENDED and $repoName runs there - the next cloud job pays ~41 s to resume it."
  Write-Output "      Warm it now (about 15 s, agentq does it for you): agentq prewarm -Ws $ws"
}

function Set-Mark {
  if (-not $Resource -or -not $State) { throw 'agentq mark -Resource <r> -State frozen|blocked|clear -Reason "..."' }
  $repo = Get-RepoInfo $Repo
  $res = Resolve-Resource $Resource $repo
  $f = Join-Path $MDir ((Safe $res) + '.json')
  if ($State -eq 'clear') {
    if (-not $Reason) { throw 'agentq mark -State clear needs -Reason (why it is safe again)' }
    Remove-Item $f -Force -ErrorAction SilentlyContinue
    Write-Journal @{ event = 'unmark'; resource = $res; reason = $Reason }
    Write-Output "cleared $res"; return
  }
  if ($State -notin 'frozen', 'blocked') { throw '-State must be frozen, blocked or clear' }
  if (-not $Reason) { throw 'agentq mark needs -Reason (other agents will read it)' }
  $m = [ordered]@{ resource = $res; state = $State; reason = $Reason; session = $Session; at = (Iso (Now)) }
  [IO.File]::WriteAllText($f, ($m | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
  Write-Journal @{ event = 'mark'; resource = $res; state = $State; reason = $Reason }
  Write-Output "$res marked $State"
}

function Invoke-Break {
  if (-not $Resource -or -not $Reason) { throw 'agentq break -Resource <r> [-Id <ticket>] -Reason "..."' }
  $repo = Get-RepoInfo $Repo
  $res = Resolve-Resource $Resource $repo
  $targets = @(Read-Tickets $res | Where-Object { -not $Id -or $_.id -eq $Id })
  # Without -Id, break only when the choice is unambiguous. "First ticket" once removed a live,
  # healthy holder instead of the STALE one next to it (2026-09-30).
  if (-not $Id -and $targets.Count -gt 1) {
    $list = ($targets | ForEach-Object { "$($_.id) $($_.session) '$($_.purpose)'" }) -join '; '
    [Console]::Error.WriteLine("agentq: $res has $($targets.Count) tickets - pass -Id <ticket>: $list")
    exit 2
  }
  if (-not $targets) { Write-Output "nothing to break on $res"; return }
  foreach ($t in $targets) {
    $alive = Test-Alive $t
    Remove-Ticket $t "$Reason$(if ($alive) { " (holder pid $($t.pid) was still ALIVE)" })" 'break'
    Write-Output "broke ticket $($t.id) on $res (held by $($t.session) '$($t.purpose)', alive=$alive)"
  }
}

# ---- workspaces (ADR 0007, DEVBOX D6): a project is ACTIVE in one place at a time --------------
# One record per workspace in <system store>/workspaces/<name>.json: holder user + host + purpose. take by
# the same user@host renews; a different holder is refused (exit 3) unless -Force -Reason (journaled, the
# previous holder is named). release by the holder (or -Force -Reason). The record is the arbiter devsync
# and the devbox consult before syncing; it says nothing about files, git stays the source of truth.
function Invoke-Workspace {
  $wd = Join-Path $SysRoot 'workspaces'
  if (-not (Test-Path -LiteralPath $wd)) { New-Item -ItemType Directory -Force $wd | Out-Null }
  $who = "$([Environment]::UserName)@$(if ($env:AGENTQ_CLIENT_HOST) { $env:AGENTQ_CLIENT_HOST } else { [Environment]::MachineName })"
  $sub = if ($Sub) { $Sub } else { 'list' }
  if ($sub -eq 'list') {
    $rows = @(Get-ChildItem -LiteralPath $wd -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { try { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -DateKind String } catch { $null } } | Where-Object { $_ })
    if ($Json) { ConvertTo-Json -InputObject @($rows) -Depth 4; return }
    if (-not $rows) { Write-Output '== WORKSPACES: none active'; return }
    Write-Output '== WORKSPACES'
    $rows | Format-Table name, holder, purpose, since -AutoSize | Out-String -Width 200 | Write-Output
    return
  }
  if (-not $WsName -or $WsName -notmatch '^[a-z0-9][a-z0-9._-]{0,63}$') { throw "agentq workspace ${sub}: -Name <lowercase workspace name> is required" }
  $f = Join-Path $wd "$WsName.json"
  With-Mutex "workspace-$WsName" {
    $cur = if (Test-Path -LiteralPath $f) { try { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String } catch { $null } } else { $null }
    switch ($sub) {
      'take' {
        if ($cur -and $cur.holder -ne $who) {
          if (-not $Force -or -not $Reason -or $Reason.Length -lt 8) {
            [Console]::Error.WriteLine("agentq: workspace $WsName is ACTIVE at $($cur.holder) since $($cur.since) ('$($cur.purpose)'). Flush + release it there first, or -Force -Reason '<why>'.")
            exit 3
          }
          Write-Journal @{ event = 'workspace-steal'; resource = "workspace:$WsName"; from = $cur.holder; to = $who; reason = $Reason }
        }
        $rec = [ordered]@{ name = $WsName; holder = $who; purpose = $(if ($Purpose) { $Purpose } else { '' }); since = $(if ($cur -and $cur.holder -eq $who) { $cur.since } else { Iso (Now) }); renewed = (Iso (Now)); session = $Session }
        Write-JsonAtomic $f $rec
        if (-not $cur -or $cur.holder -ne $who) { Write-Journal @{ event = 'workspace-take'; resource = "workspace:$WsName"; holder = $who; purpose = $rec.purpose } }
        Write-Output "workspace $WsName active at $who"
      }
      'release' {
        if (-not $cur) { Write-Output "workspace $WsName was not active"; return }
        if ($cur.holder -ne $who -and -not ($Force -and $Reason -and $Reason.Length -ge 8)) {
          [Console]::Error.WriteLine("agentq: workspace $WsName is held by $($cur.holder), not $who (-Force -Reason '<why>' to release it anyway)"); exit 3
        }
        Remove-Item -LiteralPath $f -Force
        Write-Journal @{ event = 'workspace-release'; resource = "workspace:$WsName"; holder = $cur.holder; by = $who; reason = $(if ($Reason) { $Reason } else { '' }) }
        Write-Output "workspace $WsName released"
      }
      default { throw "agentq workspace: sub-verb must be take|release|list (got '$sub')" }
    }
  }
}

function Invoke-Acquire {
  $repo = Get-RepoInfo $Repo
  $res = Resolve-Resource $Resource $repo
  if (-not $Purpose) { throw 'agentq acquire: -Purpose is required' }
  Assert-NotMarked $res
  $t = New-Ticket $res $Purpose "$($Rest -join ' ')" ($repo.Top)
  Write-Journal @{ event = 'queued'; resource = $res; ticket = $t.id; purpose = $Purpose }
  if ($NoWait) {
    $live = @(Get-Live $res)
    if ([array]::IndexOf(@($live | ForEach-Object id), $t.id) -ge (Get-Capacity $res)) {
      Remove-Ticket $t 'busy (-NoWait)' 'giveup'
      [Console]::Error.WriteLine("agentq: $res is busy (-NoWait gave up at once).")
      [Console]::Error.WriteLine("  next: drop -NoWait to queue, or agentq eval -Resource '$res' -Purpose '<what you want to do>' for a verdict + the exact command.")
      exit 3
    }
  } else { Wait-Turn $t $TimeoutMin $null }
  Write-Journal @{ event = 'start'; resource = $res; tickets = @($t.id); purpose = $Purpose }
  Write-Output $t.id
}

function Invoke-Release {
  $repo = Get-RepoInfo $Repo
  $res = Resolve-Resource $Resource $repo
  $t = @(Read-Tickets $res | Where-Object { $_.id -eq $Id })
  # perf (agentq-perf.ps1): `release` is the NORMAL end of an `acquire` - the caller took the ticket, did
  # its work and hands it back - so the outcome is 'done' with exit 0, exactly as the journal line below
  # says. Recording it as an abnormal end would make every long-running acquire (a deploy, a pre-gate)
  # count as a failure in the report's fail column.
  foreach ($x in $t) { Complete-TicketRun $x 'done' 0 }
  foreach ($x in $t) { Remove-Item -LiteralPath $x.file, "$($x.file).hb" -Force -ErrorAction SilentlyContinue }
  Write-Journal @{ event = 'done'; resource = $res; ticket = $Id; exit = 0 }
}

. (Join-Path $PSScriptRoot 'agentq-v2.ps1')
# Directed agent-to-agent messages (ask/reply/inbox + the inbox notice below). Loaded unconditionally so the
# notice can run on any working verb, not only on the three message verbs.
. (Join-Path $PSScriptRoot 'agentq-msgs.ps1')
# Per-run lane timing (agentq-perf.ps1). Loaded UNCONDITIONALLY, not only for the `perf` verb: its
# recorder is called from six ticket-removal sites in this file and agentq-v2.ps1, and a missing
# `Complete-TicketRun` would throw from INSIDE a `finally` - replacing the real error and breaking the
# very run it was meant to measure. Verified no read-only verb can reach a removal (Get-Live only reaps
# when $script:ReadOnly is off), so the conditional form would work today; the unconditional one cannot
# break tomorrow. The module's own top level is pre-initialised for the same reason.
. (Join-Path $PSScriptRoot 'agentq-perf.ps1')
if (-not $script:ReadOnly -and $Verb.ToLowerInvariant() -notin 'renew', 'lease-check', 'prune', 'probe', 'slo', 'eval', 'feedback', 'who', 'unlease', 'sweep', 'reap', 'break', 'quarantine') { Renew-ForCwd }
# B1 (2026-12-24): a call that JUDGES a lease (unlease of another session's slot - the scheduled reaper's call -
# sweep, reap, break, quarantine) must not renew the lease it is judging: with `-Repo <slot>` the breaker's own
# call touched the very heartbeat that decides whether the holder is alive.
# Session renewal only for verbs that mean "this agent is working"; maintenance verbs (sweep, break,
# unlease, metrics, rotate) from the same session must not keep a lease alive they are judging.
if ($Verb.ToLowerInvariant() -in 'run', 'commit', 'publish', 'land', 'note', 'acquire', 'release', 'bump', 'propose', 'lease', 'backup', 'since') { Renew-ForSession }
# B1 (2026-12-24, ADR 0017): the holder SESSION's heartbeat, <SysRoot>/sessions/<session>.beat. A lease's owner
# pid is the agent HOST (one shared `copilot` server per app instance, or a detached task's shell that exits at
# once), so "pid gone" is not "holder gone": 2026-12-24 03:10Z the reaper freed 13 of 15 leases after an app
# restart, every holder still working. Every working agentq call of a harness conversation (Copilot / Claude
# Code / Codex ids - stable across tool calls and host restarts) touches this file, and Read-LeasesUncached
# keeps a lease of that session alive while it is fresher than the lease's own idle threshold. Only harness ids:
# AGENTQ_SESSION / term-<pid> / nostable-<pid> keys are per process or per test, and a beat under them would
# keep a fixture's "dead" holder alive. Read-only verbs keep their no-write contract (`since` already renews).
function Get-SessionBeatFile([string]$s) { Join-Path (Join-Path $SysRoot 'sessions') ((Safe $s) + '.beat') }
function Touch-SessionBeat {
  if ($script:SessionSource -notin 'COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID') { return }
  try {
    $f = Get-SessionBeatFile $Session
    $d = Split-Path -Parent $f
    if (-not [IO.Directory]::Exists($d)) { [void][IO.Directory]::CreateDirectory($d) }
    if (-not [IO.File]::Exists($f)) { [IO.File]::WriteAllText($f, "$Session") }
    [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow)
  } catch {}
}
if (-not $script:ReadOnly -or $Verb.ToLowerInvariant() -eq 'since') { Touch-SessionBeat }
# A notice is consumed when shown, so a read-only verb leaves it for the next working call
# (`status` lists the losses of the last 24 h from the journal anyway).
if (-not $script:ReadOnly -and $Verb.ToLowerInvariant() -notin 'lease-check', 'inbox') { Show-LeaseNotices; Show-MessageNotices }

# Agent registry (S18-09, 2026-10-17). Every agentq call records WHO called: the session, the AI
# client (from env + the process ancestry), the app that owns the shell, the repo and the last
# purpose, in coord/agents/<session>.json. Readers (Vitals, the hub) join it with tickets and
# leases by `session`, so "this build belongs to that Copilot Chat in that VS Code window" is a
# lookup, not a guess. Hooks are the trust surface and not ours to edit; this path is.
function Get-AgentClient {
  if ($env:AGENTQ_CLIENT) { return $env:AGENTQ_CLIENT }
  if ($env:CLAUDECODE -or $env:CLAUDE_CODE_ENTRYPOINT) { return 'claude-code' }
  if ($env:CODEX_SANDBOX -or $env:CODEX_HOME -or $env:CODEX_MANAGED_BY_NPM) { return 'codex' }
  if ($env:CODAI_AGENT -or $env:CODAI_SESSION_ID) { return 'codai' }
  if ($env:COPILOT_AGENT -and $env:TERM_PROGRAM -eq 'vscode') { return 'vscode-copilot' }
  if ($env:COPILOT_AGENT -or $env:COPILOT_SESSION_ID) { return 'copilot-cli' }
  if ($env:TERM_PROGRAM -eq 'vscode') { return 'vscode' }
  $null
}
function Register-Agent {
  if ($env:AGENTQ_NO_REGISTRY -eq '1') { return }
  try {
    $dir = Join-Path $Root 'agents'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $f = Join-Path $dir ((Safe $Session) + '.json')
    # ancestry: shell = our parent; app = first ancestor that is a known AI host (<= 8 hops, ~20 ms each)
    $me = Get-Process -Id $PID -ErrorAction Stop
    $shell = $me.Parent; $app = $null; $p = $shell; $hops = 0
    $hosts = '^(Code - Insiders|Code|codai-desktop|copilot|copilot-runtime|claude|Claude|codex|Cursor|Windsurf|WindowsTerminal)$'
    while ($p -and $hops -lt 8) { if ($p.ProcessName -match $hosts) { $app = $p; break }; $p = $p.Parent; $hops++ }
    $prev = $null
    if (Test-Path -LiteralPath $f) { try { $prev = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable } catch {} }
    $repoName = try { (Get-RepoInfo $Repo).Name } catch { $null }
    $client = Get-AgentClient
    if (-not $client -and $app) { $client = switch -regex ($app.ProcessName) { '^codai' { 'codai' } '^copilot' { 'copilot-cli' } '^(claude|Claude)$' { 'claude-code' } '^codex$' { 'codex' } '^Code' { 'vscode' } default { $null } } }
    $rec = [ordered]@{
      v = 1; session = $Session; client = $client
      # The chat is the identity a human can act on (two chats of one window share `session`). Additive:
      # $null when unknown, and every reader that ignores it is unaffected.
      chat = $(if (Get-Command Get-CurrentChatId -ErrorAction SilentlyContinue) { try { Get-CurrentChatId } catch { $null } } else { $null })
      app = $(if ($app) { $app.ProcessName } else { $null }); appPid = $(if ($app) { $app.Id } else { $null })
      appStart = $(if ($app) { Iso $app.StartTime } else { $null })
      shellPid = $(if ($shell) { $shell.Id } else { $null }); shellStart = $(if ($shell) { Iso $shell.StartTime } else { $null })
      model = $(if ($env:COPILOT_MODEL) { $env:COPILOT_MODEL } elseif ($env:COPILOT_PROVIDER_WIRE_MODEL) { $env:COPILOT_PROVIDER_WIRE_MODEL } else { $null })
      cwd = (Get-Location).Path; repo = $repoName
      firstSeen = $(if ($prev -and $prev.firstSeen) { "$($prev.firstSeen)" } else { Iso (Now) }); lastSeen = Iso (Now)
      calls = $(if ($prev -and $prev.calls) { [int]$prev.calls + 1 } else { 1 })
      lastVerb = $Verb.ToLowerInvariant(); lastPurpose = $(if ($Purpose) { $Purpose } elseif ($prev) { $prev.lastPurpose } else { $null })
      host = [Environment]::MachineName; user = [Environment]::UserName
    }
    $tmp = "$f.$PID.tmp"
    [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)); Move-Item -Force -LiteralPath $tmp -Destination $f
  } catch {}
}
if (-not $script:ReadOnly -and $Verb.ToLowerInvariant() -notin 'since', 'help', 'prune', 'probe', 'slo', 'sweep', 'eval', 'feedback', 'who') { Register-Agent }

# One journal line per process when the session key had to fall back to a process-scoped token
# (identity program, 2026-11-30). It sits HERE, not inside the identity function: that runs before
# Write-Journal is defined, and a coordination record that cannot be written is not a record.
if ($script:SessionUnstable -and -not $script:SessionUnstableLogged) {
  $script:SessionUnstableLogged = $true
  Write-Journal @{ event = 'session-unstable'; resource = "session:$Session"; session = $Session; reason = 'no agent host found in the ancestor chain; this session key is process-scoped (nostable-<pid>-<start>) and must not be treated as a stable identity' }
}

# ---- help: ONE source of truth for discovery ------------------------------------------------
# Every verb in the switch below MUST have an entry here (tests/test-agentq-help.ps1 asserts it by
# parsing both from this file). `agentq help` is the index an agent reads in one step; `agentq help
# <verb>` is the usage. This is why `run` is the only verb an agent needs to remember.
$script:AqHelp = [ordered]@{
  'run' = @{ g = 'Queue & run'; u = 'run -Resource <build|install|commit|deploy:<target>|slot:<repo>:<slot>|any name> -Purpose "why" [-- <cmd>] [-Lane interactive|quick|gate|heavy|batch] [-Priority -50..50] [-MinFreeGB 12] [-TimeoutMin n] [-Where local|cloud|auto] [-Ws <ws>] [-NoWait]'; d = 'queue for a resource, hold it, run the command, release; a cloud run also leaves runs/<jobid>.log and one row in the repo run journal (docs/RUNS.md or RUNS.md), idempotent by job id'; e = 'agentq run -Resource build -Purpose "typecheck" -- pnpm typecheck' }
  'acquire' = @{ g = 'Queue & run'; u = 'acquire -Resource R [-Purpose p] [-Capacity n] [-NoWait]'; d = 'low-level: take one ticket and print its id (scripting; `run` does this for you)'; e = 'agentq acquire -Resource build:codai' }
  'release' = @{ g = 'Queue & run'; u = 'release -Resource R -Id <ticket> [-Reason "..."]'; d = 'low-level: give back a ticket taken with `acquire`'; e = 'agentq release -Resource build:codai -Id 93f6512f' }
  'status' = @{ g = 'Queue & run'; u = 'status [<repo>] [-All] [-Json]'; d = 'who holds what, waiters, stale, marks, leases, releases, load'; e = 'agentq status --json | ConvertFrom-Json' }
  'identity' = @{ g = 'Queue & run'; u = 'identity [-All] [-Json]'; d = 'MY identity tuple (session, chat, subagent) and everything my session holds: each slot with the CHAT bound to it, each lane with the chat waiting in it. Session = the WINDOW (shared by every terminal, chat and subagent), chat = the conversation. Read-only; -All prints every session so a foreign holder can be attributed'; e = 'agentq identity -All' }
  'log' = @{ g = 'Queue & run'; u = 'log [-Last 30] [-All] [-Json]'; d = 'recent journal: queued/start/done/fail/break/mark/note/commit'; e = 'agentq log -Last 20' }
  'since' = @{ g = 'Queue & run'; u = 'since [-Hours 12] [-Json]'; d = 'what changed in this repo: journal + git log'; e = 'agentq since -Hours 4' }
  'journal-fsck' = @{ g = 'Queue & run'; u = 'journal-fsck [-Json]'; d = 'scan the whole coord journal for a line with a malformed `ts` (the 2026-11-29 crash class): groups the offenders by event/tool and prints the repair rule. Read-only; exits 1 when any line is malformed (a cron/gate can watch it)'; e = 'agentq journal-fsck -Json' }
  'prewarm' = @{ g = 'Queue & run'; u = 'prewarm [-Ws <ws>] [-Repo <r>] [-All] [-ActivityMin n] [-MaxResumesPerDay n] [-MaxTickSec n] [-Report] [-ReportDays n] [-Off] [-Quiet]'; d = 'resume a suspended warm workspace BEFORE the job that needs it, so the ~41 s resume is not paid by the first cloud gate; only SUSPENDED acts, only while this repo is working, capped per workspace per day; -All ticks every workspace (one describe each, newest activity first), -MaxTickSec stops a tick that is over budget, -Report reads the journal and says what the wakes bought'; e = 'agentq prewarm -All   |   agentq prewarm -Report' }
    'cloud' = @{ g = 'Queue & run'; u = 'cloud autoscale [-Ws <ws>] [-All] [-Demand] [-Apply] [-Json] [-Quiet]  |  cloud status [-Ws <ws>] [-Json]'; d = 'autoscale: keep the devcloud fleet elastic - wake or create a same-group node when a queue forms, delete parked nodes past the reserve, refresh the loadmap placement reads, raise disk-low; status: the read-only workspace document (freeGB + group nodes)'; e = 'agentq cloud autoscale -Ws codai -Json   |   agentq cloud status -Ws codai' }
    'dev-ssh' = @{ g = 'Queue & run'; u = 'dev-ssh -Ws <ws> [-TimeoutMin n] [-Json] -- <remote cmd...>'; d = 'run ONE remote command on workspace VM ws-<ws> through the bounded wrapper (bin\dev-ssh.ps1): IAP tunnel, backend-correct non-interactive flags, output captured and printed; exit 124 on timeout (only its own child killed), else the remote exit code'; e = 'agentq dev-ssh -Ws codai -- uname -a' }
  'note' = @{ g = 'Queue & run'; u = 'note -Message "..." [-Repo <r>]'; d = 'free-form journal entry: handoff, "do not touch X"'; e = 'agentq note -Message "handoff: do not touch apps/x until the migration lands"' }
  'lesson' = @{ g = 'Queue & run'; u = 'lesson -Message "..." [-Repo <r>] [-Kind <class>]'; d = 'record a durable, reusable lesson (symptom -> what you believed -> what proved it -> the fix) so future agents in this repo do not relearn it'; e = 'agentq lesson -Message "vertex 400s on lone surrogates after JSON.stringify: strip them post-stringify"' }
  'lessons' = @{ g = 'Queue & run'; u = 'lessons [-Repo <r>] [-Limit 30] [-Json]'; d = 'list recorded lessons, newest first (read-only)'; e = 'agentq lessons -Repo codai -Limit 10' }
  'timings' = @{ g = 'Queue & run'; u = 'timings [-Limit 5] [-Json] [-Top n] [-NoSlots] [-MaxLogsPerDir n] [-LogDir <dir>] [-WorktreeRoot <dir>]'; d = 'per-suite gate wall times, slowest LAST run first (read-only). By default it reads the CURRENT repo''s .copilot-tmp\build-logs AND every leased slot of it (<parent>\.wt\<repo>\<slot>\.copilot-tmp\{build-logs,<name>-gate}\*.log, newest-first, -MaxLogsPerDir per dir) - a land/release writes its gate log into its SLOT, so a repo with no shared-clone gate log still has newest timings in a slot; -NoSlots reads only the shared clone'; e = 'agentq timings -Limit 10 -Top 10' }
  'approve' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'approve -Paths a,b -Purpose "why" [-Hours 2] [-MaxMin 10] [-Json]'; d = 'ask the OWNER to approve an edit ticket: a window states exactly which paths it unlocks, and Approve mints it here (exit 0 approved, 3 denied, 4 recorded for the hub/phone with -MaxMin 0, 5 the mint failed, 7 no answer)'; e = 'agentq approve -Paths "packages/x/**" -Purpose "fix the guard"' }
  'ask' = @{ g = 'Queue & run'; u = 'ask -To <repo:<name>|session:<term-id>|slot:<repo>:<slot>|any|owner> -Message "..." [-Resource <r>] [-Repo <r>]'; d = 'ask another LIVE agent a question; prints how many agents the address reaches, and a negative answer is not silent'; e = 'agentq ask -To repo:agentq -Message "is ps/bin/agentq.ps1 free to edit for 20 min?"' }
  'reply' = @{ g = 'Queue & run'; u = 'reply -Id <msg id> -Message "..."'; d = 'answer an ask (the asker replying again reopens the thread)'; e = 'agentq reply -Id 01JCK2KB7XM0Q0YA3V6M9RPSKH -Message "yes, free to edit ps/bin/agentq.ps1 for 20 min"' }
  'inbox' = @{ g = 'Queue & run'; u = 'inbox [-All] [-Id <msg id>] [-Json]'; d = 'the open messages addressed to me (repo/session/slot/any); -Id prints the whole thread'; e = 'agentq inbox -Json' }
  'bump' = @{ g = 'Fairness & overrides (v3)'; u = 'bump [-Id <ticket> | -Session <id>] -By 20 -Reason "..."'; d = 'raise a waiting ticket in the scheduler order (MY ticket by default; -Session/-Id name one explicitly; cap bumpMax)'; e = 'agentq bump -By 20 -Reason "my land is starving"' }
  'burst' = @{ g = 'Fairness & overrides (v3)'; u = 'burst [-Resource build:machine] [-By 1] [-Minutes 30] -Reason "..."'; d = 'temporary extra slot, refused when RAM/commit headroom is under 2x the gate'; e = 'agentq burst -By 1 -Minutes 30 -Reason "gate at the ceiling"' }
  'propose' = @{ g = 'Fairness & overrides (v3)'; u = 'propose [-Reason "..."]'; d = 'diagnose my wait and APPLY safe remedies (break dead/STALE >2x, bump long waits, short burst)'; e = 'agentq propose' }
  'metrics' = @{ g = 'Fairness & overrides (v3)'; u = 'metrics [-Hours 24] [-Json]'; d = 'wait/hold p50/p90 per resource x lane x kind'; e = 'agentq metrics -Hours 24' }
  'probe' = @{ g = 'Fairness & overrides (v3)'; u = 'probe [-Force] [-Json]'; d = 'take a load sample now (start latency + seconds since input) -> == LOAD / == AGENTS'; e = 'agentq probe -Force' }
  'rotate' = @{ g = 'Fairness & overrides (v3)'; u = 'rotate'; d = 'archive the journal now (sweep does it above journalRotateMB)'; e = 'agentq rotate' }
  'commit' = @{ g = 'Commit'; u = 'commit -Purpose "why" -Message "type(scope): msg" -Paths a,b [-NoPush]'; d = 'add+commit ONLY those paths under commit:<repo>, trailers, fetch+merge+push with retry'; e = 'agentq commit -Purpose "fix the parser" -Message "fix(agentq): accept -help" -Paths ps/bin/agentq.ps1' }
  'mark' = @{ g = 'Marks'; u = 'mark -Resource R -State frozen|blocked|clear -Reason "..."'; d = 'freeze/block a resource: run and acquire refuse it and print the reason'; e = 'agentq mark -Resource deploy:codai:gateway -State frozen -Reason "incident: 500s since 08:12Z"' }
  'break' = @{ g = 'Marks'; u = 'break -Resource R [-Id <ticket>] -Reason "..."'; d = 'remove a stale/stuck/dead ticket (never a live, healthy holder)'; e = 'agentq break -Resource build:codai -Reason "holder pid is dead"' }
  'lease' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'lease -Purpose "why" [-Slot task-2|scratch-1|release] [-Branch b] [-Ref r] [-Wait [-MaxMin n]] [-Hold [-HoldMin n]] [-Exclusive]'; d = 'take a worktree slot; prints the path (exit 0). -Wait polls, exit 7 = bound expired, 3 = frozen. -Exclusive = own the worktree: never reuse a slot this session holds, never take one whose holder is still alive (deploy-clean)'; e = 'agentq lease -Purpose "long task" -Wait -MaxMin 5' }
  'claim' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'claim -LeaseId <id> -Claims "apps/x/**,packages/y/**"'; d = 'declare the paths my lease owns (advisory; replaces the list)'; e = 'agentq claim -LeaseId 489096df -Claims "ps/bin/**,ps/tests/**"' }
  'unlease' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'unlease -Repo <slot dir> [-Slot <slot>] -LeaseId <id> [-Reason "..."] [-Force -Reason "..."] [-ForceLive -Reason "..."]'; d = 'give the slot back (backs up anything unpushed first); a foreign break of a lease agentq does not judge stale is refused (exit 3) with or without -Force - a dead owner PID is not a dead holder, the holder SESSION is (ADR 0017); -Force is refused while the owner PROCESS is still alive; stealing a live one needs -ForceLive -Reason (journalled as lease-forcelive; a dirty slot is quarantined for its holder)'; e = 'agentq unlease -Repo "E:\gh\.wt\codai\scratch-1" -LeaseId 489096df' }
  'renew' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'renew [-LeaseId <id>] [-Repo <r>]'; d = 'refresh my lease heartbeat (a long job OUTSIDE the slot needs -Hold)'; e = 'agentq renew -LeaseId 489096df' }
  'recover' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'recover [-Repo r] [-Slot s] [-Ref <ref|sha|slot/stamp>] [-To <my slot path>] [-Apply [-WholeTree]]'; d = 'list the backups taken before a slot was reset / restore one: -Apply writes ONLY the backup''s own change, 3-way, onto your slot (work that landed since the backup is kept; result left unstaged; a conflict exits 5 naming the paths); -WholeTree writes the whole snapshot tree, only into a clean slot exactly at the backup''s parent; a take-over also notifies the previous holder'; e = 'agentq recover -Repo codai -Ref task-3/20261219-143012-ab12 -To "<path of your slot>" -Apply' }
  'sweep' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'sweep [-WhatIf] [-Json]'; d = 'reap dead/stale tickets and leases, rotate the journal, prune state'; e = 'agentq sweep -WhatIf' }
  'reap' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'reap [<repo>] [-All] [-Apply] [-Force [-Reason "..."] ] [-Json]'; d = 'release the REAPABLE leases (stale, or with -All idle past the idle bound) in one step, LOSSLESSLY (backup first, fails closed); dry run unless -Apply'; e = 'agentq reap -All -Apply -Reason "idle slots"  |  agentq reap  (dry run)' }
  'who' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'who [<repo>] [-Json]'; d = 'one line per lease: is this slot really in use, by whom, is the holder alive'; e = 'agentq who codai' }
  'quarantine' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'quarantine [-Repo r] [-Json]  |  quarantine -Repo r -Slot s -Lift -Reason "..." [-Force]'; d = 'list the slots kept OUT of allocation because a lease ended under its holder with uncommitted work in the tree (B2, ADR 0017); the holder takes one back AS IT IS with agentq lease -Slot <slot>; -Lift ends a quarantine by hand (backs the tree up first; refused while the tree is being written unless -Force)'; e = 'agentq quarantine  |  agentq quarantine -Repo codai -Slot task-10 -Lift -Reason "WS9 restored its work into task-3"' }
  'eval' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'eval -Resource <build:repo|install:repo|commit:repo|deploy:repo:target|slot:repo:slot> [-Sample] [-Json]'; d = 'instant verdict on preemption: PREEMPT-OK | WAIT | NEVER + the exact command to run'; e = 'agentq eval -Resource build:codai' }
  'feedback' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'feedback -Kind note|idea|bug|anomaly|praise -Message "..."'; d = 'tell the owner what worked or broke (journaled, shown on the hub)'; e = 'agentq feedback -Kind bug -Message "land queue hit p90 8h today"' }
  'lease-check' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'lease-check [-Json]'; d = 'diagnose my own lease binding (chat/session -> slot, liveness clock, work clock)'; e = 'agentq lease-check' }
  'backup' = @{ g = 'Slots & leases (ADR 0001/0012)'; u = 'backup -Path <worktree> [-Slot <name>] -Reason "..."'; d = 'proof-of-work snapshot of a slot -> refs/backup/... plus a bundle'; e = 'agentq backup -Path "E:\gh\.wt\codai\scratch-1" -Slot scratch-1 -Reason "before a reset"' }
  'land' = @{ g = 'Land & release (ADR 0001)'; u = 'land -Branch <topic> -Onto <dev|main> -Purpose "why" [-Gate "<cmd>"] [-Also a,b] [-Ref <ref>] [-Force] [-RebaseOnConflict] [-KeepSlot]'; d = 'land my branch: pre-gate the rebased result (my slot, or a scratch slot when started from the shared clone), then serialized merge+push (exit 5 conflict, a diverged local/origin topic or an empty land of a published topic; 6 pre-gate; 12 environment - the pre-push could not run its tool in this process, not a conflict). The topic is local vs origin/<topic> by ancestry; -Ref picks one explicitly (ADR 0017). Where config landReleaseSlot is on, a clean task slot whose topic is on origin goes back to the pool once the ticket queues; -KeepSlot keeps it (a stacked branch in the same slot)'; e = 'agentq land -Branch feat/x -Onto main -Purpose "ship" -Gate "pnpm typecheck"' }
  'publish' = @{ g = 'Land & release (ADR 0001)'; u = 'publish -Paths a,b -Message "type(scope): msg" -Purpose "why" [-Onto main] [-Base <ref>] [-Land] [-NoPush]'; d = 'commit my paths and, with -Land, land them in one step'; e = 'agentq publish -Paths ps/bin/agentq.ps1 -Message "fix(agentq): accept -help" -Purpose "why" -Onto main -Land' }
  'release-begin' = @{ g = 'Land & release (ADR 0001)'; u = 'release-begin -Repo <r> -Target <t> -Sha <sha> [-Ref r] [-Follow branch] [-OwnerPid n]'; d = 'deploy-clean opens a release run (supersede-aware; see ADR 0001)'; e = 'agentq release-begin -Repo codai -Target gateway -Sha <sha>' }
  'release-phase' = @{ g = 'Land & release (ADR 0001)'; u = 'release-phase -Phase <name> [-Unsafe]'; d = 'checkpoint of a release; a landing during a SAFE phase makes the next one exit 4 superseded'; e = 'agentq release-phase -Phase migrate' }
  'release-end' = @{ g = 'Land & release (ADR 0001)'; u = 'release-end -State done|failed|superseded'; d = 'close the release run'; e = 'agentq release-end -State done' }
  'release-cancel' = @{ g = 'Land & release (ADR 0001)'; u = 'release-cancel -Target <t> -Reason "..."'; d = 'abandon a release record, with a reason'; e = 'agentq release-cancel -Target gateway -Reason "superseded by the new deploy"' }
  'notify-landing' = @{ g = 'Land & release (ADR 0001)'; u = 'notify-landing -Repo <r> -Branch <b> [-Sha <sha>] [-Target <t>]'; d = 'tell running releases that a commit landed (called by commit/land)'; e = 'agentq notify-landing -Repo codai -Branch main -Sha <sha>' }
  'workspace' = @{ g = 'Cloud workspaces (devcloud F2)'; u = 'workspace take|release|list -Name <ws>'; d = 'register or look up a warm cloud workspace used by run -Where cloud'; e = 'agentq workspace list' }
  'prune' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'prune [-WhatIf] [-Days n] [-All] [-Json]'; d = 'remove state nobody needs any more (sweep runs it too)'; e = 'agentq prune -WhatIf' }
  'doctor' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'doctor [-All] [-Src <checkout>/ps] [-Json] [-Only <check[,check]>] [-Quiet]'; d = 'health report read-only; exit 1 when a check fails. -Only runs just those checks (an unknown name exits 2 and prints the valid list), -Quiet prints the findings only. checks: stale-index-lock, empty-package-store, install-drift, config-drift, install-proof, stale-install, dead-owner, lease-hygiene, dead-keeper, marks, machine-memory, state-size, scheduled-tasks, git-autosync, daemons, cloud-lanes, prewarm, chat-hint'; e = 'agentq doctor -Only cloud-lanes,install-drift -Quiet' }
  'slo' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'slo [-Hours 168] [-Json] [-Track]'; d = 'queue time, waits over 10 min, hook cost per day, slots lost with a live chat'; e = 'agentq slo -Hours 168' }
  'scale' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'scale [-Json]'; d = 'why N/N is not a small pool: the machine-wide slot room, its formula and the live numbers'; e = 'agentq scale' }
  'flakes' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'flakes [-Id <test key or substring> -Reason "why"]'; d = 'quarantine report; -Id lifts a quarantine'; e = 'agentq flakes' }
  'store' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'store [-State status|sync|query|rebuild] [-Id <event>] [-Repo <name>] [-Hours N]'; d = 'SQLite index of the journal + job registry (the JSONL stays the source of truth)'; e = 'agentq store -State status' }
  # 2026-11-28: per-run lane timing. The RECORDER has no verb of its own - it is called from the six
  # ticket-removal sites in this file and agentq-v2.ps1 - so `perf` is the READER, plus the one writing
  # form, -RefreshBaseline. Read-only otherwise, which is why 'perf' is in $script:ReadOnly above.
  'perf' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'perf [-Repo <name>] [-Lane <lane>] [-Since 90s|30m|48h|7d|2w] [-Top n] [-Slow] [-Trend] [-RefreshBaseline] [-FailOnRegression] [-Json]'; d = 'per-run timing from the perf store: one line per ticket removal (wait / hold / duration / exit / outcome) grouped by resource x lane, with p50/p90 against perf/baseline.json. Read-only; -Slow lists the slowest runs, -Trend compares the recent window with the older one, -RefreshBaseline is the ONLY writer of baseline.json, and -FailOnRegression exits 2 when a lane regressed (for a cron). AGENTQ_NO_PERF=1 disables recording entirely.'; e = 'agentq perf -Since 24h -Slow -Top 10' }
  # Deterministic, parameterised automations (recipes/*.json): a sequence of shell/agentq steps with NO
  # model and NO tokens. run journals a per-step timing + exit and stops on the first failure unless the
  # step says continueOnError; schedule registers the recipe on Windows Task Scheduler (the same hidden
  # launcher every other registrar uses); run --detach fires it as a registered background job.
  'recipe' = @{ g = 'Health (ADR 0003/0006/0009)'; u = 'recipe list | run <name> [-Param k=v ...] [--detach] | schedule <name> -Every 15m | unschedule <name>'; d = 'deterministic recipes: a named, parameterised sequence of steps (shell commands / agentq verbs) in recipes/*.json, with NO model. run validates params, runs each step in order, journals per-step timings + exit codes and stops on the first failure unless a step is continueOnError; schedule/unschedule drive a Windows scheduled task; --detach launches the run as a background job and prints its log path'; e = 'agentq recipe run perf-report -Param Since=48h' }
  # 2026-11-28: the tracking/resume verbs. Each is a ONE-LINE pass-through to tools/track.mjs, the single
  # implementation of the tracking store (the module resolves it as <root>\tools\track.mjs and never
  # reimplements a query), so `agentq trackers` prints the same bytes and returns the same exit code as
  # `node tools/track.mjs status`. Arguments arrive after `--`, the only channel this parser leaves alone.
  'trackers' = @{ g = 'Tracking'; u = 'trackers [scan [--roots <file>] [--health]] [push [-Hub <url>] [-KeyFile <path>] [-DryRun] [-Repo <name>] [-BatchBytes <n>]] [-- --json]'; d = 'tracker index: repo/item counts and drift (tools/track.mjs status); scan rebuilds the merged index from spec/machine-roots.json (--health also lists repos whose registry is on origin/main only); push uploads it to the Codwen hub, split under the gateway body cap'; e = 'agentq trackers -- --json  |  agentq trackers scan --health  |  agentq trackers push -DryRun' }
  'plan' = @{ g = 'Tracking'; u = 'plan -- set|show [--session <id>] [--goal s] [--json]'; d = 'the per-session plan record: goal, done means, next step, roster, jobs, todos; set without --session keys the plan to THIS chat when agentq can CONFIRM it (never a guess), which is what the resume hook re-injects on continue'; e = 'agentq plan -- set --goal "..."  |  agentq plan -- show --session <id>' }
  'task' = @{ g = 'Tracking'; u = 'task -- add|claim|next|block|done|show|list [flags]'; d = 'a claimable task; claim is atomic across agents, next skips open dependencies'; e = 'agentq task -- list --json' }
  'help' = @{ g = 'Help'; u = 'help [<verb>]'; d = 'this index, or one verb''s usage and an example'; e = 'agentq help land' }
}
# Identity read-back (owner program, 2026-11-30): answer "which CHAT holds which LANE and which SLOT" in
# one command. The SESSION key is the WINDOW (`term-<AgentHostPid>`): every terminal, every chat of that
# window and every subagent of those chats reports the same session, so a session alone cannot say who is
# holding a lane or a slot. What is unique per conversation is the CHAT id; it is recorded on the agent
# registry (Register-Agent) and on every journal line (Write-Journal) and on every queue ticket
# (New-Ticket), and a lease carries it in its `<lease>.json.chat` sidecar, written by the per-tool-call
# guard hook. This verb only reads that back - it never queues, never reaps, never renews.
# RESIDUAL, stated rather than hidden: the subagent column says what the ENVIRONMENT declares
# (CODAI_SUBAGENT), and nothing in this harness sets it yet, so a fan-out of subagents is legible only as
# "several chats of one session". Recording the parent on the hook side is an owner-ticket change.
function Get-IdentityChats([string]$LeaseFile) {
  $cf = "$LeaseFile.chat"
  if (-not [IO.File]::Exists($cf)) { return @() }
  try { return @(P ([IO.File]::ReadAllText($cf) | ConvertFrom-Json) 'chats' @() | ForEach-Object { "$_" } | Where-Object { $_ }) } catch { return @() }
}
function Get-LeaseIdentityRows {
  $out = @()
  $dir = Join-Path $Root 'leases'
  if (-not (Test-Path -LiteralPath $dir)) { return $out }
  foreach ($file in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
    $l = $null
    try { $l = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json } catch { continue }
    $created = ParseUtcOrNull (P $l 'created' $null)
    if (-not $created) { $created = $file.LastWriteTimeUtc }
    $out += [pscustomobject]@{
      session = "$(P $l 'session' '')"; chats = ((Get-IdentityChats $file.FullName) -join ',')
      repo = "$(P $l 'repo' '')"; slot = "$(P $l 'slot' '')"; role = "$(P $l 'role' '')"
      ageMin = [math]::Round(((Now) - $created).TotalMinutes, 1); purpose = "$(P $l 'purpose' '')"
    }
  }
  @($out | Sort-Object ageMin)
}
function Get-TicketIdentityRows {
  $out = @()
  $dir = Join-Path $Root 'queues'
  if (-not (Test-Path -LiteralPath $dir)) { return $out }
  foreach ($file in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
    $t = $null
    try { $t = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json } catch {
      $script:IdentitySkipped += "$(Split-Path (Split-Path $file.FullName -Parent) -Leaf)/$($file.Name) (unparsable)"
      continue
    }
    # A ticket always carries both fields (New-Ticket). Anything else in a queue folder - the scheduler's
    # `adaptive.json` capacity hint, a leftover `.tmp` - is NOT a lane row; it is counted and reported.
    if (-not (($t.PSObject.Properties.Name -contains 'resource') -and ($t.PSObject.Properties.Name -contains 'held'))) {
      $script:IdentitySkipped += "$(Split-Path (Split-Path $file.FullName -Parent) -Leaf)/$($file.Name)"
      continue
    }
    $created = ParseUtcOrNull (P $t 'created' $null)
    if (-not $created) { $created = $file.LastWriteTimeUtc }
    $out += [pscustomobject]@{
      resource = "$(P $t 'resource' '')"; state = $(if ([bool](P $t 'held' $false)) { 'holder' } else { 'waiter' })
      lane = "$(P $t 'lane' '')"; session = "$(P $t 'session' '')"; chat = "$(P $t 'chat' '')"
      ageMin = [math]::Round(((Now) - $created).TotalMinutes, 1); purpose = "$(P $t 'purpose' '')"
    }
  }
  @($out | Sort-Object ageMin)
}
function Show-Identity {
  $script:IdentitySkipped = @()
  $meChat = "$(Get-CurrentChatId)"
  $sub = ($env:CODAI_SUBAGENT -eq '1' -or $env:AGENTQ_FAIL_FAST -eq '1')
  $myLeases = @(Get-LeaseIdentityRows | Where-Object { $_.session -eq "$Session" })
  $myTickets = @(Get-TicketIdentityRows | Where-Object { $_.session -eq "$Session" })
  if ($Json) {
    [pscustomobject]@{
      me = [pscustomobject]@{ session = "$Session"; chat = $meChat; subagent = $sub; cwd = "$(Get-Location)"; host = "$([Environment]::MachineName)"; user = "$([Environment]::UserName)" }
      leases = $(if ($All) { Get-LeaseIdentityRows } else { $myLeases })
      tickets = $(if ($All) { Get-TicketIdentityRows } else { $myTickets })
      skipped = @($script:IdentitySkipped)
    } | ConvertTo-Json -Depth 5
    return
  }
  Write-Output '== me'
  Write-Output ("  session   {0}   (the WINDOW key: every terminal, chat and subagent of that window)" -f $Session)
  Write-Output ("  chat      {0}" -f $(if ($meChat) { $meChat } else { '(unknown - no hook wrote chats/.last.json in the last 30 s; set AGENTQ_CHAT_ID)' }))
  Write-Output ("  subagent  {0}" -f $(if ($sub) { 'yes' } else { 'no' }))
  Write-Output ("  cwd       {0}" -f (Get-Location))
  Write-Output ("  host      {0}/{1}" -f [Environment]::MachineName, [Environment]::UserName)

  $leases = if ($All) { Get-LeaseIdentityRows } else { $myLeases }
  $tickets = if ($All) { Get-TicketIdentityRows } else { $myTickets }
  Write-Output ''
  Write-Output ("== slots {0}" -f $(if ($All) { '(every session)' } else { '(mine)' }))
  if (-not $leases) { Write-Output '  (none)' }
  else {
    foreach ($l in $leases) {
      Write-Output ("  {0,-22} {1,-11} {2,-9} {3,7}m  chat {4,-34} {5}" -f "$($l.session)", "$($l.repo)/$($l.slot)", "$($l.role)", $l.ageMin, $(if ($l.chats) { $l.chats } else { '-' }), $l.purpose)
    }
  }
  Write-Output ''
  Write-Output ("== lanes {0}" -f $(if ($All) { '(every session)' } else { '(mine)' }))
  if (-not $tickets) { Write-Output '  (none)' }
  else {
    foreach ($t in $tickets) {
      Write-Output ("  {0,-24} {1,-7} {2,-7} {3,7}m  chat {4,-34} {5}" -f $t.resource, $t.state, $t.lane, $t.ageMin, $(if ($t.chat) { $t.chat } else { '-' }), $t.purpose)
    }
  }
  if (@($script:IdentitySkipped).Count) { Write-Output ("  (not a ticket, skipped: {0})" -f ((@($script:IdentitySkipped) | Select-Object -Unique) -join ', ')) }
  if (-not $All) { Write-Output '' ; Write-Output '(-All prints every session, subagents included, so a foreign holder can be attributed)' }
}
function Show-AgentqHelp([string]$For) {
  if ($For) {
    if ($script:AqHelp.Contains($For)) {
      $h = $script:AqHelp[$For]
      Write-Output "agentq $For - $($h.d)"
      Write-Output ''
      Write-Output "  usage:   agentq $($h.u)"
      if ($h.ContainsKey('e')) { Write-Output "  example: $($h.e)" }
      return
    }
    [Console]::Error.WriteLine("agentq: no verb '$For'")
  }
  Write-Output 'agentq - cross-agent coordination: builds, installs, commits, deploys, worktree slots.'
  Write-Output "  One verb to remember: run. Everything else: agentq help <verb>   (-h|-help|--help|-? also print this; 'agentq <verb> -help' = one verb; config: agentq-config.json)"
  $last = ''
  foreach ($k in $script:AqHelp.Keys) {
    $h = $script:AqHelp[$k]
    if ($h.g -ne $last) { Write-Output ''; Write-Output "== $($h.g)"; $last = $h.g }
    Write-Output ("  {0,-15} {1}" -f $k, $h.d)
  }
  Write-Output ''
  Write-Output 'READ-ONLY (never queue, never reap): status log since who metrics slo scale flakes doctor probe eval'
  Write-Output 'EXIT: 0 ok | 2 usage | 3 frozen/blocked/timeout | 4 release superseded | 5 land/recover conflict | 6 land pre-gate | 7 lease -Wait bound expired | 12 land environment failure (not a conflict)'
  Write-Output 'DESIGN: 4 ADRs in docs/adr (0001 slots/leases/land, 0002 v3 scheduler, 0007 system store, 0009 orchestrator)'
}

  # `agentq <verb> -h|-help|--help|-?` (the flag parsed above): show that verb's usage + example and exit 0.
  # Here, not in the parser, because Show-AgentqHelp is defined BELOW the parser. A verb with no help entry
  # still exits 2, like `agentq help <bogus>`.
  if ((Get-Variable -Name VerbHelp -Scope Script -ErrorAction SilentlyContinue) -and $script:VerbHelp) { Show-AgentqHelp $Verb; if (-not $script:AqHelp.Contains($Verb)) { exit 2 }; exit 0 }
switch ($Verb.ToLowerInvariant()) {
  # Agent-facing discovery mirror of $AqHelp. Keep the two in step (test-agentq-help.ps1 asserts it).
  'help' { Show-AgentqHelp $Sub; if ($Sub -and -not $script:AqHelp.Contains($Sub)) { exit 2 }; exit 0 }
  'run' { Invoke-Run }
  'commit' { Invoke-Commit }
  'status' { Show-Status }
  'identity' { Show-Identity }
  'log' { Show-Log }
  'since' { Show-Since }
  'journal-fsck' { Show-JournalFsck }
  'mark' { Set-Mark }
  'break' { Invoke-Break }
  'note' {
    if (-not $Message) { throw 'agentq note -Message "..."' }
    $repo = Get-RepoInfo $Repo
    Write-Journal @{ event = 'note'; resource = $(if ($repo) { "note:$($repo.Name)" } else { 'note' }); message = $Message; repo = $(if ($repo) { $repo.Name } else { '' }) }
    Write-Output 'noted'
  }
  # A durable lesson any future agent can read back (`agentq lessons`). Another journal event next to
  # `note`, so it inherits the hash chain and the hub mirror for free; -Kind is an optional free class
  # (it reuses the parser's existing 'kind' slot - feedback and a lesson never run in the same process).
  'lesson' {
    if (-not $Message) { throw 'agentq lesson -Message "..."' }
    $rawRepo = $Repo   # $repo/$Repo are ONE slot (PowerShell is case-insensitive); capture before Get-RepoInfo
    $repo = Get-RepoInfo $rawRepo
    # -Repo may be a path (resolved to its repo name) or a bare repo name; use the name literally then.
    $repoName = if ($repo) { $repo.Name } elseif ($rawRepo) { "$rawRepo".ToLowerInvariant() } else { '' }
    $entry = @{ event = 'lesson'; resource = $(if ($repoName) { "lesson:$repoName" } else { 'lesson' }); message = $Message; repo = $repoName }
    if ($FbKind) { $entry.kind = $FbKind }
    Write-Journal $entry
    Write-Output 'lesson recorded'
  }
  'lessons' {
    $rawRepo = $Repo
    $repo = Get-RepoInfo $rawRepo
    $name = if ($repo) { $repo.Name } elseif ($rawRepo) { "$rawRepo".ToLowerInvariant() } else { $null }
    # Read a generous window so the event filter sees enough lessons, keep the newest -Limit ($Last), then
    # reverse so the newest prints first (the help text promises "newest first"; the file order is oldest).
    $items = @(Read-Journal ([math]::Max($Last * 10, 400)) $null $name | Where-Object { (JProp $_ 'event') -eq 'lesson' } | Select-Object -Last $Last)
    [array]::Reverse($items)
    if ($Json) { $items | ConvertTo-Json -Depth 5 }
    elseif (-not $items) { Write-Output '(no lessons)' }
    else { $items | ForEach-Object { Format-Entry $_ } }
  }
  # The per-suite gate wall times, read back from the gate build logs (bin\agentq-timings.ps1). NOT called
  # from `status`: reading codai's ~2400 logs costs 18 s, and `status` is on the hot path of every agent
  # turn. Read-only - it only reads logs, which is why 'timings' is in $script:ReadOnly above.
  'timings' {
    $t = Join-Path $PSScriptRoot 'agentq-timings.ps1'
    if (-not (Test-Path -LiteralPath $t)) { throw "agentq timings: missing module $t" }
    $n = if ($Last -is [int] -and $Last -gt 0) { $Last } else { 5 }
    $argv = @('-NoProfile', '-File', $t, '-Last', "$n")
    if ($Json) { $argv += '-Json' }
    if ($TimingsExtra.Count) { $argv += $TimingsExtra }
    $out = @(& pwsh @argv 2>&1)
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Output "$_" }
    if ($code -eq 3) { Write-Output 'agentq timings: nothing recorded yet (no gate log has been read back)' }
    elseif ($code -ne 0) { throw "agentq timings: exit $code" }
  }
  # Per-run lane timing: the READER of the perf store (bin\agentq-perf.ps1, dot-sourced at the top of this
  # file because its recorder is called from six ticket-removal sites and a missing function would throw
  # from inside a finally). Read-only except the ONE writing form - `-RefreshBaseline` rewrites
  # perf\baseline.json - so that flag clears $script:ReadOnly for this call. Its other effect here is nil
  # (a read-only verb renews no session, reaps nothing, registers nothing); clearing it makes the arm say
  # what the flag means instead of leaving the module writing a file behind a read-only verb.
  'perf' {
    if ($RefreshBaseline) { $script:ReadOnly = $false }
    Show-Perf
    exit $script:PerfExit
  }
  # Deterministic recipes (agentq-recipes.ps1): params are validated by the module BEFORE any step runs.
  'recipe' { . (Join-Path $PSScriptRoot 'agentq-recipes.ps1'); Invoke-Recipe -ArgList $RecipeArgs; exit $script:RecipeExit }
  # Trust-surface work. An agent CANNOT mint an edit ticket itself: `rules-ticket.ps1 -Issue` refuses a
  # redirected console, which is the point. So this asks the OWNER in a window, and the WINDOW mints it -
  # it is the only process in the chain that owns a real console (bin\agentq-approve.ps1).
  'approve' {
    $a = Join-Path $PSScriptRoot 'agentq-approve.ps1'
    if (-not (Test-Path -LiteralPath $a)) { throw "agentq approve: missing module $a" }
    if (-not @($Paths).Count) { [Console]::Error.WriteLine('agentq approve: -Paths a,b is required (the exact paths the ticket must authorise)'); exit 2 }
    $argv = @('-NoProfile', '-File', $a, '-Paths', ($Paths -join ','))
    if ($Purpose) { $argv += @('-Purpose', "$Purpose") }
    if ($MaxMinGiven) { $argv += @('-MaxMin', "$MaxMin") }
    # $Hours defaults to 12 in THIS file (the `since -Hours 12` default) while a ticket lives at most
    # 2 h, so only an explicitly LOWER value is forwarded - otherwise the clamp would warn on every call.
    if ($Hours -lt 12) { $argv += @('-Hours', "$Hours") }
    if ($Json) { $argv += '-Json' }
    & pwsh @argv
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
  }
  # A directed channel between agents (agentq-msgs.ps1). Next to `note`, which has no addressee, no answer
  # and no notification: an agent that needs a decision from the agent next door asks instead of guessing.
  'ask' { Invoke-Ask }
  'reply' { Invoke-Reply }
  'inbox' { Show-Inbox }
  'acquire' { Invoke-Acquire }
  'release' { Invoke-Release }
  'workspace' { Invoke-Workspace }
  'bump' { Invoke-Bump }
  'burst' { Invoke-Burst }
  'propose' { Invoke-Propose }
  'metrics' { Show-Metrics }
  'rotate' { Invoke-RotateJournal -Force }
  # OQ-004: take a load sample now (the sync loop calls this path once a minute) and print the verdict.
  'probe' {
    $a = Get-AdmissionConfig
    $p = Invoke-LoadProbe $Root $(if ($Force) { 0 } else { [double]$a.everySec }) 12 $(if ($env:AGENTQ_PROBE_SRC) { $env:AGENTQ_PROBE_SRC } else { 'agentq' })
    $v = Get-LoadVerdict $p ([double]$a.probeMs) ([int]$a.window) ([double]$a.staleSec) (Get-AdmissionPressureCfg $a)
    $idle = if ($p) { $p['idleSec'] } else { $null }
    if ($Json) { [ordered]@{ probeMs = $v.last; medianMs = $v.median; samples = $v.n; ageSec = $v.ageSec; thresholdMs = $v.thresholdMs; saturated = [bool]$v.saturated; latencyHigh = [bool]$v.latencyHigh; pressure = $v.pressure; inputIdleSec = $idle } | ConvertTo-Json -Compress -Depth 4 }
    else {
      $pv = $v.pressure
      $pTxt = if ($pv -and $pv.known) { "; pressure: CPU $(if ($null -ne $pv.cpuBusyPct) { $pv.cpuBusyPct } else { '-' }) % busy, RAM $(if ($null -ne $pv.availPhysGB) { $pv.availPhysGB } else { '-' }) GB, commit $(if ($null -ne $pv.availCommitGB) { $pv.availCommitGB } else { '-' }) GB free$(if (@($pv.reasons).Count) { " (short: $(@($pv.reasons) -join ', '))" })" } else { '' }
      Write-Output ("start probe {0} ms; median of last {1}: {2} ms; limit {3} ms{4}; {5}; input idle {6}" -f $v.last, $v.n, $v.median, $v.thresholdMs, $pTxt, $(if ($v.saturated) { 'SATURATED' } elseif ($v.latencyHigh) { 'ok (slow starts, nothing short)' } else { 'ok' }), $(if ($null -ne $idle) { "$idle s" } else { 'unknown' }))
    }
  }
  'prewarm' { Invoke-Prewarm }
    'cloud' {
      # The devcloud lane surface (2026-12-17). Sub-verbs: `autoscale` (elasticity tick) and `status`
      # (read-only). The parser forwards everything after the verb VERBATIM (see the default branch of
      # the flag loop), so the tool's own flags arrive untouched.
      $sub = if ($Rest.Count) { "$($Rest[0])" } else { 'status' }
      $rest2 = @($Rest | Select-Object -Skip 1)
      if ($sub -eq 'autoscale') {
        $az = Join-Path $PSScriptRoot 'devcloud-autoscale.ps1'
        if (-not (Test-Path -LiteralPath $az)) { $az = Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\devcloud-autoscale.ps1' }
        if (-not (Test-Path -LiteralPath $az)) { throw 'agentq cloud: devcloud-autoscale.ps1 not found (bin\devcloud-autoscale.ps1 installed; ps\devcloud\ in the repo)' }
        & pwsh -NoProfile -File $az @rest2
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
      } elseif ($sub -eq 'status') {
        $tool = Join-Path $PSScriptRoot 'agentq-cloud.ps1'
        if (-not (Test-Path -LiteralPath $tool)) { throw 'agentq cloud: agentq-cloud.ps1 not found' }
        & pwsh -NoProfile -File $tool @rest2 '-Status'
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
      } else {
        [Console]::Error.WriteLine("agentq cloud: unknown sub-verb '$sub' (autoscale | status)")
        exit 2
      }
    }
    'dev-ssh' {
      $d = Join-Path $PSScriptRoot 'dev-ssh.ps1'
      if (-not (Test-Path -LiteralPath $d)) { $d = Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\dev-ssh.ps1' }
      if (-not (Test-Path -LiteralPath $d)) { throw 'agentq dev-ssh: dev-ssh.ps1 not found (bin\dev-ssh.ps1 installed; ps\devcloud\dev-ssh.ps1 in the repo)' }
      $argv = @('-NoProfile', '-File', $d)
      if ($Ws) { $argv += @('-Ws', "$Ws") }
      if ($Json) { $argv += '-Json' }
      if ($TimeoutGiven -and $TimeoutMin -gt 0) { $argv += @('-TimeoutSec', "$([int]$TimeoutMin * 60)") }
      if ($Rest.Count) { $argv += @('-Command', ($Rest -join ' ')) }
      & pwsh @argv
      if ($LASTEXITCODE) { exit $LASTEXITCODE }
    }
  'lease' { Invoke-Lease }
  'claim' { Invoke-Claim }
  'unlease' { Invoke-Unlease }
  'renew' { Invoke-Renew }
  'recover' { Invoke-Recover }
  'sweep' { Invoke-Sweep }
  'reap' { Invoke-Reap }
  'who' { Invoke-Who }
  'quarantine' { Invoke-Quarantine }
  'eval' { Invoke-Eval }
  'feedback' { Invoke-Feedback }
  'lease-check' { Invoke-LeaseCheck }
  'backup' { Invoke-Backup }
  'release-begin' { Invoke-ReleaseBegin }
  'release-phase' { Invoke-ReleasePhase }
  'release-end' { Invoke-ReleaseEnd }
  'release-cancel' { Invoke-ReleaseCancel }
  'notify-landing' { Invoke-NotifyLanding }
  'land' {
    Invoke-Land
    # 2026-12-10 (proposal AGENTQLANDALSOREAL): `-Also a,b` was advertised in `help land` but Invoke-Land
    # never read it, so the extra topics were silently dropped. Land each extra topic AFTER the primary one
    # succeeds, one at a time (each is a full land of its own ref). Stop at the first failure so the exit
    # code points at the topic that broke; the ones already landed stay landed.
    if ($script:LandExit -eq 0 -and $Also -and @($Also).Count) {
      foreach ($t in @($Also)) {
        if (-not "$t".Trim()) { continue }
        Write-Output "land: -Also $t"
        $script:Branch = "$t"
        Invoke-Land
        if ($script:LandExit -ne 0) { break }
      }
    }
    exit $script:LandExit
  }
  'publish' { Invoke-Publish; if ($DoLand) { exit $script:LandExit } }
  # ADR 0009 stage 0 (OQ-006, OQ-011): state pruning and a health report, each in its own file.
  'prune' { . (Join-Path $PSScriptRoot 'agentq-prune.ps1'); Invoke-Prune }
  'doctor' { . (Join-Path $PSScriptRoot 'agentq-doctor.ps1'); Invoke-Doctor; exit $script:DoctorExit }
  # ADR 0003 W4-4: SLO report from the journal (ready->landed p90, flake rate, lost work, queue waits, bypass).
  'flakes' { Invoke-FlakesVerb }
  'slo' {
    $sa = @((Join-Path $PSScriptRoot 'agentq-slo.mjs'), '--journal', $Journal, '--days', "$([math]::Max(1, [math]::Round($Hours / 24)))")
    if (-not $env:AGENTQ_NO_STORE) { $sa += @('--store', $Root) }
    # default path is unchanged (pass-through, --json only when asked)
    if (-not $Track) { if ($Json) { $sa += '--json' }; & node @sa; exit $LASTEXITCODE }
    # --track (idea 6): compute the metric, journal `slo-alert` when slotsLostLiveChat moved, and remember it.
    # The alert SINK (hub tile / mail) lives outside this repo; this is the in-repo signal.
    $sa += '--json'
    $slOut = @(& node @sa 2>&1 | ForEach-Object { "$_" }); $slCode = $LASTEXITCODE
    try {
      $now = [int]((($slOut -join "`n") | ConvertFrom-Json).slo.slotsLostLiveChat.value)
      $sf = Join-Path $Root 'slo-state.json'
      $prev = $null
      if (Test-Path -LiteralPath $sf) { try { $prev = [int]((Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json).slotsLostLiveChat) } catch {} }
      if ($null -ne $prev -and $now -gt $prev) {
        Write-Journal @{ event = 'slo-alert'; resource = 'slo'; metric = 'slotsLostLiveChat'; prev = $prev; now = $now; reason = "slots lost with a live chat increased ($prev -> $now), target = 0" }
        [Console]::Error.WriteLine("agentq: SLO ALERT slotsLostLiveChat $prev -> $now (target 0) - a slot was taken from a live chat")
      }
      if ($null -eq $prev -or $now -ne $prev) { [IO.File]::WriteAllText($sf, (@{ slotsLostLiveChat = $now; at = (Iso (Now)) } | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)) }
    } catch { [Console]::Error.WriteLine("agentq: slo --track could not read the metric: $($_.Exception.Message)") }
    $slOut | ForEach-Object { Write-Output $_ }
    exit $slCode
  }
  # Item #10 (2026-11-26): the pool an agent reads as "N/N, too small" is DERIVED from the machine and
  # measured live. One step to see the formula and the numbers, instead of asking for more slots.
  'scale' { Show-Scale; exit 0 }
  # ADR 0006: SQLite index of the journal + job registry (rebuildable; JSONL stays the source of truth).
    # agentq store [-State status|sync|query|rebuild] [-Id <event>] [-Repo <name>] [-Hours N]
    'store' { $sub = if ($State) { "$State" } else { 'status' }; $sa = @((Join-Path $PSScriptRoot 'agentq-store.mjs'), $sub, '--home', $Root); if ($Id) { $sa += @('--event', $Id) }; if ($Repo) { $sa += @('--repo', (Split-Path -Leaf $Repo)) }; if ($sub -eq 'query') { $sa += @('--hours', "$Hours") }; & node @sa; exit $LASTEXITCODE }
  # THREE explicit cases, not one `{ $_ -in 'trackers','plan','task' }` clause: test-agentq-help.ps1 parses
  # this switch for `'<name>' {` and refuses a help key with no matching case (a verb an agent can read
  # about but not run), so a shared clause would leave all three checking as orphans.
  'trackers' { . (Join-Path $PSScriptRoot 'agentq-trackers.ps1'); Invoke-AgentqTrackerVerb -Verb 'trackers' -Arguments $Rest; exit $script:AgentqTrackExit }
  'plan' { . (Join-Path $PSScriptRoot 'agentq-trackers.ps1'); Invoke-AgentqTrackerVerb -Verb 'plan' -Arguments $Rest; exit $script:AgentqTrackExit }
  'task' { . (Join-Path $PSScriptRoot 'agentq-trackers.ps1'); Invoke-AgentqTrackerVerb -Verb 'task' -Arguments $Rest; exit $script:AgentqTrackExit }
    # An unknown verb is an agent guessing. Teach it instead of dumping the 148-line header and exiting
    # 2 with no hint (the `land` 7-turn waste, 2026-11-20). Same content, one screen, exit 2 = usage.
    default {
      [Console]::Error.WriteLine("agentq: unknown verb '$Verb'")
      [Console]::Error.WriteLine("  next: agentq help            (every verb, one line each)")
      [Console]::Error.WriteLine("        agentq help <verb>     (usage + example for one verb; e.g. agentq help land)")
      Write-Output ''
      Show-AgentqHelp
      exit 2
    }
}
