# agentq v2 (ADR 0001, docs/adr/0001-slots-leases-release-supersede.md): worktree SLOTS + LEASES,
# RELEASE RUNS + SUPERSEDE, LANDING QUEUE. Dot-sourced by agentq.ps1 (shares its script scope:
# $Root, $Session, $RepoArg, $Slot, ... and helpers Write-Journal, New-Ticket, Wait-Turn, Test-Alive).

# PowerShell variables are case-insensitive: `$repo = Get-RepoInfo `$Repo` inside a function REPLACES
# the -Repo argument. v2 code reads the argument only through `$RepoArg`.
$RepoArg = $Repo
# leases + releases are machine state: the system store when one exists (ADR 0007), else the user store
$LDir = Join-Path $SysRoot 'leases'
$RDir = Join-Path $SysRoot 'releases'
foreach ($d in $LDir, $RDir) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force $d | Out-Null } }
# pre-initialised so a read-before-assignment cannot throw under StrictMode 3 (2026-11-22)
$script:LandSetOut = $null
$script:GateSec = $null
$script:PickBad = $null
$script:LandAcc = $null
# the caller's task slot for the land conflict message (set in Invoke-Land). Deliberately NOT
# $script:RebaseOnConflict: agentq.ps1's parser sets that before this file is dot-sourced, so a
# default here would wipe the flag - the clobber class ps/tests/test-script-scope.ps1 guards.
$script:LandSrcSlot = $null
# The land-queue release of that slot (Invoke-LandReleaseSlot's result), so the conflict message names the re-lease.
$script:LandSrcReleased = $null
$script:SlotWorkCache = $null
# `$script:ReadOnly` is NOT reset here: agentq.ps1 computes it (from the verb) at its line ~295 and only
# dot-sources this file at ~1922, so `$script:ReadOnly = $null` here wiped it and turned every READ-ONLY
# verb (status/log/since/metrics/doctor/help) back into a writer - the reader-reaps-dead-tickets bug that
# comment in agentq.ps1 says was fixed. Verified by ps/tests/test-status-readonly.ps1 (2026-11-22).
$script:GateExit = $null
$script:GateFailedMembers = @()
$script:GateLog = $null
$script:GateAttest = @()
$script:PregateResult = $null
# B4 (2026-12-24, ADR 0017): the land ticket this process holds (Invoke-GateRun links its gate's own tickets
# to it, so the stall reaper can see a holder whose gate is queued or running), the New-Lease abort hook (a
# land whose ticket was broken stops polling for the land slot), and the once-per-process slot-gate note.
$script:LandTicketId = $null
$script:LandTicket = $null
$script:LeaseAbort = $null
$script:LandSlotGateSaid = $false
# B6 (2026-12-24): branch -> revert offences of the last Test-LandRevert (Invoke-LandSet refuses only those).
$script:LandRevertBy = @{}
$script:LandRevertUnattributed = @()
# B1 (2026-12-24): session -> @{ at; read } - the holder session's last working agentq call (Get-SessionBeatAt).
$script:SessionBeatCache = @{}
# P1 (2026-12-25): session -> @{ exists; at; read } from the Copilot app's own session store (Get-SessionStateAt),
# the store roots (resolved once), and the newest app-host start (Get-AppHostStart, read once per process).
$script:SessionStateCache = @{}
$script:SessionStateRoots = $null
$script:AppHostStart = $null
$script:AppHostStartRead = $false

# ---- policy -------------------------------------------------------------------------------
# AGENTQ_CONFIG overrides the file (tests); missing keys fall back to these defaults.
$script:Cfg = $null
$script:LeaseActivity = $null
# Per-process cache of the parsed journal tail (see Get-JournalTailItems in agentq.ps1).
$script:JTail = $null
# Per-process cache of the ALL-repos lease view (see Read-Leases below).
$script:LeaseAll = $null
function Get-Config {
  if ($script:Cfg) { return $script:Cfg }
  $c = @{
    taskSlotsPerRepo = 3; taskSlotsMachine = 10; releaseSlots = @{}; pinned = @{}
    # leaseMaxIdleMin: the hard cap on a slot nobody works in. 24 h let a chat that merely POLLED keep a
    # slot for a day (2026-11-19: 17 leases, several idle 5-7 h, none stale because a bound chat was
    # fresh); 6 h reclaims an idle slot within a workday. A genuine long job outside the slot uses -Hold.
    leaseDeadIdleMin = 120; leaseMaxIdleMin = 360; unleasedRemoveIdleHours = 168; minFreeCommitGB = 12
    # v3 scheduler (devcloud F1): machine cap, soft slots, aging, idle-yield watchdog, override limits.
    machineCap = 2; quickBurst = 1; agingMin = 5; idleYieldMin = 5; idleCpuSec = 10
    bumpMax = 50; burstMax = 2; burstMaxMin = 60; overridesPerHour = 6; runBuildTimeoutMin = 240
    journalRotateMB = 64
    # gitNetTimeoutSec: the wall-clock bound on a NETWORK git verb (fetch/push/ls-remote). Local git is
    # instant; a network verb is not, and git has NO transfer timeout of its own, so a wedged child
    # holds the caller for tens of minutes with no output. Measured 2026-11-28: a `git fetch -q origin
    # main` inside `agentq land` sat 10 minutes (2.9 s from another shell at the same moment) and an
    # earlier one sat 55 minutes - both holding a serialized resource the whole time. See Invoke-GitNet.
    gitNetTimeoutSec = 180
    # gitPushTimeoutSec: same, for `push`. A push runs the repo's pre-push hook, which is legitimately
    # slow (codai gate:platform 145-182 s per member), so this is a safety net against a wedged
    # transport, not a performance bound. Keep it an order of magnitude above gitNetTimeoutSec.
    gitPushTimeoutSec = 1800
    # priority classes (2026-11-30): `starvationPromoteMin` promotes a waiter one class per N minutes
    # waited (so age -> critical and seq decides - no starvation); `preemptRunning` (default FALSE) makes
    # a critical waiter able to break/signal a stoppable holder; `preemptGraceMin` bounds a checkpoint
    # signal to a running land. With preemptRunning=false the change is pure re-ordering (zero risk).
    starvationPromoteMin = 30; preemptRunning = $false; preemptGraceMin = 10
  }
  $f = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
  if (Test-Path -LiteralPath $f) {
    $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable
    foreach ($k in $j.Keys) { $c[$k] = $j[$k] }
  }
  # system policy (devbox): machine caps/slot counts are set once by root for every user and win over
  # a user's copy, so nobody raises the machine cap for themselves (ADR 0007)
  if ($SystemMode -and -not $env:AGENTQ_CONFIG) {
    $sf = Join-Path $SysRoot 'system.json'
    if (Test-Path -LiteralPath $sf) {
      $s = Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json -AsHashtable
      if ($s.ContainsKey('policy') -and $s['policy']) { foreach ($k in $s['policy'].Keys) { $c[$k] = $s['policy'][$k] } }
    }
  }
  $script:Cfg = $c
  $c
}
# `E:\gh\.wt` is this workstation's layout, and CODAI_WT_ROOT overrides it everywhere else. But a
# pool/devcloud checkout lives on a volume that does not exist here: `Join-Path 'E:\gh\.wt' <repo>` then
# THROWS ("Cannot find drive. A drive with the name 'E' does not exist.") and every slot-aware path dies
# with exit 1 - measured 2026-11-25 on ws-agentq, where `agentq v1`'s two shared-clone checks reported
# "got 1" instead of the expected 3 and 0. Fall back only when the drive is genuinely absent, so the
# workstation keeps the exact path it had.
function Get-WtRoot {
  if ($env:CODAI_WT_ROOT) { $env:CODAI_WT_ROOT }
  elseif ($IsWindows) { if (Test-Path 'E:\') { 'E:\gh\.wt' } else { Join-Path $env:USERPROFILE '.agentq\wt' } }
  else { '/work/.wt' }
}
function Get-ReleaseSlotCount([string]$repoName) { $r = (Get-Config).releaseSlots; if ($r -and $r.ContainsKey($repoName)) { [int]$r[$repoName] } else { 1 } }
# Index access, not property access: under StrictMode 3 `(Get-Config).scratchSlots` THROWS when the key is
# absent (the default map has no scratchSlots), so a scratch lease failed before the default 3 could apply.
# scratchSlots    = the GUARANTEED floor (always allocatable, reclaimed after leaseScratchIdleMin);
# scratchSlotsMax = the hard CEILING a scratch slot NAME may reach. How many are actually OFFERED is measured,
#   not merely gated (Get-ScratchOfferCeiling): task and scratch slots draw on ONE machine budget, so raising
#   either ceiling can never promise more worktrees than the machine holds. 2026-11-23: a HARD cap of 3 starved
#   the `agentq land` pre-gate (it rents a scratch slot for the length of the gate), so three permanently-leased
#   scratches pushed the ~14-21 min repo gate inside the cap-1 land mutex - one holder held it 157 min with 4-5
#   waiters, each land paying ~830 s under the mutex.
#   2026-11-26, the opposite failure: a hard ceiling of 8 plus an all-or-nothing gate let ONE window lease all
#   eight, and 81 of 94 slot timeouts in 24 h were `slot:codai:scratch ... it is still held`. The old gate also
#   mis-sized the pool: it asked only for scratchMinFreeGB free, never "is there room for one more worktree".
function Get-ScratchSlotCount { $c = Get-Config; if ($c -and $c.ContainsKey('scratchSlots') -and $c['scratchSlots']) { [int]$c['scratchSlots'] } else { 3 } }
function Get-ScratchSlotCeiling { $c = Get-Config; if ($c -and $c.ContainsKey('scratchSlotsMax') -and $c['scratchSlotsMax']) { [int]$c['scratchSlotsMax'] } else { 8 } }
function Get-ScratchMinFreeGB { $c = Get-Config; if ($c -and $c.ContainsKey('scratchMinFreeGB') -and $null -ne $c['scratchMinFreeGB']) { [double]$c['scratchMinFreeGB'] } else { 25 } }
# Measured machine resources used by slot admission, in ONE place. Injectable for tests:
# AGENTQ_TEST_SLOT_BUDGET "<freeGB>,<freeCommitGB>" replaces the probe. Real path: free space on the slot
# volume (E:) + the SAME free-commit-charge number the task admission guard uses (Get-MemInfo.FreeVirtualMemory).
function Get-MachineBudget {
  if ($env:AGENTQ_TEST_SLOT_BUDGET) {
    $parts = "$($env:AGENTQ_TEST_SLOT_BUDGET)" -split ','
    $g = if ($parts.Count -ge 1 -and "$($parts[0])".Trim() -ne '') { [double]$parts[0] } else { 0.0 }
    $c = if ($parts.Count -ge 2 -and "$($parts[1])".Trim() -ne '') { [double]$parts[1] } else { 0.0 }
    return [pscustomobject]@{ freeGB = $g; freeCommitGB = $c; source = 'test' }
  }
  $freeGB = 0.0
  try {
    $letter = ([IO.Path]::GetPathRoot((Get-WtRoot))).TrimEnd('\', ':')
    if ($letter) { $d = Get-PSDrive -Name $letter -ErrorAction Stop; if ($null -ne $d.Free) { $freeGB = [math]::Round($d.Free / 1GB, 1) } }
  } catch {}
  $freeCommitGB = 0.0
  try { $freeCommitGB = [math]::Round((Get-MemInfo).FreeVirtualMemory / 1MB, 1) } catch {}
  [pscustomobject]@{ freeGB = $freeGB; freeCommitGB = $freeCommitGB; source = 'machine' }
}
# Total worktree slots the machine has room for RIGHT NOW, in ONE formula both pools share: disk free on the
# slot volume (keep 20 GB) and commit charge (keep minFreeCommitGB), each divided by the measured cost of one
# real worktree + node_modules. Sharing it is what makes raising the ceilings safe - task + scratch can no
# longer promise more worktrees than the machine has.
function Get-SlotRoom {
  $b = Get-MachineBudget
  $keepFreeGB = 20.0; $perSlotGB = 8.0; $perSlotCommitGB = 2.0
  $commitKeepGB = [double](P (Get-Config) 'minFreeCommitGB' 12)
  $byDisk = [int][math]::Floor([math]::Max(0.0, $b.freeGB - $keepFreeGB) / $perSlotGB)
  $byCommit = [int][math]::Floor([math]::Max(0.0, $b.freeCommitGB - $commitKeepGB) / $perSlotCommitGB)
  [pscustomobject]@{ total = [int][math]::Min($byDisk, $byCommit); byDisk = $byDisk; byCommit = $byCommit; freeGB = $b.freeGB; freeCommitGB = $b.freeCommitGB }
}
# How many scratch slots may be OFFERED right now: the machine's room (Get-SlotRoom) minus the TASK slots it
# already holds, clamped to [scratchSlots, scratchSlotsMax], and never above the floor unless the machine still
# has scratchMinFreeGB free (the inherited coarse guard, kept because owners set that knob).
# Pure apart from the measured budget (injectable with AGENTQ_TEST_SLOT_BUDGET, like Get-MachineBudget).
function Get-ScratchOfferCeiling([int]$taskHeld = 0) {
  $floor = Get-ScratchSlotCount
  $hard = Get-ScratchSlotCeiling
  $held = [math]::Max(0, $taskHeld)
  $r = Get-SlotRoom
  if ($r.freeGB -lt (Get-ScratchMinFreeGB)) { return [pscustomobject]@{ offer = $floor; floor = $floor; hard = $hard; room = 0; tasksHeld = $held; freeGB = $r.freeGB; freeCommitGB = $r.freeCommitGB } }
  $room = [math]::Max(0, $r.total - $held)
  [pscustomobject]@{ offer = [int][math]::Min($hard, [math]::Max($floor, $room)); floor = $floor; hard = $hard; room = [int]$room; tasksHeld = $held; freeGB = $r.freeGB; freeCommitGB = $r.freeCommitGB }
}
# WHY this budget is measured, not a hand-raised number: session identity = the DIRECT parent process (the
# VS Code window), so every terminal and subagent of one window shares one session; the measured pressure that
# motivated the elastic scratch pool was ONE window holding 3 task + 2 scratch slots, and the 3-slot scratch
# cap starved the land pre-gate. `taskSlotsMachine` was a fixed 22/26 raised by hand, while each slot is a real
# worktree + node_modules (GBs), so the admission decision is derived from the machine's real resources:
#   ceiling = taskSlotsMachine (config), the most this machine may ever run;
#   floor   = taskSlotsMachineFloor (config, default 10) - the first `floor` task slots are ALWAYS admitted;
#   per slot: a real worktree + node_modules (~8 GB disk here) + a little commit charge (keep 20 GB disk and
#   minFreeCommitGB commit free). cap = clamp(derived, floor+1, ceiling): held < cap is admitted, so the first
#   `floor` are never refused (a lease is only refused once the machine already holds > floor task slots).
#   2026-11-26: the scratch leases the machine already holds are claimed against this budget too, because both
#   pools are real worktrees on the same volume - that shared budget is what makes raising either ceiling safe.
function Get-TaskSlotBudget {
  $cfg = Get-Config
  $ceiling = [int](P $cfg 'taskSlotsMachine' 26)
  $floor = [int](P $cfg 'taskSlotsMachineFloor' 10)
  if ($ceiling -lt 1) { $ceiling = 1 }
  if ($floor -lt 0) { $floor = 0 }
  $r = Get-SlotRoom
  $scratchHeld = Get-ScratchLeaseCount
  $derived = [math]::Max(0, $r.total - $scratchHeld)
  $cap = [math]::Min($ceiling, [math]::Max($floor + 1, $derived))
  [pscustomobject]@{ cap = [int]$cap; floor = $floor; ceiling = $ceiling; derived = [int]$derived; scratchHeld = $scratchHeld; freeGB = $r.freeGB; freeCommitGB = $r.freeCommitGB }
}
# B4 (2026-12-24): the INPUTS of the machine task cap, for the SLOT SHARE line and the share refusal - the same
# instant read 15 in a land's refusal and 48 in `status` (the refusing process held a 30-min-old memory sample,
# fixed by Get-MemInfo's TTL). Printing what the number was derived from, and when, makes any residual
# difference explainable at a glance instead of by a forensic dig.
function Format-TaskCapInputs {
  try {
    $tb = Get-TaskSlotBudget
    $at = if ($script:MemInfoAt) { ([datetime]$script:MemInfoAt).ToUniversalTime().ToString('HH:mm:ss') + 'Z' } else { 'not sampled' }
    "derived $($tb.derived) from freeCommitGB $($tb.freeCommitGB) / freeGB $($tb.freeGB) sampled $at, minus $($tb.scratchHeld) scratch, clamped $($tb.floor + 1)..$($tb.ceiling)"
  } catch { '' }
}
# HOW BIG THE SLOT POOL REALLY IS (item #10, 2026-11-26). An agent that reads `26/26` takes it for a fixed,
# too-small pool and asks for more slots. It is not a setting: the number is DERIVED from the machine and
# re-measured on every call, and the two pools (task + scratch) each spend the same room on one volume.
# READ-ONLY: no queue, no lease, no reap - safe to call at any time.
function Show-Scale {
  $room = Get-SlotRoom
  $tb = Get-TaskSlotBudget
  $commitKeep = [double](P (Get-Config) 'minFreeCommitGB' 12)
  $scratchFloor = Get-ScratchSlotCount
  $scratchHard = Get-ScratchSlotCeiling
  $scratchHeld = Get-ScratchLeaseCount
  $taskHeld = Get-TaskLeaseCount
  $sc = Get-ScratchOfferCeiling $taskHeld
  if ($Json) {
    [pscustomobject]@{ room = $room; task = $tb; scratchOffer = $sc; taskHeld = $taskHeld; scratchHeld = $scratchHeld } | ConvertTo-Json -Depth 5
    return
  }
  Write-Output 'agentq scale - the slot pool is DERIVED from this machine, not a number to raise'
  Write-Output ''
  Write-Output '  room    = min( floor((freeDisk - 20 GB) / 8 GB), floor((freeCommit - keep) / 2 GB) )'
  Write-Output ("          = min( floor(({0} - 20) / 8) = {1}, floor(({2} - {3}) / 2) = {4} ) = {5}" -f $room.freeGB, $room.byDisk, $room.freeCommitGB, $commitKeep, $room.byCommit, $room.total)
  Write-Output ("  task    = clamp(room - scratchHeld, floor + 1 .. ceiling) = clamp({0} - {1}, {2} .. {3}) = {4}" -f $room.total, $tb.scratchHeld, ($tb.floor + 1), $tb.ceiling, $tb.cap)
  Write-Output ("  scratch = clamp(room - taskHeld, {0} .. {1}), never above {0} while disk < scratchMinFreeGB" -f $scratchFloor, $scratchHard)
  Write-Output ("          = clamp({0} - {1}, {2} .. {3}) = {4} offered now" -f $room.total, $taskHeld, $scratchFloor, $scratchHard, $sc.offer)
  Write-Output ''
  Write-Output ("  held now: {0} task + {1} scratch, against a room of {2} worktrees" -f $taskHeld, $scratchHeld, $room.total)
  Write-Output ''
  Write-Output '  A per-repo N/N is the LANES, not the machine: build:<repo> tickets are per repo and'
  Write-Output '  independent, so a busy repo never blocks another. The shared machine-wide tickets are'
  $gateCapNow = if ((Get-Config).ContainsKey('gateMachineCap')) { (Get-Config)['gateMachineCap'] } else { 3 }
  Write-Output "  build:machine (max 2) and gate:machine (max $gateCapNow, taken by heavy gate/verify runs)."
  Write-Output '  Elastic by design - a scratch slot rides on free room; a refused slot now reports the'
  Write-Output '  measured offer and room instead of a bare "it is still held".'
}
function Get-PinnedSlots([string]$repoName) { $p = (Get-Config)['pinned']; if ($p -and $p.ContainsKey($repoName)) { @($p[$repoName]) } else { @() } }
# The ONLY slot names that exist. Anything else is legacy and gets migrated away.
function Get-SlotRole([string]$repoName, [string]$slot) {
  if ($slot -match '^task-(\d+)$') { if ([int]$Matches[1] -ge 1 -and [int]$Matches[1] -le (Get-Config).taskSlotsPerRepo) { return 'task' }; return $null }
  # scratch-N (ADR 0012): a SHORT-LIVED slot for work that must not consume a task slot - a subagent's
  # one-off task, a scratch edit. Not counted in taskSlotsPerRepo / taskSlotsMachine, reclaimed after
  # leaseScratchIdleMin (15 min) with no work. Unsaved state is still backed up before reclaiming.
  if ($slot -match '^scratch-(\d+)$') { if ([int]$Matches[1] -ge 1 -and [int]$Matches[1] -le (Get-ScratchSlotCeiling)) { return 'scratch' }; return $null }
  if ($slot -eq 'release') { return 'release' }
  if ($slot -match '^release-(\d+)$') { if ([int]$Matches[1] -ge 2 -and [int]$Matches[1] -le (Get-ReleaseSlotCount $repoName)) { return 'release' }; return $null }
  if ($slot -eq 'land') { return 'land' }
  if ((Get-PinnedSlots $repoName) -contains $slot) { return 'pinned' }
  $null
}

# ---- helpers ------------------------------------------------------------------------------
# Get-Config returns a HASHTABLE, and PSObject.Properties does NOT list a hashtable's keys, so the old
# property-name check always missed and every config value read through P silently fell back to its default
# (leaseIdleMin, leaseOwnerIdleMin, leaseScratchIdleMin, leaseChatGraceMin, holdDefaultMin were never honoured).
function P($o, [string]$n, $d = '') {
  if ($null -eq $o) { return $d }
  if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($n) -and $null -ne $o[$n]) { return $o[$n] } ; return $d }
  if ($o.PSObject.Properties.Name -contains $n -and $null -ne $o.$n) { $o.$n } else { $d }
}
function Write-JsonAtomic([string]$file, $obj) {
  $dir = Split-Path -Parent $file
  if (-not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    if ((Split-Path -Parent $dir) -eq $LDir) { Set-RepoGroupDir $dir (Split-Path -Leaf $dir) }
  }
  $tmp = "$file.$PID.tmp"
  [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($tmp, $file, $true)
}
function Read-JsonFile([string]$file) {
  for ($r = 0; $r -lt 5; $r++) {
    try { return (Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json -DateKind String) } catch { if (-not (Test-Path -LiteralPath $file)) { return $null } }
    Start-Sleep -Milliseconds 40
  }
  'UNREADABLE'
}
function With-Mutex([string]$name, [scriptblock]$body) {
  $m = [Threading.Mutex]::new($false, "Global\agentq-$(Safe $name)$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  # 2026-11-27: 30000 was a SILENT cap - the boolean was discarded, so a caller that lost the race sat in
  # WaitOne for the full 30 s of dead time and then ran the body ANYWAY (the mutex is not held by then, so
  # 30 s bought nothing). Every `land capacity` pool run reported sec=30, and a local land that contended
  # twice took 64.7 s = 2x30 + work, while the suite's own assertions take ~1 s. Bound it, say so when the
  # wait is exhausted, and let a test shrink it (AGENTQ_MUTEX_WAIT_MS) instead of waiting 30 s to prove a
  # timeout path.
  $w = [int]$env:AGENTQ_MUTEX_WAIT_MS; if ($w -le 0) { $w = 30000 }
  try {
    try {
      if (-not $m.WaitOne($w)) { try { Write-Journal @{ event = 'mutex-timeout'; mutex = "agentq-$name"; waitedMs = $w } } catch {} }
    } catch [Threading.AbandonedMutexException] {}
    & $body
  } finally { try { $m.ReleaseMutex() } catch {} ; $m.Dispose() }
}
# TASK 1: with `landCapacity: 2` TWO lands may hold `land:<repo>` at once, and the merge/push phase - the
# part that actually moves origin/<onto> - must still be mutually exclusive per repo. This is that mutex:
# the SAME primitive With-Mutex uses (a named [Threading.Mutex], AGENTQ_HOME-suffixed so a test coordinate
# root gets its own mutex and can never serialise a real one), but BOUNDED - WaitOne returns $false on
# timeout instead of blocking forever, so the second land REFUSES (exit 3, nothing queued, nothing pushed)
# rather than deadlocking. An abandoned mutex (the previous holder died mid-merge) counts as acquired: the
# OS already released it, and refusing there would wedge the repo until a human intervened.
function Get-LandMergeMutexName([string]$repoName) {
  "Global\agentq-land-merge-$(Safe $repoName)$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })"
}
function Enter-LandMergeMutex([string]$repoName, [int]$boundSec) {
  $name = Get-LandMergeMutexName $repoName
  $m = [Threading.Mutex]::new($false, $name)
  $ok = $false
  try { $ok = $m.WaitOne([int]([math]::Max(1, $boundSec) * 1000)) }
  catch [Threading.AbandonedMutexException] { $ok = $true }
  catch { $ok = $false }
  if (-not $ok) { try { $m.Dispose() } catch {} ; return $null }
  [pscustomobject]@{ repo = $repoName; name = $name; at = (Iso (Now)); mutex = $m }
}
function Exit-LandMergeMutex($lock) {
  if (-not $lock) { return }
  try { $lock.mutex.ReleaseMutex() } catch {}
  try { $lock.mutex.Dispose() } catch {}
}
# How long a second land waits for the per-repo merge mutex before refusing. Config `landMergeWaitMin`
# (default 90): long enough for a real merge + in-ticket gate, short enough that a wedged holder is reported
# instead of hanging the caller. A refusal is cheap - the land has already passed its own pre-gate.
function Get-LandMergeWaitSec {
  # The suite drives the REFUSAL path with a bound of a few seconds: `landMergeWaitMin` is whole minutes
  # (a real merge is minutes, not seconds), so a one-minute floor would make the case cost a minute.
  if ($env:AGENTQ_LAND_MERGE_WAIT_SEC) { return [int]([math]::Max(1, [int]$env:AGENTQ_LAND_MERGE_WAIT_SEC)) }
  $c = Get-Config
  $min = if ($c -and $c.ContainsKey('landMergeWaitMin')) { [int]$c['landMergeWaitMin'] } else { 90 }
  [int]([math]::Max(1, $min) * 60)
}
function Get-MainTop($repo) { Split-Path -Parent $repo.Common }
function Get-SlotPath([string]$repoName, [string]$slot) { Join-Path (Join-Path (Get-WtRoot) $repoName) $slot }
# Which clone owns the worktree at $slotPath (the main top of its git common dir), or $null when the path
# is not (yet) a worktree. Used by the land path to refuse a land resolved against a DIFFERENT clone than
# the one that owns the repo's slot (see Test-LandCloneOwnsSlot / Invoke-Land).
function Get-SlotOwnerMain([string]$slotPath) {
  if (-not $slotPath) { return $null }
  if (-not (Test-Path -LiteralPath (Join-Path $slotPath '.git'))) { return $null }
  $cd = "$(& git -C $slotPath rev-parse --path-format=absolute --git-common-dir 2>$null)".Trim()
  if (-not $cd) { return $null }
  Split-Path -Parent ($cd -replace '/', [IO.Path]::DirectorySeparatorChar)
}
# C) The `land` slot is a single <wtroot>/<repoName>/land worktree per repo NAME, owned by whichever clone
# created it. A land resolved against a DIFFERENT clone of the same repo would move another clone's slot
# (and `Initialize-Slot` refuses it anyway, but only AFTER the ticket and the gate slot are set up).
# Returns { slot, owner } when the land slot belongs to a clone other than $main, else $null.
function Test-LandCloneOwnsSlot($repo, [string]$main) {
  $land = Get-SlotPath $repo.Name 'land'
  $owner = Get-SlotOwnerMain $land
  if (-not $owner) { return $null }
  if ((Norm-Dir $owner) -eq (Norm-Dir $main)) { return $null }
  [pscustomobject]@{ slot = $land; owner = $owner }
}
function Get-LeaseFile([string]$repoName, [string]$slot) { Join-Path (Join-Path $LDir $repoName) "$slot.json" }
function Get-DefaultOwner { if ($OwnerPid -gt 0) { return $OwnerPid }; if ($env:AGENTQ_OWNER_PID) { return [int]$env:AGENTQ_OWNER_PID }; Get-AgentHostPid }
function Short([string]$s, [int]$n = 10) { if (-not $s) { return '' }; $s.Substring(0, [math]::Min($n, $s.Length)) }

# ---- lease activity beyond the slot (ADR 0003 W1-3) ---------------------------------------------
# 24 leases of live work expired in 15 days (ADR 0002) and ~9 more after DC-021: the owner shell died
# or the work ran OUTSIDE the slot (job-start gates, run-build, land, agentq calls from the main clone).
# A lease is now also active while (a) a live agentq ticket runs with its repo inside the slot,
# (b) a running job-start job has its cwd or command inside the slot, or (c) an agentq call names the
# lease (-LeaseId) or comes from the lease's session. Computed once per process (Read-Leases runs
# on every status/sync call).
function Get-ExtraLeaseActivity {
  if ($null -ne $script:LeaseActivity) { return $script:LeaseActivity }
  $acts = @()
  try {
    foreach ($d in @(Get-ChildItem $QDir -Directory -ErrorAction SilentlyContinue)) {
      foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
          $t = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -DateKind String
          if (-not $t.repo -or -not (Test-Alive $t)) { continue }
          $hb = "$($f.FullName).hb"; $at = if (Test-Path -LiteralPath $hb) { (Get-Item -LiteralPath $hb).LastWriteTimeUtc } else { $f.LastWriteTimeUtc }
          $acts += [pscustomobject]@{ path = (Norm-Dir "$($t.repo)"); text = ''; at = $at }
        } catch {}
      }
    }
    # system sweep (root timer on the devbox) judges every user's leases: it must see every user's jobs
    $jds = @(Join-Path $Root 'jobs')
    if ($SystemMode -and -not $IsWindows -and [Environment]::UserName -eq 'root') { $jds += @(Get-ChildItem -Path '/home/*/.codai/coord/jobs' -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName) }
    foreach ($jd in $jds) { if (Test-Path -LiteralPath $jd) {
      $cut = (Now).AddDays(-2)
      foreach ($f in @(Get-ChildItem -LiteralPath $jd -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -gt $cut } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 200)) {
        try {
          $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -DateKind String
          if ((P $j 'state' '') -ne 'running' -or -not (P $j 'pid' 0)) { continue }
          if (-not (Get-Process -Id ([int]$j.pid) -ErrorAction SilentlyContinue)) { continue }
          $log = P $j 'log' ''; $at = if ($log -and (Test-Path -LiteralPath $log)) { (Get-Item -LiteralPath $log).LastWriteTimeUtc } else { $f.LastWriteTimeUtc }
          $acts += [pscustomobject]@{ path = $(if (P $j 'cwd' '') { Norm-Dir "$($j.cwd)" } else { '' }); text = "$(P $j 'command' '')".ToLowerInvariant(); at = $at }
        } catch {}
      }
    } }
  } catch {}
  $script:LeaseActivity = $acts
  $acts
}
function Get-LeaseExtraBeat($l) {
  $lp = "$(P $l 'path' '')"; if (-not $lp) { return $null }
  $ln = Norm-Dir $lp; $lt = $lp.ToLowerInvariant()
  $best = $null
  foreach ($a in @(Get-ExtraLeaseActivity)) {
    $hit = ($a.path -and $a.path.StartsWith($ln)) -or ($a.text -and $a.text.Contains($lt))
    if ($hit -and (-not $best -or $a.at -gt $best)) { $best = $a.at }
  }
  $best
}
# Any agentq call FOR THE LEASE'S OWN REPO from its session, or naming it with -LeaseId, renews it.
# ADR 0012: this used to renew EVERY lease of the session, so one `agentq run` for repo A kept a lease in
# repo B alive - measured 2026-11-19: session term-32600 held 5 leases across 3 repos and all 5 showed a
# 17-minute heartbeat while nobody had touched those slots for hours.
function Renew-ForSession {
  try {
    $ri = Get-RepoInfo $(if ($RepoArg) { $RepoArg } else { (Get-Location).Path })
    $rn = if ($ri) { $ri.Name } else { $null }
    # PER-CHAT renewal (2026-12-15). ADR 0012 made this per-REPO (a call for repo A no longer kept a
    # lease in repo B alive), but within a repo it was still per-SESSION - and ONE VS Code window is ONE
    # session shared by every chat in it. So a call from ANY chat renewed EVERY lease of that window in
    # that repo, including leases whose own bound chat had been gone for hours. Measured 2026-12-15
    # 12:0xZ: one window held 10 of the 18 task slots; several had a bound chat idle 5-6 h yet kept a
    # ~2 min heartbeat (renewed by sibling chats), so `sweep` saw none stale and every OTHER session was
    # refused with "my session is at its slot share" - the land pre-gate then found no scratch slot, was
    # SKIPPED, and ran the whole 5-40 min gate inside the cap-1 land lock (the land waits agents report).
    # Now a lease is renewed only by a call from ITS OWN chat. A lease with no chat recorded
    # (legacy/external harness) or a call whose chat cannot be resolved keeps the OLD behaviour, so this
    # is strictly narrower than before - it can only stop renewing, never start.
    $myChat = "$(Get-CurrentChatId)"
    foreach ($f in @(Get-ChildItem -LiteralPath $LDir -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      $raw = [IO.File]::ReadAllText($f.FullName)
      if (-not ($raw.Contains("`"$Session`"") -or ($LeaseId -and $raw.Contains("`"$LeaseId`"")))) { continue }
      $l = $raw | ConvertFrom-Json
      if ($LeaseId -and (P $l 'leaseId') -eq $LeaseId) { Touch-Lease ([pscustomobject]@{ file = $f.FullName }); continue }
      if ((P $l 'session') -ne $Session) { continue }
      if (-not $rn -or (P $l 'repo') -ne $rn) { continue }
      $lChat = "$(P $l 'chat' '')"
      if ($myChat -and $lChat -and $lChat -ne $myChat) { continue }
      Touch-Lease ([pscustomobject]@{ file = $f.FullName })
    }
  } catch {}
}

# ---- lease-loss notices (ADR 0003 W1-3) -------------------------------------------------------
# An expired or broken lease used to be discovered only by finding foreign files in "my" slot. The
# holder's session now gets a notice that agentq prints (stderr) on its next call, and `status`
# lists losses of the last 24 h with the backup ref to restore from.
# System mode: the notice is for ANOTHER user, so it goes next to the lease (leases/<repo>, group r-<repo>)
# where that user's agentq finds it; the user store would only ever be read by the writer.
function Get-NoticeDirs { if ($SystemMode) { @(Get-ChildItem -LiteralPath $LDir -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName) } else { @(Join-Path $Root 'notices') } }
function Add-LeaseNotice($l, [string]$event, [string]$why, [string]$ref) {
  try {
    $nd = if ($SystemMode) { Join-Path $LDir "$($l.repo)" } else { Join-Path $Root 'notices' }
    if (-not (Test-Path -LiteralPath $nd)) { New-Item -ItemType Directory -Force $nd | Out-Null }
    $n = [ordered]@{ ts = (Iso (Now)); event = $event; repo = $l.repo; slot = $l.slot; leaseId = (P $l 'leaseId'); purpose = (P $l 'purpose'); branch = (P $l 'branch'); reason = $why; ref = $ref; by = $Session }
    $nf = if ($SystemMode) { 'notice-' + (Safe "$(P $l 'session')") + '.jsonl' } else { (Safe "$(P $l 'session')") + '.jsonl' }
    [IO.File]::AppendAllText((Join-Path $nd $nf), (($n | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
  } catch {}
}
function Show-LeaseNotices {
  try {
    $nf = if ($SystemMode) { 'notice-' + (Safe $Session) + '.jsonl' } else { (Safe $Session) + '.jsonl' }
    $lines = @()
    foreach ($nd in Get-NoticeDirs) {
      $f = Join-Path $nd $nf
      if (-not (Test-Path -LiteralPath $f)) { continue }
      $lines += @(Get-Content -LiteralPath $f | Where-Object { $_ })
      Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
    if (-not $lines) { return }
    # B2: a lease that ended with its work quarantined for this session arrives as TWO notices (the end, then the
    # quarantine). They are told as ONE, from the CURRENT record: "do not write to that slot again" is wrong advice for
    # a slot kept for you, and "it is kept for you" is wrong once it was lifted (the lift notice then says so).
    $parsed = @($lines | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
    $endedFor = @{}
    foreach ($n in $parsed) { if ("$($n.event)" -in 'lease-expire', 'lease-break', 'lease-reap') { $endedFor["$($n.repo)/$($n.slot)"] = $true } }
    foreach ($n in $parsed) {
      # Throughput 2/3 (2026-12-26): a long-hold alert or a hold timeout is a message, not about a lease of yours.
      if ("$($n.event)" -in 'land-hold-long', 'land-hold-timeout') { [Console]::Error.WriteLine("agentq: NOTICE $($n.reason)"); continue }
      # B1 (2026-12-24): an idle-cap notice is a nudge about a lease that is still YOURS - never "ended".
      if ("$($n.event)" -eq 'lease-idle-cap') { [Console]::Error.WriteLine("agentq: NOTICE your lease $($n.leaseId) on $($n.repo)/$($n.slot) ('$($n.purpose)') is kept because your session is alive - $($n.reason)"); continue }
      $liveQ = $null
      if ("$($n.event)" -in 'slot-quarantine', 'lease-expire', 'lease-break', 'lease-reap') { $liveQ = Read-SlotQuarantine "$($n.repo)" "$($n.slot)"; if ($liveQ -and -not (Test-SlotQuarantineMine $liveQ)) { $liveQ = $null } }
      # B2 (2026-12-24): the slot still holds this session's uncommitted work and nobody else will be handed it.
      if ("$($n.event)" -eq 'slot-quarantine') {
        if ($endedFor.ContainsKey("$($n.repo)/$($n.slot)") -or -not $liveQ) { continue }
        [Console]::Error.WriteLine("agentq: NOTICE $($n.repo)/$($n.slot) is QUARANTINED for you: $($n.reason). Your uncommitted work is still in that tree and no other lease will be handed it. Take it back AS IT IS from this session: agentq lease -Repo $($n.repo) -Slot $($n.slot) -Purpose '<why>' (then commit or clean it)$(if ($n.ref) { "; or restore $($n.ref) into a slot you hold: agentq recover -Repo $($n.repo) -Ref $($n.ref) -To <your slot> -Apply" }).")
        continue
      }
      if ("$($n.event)" -eq 'slot-quarantine-lift') {
        [Console]::Error.WriteLine("agentq: NOTICE the quarantine of $($n.repo)/$($n.slot) (your uncommitted work) was lifted - $($n.reason).$(if ($n.ref) { " The tree as it was is saved to $($n.ref): agentq recover -Repo $($n.repo) -Ref $($n.ref) -To <your slot> -Apply." }) Do not write to that slot without a new lease.")
        continue
      }
      $restore = if ($n.ref) { " Unsaved state is in $($n.ref): git diff --binary <base> $($n.ref) --output=x.patch, then git apply --3way x.patch in a NEW lease." } else { ' Nothing unsaved was in it.' }
      $after = if ($liveQ) { " Your uncommitted work is STILL IN THAT TREE and the slot is QUARANTINED for you - no other lease will be handed it. Take it back AS IT IS from this session before you write to it again: agentq lease -Repo $($n.repo) -Slot $($n.slot) -Purpose '<why>'." } else { ' Do not write to that slot again.' }
      [Console]::Error.WriteLine("agentq: NOTICE your lease $($n.leaseId) on $($n.repo)/$($n.slot) ('$($n.purpose)') ended at $($n.ts): $($n.event) - $($n.reason).$restore$after")
    }
  } catch {}
}
function Get-RecentLeaseLosses([int]$hours = 24) {
  try {
    $cut = (Now).AddHours(-$hours)
    # Served from the per-process journal-tail cache (2026-11-26): this used to re-read and re-parse
    # the journal tail on every call, and `status`/`since` call it on top of Get-LandHoldStats. The
    # `only` filter keeps the parse to the lines that can possibly match (25 of 4 000 here).
    # ParseUtcOrNull, not ParseUtc: a malformed `ts` in one line must not lose the whole list. The caller
    # wraps this in try/catch, so the OLD form silently returned @() and dropped every lease-loss notice.
    @(Get-JournalTailItems 4000 @('"event":"lease-expire"', '"event":"lease-break"') | Where-Object { $t = ParseUtcOrNull "$(P $_ 'ts' '')"; "$(P $_ 'event' '')" -match '^(lease-expire|lease-break)$' -and $t -and $t -gt $cut })
  } catch { @() }
}

# ---- leases -------------------------------------------------------------------------------
# Liveness for AGENTS (no long-lived process): owner shell pid + activity heartbeat (guard hook on
# every tool call touching the slot, agentq calls from inside it, renew).
# Stale = (owner dead AND idle > leaseDeadIdleMin, 3 min for the land slot) OR idle > leaseMaxIdleMin.
#
# ADR 0009 stage 0 (OQ-001): the CHAT is the unit that works, not a shell. 185 lease-break and 40
# lease-expire in 7 days came from leases whose owner shell had ended (a keeper reaped with its terminal,
# a one-shot lease job) while the chat kept working outside the slot: deploys, queue waits, subagents.
# The per-tool-call hook (hooks/guard-tooluse.ps1) knows the chat id. When a chat WORKS in a slot (an edit
# inside it, or a working command that names it) the hook binds the chat to the lease in <lease>.json.chat
# ({ leaseId, chats: [ids] }) and from then on touches that file on EVERY tool call of the chat, whatever
# the call is about. A chat whose last tool call is younger than leaseDeadIdleMin counts exactly like a
# live owner shell: the lease is stale only when the SLOT has been idle longer than leaseMaxIdleMin
# (24 h), the same limit a lease with a live keeper has. idleMin keeps meaning "slot idle"; chatIdleMin
# is the chat. A chat that stops (or moves on for more than leaseDeadIdleMin) gives no protection.
function Read-LeaseChat([string]$leaseFile) {
  $r = @{ chats = @(); at = $null; releaseBy = ''; releaseAt = $null }
  try {
    $cf = "$leaseFile.chat"
    if ([IO.File]::Exists($cf)) {
      $r.at = [IO.File]::GetLastWriteTimeUtc($cf)
      $j = [IO.File]::ReadAllText($cf) | ConvertFrom-Json
      $r.chats = @(P $j 'chats' @() | ForEach-Object { "$_" } | Where-Object { $_ })
    }
    # <lease>.json.release: written by the hook when a chat runs `unlease` for this lease (who released it).
    $rf = "$leaseFile.release"
    if ([IO.File]::Exists($rf)) { $r.releaseAt = [IO.File]::GetLastWriteTimeUtc($rf); $r.releaseBy = "$([IO.File]::ReadAllText($rf))".Trim() }
  } catch {}
  $r
}
# TASK 2: WHICH chat is running THIS agentq call, best effort. A take-over must be announced unless the
# chat that took the slot is the SAME chat that was working in it. The suppression used to key on the
# SESSION, and `Publish-SlotTakeover` dropped its note whenever `$holder -eq $Session` - so a SIBLING chat
# of the same session could reset a slot over another chat's unsaved work with no announcement at all,
# even though `Backup-Slot` had really run (the work was saved, but nobody was told).
# agentq has no chat id on its command line. The guard hook knows it (it is the harness's `session_id`) and
# records the chat it is serving in <Root>/chats/.last.json immediately before the tool call runs. So:
#   1. an explicit $env:AGENTQ_CHAT_ID wins (scripts, and the suite drives this deterministically);
#   2. otherwise the chat the hook recorded within the last `chatNowSec` seconds (default 30);
#   3. otherwise $null - and a $null current chat NEVER suppresses a note, because an extra note is cheap
#      and a silent clobber is not.
function Get-CurrentChatId {
  if ($env:AGENTQ_CHAT_ID) { return "$env:AGENTQ_CHAT_ID" }
  # P1 fix (i) (2026-12-25): a STABLE conversation id (a Copilot app/CLI, Claude Code or Codex session: a GUID that
  # survives host restarts) IS its own chat, so a hint written by some other conversation's hook is never ours.
  # Measured 2026-12-24: the VS Code guard hook's chat (c3996c6b) sat in the machine-wide .last.json, every app
  # session's agentq call within 30 s adopted it - WS6's 21:35Z lease, this session's notes - and the D7 hand-back
  # then treated WS6's slot as "my chat's slot" for the VS Code agent (23:03:08Z). An explicit AGENTQ_CHAT_ID above
  # still wins; window/process keys (term-<pid>, nostable-*) keep reading the hint exactly as before.
  if (Test-StableSessionId "$Session") { return $null }
  # CHATHINTPERSESSION20261128: prefer a per-WINDOW hint (the guard writes <coord>/chats/.last-<agentHostPid>.json
  # when it can resolve the pid cheaply) over the single machine-wide .last.json that ANY chat of ANY window
  # rewrites on every tool call. Our own session already names the host -- Get-SessionId returns `term-<pid>`
  # (see Get-AgentHostPid) -- so the pid costs nothing here. Absent that file (a 5.1 hook that could not get the
  # pid, or no hook at all) it falls back to .last.json, i.e. exactly today's behaviour.
  $candFiles = @()
  $tm = [regex]::Match("$Session", '^term-(\d+)$')
  if ($tm.Success) { $candFiles += (Join-Path (Join-Path $Root 'chats') ('.last-' + $tm.Groups[1].Value + '.json')) }
  $candFiles += (Join-Path (Join-Path $Root 'chats') '.last.json')
  # ParseUtc takes the RAW value: ConvertFrom-Json already turned the ISO-8601 string into a [datetime]
  # (Kind=Utc), and casting it back with "$( )" renders it in the host culture with no zone, which ParseUtc
  # then reads as LOCAL time. On this UTC+2 box that made a marker written a second ago 7215 s old, so the
  # freshness window never matched and the suppression never fired (measured 2026-11-27, D1 of the takeover
  # suite). A [datetime] goes through ToUniversalTime, a string through DateTimeOffset.Parse.
  foreach ($f in $candFiles) {
    try {
      if (-not [IO.File]::Exists($f)) { continue }
      $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable
      $id = "$(P $j 'chatId' '')"; $at = P $j 'at' $null
      if (-not $id -or $null -eq $at) { continue }
      $win = [double](P (Get-Config) 'chatNowSec' 30)
      if (((Now) - (ParseUtc $at)).TotalSeconds -gt $win) { continue }
      return $id
    } catch { continue }
  }
  return $null
}
# D6 (owner 2026-11-28, proposal SHAREPERCHAT): the fair-share KEY must be MY chat, and `.last.json` alone
# cannot say which chat that is - the guard rewrites it on EVERY tool call of EVERY chat, so it usually
# names a SIBLING chat of the same window. Measured 2026-11-28 04:33Z: `.last.json` carried
# `394e4227-...` (a chat holding codai/task-2 AND the land slot) while this chat was `0182c24f-...`, and the
# value changed again three minutes later. Feeding that straight into Get-SlotShare would charge one chat's
# slots to another and hand out a refusal (or a free slot) at random - the same land allowed or refused
# depending on which sibling spoke last.
# So the candidate is CONFIRMED against the per-chat registry the same hook writes on every tool call of
# that chat (<Root>/chats/<chatId>.json): accept it only when it is the ONE chat of MY session that is
# fresh right now. Anything else -> $null, and Get-SlotShare treats $null as session keying, i.e. exactly
# the pre-D6 behaviour. An explicit $env:AGENTQ_CHAT_ID is taken as given (scripts and the suite state their
# identity that way). BOUND, measured in the guard (guard-tooluse.ps1:288 writes <chat>.json only when the
# binding set changed, :292 only touches it while the chat HOLDS a lease, and it is DELETED when the last
# binding goes): the registry is a per-chat record only for chats that hold something, so the chat key is
# provable exactly when this chat already holds a lease - which is also the only case where it changes the
# verdict (its own slots, not its siblings'). A chat holding nothing falls back to session keying, and D5
# then refuses it BEFORE the cap-1 land ticket, in seconds rather than after a 10-minute wait.
# RESIDUAL, stated rather than hidden: this is a confirmation, not a proof. If the hint names a SIBLING of
# my session that happens to be the only fresh chat, that sibling's live leases are charged to this call.
# The window is the few hundred ms between the hook's write and this process (the guard writes .last.json
# immediately before the tool call), and the charge is bounded by ONE chat of my own session instead of the
# whole session - which is the proposal's intent either way (one chat, one slot, never a guess about a chat
# of another session).
function Get-ShareChatId($leases) {
  $cand = "$(Get-CurrentChatId)"
  if (-not $cand) { return $null }
  if ($env:AGENTQ_CHAT_ID) { return $cand }
  try {
    $win = [double](P (Get-Config) 'chatNowSec' 30)
    $nowD = Now; $dir = Join-Path $Root 'chats'; $fresh = @()
    $mine = @(@($leases) | Where-Object { $_ -and -not [bool](P $_ 'stale' $false) -and "$(P $_ 'session' '')" -eq "$Session" })
    foreach ($id in @($mine | ForEach-Object { @(P $_ 'chats' @()) } | ForEach-Object { "$_" } | Where-Object { $_ } | Sort-Object -Unique)) {
      $cf = Join-Path $dir (($id -replace '[^A-Za-z0-9._-]', '_') + '.json')
      if (-not [IO.File]::Exists($cf)) { continue }
      if (($nowD - [IO.File]::GetLastWriteTimeUtc($cf)).TotalSeconds -le $win) { $fresh += $id }
    }
    if (@($fresh).Count -ne 1) { return $null }
    if ("$($fresh[0])" -ne $cand) { return $null }
    return $cand
  } catch { return $null }
}
# OQ-001 / ADR 0009 stage 0: the chat side of a lease, computed in ONE place so `unlease` and the journal
# cannot drift apart (they did: the reaper's 20-min chat grace sat INSIDE the SLO's 30-min live window, so
# a slot could be expired while the SLO still called its chat live).
#   idle   = minutes since the bound chat's last call (null = no chat ever bound to this lease)
#   byChat = the release was initiated by a chat bound to this lease (the hook records it in <lease>.release):
#            the holder gave its own slot back from another shell - not a loss.
#   live   = the state the SLO counts as a loss when a lease ends, and that `unlease` refuses to break.
# 30 must match TARGETS.liveChatIdleMin in agentq-slo.mjs (the number the daily report judges against).
function Get-LeaseChatFacts($l) {
  $ch = Read-LeaseChat $l.file
  $idle = if ($ch.at) { [math]::Round(((Now) - $ch.at).TotalMinutes, 1) } else { $null }
  $byChat = [bool]($ch.releaseBy -and $ch.releaseAt -and ((Now) - $ch.releaseAt).TotalMinutes -le 15 -and (@($ch.chats) -contains $ch.releaseBy))
  $live = ($null -ne $idle) -and ($idle -le 30) -and (-not $byChat) -and (-not (@($ch.chats) -contains $Session))
  [pscustomobject]@{ chats = @($ch.chats); idle = $idle; byChat = $byChat; live = $live }
}
# D7 (owner 2026-11-28): WHOSE lease this is - the one predicate for every decision that used to test the
# SESSION alone. `$Session` is `term-<AgentHostPid>`: it survives a terminal closing (the pid does not
# change), but it DOES change when the editor window reloads - and that is the whole point. A chat that
# still held a slot came back under a new session id and could then neither REUSE it (plain `lease` rented
# a SECOND slot instead: measured 2026-11-28 with an isolated probe - same chat, new session,
# `same slot = False`, while the old slot stayed leased and chat-bound, so the chat could not even name it)
# nor RECOVER it (`recover -To` threw "do not write into another session's slot") nor give it back
# (`unlease` demanded -Reason, and refused outright with exit 3 while its own chat was live).
# The lease already records the CHATS that worked in it (<lease>.json.chat, written by the guard hook),
# so the two questions are answered by TWO predicates - they are not the same question, and only one of
# them may be answered from a chat id:
#   Test-LeaseMine     - my SESSION holds it. Every classification that ends up in the journal asks this
#                        (`unlease` decides lease-break vs unlease, the -LeaseId hint decides whether
#                        -Reason is demanded). A chat id must NOT decide those: `.chats` remembers a chat
#                        that worked in the slot once, so a wrong 'mine' there would record a real loss as
#                        a benign release. Measured 2026-11-28: the suite's "released by its own chat from
#                        another shell -> lease-break with byChat=true" case turned into a silent `unlease`
#                        when the chat key was allowed into this predicate.
#   Test-LeaseChatMine - my CHAT worked in it AND its recorded owner HOST is gone. This is the RECOVERY
#                        question: `Get-DefaultOwner` records the harness pid, and a window reload restarts
#                        it, so the slot the chat was working in is free again while the chat's session id
#                        is new - the facts the chat key is FOR. The `-not alive` half keeps it honest:
#                        without it my chat could take back a slot ANOTHER LIVE host has since leased, a
#                        real cross-session clobber.
#   Test-LeaseOurs     - mine, or recoverable by my chat: what the RECOVERY paths ask (leasing a slot back,
#                        reusing it, `recover`, the land pre-gate standing in one).
# A chat id is ONE conversation, so the chat key is narrower than the old session key: two sibling chats of
# one window stop counting as each other's owner (the fair-share D6 key).
# RESIDUAL, stated rather than hidden: agentq has no chat id of its own, so the chat is read from the hint
# the guard writes (<Root>/chats/.last.json, accepted only within chatNowSec) - and that hint usually names
# whichever chat of the window spoke LAST. Two sibling chats that BOTH came back after a reload can therefore
# recover each other's slot, and the hint names the wrong chat at random in exactly that window. Bounded, not
# fixed: the hint must be fresh (30 s) AND the lease's recorded owner host must be gone, so a LIVE host is
# never clobbered and no slot of a live session is ever taken; the slot is backed up on take-over either way.
# A per-SESSION hint (chats/.last-<agentHostPid>.json, written by the same guard) would remove the ambiguity,
# but the guard lives on the trust surface (~/.copilot/hooks) and an install of it needs an owner ticket.
# Do NOT confirm this key against Get-ShareChatId (D6): that helper enumerates MY SESSION's leases, and a
# slot to recover is by construction one whose recorded session is the DEAD pre-reload one - the set would be
# empty and recovery would silently stop working (the reason the two chat keys are computed separately).
function Test-LeaseMine($l) { if (-not $l) { return $false }; "$(P $l 'session' '')" -eq "$Session" }
function Test-LeaseChatMine($l) {
  if (-not $l) { return $false }
  if ([bool](P $l 'alive' $true)) { return $false }
  # P1 fix (ii) (2026-12-25): chat recovery exists for a WINDOW key (term-<pid>), which changes when the window
  # reloads. A lease recorded under a stable conversation id (an app session's GUID) is taken back by THAT id
  # (Test-LeaseMine) and never through a chat: after an app restart every app lease has a dead owner pid, so
  # "owner gone" no longer separates a returning chat from a stranger - 23:03:08Z the D7 hand-back gave WS6's live
  # codai/task-3 to the VS Code agent this way.
  if (Test-StableSessionId "$(P $l 'session' '')") { return $false }
  # ONE chat lookup per process: every ownership decision over a repo's leases asks this, and behind it are
  # <Root>/chats/.last.json and the env. Get-Variable, because Set-StrictMode 3 makes READING an unset
  # $script: variable a terminating error.
  if (-not (Get-Variable -Name MineChat -Scope Script -ErrorAction SilentlyContinue)) { $script:MineChat = @{ v = "$(Get-CurrentChatId)" } }
  $me = "$($script:MineChat.v)"
  if (-not $me) { return $false }
  if (@($l.PSObject.Properties.Name) -contains 'chats') { return (@(P $l 'chats' @()) -contains $me) }
  try { return (@((Read-LeaseChat (P $l 'file' '')).chats) -contains $me) } catch { return $false }
}
function Test-LeaseOurs($l) { if (-not $l) { return $false }; (Test-LeaseMine $l) -or (Test-LeaseChatMine $l) }
# P1 (2026-12-25): a STABLE conversation id - the GUID a Copilot app/CLI, Claude Code or Codex session is named by.
# It survives host restarts, unlike a window key (term-<pid>) or a process key (nostable-<pid>-<start>), so it is
# the only kind of session the app's own session store can vouch for and the only kind a chat can never stand in for.
function Test-StableSessionId([string]$s) { "$s" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' }
# P1: where the Copilot app keeps its sessions (<root>\<session id>\events.jsonl). AGENTQ_SESSION_STATE_ROOTS (';'
# list) replaces the defaults - the suites point it at a fixture. Defaults: every profile home of the app
# (%LOCALAPPDATA%\Microsoft\Copilot\User Data\CopilotCodingHome\*\session-state) and the standalone CLI's
# ~\.copilot\session-state. Resolved once per process.
function Get-SessionStateRoots {
  if ($null -ne $script:SessionStateRoots) { return @($script:SessionStateRoots) }
  $roots = @()
  if ($env:AGENTQ_SESSION_STATE_ROOTS) { $roots = @("$env:AGENTQ_SESSION_STATE_ROOTS" -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
  else {
    try {
      if ($env:LOCALAPPDATA) {
        $appHome = Join-Path $env:LOCALAPPDATA 'Microsoft\Copilot\User Data\CopilotCodingHome'
        if ([IO.Directory]::Exists($appHome)) { foreach ($d in [IO.Directory]::GetDirectories($appHome)) { $ss = Join-Path $d 'session-state'; if ([IO.Directory]::Exists($ss)) { $roots += $ss } } }
      }
      $cli = Join-Path (Join-Path $HOME '.copilot') 'session-state'
      if ([IO.Directory]::Exists($cli)) { $roots += $cli }
    } catch { }
  }
  $script:SessionStateRoots = @($roots)
  @($roots)
}
# P1: the app's own record of a session - @{ exists; at } where `at` is when its events.jsonl was last written (every
# turn and tool call of the conversation appends to it), or $null for a key the app cannot know (not a stable id).
# Cached 30 s per process, like the session beat.
function Get-SessionStateAt([string]$s) {
  if (-not (Test-StableSessionId $s)) { return $null }
  $c = $script:SessionStateCache[$s]
  if ($c -and ((Now) - $c.read).TotalSeconds -lt 30) { return $c }
  $r = @{ exists = $false; at = $null; read = (Now) }
  foreach ($root in @(Get-SessionStateRoots)) {
    try {
      $d = Join-Path $root $s
      if (-not [IO.Directory]::Exists($d)) { continue }
      $r.exists = $true
      $ev = Join-Path $d 'events.jsonl'
      if ([IO.File]::Exists($ev)) { $t = [IO.File]::GetLastWriteTimeUtc($ev); if (-not $r.at -or $t -gt $r.at) { $r.at = $t } }
    } catch { }
  }
  $script:SessionStateCache[$s] = $r
  $r
}
# P1: when the app host last (re)started - the newest start among the processes named appHostProcessNames
# (default copilotapphost). An app restart gives every session a new process, so for a while every app lease has a
# dead owner pid while its conversation is about to resume. $null when no such process runs. Read once per process.
function Get-AppHostStart {
  if ($script:AppHostStartRead) { return $script:AppHostStart }
  $script:AppHostStartRead = $true
  $latest = $null
  try {
    foreach ($n in @(P (Get-Config) 'appHostProcessNames' @('copilotapphost'))) {
      if (-not "$n") { continue }
      foreach ($p in @(Get-Process -Name "$n" -ErrorAction SilentlyContinue)) {
        try { $st = $p.StartTime.ToUniversalTime(); if (-not $latest -or $st -gt $latest) { $latest = $st } } catch { }
      }
    }
  } catch { $latest = $null }
  $script:AppHostStart = $latest
  $latest
}
# B1 (2026-12-24, ADR 0017): when the holder SESSION last made a working agentq call (Touch-SessionBeat in
# agentq.ps1), or $null when it never did (a non-harness key). Cached 30 s per process: Read-Leases runs on every
# poll of a long wait, and a beat is a minute-scale signal.
function Get-SessionBeatAt([string]$s) {
  if (-not $s) { return $null }
  $c = $script:SessionBeatCache[$s]
  if ($c -and ((Now) - $c.read).TotalSeconds -lt 30) { return $c.at }
  $at = $null
  try { $f = Get-SessionBeatFile $s; if ([IO.File]::Exists($f)) { $at = [IO.File]::GetLastWriteTimeUtc($f) } } catch { $at = $null }
  $script:SessionBeatCache[$s] = @{ at = $at; read = (Now) }
  $at
}
# PERF (2026-11-26). `status`, `since` and `show-scale` each read the ALL-repos lease view several
# times per command (Get-V2Status, Get-TaskSlotBudget -> Get-ScratchLeaseCount, Get-TaskLeaseCount,
# Show-SlotShare, Test-SlotShareRefusal), and one read used to cost ~0.6 s over 19 lease records, each
# paying a pid liveness probe plus the per-repo directory enumeration in Read-LeasesUncached (measured
# 2026-11-26). The slot "git activity" beat is file MTIMEs only (~2 ms/lease) and was never the cost. The signature
# is the set of lease RECORD files with mtime+size, so any write - create, renew, touch, expire, delete -
# changes it and the cache can never serve a view older than the last write. No TTL is needed: a
# read-only verb is one command that ends, and a mutating verb invalidates by writing.
function Get-LeaseReadKey {
  @(Get-ChildItem -LiteralPath $LDir -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue |
    ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$($_.Length)" }) -join "`n"
}
function Read-Leases([string]$repoName) {
  if ($repoName) { return Read-LeasesUncached $repoName }
  $key = Get-LeaseReadKey
  $c = $script:LeaseAll
  if ($c -and $c.key -eq $key) { return $c.items }
  $items = @(Read-LeasesUncached $null)
  $script:LeaseAll = @{ key = $key; items = $items }
  return $items
}
function Read-LeasesUncached([string]$repoName) {
  $cfg = Get-Config
  # PERF (2026-11-26). The loop below used to enumerate every REPO directory one at a time (42 dirs x one
  # Get-ChildItem each, 2-8 ms for a directory that holds nothing) before it could read 19 lease files:
  # measured 290 ms of a 493 ms Read-Leases. ONE recursive walk of leases/ costs ~25 ms, the -Filter still
  # excludes the `*.json.hb` / `.work` sidecars, and grouping by directory keeps the old order (sorted keys,
  # then the files of each directory in the order the walk returned them).
  $lfiles = @(Get-ChildItem -LiteralPath $LDir -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue)
  $groups = @{}
  foreach ($f in $lfiles) {
    $k = $f.DirectoryName
    if (-not $groups.ContainsKey($k)) { $groups[$k] = [System.Collections.ArrayList]::new() }
    [void]$groups[$k].Add($f)
  }
  $out = @()
  foreach ($d in @($groups.Keys | Sort-Object)) {
    if ($repoName -and (Split-Path $d -Leaf) -ne $repoName) { continue }
    foreach ($f in @($groups[$d])) {
      $l = Read-JsonFile $f.FullName
      if ($null -eq $l) { continue }
      if ($l -eq 'UNREADABLE') {
        # Fail closed: an unreadable lease still holds its slot (owner = us, so it looks alive).
        $rn = Split-Path $d -Leaf
        $l = [pscustomobject]@{ leaseId = 'unreadable'; repo = $rn; slot = $f.BaseName; role = '?'; path = (Get-SlotPath $rn $f.BaseName); branch = ''; purpose = 'unreadable lease file'; session = '?'; pid = $PID; procStart = $null; created = (Iso (Now)) }
      }
      $createdAt = ParseUtc (P $l 'created' (Iso (Now)))
      # LIVENESS = WORK IN THE SLOT (ADR 0012, 2026-11-19). Three beats, in order of authority:
      #   .work - a tool call that NAMES the slot (an edit inside it, a command whose cwd is in it), written
      #           only by hooks/guard-tooluse.ps1. Primary proof somebody works IN the slot.
      #   .hb   - an agentq call from this lease's repo/session (Renew-ForCwd / Renew-ForSession) or renew.
      #   slot git activity (index/HEAD/logs) - work from outside agentq (DC-021).
      # The retired model treated "the chat made ANY tool call" as liveness, so a chat that moved on held
      # its slots for hours: measured 2026-11-19, 14 leases, 6 with no slot activity for 5-23 h, none stale.
      $hbFile = "$($f.FullName).hb"
      $beats = @($(if (Test-Path -LiteralPath $hbFile) { (Get-Item -LiteralPath $hbFile).LastWriteTimeUtc } else { $createdAt }))
      $workFile = "$($f.FullName).work"
      if (Test-Path -LiteralPath $workFile) { $beats += (Get-Item -LiteralPath $workFile).LastWriteTimeUtc }
      $act = Get-SlotGitActivity (P $l 'path' '')
      # Ignore the index writes of the lease's own checkout (first 2 min after creation).
      if ($act -and $act -gt $createdAt.AddMinutes(2)) { $beats += $act }
      $beat = @($beats | Sort-Object -Descending)[0]
      $alive = Test-Alive ([pscustomobject]@{ pid = [int](P $l 'pid' 0); procStart = (P $l 'procStart' $null) })
      $idle = ((Now) - $beat).TotalMinutes
      $lrole = "$(P $l 'role' '')"
      # A live owner pid is a reason to be more patient, never a licence to hold a slot forever: the old
      # rule let an open shell keep a slot for 24 h with nobody in it.
      if ($lrole -eq 'land') { $deadIdle = 3 }                       # the land process heartbeats every 20 s
      elseif ($lrole -eq 'scratch') { $deadIdle = [double](P $cfg 'leaseScratchIdleMin' 15) }
      elseif ($alive) { $deadIdle = [double](P $cfg 'leaseOwnerIdleMin' 90) }
      else { $deadIdle = [double](P $cfg 'leaseIdleMin' 45) }
      # A bound chat's call that NAMES the slot buys a SHORT grace (a burst of calls, a build that touches
      # no git). It is no longer a licence to hold the slot while the chat works somewhere else.
      $chatAt = $null
      if ($lrole -in 'task', 'pinned', 'scratch') { try { $chatF = "$($f.FullName).chat"; if ([IO.File]::Exists($chatF)) { $chatAt = [IO.File]::GetLastWriteTimeUtc($chatF) } } catch {} }
      # 30 = the live-chat window the SLO judges against (TARGETS.liveChatIdleMin). At 20 the reaper expired
      # slots whose chat the same report still called live - the avoidable half of `slotsLostLiveChat`.
      $graceMin = if ($lrole -eq 'scratch') { 0 } else { [double](P $cfg 'leaseChatGraceMin' 30) }
      $chatOld = (-not $chatAt) -or (((Now) - $chatAt).TotalMinutes -gt $graceMin)
      # -Hold: an explicit, journalled "I am running a long job OUTSIDE the slot, keep it" with its own expiry.
      $held = $false
      $hu = P $l 'holdUntil' $null
      if ($hu) { $huT = ParseUtc $hu; $held = [bool]($huT -and $huT -gt (Now)) }
      $stale = (-not $held) -and ((($idle -gt $deadIdle) -and $chatOld) -or ($idle -gt $cfg.leaseMaxIdleMin))
      # W1-3: the ticket/job scan costs seconds on a big registry, so only a lease that would be
      # stale pays for it (most calls see no stale lease and never scan).
      if ($stale) {
        $xa = Get-LeaseExtraBeat $l
        if ($xa -and $xa -gt $beat) { $beat = $xa; $idle = ((Now) - $beat).TotalMinutes; $stale = (-not $held) -and ((($idle -gt $deadIdle) -and $chatOld) -or ($idle -gt $cfg.leaseMaxIdleMin)) }
      }
      # UNSAVED WORK guard (2026-11-22): a slot with uncommitted or unpushed work is not reset after the
      # short idle thresholds - an agent thinking/compacting for 45 min is not gone, and a reset (even
      # with a backup ref) reads as "my work was lost". It is protected up to leaseDirtyIdleMin.
      # A pre-gate lease (stamped by Get-PregateScratchSlot) borrows the tree for one gate: it lives exactly
      # as long as its land process and never past its deadline, whatever the session heartbeat says.
      $pgDead = $false
      $pgPid = [int](P $l 'pregatePid' 0)
      if ($pgPid) {
        $pgAlive = Test-Alive ([pscustomobject]@{ pid = $pgPid; procStart = (P $l 'pregateProcStart' $null) })
        $pgU = try { $pu = P $l 'pregateUntil' $null; if ($pu) { ParseUtc $pu } else { $null } } catch { $null }
        if (-not $pgAlive -or ($pgU -and (Now) -gt $pgU)) { $stale = $true; $pgDead = $true }
      }
      # A DEAD OWNER is not "an agent thinking": measured 2026-11-24, 18 codai slots were held by a shell
      # whose pid was long gone and whose tree had a little uncommitted work, so `sweep` reaped none of
      # them and `lease` had to refuse. Once the owner pid has been gone longer than leaseOwnerGoneIdleMin
      # the unsaved-work guard stops applying; sweep may then reclaim the slot, and Expire-Lease backs the
      # tree up (fail-closed) BEFORE resetting it.
      $ownerGone = (-not $alive) -and ($idle -gt [double](P $cfg 'leaseOwnerGoneIdleMin' 120))
      # B1 (2026-12-24, ADR 0017): liveness follows the holder SESSION. A task/pinned/scratch lease whose session
      # made a working agentq call (Touch-SessionBeat) within the lease's own idle threshold is NOT stale, however
      # dead its owner pid looks and however long the slot itself has been quiet - the agent is alive and may be
      # working elsewhere in the repo or thinking. A pre-gate lease (pgDead) is bound to its land process and
      # never kept this way. The beat is read once per session per process (Get-SessionBeatAt).
      $sessIdle = $null; $sessionAlive = $false; $sessionVia = ''
      if ($lrole -in 'task', 'pinned', 'scratch' -and -not $pgDead) {
        $lsess = "$(P $l 'session' '')"
        $sbAt = Get-SessionBeatAt $lsess
        # P1 (2026-12-25): the app's OWN record of the conversation counts as its session clock too - every turn and
        # tool call appends to <session-state>\<id>\events.jsonl, whether or not the agent called agentq, and the
        # file outlives the agent host. ~22:28Z the app restarted: every app lease's owner pid died at once, `since`
        # called nearly every live slot owner-gone/STALE and BREAKABLE NOW, and the dead-owner takeover could reset
        # any clean one. The newer of the two clocks decides, against the lease's own threshold.
        $ssInfo = Get-SessionStateAt $lsess
        $sessAt = $sbAt; $via = 'beat'
        if ($ssInfo -and $ssInfo.at -and (-not $sessAt -or $ssInfo.at -gt $sessAt)) { $sessAt = $ssInfo.at; $via = 'events' }
        if ($sessAt) { $sessIdle = ((Now) - $sessAt).TotalMinutes; $sessionAlive = ($sessIdle -le $deadIdle); if ($sessionAlive) { $sessionVia = $via } }
        # P1 RESTART GRACE: right after the app host (re)started, a conversation that the app still has (its
        # session-state dir is there) and whose lease predates the restart has not had the time to resume. For
        # leaseRestartGraceMin (30) after the newest app-host start it is kept, whatever its events say; past that,
        # its own clocks decide again. A key the app does not know (no dir, not a stable id) gets no grace.
        if (-not $sessionAlive -and -not $alive -and $ssInfo -and $ssInfo.exists) {
          $restartGraceMin = [double](P $cfg 'leaseRestartGraceMin' 30)
          $hostAt = if ($restartGraceMin -gt 0) { Get-AppHostStart } else { $null }
          if ($hostAt -and $createdAt -lt $hostAt -and ((Now) - $hostAt).TotalMinutes -le $restartGraceMin) { $sessionAlive = $true; $sessionVia = 'restart grace' }
        }
      }
      $sessionKept = $false
      if ($stale -and $sessionAlive) { $stale = $false; $sessionKept = $true }
      $unsaved = $false
      if ($stale -and -not $pgDead -and -not $ownerGone -and $lrole -in 'task', 'pinned', 'scratch' -and $idle -le [double](P $cfg 'leaseDirtyIdleMin' 240) -and $idle -le [double]$cfg.leaseMaxIdleMin) {
        if (Test-SlotHasWork (P $l 'path' '')) { $stale = $false; $unsaved = $true }
      }
      $l | Add-Member -NotePropertyName file -NotePropertyValue $f.FullName -Force
      $l | Add-Member -NotePropertyName beat -NotePropertyValue $beat -Force
      $l | Add-Member -NotePropertyName alive -NotePropertyValue $alive -Force
      $l | Add-Member -NotePropertyName idleMin -NotePropertyValue ([math]::Round($idle, 1)) -Force
      $l | Add-Member -NotePropertyName stale -NotePropertyValue $stale -Force
      $l | Add-Member -NotePropertyName chatIdleMin -NotePropertyValue $(if ($chatAt) { [math]::Round(((Now) - $chatAt).TotalMinutes, 1) } else { $null }) -Force
      # B1: the holder's session clock, and the one verdict a breaker (the scheduled reaper, agentq-reclaim)
      # should read instead of guessing from a pid: alive = live owner pid, OR a fresh session beat, OR work in
      # the slot within the threshold.
      $l | Add-Member -NotePropertyName sessionIdleMin -NotePropertyValue $(if ($null -ne $sessIdle) { [math]::Round($sessIdle, 1) } else { $null }) -Force
      $l | Add-Member -NotePropertyName holderAlive -NotePropertyValue ([bool]($alive -or $sessionAlive -or ($idle -le $deadIdle))) -Force
      # P1: WHICH session signal keeps it (beat | events | restart grace), '' when none does.
      $l | Add-Member -NotePropertyName sessionAlive -NotePropertyValue ([bool]$sessionAlive) -Force
      $l | Add-Member -NotePropertyName sessionVia -NotePropertyValue $sessionVia -Force
      # why this lease is (or is not) taken by the next sweep: the threshold that applied, the chat grace,
      # -Hold, and a short reason. Used by `who` and by the lease-kept journal line Invoke-Sweep writes.
      $why = if ($stale) { 'stale' } elseif ($held) { 'held' } elseif ($unsaved) { 'unsaved work' } elseif ($idle -le $deadIdle) { 'recent work' } elseif ($sessionKept -or $sessionAlive) { 'session alive' } elseif (-not $chatOld) { 'chat grace' } else { 'ok' }
      $l | Add-Member -NotePropertyName thresholdMin -NotePropertyValue ([math]::Round($deadIdle, 1)) -Force
      $l | Add-Member -NotePropertyName graceMin -NotePropertyValue ([math]::Round($graceMin, 1)) -Force
      $l | Add-Member -NotePropertyName held -NotePropertyValue $held -Force
      $l | Add-Member -NotePropertyName why -NotePropertyValue $why -Force
      $out += $l
    }
  }
  $out
}
# Windows paths compare case-insensitively; Linux paths are case-sensitive, so no lowering there.
function Norm-Dir([string]$p) { $ds = [IO.Path]::DirectorySeparatorChar; $n = [IO.Path]::GetFullPath($p).TrimEnd('\', '/') + $ds; if ($IsWindows) { $n.ToLowerInvariant() } else { $n } }
function Get-SlotGitActivity([string]$slotPath) {
  if (-not $slotPath) { return $null }
  try {
    $gf = Join-Path $slotPath '.git'
    if (-not (Test-Path -LiteralPath $gf -PathType Leaf)) { return $null }
    $gd = ((Get-Content -LiteralPath $gf -Raw) -replace '^gitdir:\s*', '').Trim()
    if (-not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $slotPath $gd }
    $times = foreach ($n in 'index', 'HEAD', 'logs\HEAD') { $p = Join-Path $gd $n; if (Test-Path -LiteralPath $p) { (Get-Item -LiteralPath $p).LastWriteTimeUtc } }
    @($times | Sort-Object -Descending)[0]
  } catch { $null }
}
# Lease whose slot contains $path, or whose slot lies inside $path (deleting a parent dir hits it too).
function Find-LeaseForPath([string]$path) {
  if (-not $path) { return $null }
  $p = Norm-Dir $path
  foreach ($l in Read-Leases $null) {
    $lp = Norm-Dir "$(P $l 'path')"
    if ($p.StartsWith($lp) -or $lp.StartsWith($p)) { return $l }
  }
  $null
}
function Touch-Lease($l) { try { if (-not (Test-Path -LiteralPath "$($l.file).hb")) { [IO.File]::WriteAllText("$($l.file).hb", '') }; [IO.File]::SetLastWriteTimeUtc("$($l.file).hb", (Now)) } catch {} }
# B1 (2026-12-24, coordinator ask): every slot-WRITING verb (commit, publish, run) verifies the caller
# still holds the slot's lease, and refuses otherwise (`renew` only refreshes a heartbeat; `renew -LeaseId` stays
# open from anywhere, as test-agentq-lease3 case 5 pins). Measured 2026-12-24: after leases were broken, sessions
# kept writing into slots they no longer owned - WS2 ran `git reset --hard` + commit in task-8 after WS9 had
# leased it (7 tracked files of WS9's lost, recovered by hand). Rules, for a standard slot under the wt root:
#   - the holder, or its own chat after a window reload (Test-LeaseOurs)                 -> allowed;
#   - an EX-holder of THIS slot (it is in the slot's history, someone else holds it now) -> refused, always;
#   - the holder's agent HOST (a subagent of the lead: same `copilot` pid, own session id) -> allowed, journalled;
#   - AGENTQ_SUBAGENT_PARENT naming the holder session                                   -> allowed;
#   - a process-scoped key (nostable-*) on either side cannot be verified               -> allowed, journalled;
#   - machinery slots (land, pregate-N, release) are written by their own process tree  -> allowed;
#   - anything else, or a task/scratch/pinned slot nobody leases                         -> refused (exit 3).
# The shared clone and any checkout outside the wt root are not slots and are not checked.
# AGENTQ_NO_SLOT_WRITER_CHECK=1 turns it off (journalled `slot-write-unchecked`).
function Assert-SlotWriter([string]$path, [string]$verb) {
  if (-not $path) { return }
  # `sw`-prefixed locals: PowerShell names are case-insensitive and dynamically scoped, so a local `$root` here WAS the
  # script's `$Root` (the coord dir) for every callee - Get-SlotHistory then read <wtroot>\slots (and created it), so
  # an ex-holder was never recognised, and Get-CurrentChatId looked for <wtroot>\chats (found by `lease session
  # liveness` S4a, 2026-12-24).
  $swRoot = Norm-Dir (Get-WtRoot); $swPath = Norm-Dir $path
  if (-not $swPath.StartsWith($swRoot)) { return }
  $parts = @($swPath.Substring($swRoot.Length).Split([char[]]@('\', '/'), [StringSplitOptions]::RemoveEmptyEntries))
  if ($parts.Count -lt 2) { return }
  $repoName = $parts[0]; $slot = $parts[1]
  $role = Get-SlotRole $repoName $slot
  if (-not $role) { return }
  if ($env:AGENTQ_NO_SLOT_WRITER_CHECK -eq '1') { Write-Journal @{ event = 'slot-write-unchecked'; resource = "slot:${repoName}:$slot"; verb = $verb; reason = 'AGENTQ_NO_SLOT_WRITER_CHECK=1'; repo = $repoName }; return }
  $l = @(Read-Leases $repoName | Where-Object { $_.slot -eq $slot }) | Select-Object -First 1
  if ($role -in 'land', 'pregate', 'release') { return }
  if (-not $l) {
    $wq = if ($role -in $script:QuarantineRoles) { Read-SlotQuarantine $repoName $slot } else { $null }
    # release-slot-at-land-queue: a write right after this session's own land released the slot is the case the
    # default is judged by (coordinator: more than a handful within 30 min and it is revisited), so it is named and counted.
    $lr = Get-LandReleaseMark $repoName $slot
    if ($wq -and (Test-SlotQuarantineMine $wq)) {
      [Console]::Error.WriteLine("agentq ${verb}: REFUSED - $repoName/$slot is QUARANTINED for this session's uncommitted work, but it holds no lease. Take it back first - it is handed back AS IT IS: agentq lease -Repo $repoName -Slot $slot -Purpose '<why>'. Nothing was written.")
    } elseif ($wq) {
      [Console]::Error.WriteLine("agentq ${verb}: REFUSED - $repoName/$slot is QUARANTINED for $(if ("$(P $wq 'holderSession' '')") { "$(P $wq 'holderSession' '')" } else { 'its last writer' })'s uncommitted work ($(P $wq 'cause' '')). Do not write into it: lease a slot of your own (agentq lease -Purpose '<why>'). Nothing was written.")
    } elseif ($lr) {
      [Console]::Error.WriteLine("agentq ${verb}: REFUSED - $repoName/$slot is not leased: agentq land released it $($lr.minAgo) min ago, when your land of $(P $lr 'branch' '') queued (landReleaseSlot - the topic is on origin and the tree was clean). Take a slot back first: agentq lease -Repo $repoName -Slot $slot -Branch $(P $lr 'branch' '') -Purpose '<why>'. Building a stacked branch in the same slot after a land? Pass -KeepSlot to agentq land. Nothing was written.")
    } else {
      [Console]::Error.WriteLine("agentq ${verb}: REFUSED - $repoName/$slot is not leased by anyone, so writing into it here would race the next agent that leases it. Lease it first (agentq lease -Repo <clone> -Slot $slot -Purpose '<why>'), or work in a slot you hold. Nothing was written.")
    }
    # Literal rows only (the journal-order guard in test-agentq-v2 reads literal rows; a built `$je` escapes it): the
    # after-land-release pair rides only when it applies, as before.
    $swWhy = if ($wq) { 'the slot is quarantined and not leased' } else { 'the slot is not leased' }
    if ($lr) { Write-Journal @{ event = 'slot-write-refused'; resource = "slot:${repoName}:$slot"; verb = $verb; reason = $swWhy; repo = $repoName; afterLandRelease = $true; releasedMinAgo = $lr.minAgo } }
    else { Write-Journal @{ event = 'slot-write-refused'; resource = "slot:${repoName}:$slot"; verb = $verb; reason = $swWhy; repo = $repoName } }
    exit 3
  }
  if (Test-LeaseOurs $l) { return }
  $holder = "$(P $l 'session' '')"
  $exHolder = @(Get-SlotHistory $repoName $slot 40 | Where-Object { "$(P $_ 'holder' '')" -eq "$Session" }).Count -gt 0
  if (-not $exHolder) {
    $hp = [int](P $l 'pid' 0)
    if ($hp -gt 0 -and $hp -eq [int](Get-DefaultOwner)) { Write-Journal @{ event = 'slot-write-shared-host'; resource = "slot:${repoName}:$slot"; verb = $verb; holderSession = $holder; reason = "the caller shares the holder's agent host (pid $hp): a subagent of the holder"; repo = $repoName }; return }
    if ($env:AGENTQ_SUBAGENT_PARENT -and "$env:AGENTQ_SUBAGENT_PARENT" -eq $holder) { return }
    if ($holder -like 'nostable-*' -or "$Session" -like 'nostable-*') { Write-Journal @{ event = 'slot-write-unverified'; resource = "slot:${repoName}:$slot"; verb = $verb; holderSession = $holder; reason = 'a process-scoped session key cannot be verified'; repo = $repoName }; return }
  }
  $lr = Get-LandReleaseMark $repoName $slot
  if ($lr) { Write-Journal @{ event = 'slot-write-refused'; resource = "slot:${repoName}:$slot"; verb = $verb; holderSession = $holder; exHolder = $exHolder; reason = "the caller is not the holder of this slot's lease"; repo = $repoName; afterLandRelease = $true; releasedMinAgo = $lr.minAgo } }
  else { Write-Journal @{ event = 'slot-write-refused'; resource = "slot:${repoName}:$slot"; verb = $verb; holderSession = $holder; exHolder = $exHolder; reason = "the caller is not the holder of this slot's lease"; repo = $repoName } }
  $lrTxt = if ($lr) { " agentq land released it from you $($lr.minAgo) min ago, when your land of $(P $lr 'branch' '') queued (landReleaseSlot; the topic is on origin): take a slot of your own with agentq lease -Repo $repoName -Branch $(P $lr 'branch' '') -Purpose '<why>', and pass -KeepSlot to agentq land when you build a stacked branch in the same slot." } else { '' }
  [Console]::Error.WriteLine("agentq ${verb}: REFUSED - $repoName/$slot is leased by $holder ($(P $l 'leaseId' ''), '$(P $l 'purpose' '')') and this session ($Session) is not its holder$(if ($exHolder) { ' - you held this slot before, and your lease has ENDED (agentq status shows the loss and its backup ref)' }). Writing here would overwrite another agent's work.$lrTxt Nothing was written: lease a slot of your own (agentq lease -Purpose '<why>'), and if your work is still in this tree, recover it into that slot (agentq recover -Repo $repoName -Slot $slot).")
  exit 3
}
function Renew-ForCwd {
  # Any agentq call from inside a slot (cwd or -Repo) counts as activity for that slot's lease.
  try {
    $start = if ($RepoArg) { $RepoArg } else { (Get-Location).Path }
    if ((Norm-Dir $start).StartsWith((Norm-Dir (Get-WtRoot)))) { $l = Find-LeaseForPath $start; if ($l) { Touch-Lease $l } }
  } catch {}
}
function Test-SlotHasWork([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $false }
  if ($null -eq $script:SlotWorkCache) { $script:SlotWorkCache = @{} }
  if ($script:SlotWorkCache.ContainsKey($path)) { return $script:SlotWorkCache[$path] }
  $has = $false
  try {
    $head = (& git -C $path rev-parse --verify -q HEAD 2>$null)
    if ($head) { $has = (-not (Test-GitClean $path)) -or (-not (Test-OnRemote $path $head)) }
  } catch {}
  $script:SlotWorkCache[$path] = $has
  $has
}
function Test-GitClean([string]$path) { -not @(& git --no-optional-locks -C $path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ }).Count }
# A dirty path written within `slotFreshWorkMin` (default 30; 0 disables): someone is still working in this tree.
function Test-SlotFreshWork([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $false }
  $min = [double](P (Get-Config) 'slotFreshWorkMin' 30)
  if ($min -le 0) { return $false }
  Test-SlotWrittenSince $path ([DateTime]::UtcNow.AddMinutes(-$min))
}
# A dirty path of the tree written after $cut (B2: the quarantine's abandonment test uses its own, longer cut).
function Test-SlotWrittenSince([string]$path, [datetime]$cut) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $false }
  try {
    foreach ($ln in @(& git --no-optional-locks -C $path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ -and $_.Length -gt 3 } | Select-Object -First 400)) {
      $rel = $ln.Substring(3); $ar = $rel.IndexOf(' -> '); if ($ar -ge 0) { $rel = $rel.Substring($ar + 4) }
      $fp = Join-Path $path $rel.Trim().Trim('"')
      if ([IO.File]::Exists($fp)) { if ([IO.File]::GetLastWriteTimeUtc($fp) -gt $cut) { return $true } }
      elseif ([IO.Directory]::Exists($fp)) { if ([IO.Directory]::GetLastWriteTimeUtc($fp) -gt $cut) { return $true } }
    }
  } catch {}
  $false
}
# Tracked-only cleanliness: a TRACKED modification disqualifies a slot as a gate tree (the gate would judge
# files that are not the topic's, and `git checkout --detach` could carry or refuse them). Non-ignored
# UNTRACKED files do not: checkout never removes them, and the caller that owns them is the one landing.
function Test-GitCleanTracked([string]$path) { -not @(& git --no-optional-locks -C $path status --porcelain --untracked-files=no 2>$null | Where-Object { $_ }).Count }
function Get-UntrackedPaths([string]$path) { @(& git --no-optional-locks -C $path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ -match '^\?\?' } | ForEach-Object { $_.Substring(2).Trim() }) }
function Test-OnRemote([string]$path, [string]$sha) {
  if (-not $sha) { return $false }
  [bool]@(& git -C $path for-each-ref --count=1 --contains $sha --format='%(refname)' refs/remotes 2>$null | Where-Object { $_ }).Count
}

# Snapshot EVERYTHING not on a remote (tracked edits, untracked non-ignored files, unpushed commits)
# into one commit via a TEMP index - never a stash (stashes are shared by all worktrees of a repo,
# memory 2026-09-30) - and publish it as refs/backup/wt/<repo>/<slot>/<ts>: not a branch, so no CI
# (verified on GitHub 2026-10-06). Repos without origin get a bundle in <wtroot>\_bundles.
# Returns the ref, '' when nothing is unique; THROWS when the backup could not be proven.
# -CommitsOnly (release slots): tracked/untracked changes there are build byproducts, only unpushed
# commits are worth keeping.
function Backup-Slot([string]$path, [string]$repoName, [string]$slot, [string]$why, [switch]$CommitsOnly) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
  # B2 (2026-12-24): a slot directory that is not a worktree at all and holds nothing but what Initialize-Slot itself
  # discards (node_modules, .copilot-tmp) has nothing to save - Initialize-Slot re-creates the worktree there. It used
  # to fail every lease as "no valid HEAD": codai/scratch-1 (empty since 2026-12-21) failed 7 leases of 4 sessions on
  # 2026-12-24 alone. A listing that fails, or anything else in the directory, still takes the guard below.
  if (-not (Test-Path -LiteralPath (Join-Path $path '.git'))) {
    $left = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Where-Object { $_.Name -notin 'node_modules', '.copilot-tmp' })
    if ($left.Count -eq 0) { return '' }
  }
  $head = Get-SlotHead $path
  if (-not $head) { throw "backup: $path has no valid HEAD (broken worktree) - inspect by hand" }
  $clean = $CommitsOnly -or (Test-GitClean $path)
  if ($clean -and (Test-OnRemote $path $head)) { return '' }
  $commit = $head; $big = @()
  if (-not $clean) {
    $gitDir = (& git -C $path rev-parse --path-format=absolute --git-dir).Replace('/', [IO.Path]::DirectorySeparatorChar)
    $tmpIdx = Join-Path ([IO.Path]::GetTempPath()) ("aq-idx-" + [guid]::NewGuid().ToString('N'))
    $idx = Join-Path $gitDir 'index'
    if (Test-Path -LiteralPath $idx) { Copy-Item -LiteralPath $idx $tmpIdx -Force }
    $prevIdx = $env:GIT_INDEX_FILE
    try {
      $env:GIT_INDEX_FILE = $tmpIdx
      & git -C $path add -A 2>$null | Out-Null
      if ($LASTEXITCODE) { throw "backup: git add -A on a temp index failed in $path" }
      # GitHub rejects blobs > 100 MB: leave huge untracked files out and name them in the message.
      $big = @(& git -C $path diff --cached --name-only --diff-filter=A HEAD 2>$null | Where-Object { $_ } | Where-Object { $f = Join-Path $path $_; (Test-Path -LiteralPath $f) -and (Get-Item -LiteralPath $f).Length -gt 50MB })
      foreach ($b in $big) { & git -C $path rm -q --cached -- $b 2>$null | Out-Null }
      $tree = (& git -C $path write-tree).Trim()
      if ($LASTEXITCODE -or -not $tree) { throw 'backup: write-tree failed' }
    } finally {
      if ($prevIdx) { $env:GIT_INDEX_FILE = $prevIdx } else { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue }
      Remove-Item -LiteralPath $tmpIdx -Force -ErrorAction SilentlyContinue
    }
    $msgFile = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($msgFile, "agentq backup ${repoName}/${slot}: $why`n`nhead: $head`nsession: $Session`nskipped-large: $($big -join ', ')`n", [Text.UTF8Encoding]::new($false))
    $commit = (& git -C $path -c user.name=agentq -c user.email=agentq@localhost commit-tree $tree -p $head -F $msgFile).Trim()
    Remove-Item $msgFile -Force
    if ($LASTEXITCODE -or -not $commit) { throw 'backup: commit-tree failed' }
  }
  $ref = "refs/backup/wt/$repoName/$slot/$((Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'))-$(Short ([guid]::NewGuid().ToString('N')) 4)"
  & git -C $path update-ref $ref $commit
  if ($LASTEXITCODE) { throw "backup: update-ref $ref failed" }
  $hasOrigin = [bool](@(& git -C $path remote 2>$null) -contains 'origin')
  $pushError = ''; $bundle = ''
  if ($hasOrigin) {
    # --no-verify: a backup ref is not a release; pre-push gates (minutes) would make expiry unusable.
    # Output is CAPTURED (it used to go to $null): a refused push (GitHub GH001 on a >100 MB blob,
    # 2026-10-15) then surfaced only as "could not be verified (got '')" and wedged every later land.
    $pushOut = @(Invoke-GitNet @('-C', $path, 'push', '--no-verify', 'origin', "${commit}:$ref"))
    $pushCode = $LASTEXITCODE
    $remote = ''
    for ($try = 1; $try -le 3 -and -not $pushCode; $try++) {
      $remote = "$((Invoke-GitNet @('-C', $path, 'ls-remote', 'origin', $ref)) | Select-Object -First 1)" -split '\s+' | Select-Object -First 1
      if ($remote -eq $commit) { break }
      Start-Sleep -Milliseconds (500 * $try)
    }
    if ($pushCode -or $remote -ne $commit) {
      $pushError = (@($pushOut | Where-Object { $_ -match '\S' } | Select-Object -Last 6) -join ' | ')
      if (-not $pushError) { $pushError = "push exit $pushCode; ls-remote got '$remote'" }
      $pushError = $pushError.Substring(0, [math]::Min(500, $pushError.Length))
    }
  }
  # Origin unreachable (network, wrong URL) = fail closed, the caller keeps the lease. Only an origin
  # that answered and REFUSED the ref (GH001 size limit, a hook) gets the local-bundle fallback.
  if ($pushError -and $pushError -notmatch 'remote rejected|pre-receive hook declined|GH001|rejected') {
    throw "backup: push of $ref to origin failed ($pushError); local ref kept"
  }
  if (-not $hasOrigin -or $pushError) {
    # No origin, or origin refused the ref: keep a LOCAL bundle and prove it with `bundle verify`.
    # With origin only the commits not on it go in (brivio's full history would be GBs).
    $bdir = Join-Path (Get-WtRoot) '_bundles'; New-Item -ItemType Directory -Force $bdir | Out-Null
    $bundle = Join-Path $bdir "$repoName-$slot-$((Get-Date).ToString('yyyyMMdd-HHmmss'))-$(Short ([guid]::NewGuid().ToString('N')) 4).bundle"
    $bargs = @('bundle', 'create', '-q', $bundle, $ref); if ($hasOrigin) { $bargs += @('--not', '--remotes=origin') }
    & git -C $path @bargs 2>$null
    if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $bundle)) { throw "backup: bundle $bundle failed (local ref $ref kept)$(if ($pushError) { "; origin refused the push: $pushError" })" }
    & git -C $path bundle verify -q $bundle 2>$null | Out-Null
    if ($LASTEXITCODE) { throw "backup: bundle $bundle does not verify (local ref $ref kept)$(if ($pushError) { "; origin refused the push: $pushError" })" }
    if ($pushError) { [Console]::Error.WriteLine("agentq: backup push of $ref refused by origin ($pushError); kept as verified bundle $bundle") }
  }
  $j = @{ event = 'backup'; resource = "slot:${repoName}:$slot"; sha = $commit; ref = $ref; reason = $why; repo = $repoName }
  if ($pushError) { $j.pushError = $pushError }
  if ($bundle) { $j.bundle = $bundle }
  Write-Journal $j
  if ($pushError) { "$ref (bundle $bundle)" } else { $ref }
}

# ---- slot readiness (ADR 0003 W1-4) ---------------------------------------------------------------
# A stale <gitdir>/index.lock left by a killed checkout made `lease` fail with "checkout origin/main
# failed" 54 times and blocked prod releases for 3 h (2026-10-15). Remove it only when no git process
# is using that worktree.
function Clear-StaleIndexLock([string]$path) {
  try {
    $gf = Join-Path $path '.git'
    if (-not (Test-Path -LiteralPath $gf -PathType Leaf)) { return }
    $gd = ((Get-Content -LiteralPath $gf -Raw) -replace '^gitdir:\s*', '').Trim()
    if (-not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $path $gd }
    $lock = Join-Path $gd 'index.lock'
    if (-not (Test-Path -LiteralPath $lock)) { return }
    $needle = $path.TrimEnd('\').ToLowerInvariant()
    # @(...) around the if: an empty array returned by a statement becomes $null, and $null.Count throws
    # under StrictMode 3 (swallowed by the catch below -> the stale lock was never removed)
    $busy = @(if ($IsWindows) { Get-CimInstance Win32_Process -Filter "Name='git.exe'" -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)".ToLowerInvariant().Contains($needle) } }
      else { Get-Process -Name git -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)".ToLowerInvariant().Contains($needle) } })
    if ($busy.Count) { return }
    if (((Now) - (Get-Item -LiteralPath $lock).LastWriteTimeUtc).TotalSeconds -lt 30) { return }
    Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
    Write-Journal @{ event = 'slot-unlock'; resource = "slot:$path"; reason = 'stale index.lock removed (no git process on the worktree)' }
  } catch {}
}
# ---- hollow pnpm slots (ADR 0027, 2026-12-26) ---------------------------------------------------------------------
# 12 of 28 codai slots had no node_modules: slot prep's install ran in the cloud (cloudDefaultWhere=cloud), and an agent
# process cannot run pnpm at all - Windows RedirectionGuard (os error 448) bars it from the links pnpm resolves itself
# through. The prep record still said ready, and the first commit failed: the pre-commit prettier probe read 'missing' (no
# node_modules/prettier) instead of 'env-blocked' (a link this process may not traverse), which it would have DEFERRED to
# the land gate. So a hollow slot is given the node_modules of a DONOR slot with the same lockfile, by THIS process and
# with nothing read THROUGH a link: real files are hard-linked (no bytes copied), every link is recreated with the donor's
# own target (an absolute one inside the donor is re-rooted), and the files that name the donor's absolute path (pnpm's
# state files, every .bin shim) are copied with that path rewritten. No unrestricted helper is involved - the mitigation
# is never bypassed: the clone gives an agent exactly what a warm slot gives it (links it may lstat but not traverse).
function Initialize-NmCloneType {
  if ('AqNmClone' -as [type]) { return }
  Add-Type -Language CSharp -TypeDefinition @'
using System; using System.IO; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text; using System.Text.RegularExpressions;
public static class AqNmClone {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CreateHardLinkW(string newName, string existing, IntPtr sa);
  public sealed class Result { public long Dirs, Files, Links, Copies, Rewritten; }
  static string Long(string p) { return (p.Length >= 240 && !p.StartsWith(@"\\?\")) ? @"\\?\" + p : p; }
  // The files that carry the donor's absolute path: pnpm's state files at the node_modules root and every .bin shim.
  static bool NeedsRewrite(string rel) {
    string r = rel.Replace('/', '\\');
    if (r.Equals(".modules.yaml", StringComparison.OrdinalIgnoreCase)) return true;
    if (!r.Contains("\\") && r.StartsWith(".pnpm-workspace-state", StringComparison.OrdinalIgnoreCase)) return true;
    return r.StartsWith(".bin\\", StringComparison.OrdinalIgnoreCase) || r.IndexOf("\\.bin\\", StringComparison.OrdinalIgnoreCase) >= 0;
  }
  public static void CopyRewritten(string src, string dst, string srcRoot, string dstRoot) {
    byte[] raw = File.ReadAllBytes(Long(src));
    bool bom = raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF;
    string t = new UTF8Encoding(false).GetString(raw, bom ? 3 : 0, raw.Length - (bom ? 3 : 0));
    string s = srcRoot.TrimEnd('\\'), d = dstRoot.TrimEnd('\\');
    string[][] forms = new string[][] { new[] { s.Replace("\\", "\\\\"), d.Replace("\\", "\\\\") }, new[] { s, d }, new[] { s.Replace('\\', '/'), d.Replace('\\', '/') } };
    foreach (string[] f in forms) { string to = f[1]; t = Regex.Replace(t, Regex.Escape(f[0]), m => to, RegexOptions.IgnoreCase); }
    byte[] body = new UTF8Encoding(false).GetBytes(t);
    File.WriteAllBytes(Long(dst), bom ? Concat(new byte[] { 0xEF, 0xBB, 0xBF }, body) : body);
  }
  static byte[] Concat(byte[] a, byte[] b) { byte[] r = new byte[a.Length + b.Length]; Buffer.BlockCopy(a, 0, r, 0, a.Length); Buffer.BlockCopy(b, 0, r, a.Length, b.Length); return r; }
  // Clone the tree at src (a REAL directory) into dst. Never follows a reparse point: a link is recreated, not entered.
  // skipRel: a root-relative file left out (the caller writes it last, as the completion mark). The walk (directories and
  // links, in order) feeds the file work to `threads` workers: one thread took 479 s for a real codai node_modules
  // (134k files, 2026-12-26) - the time is per-file latency, not bandwidth.
  sealed class Item { public string From, To; public bool Rewrite; }
  static IEnumerable<Item> Walk(string src, string dst, string srcRoot, string dstRoot, long deadlineTicks, string skipRel, Result r) {
    string s0 = srcRoot.TrimEnd('\\'), d0 = dstRoot.TrimEnd('\\'), sRoot = src.TrimEnd('\\');
    var stack = new Stack<KeyValuePair<string, string>>();
    Directory.CreateDirectory(dst);
    stack.Push(new KeyValuePair<string, string>(src, dst));
    long n = 0;
    while (stack.Count > 0) {
      var cur = stack.Pop();
      foreach (FileSystemInfo e in new DirectoryInfo(cur.Key).EnumerateFileSystemInfos()) {
        if ((++n & 1023) == 0 && DateTime.UtcNow.Ticks > deadlineTicks) throw new TimeoutException("node_modules clone past its deadline after " + n + " entries");
        string to = Path.Combine(cur.Value, e.Name);
        string rel = e.FullName.Substring(sRoot.Length).TrimStart('\\');
        bool isDir = (e.Attributes & FileAttributes.Directory) != 0;
        if ((e.Attributes & FileAttributes.ReparsePoint) != 0) {
          string target = e.LinkTarget;
          if (target == null) throw new IOException("a reparse point that is not a link: " + e.FullName);
          if (Path.IsPathRooted(target)) {
            string tt = target.StartsWith(@"\\?\") ? target.Substring(4) : target;
            if (tt.Equals(s0, StringComparison.OrdinalIgnoreCase) || tt.StartsWith(s0 + "\\", StringComparison.OrdinalIgnoreCase)) target = d0 + tt.Substring(s0.Length);
          }
          if (isDir) Directory.CreateSymbolicLink(to, target); else File.CreateSymbolicLink(to, target);
          r.Links++; continue;
        }
        if (isDir) { Directory.CreateDirectory(to); r.Dirs++; stack.Push(new KeyValuePair<string, string>(e.FullName, to)); continue; }
        if (skipRel != null && rel.Equals(skipRel, StringComparison.OrdinalIgnoreCase)) continue;
        yield return new Item { From = e.FullName, To = to, Rewrite = NeedsRewrite(rel) };
      }
    }
  }
  public static Result Clone(string src, string dst, string srcRoot, string dstRoot, long deadlineTicks, string skipRel, int threads) {
    Result r = new Result();
    var po = new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = Math.Max(1, threads) };
    System.Threading.Tasks.Parallel.ForEach(Walk(src, dst, srcRoot, dstRoot, deadlineTicks, skipRel, r), po, (it, state) => {
      if (DateTime.UtcNow.Ticks > deadlineTicks) throw new TimeoutException("node_modules clone past its deadline");
      if (it.Rewrite) { CopyRewritten(it.From, it.To, srcRoot, dstRoot); System.Threading.Interlocked.Increment(ref r.Rewritten); return; }
      if (CreateHardLinkW(Long(it.To), Long(it.From), IntPtr.Zero)) { System.Threading.Interlocked.Increment(ref r.Files); return; }
      File.Copy(Long(it.From), Long(it.To)); System.Threading.Interlocked.Increment(ref r.Copies);
    });
    return r;
  }
  // Delete a tree WITHOUT following a reparse point: a link is removed as an entry, its target is never touched.
  public static long SafeDelete(string root) {
    var di = new DirectoryInfo(root);
    if (!di.Exists) return 0;
    if ((di.Attributes & FileAttributes.ReparsePoint) != 0) { di.Delete(false); return 1; }
    long n = 0;
    foreach (FileSystemInfo e in di.EnumerateFileSystemInfos()) {
      bool isDir = (e.Attributes & FileAttributes.Directory) != 0;
      if ((e.Attributes & FileAttributes.ReparsePoint) != 0) { if (isDir) ((DirectoryInfo)e).Delete(false); else e.Delete(); n++; continue; }
      if (isDir) { n += SafeDelete(e.FullName); continue; }
      if ((e.Attributes & FileAttributes.ReadOnly) != 0) e.Attributes = FileAttributes.Normal;
      e.Delete(); n++;
    }
    di.Delete(false);
    return n + 1;
  }
}
'@ | Out-Null
}
# The importer keys of a pnpm lockfile - the wanted `pnpm-lock.yaml` or pnpm's CURRENT `node_modules/.pnpm/lock.yaml` (what
# it last installed; not a byte copy of the wanted one): the two-space keys of the top-level `importers:` map. $null when
# there is no such map.
function Get-LockImporters([string]$file) {
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
  $m = [regex]::Match([IO.File]::ReadAllText($file), '(?m)^importers:[ \t]*\r?\n((?:[ \t][^\r\n]*\r?\n|\r?\n)*)')
  if (-not $m.Success) { return $null }
  @([regex]::Matches($m.Groups[1].Value, '(?m)^  (?![ \t#])([^:\r\n]+):') | ForEach-Object { $_.Groups[1].Value.Trim().Trim("'", '"') } | Sort-Object -Unique)
}
# A donor: the main clone or a sibling slot whose pnpm-lock.yaml is byte-identical to the slot's AND whose current lockfile
# lists every importer the slot's lockfile does (a filtered/partial install is never cloned). The freshest install wins.
function Find-NodeModulesDonor([string]$main, [string]$path) {
  $lockF = Join-Path $path 'pnpm-lock.yaml'
  $want = (Get-FileHash -LiteralPath $lockF -Algorithm SHA1).Hash
  $need = @(Get-LockImporters $lockF)
  $self = $path.TrimEnd('\')
  $cands = @(@($main) + @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) |
      Where-Object { $_ -and $_.TrimEnd('\') -ine $self } | Sort-Object -Unique)
  $rows = @(foreach ($c in $cands) {
      $my = Join-Path $c 'node_modules\.modules.yaml'
      if (Test-Path -LiteralPath $my -PathType Leaf) { [pscustomobject]@{ path = $c; at = [IO.File]::GetLastWriteTimeUtc($my) } }
    })
  $why = 'no slot of this repo has node_modules'
  foreach ($r in @($rows | Sort-Object at -Descending)) {
    $lk = Join-Path $r.path 'pnpm-lock.yaml'
    if (-not (Test-Path -LiteralPath $lk -PathType Leaf) -or (Get-FileHash -LiteralPath $lk -Algorithm SHA1).Hash -ne $want) { $why = "no slot has node_modules for lockfile $($want.Substring(0, 8))"; continue }
    $have = Get-LockImporters (Join-Path $r.path 'node_modules\.pnpm\lock.yaml')
    if ($null -eq $have -or @($need | Where-Object { $_ -notin $have }).Count -gt 0) { $why = "only partial installs for lockfile $($want.Substring(0, 8))"; continue }
    return @{ donor = $r.path; at = $r.at; lock = $want; why = '' }
  }
  @{ donor = $null; at = $null; lock = $want; why = $why }
}
# Give the hollow slot at $path a donor's node_modules (root + every importer's). All or nothing: a marker is written
# first and pnpm's state file .modules.yaml last, so an interrupted clone is recognised (and redone) by the next prep, and
# a failed one is removed. A node_modules this function did not start is never touched.
function Copy-SlotNodeModules([string]$main, [string]$path, [string]$repoName) {
  if ($env:AGENTQ_NO_PREP_CLONE -eq '1') { return @{ ok = $false; step = 'node_modules clone disabled (AGENTQ_NO_PREP_CLONE=1)' } }
  if (-not $IsWindows) { return @{ ok = $false; step = 'node_modules clone runs on Windows only' } }
  $nm = Join-Path $path 'node_modules'
  $marker = Join-Path $nm '.agentq-clone-incomplete'
  $importers = @(Get-LockImporters (Join-Path $path 'pnpm-lock.yaml') | Where-Object { $_ -and $_ -ne '.' })
  $impDirs = @($importers | ForEach-Object { Join-Path (Join-Path $path ($_ -replace '/', '\')) 'node_modules' })
  try { Initialize-NmCloneType } catch { return @{ ok = $false; step = "node_modules clone unavailable: $($_.Exception.Message)" } }
  if (Test-Path -LiteralPath $marker) {
    [void][AqNmClone]::SafeDelete($nm)
    foreach ($x in $impDirs) { if (Test-Path -LiteralPath (Join-Path $x '.agentq-clone-incomplete')) { [void][AqNmClone]::SafeDelete($x) } }
  }
  if (Test-Path -LiteralPath $nm) { return @{ ok = $false; step = 'node_modules exists without .modules.yaml (a partial install) - not overwritten' } }
  $d = Find-NodeModulesDonor $main $path
  if (-not $d.donor) { return @{ ok = $false; step = "no node_modules donor: $($d.why)" } }
  $donorNm = Join-Path $d.donor 'node_modules'
  $maxMin = 15.0
  $cfg = Get-Config
  if ($cfg.ContainsKey('slotPrepCloneMaxMin') -and [double]$cfg['slotPrepCloneMaxMin'] -gt 0) { $maxMin = [double]$cfg['slotPrepCloneMaxMin'] }
  $deadline = [DateTime]::UtcNow.AddMinutes($maxMin).Ticks
  $threads = 8
  if ($cfg.ContainsKey('slotPrepCloneThreads') -and [int]$cfg['slotPrepCloneThreads'] -gt 0) { $threads = [int]$cfg['slotPrepCloneThreads'] }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $made = [Collections.Generic.List[string]]::new()
  $tot = @{ dirs = 0L; files = 0L; links = 0L; copies = 0L; rewritten = 0L }
  try {
    [void][IO.Directory]::CreateDirectory($nm); $made.Add($nm)
    [IO.File]::WriteAllText($marker, (Iso (Now)))
    $parts = @(, @($donorNm, $nm, '.modules.yaml'))
    foreach ($imp in $importers) {
      $rel = $imp -replace '/', '\'
      $src = Join-Path (Join-Path $d.donor $rel) 'node_modules'; $dstDir = Join-Path $path $rel
      if ((Test-Path -LiteralPath $src -PathType Container) -and (Test-Path -LiteralPath $dstDir -PathType Container) -and -not (Test-Path -LiteralPath (Join-Path $dstDir 'node_modules'))) { $parts += , @($src, (Join-Path $dstDir 'node_modules'), $null) }
    }
    foreach ($p in $parts) {
      if ($p[1] -ne $nm) { [void][IO.Directory]::CreateDirectory($p[1]); $made.Add($p[1]); [IO.File]::WriteAllText((Join-Path $p[1] '.agentq-clone-incomplete'), (Iso (Now))) }
      $r = [AqNmClone]::Clone($p[0], $p[1], $d.donor, $path, $deadline, $p[2], $threads)
      $tot.dirs += $r.Dirs; $tot.files += $r.Files; $tot.links += $r.Links; $tot.copies += $r.Copies; $tot.rewritten += $r.Rewritten
    }
    # The donor must not have moved under us (a reinstall, a checkout): its lockfile and install stamp are re-read.
    $lk2 = (Get-FileHash -LiteralPath (Join-Path $d.donor 'pnpm-lock.yaml') -Algorithm SHA1).Hash
    if ($lk2 -ne $d.lock -or [IO.File]::GetLastWriteTimeUtc((Join-Path $donorNm '.modules.yaml')) -ne $d.at) { throw "the donor $(Split-Path $d.donor -Leaf) changed during the clone" }
    foreach ($x in @($made | Where-Object { $_ -ne $nm })) { Remove-Item -LiteralPath (Join-Path $x '.agentq-clone-incomplete') -Force }
    [AqNmClone]::CopyRewritten((Join-Path $donorNm '.modules.yaml'), (Join-Path $nm '.modules.yaml'), $d.donor, $path)
    Remove-Item -LiteralPath $marker -Force
  } catch {
    $msg = $_.Exception.Message
    foreach ($x in @($made)) { try { [void][AqNmClone]::SafeDelete($x) } catch {} }
    return @{ ok = $false; step = "node_modules clone from $(Split-Path $d.donor -Leaf) failed: $msg" }
  }
  $sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  Write-Journal @{ event = 'slot-prep-cloned'; resource = "slot:${repoName}:$(Split-Path $path -Leaf)"; repo = $repoName; donor = $d.donor; lock = $d.lock.Substring(0, 8); dirs = $tot.dirs; files = $tot.files; links = $tot.links; copies = $tot.copies; rewritten = $tot.rewritten; importers = ($parts.Count - 1); sec = $sec }
  @{ ok = $true; step = "cloned node_modules from $(Split-Path $d.donor -Leaf) ($($tot.files) hard-linked files, $($tot.links) links, $($tot.rewritten) rewritten, ${sec}s)" }
}
# Fresh slots failed their first commit/gate ~19 times: missing node_modules after a lockfile change,
# no .husky/_ (hooks silently skipped), unbuilt workspace dists. Prepare-Slot makes the slot usable:
#  - a hollow pnpm slot first gets a donor slot's node_modules (Copy-SlotNodeModules, ADR 0027);
#  - repo script scripts/slot-prep.ps1 -Worktree <path> -Main <main> if present (repo knows best), with every agentq run
#    it starts pinned to this machine (AGENTQ_WHERE=local): a slot-prep install or build in the cloud returns 0 and
#    leaves the LOCAL slot exactly as it was;
#  - else for pnpm repos: frozen install under install:<repo> (-Where local) when the lockfile differs from the last
#    prep, and .husky/_ copied from the main clone when the worktree lacks it.
# Never fails the lease: problems are printed + journaled (slot-prep-failed) and the slot is marked
# not ready in <coord>/prep/<repo>--<slot>.json, so the agent knows before its first commit. A pnpm slot that still has
# no node_modules is never ready, whatever the prep script returned.
function Prepare-Slot([string]$main, [string]$path, [string]$repoName) {
  if ($env:AGENTQ_NO_PREP -eq '1') { return }
  # State lives in the coord dir, not in the slot: an untracked file there made every clean slot look
  # dirty (unlease backed it up, worktree v2 test 2026-10-18).
  $pd = Join-Path $Root 'prep'; if (-not (Test-Path -LiteralPath $pd)) { New-Item -ItemType Directory -Force $pd | Out-Null }
  $stateF = Join-Path $pd ((Safe "$repoName--$(Split-Path $path -Leaf)") + '.json')
  $st = [ordered]@{ at = (Iso (Now)); lock = ''; steps = @(); ready = $true }
  $lockF = Join-Path $path 'pnpm-lock.yaml'
  $isPnpm = Test-Path -LiteralPath $lockF
  $modsF = Join-Path $path 'node_modules\.modules.yaml'
  $cloned = $false
  try {
    if ($isPnpm -and -not (Test-Path -LiteralPath $modsF)) {
      $cl = Copy-SlotNodeModules $main $path $repoName
      $st.steps += $cl.step; $cloned = [bool]$cl.ok
    }
    $custom = Join-Path $path 'scripts\slot-prep.ps1'
    if (Test-Path -LiteralPath $custom) {
      $prevWhere = $env:AGENTQ_WHERE
      $env:AGENTQ_WHERE = 'local'
      try {
        $out = @(& pwsh -NoProfile -File $custom -Worktree $path -Main $main 2>&1 | ForEach-Object { "$_" })
        $rc = $LASTEXITCODE
      } finally { if ($null -eq $prevWhere) { Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue } else { $env:AGENTQ_WHERE = $prevWhere } }
      $st.steps += "slot-prep.ps1 rc=$rc"
      if ($rc) { $st.ready = $false; $out | Select-Object -Last 15 | ForEach-Object { [Console]::Error.WriteLine("  slot-prep: $_") } }
    } elseif ($isPnpm) {
      $lockHash = (Get-FileHash -LiteralPath $lockF -Algorithm SHA1).Hash
      $prev = $null; if (Test-Path -LiteralPath $stateF) { try { $prev = Get-Content -LiteralPath $stateF -Raw | ConvertFrom-Json } catch {} }
      $st.lock = $lockHash
      $nm = Test-Path -LiteralPath $modsF
      if ($cloned) { $st.steps += 'pnpm install skipped (node_modules cloned for this lockfile)' }
      elseif (-not $nm -or -not $prev -or (P $prev 'lock' '') -ne $lockHash -or -not (P $prev 'ready' $false)) {
        $aq = Join-Path $PSScriptRoot 'agentq.ps1'
        $out = @(& pwsh -NoProfile -File $aq run -Resource install -Where local -Purpose "slot prep $repoName/$(Split-Path $path -Leaf)" -Repo $path -- pnpm install --frozen-lockfile --prefer-offline 2>&1 | ForEach-Object { "$_" })
        $st.steps += "pnpm install rc=$LASTEXITCODE"
        if ($LASTEXITCODE) { $st.ready = $false; $out | Select-Object -Last 12 | ForEach-Object { [Console]::Error.WriteLine("  slot-prep: $_") } }
      } else { $st.steps += 'pnpm install skipped (lockfile unchanged)' }
    }
    if ($isPnpm -and -not (Test-Path -LiteralPath $modsF)) { $st.ready = $false; $st.steps += 'no node_modules after prep (the first commit would fail its prettier step)' }
    $hp = "$(& git -C $path config --get core.hooksPath 2>$null)".Trim()
    if ($hp -eq '.husky/_' -and -not (Test-Path -LiteralPath (Join-Path $path '.husky\_\pre-commit'))) {
      $srcH = Join-Path $main '.husky\_'
      if (Test-Path -LiteralPath $srcH) { Copy-Item -LiteralPath $srcH -Destination (Join-Path $path '.husky') -Recurse -Force; $st.steps += 'copied .husky/_ from main clone' }
      else { $st.ready = $false; $st.steps += '.husky/_ missing (run pnpm exec husky)' }
    }
  } catch { $st.ready = $false; $st.steps += "error: $($_.Exception.Message)" }
  try { [IO.File]::WriteAllText($stateF, ($st | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)) } catch {}
  if (-not $st.ready) {
    Write-Journal @{ event = 'slot-prep-failed'; resource = "slot:${repoName}:$(Split-Path $path -Leaf)"; reason = ($st.steps -join '; '); repo = $repoName }
    [Console]::Error.WriteLine("agentq: WARNING slot $path is not ready: $($st.steps -join '; ')")
  }
  $st
}

# Bring a slot to a fresh state at $ref (+ optional branch). The caller holds the lease and has
# already backed up anything unique, so discarding inside THIS slot is safe by construction.
function Initialize-Slot([string]$main, [string]$path, [string]$ref, [string]$branch, [bool]$copyEnv, [switch]$Preserve, [string]$BackupRef = '') {
  # Registration is decided with ZERO git spawns: a linked worktree's `.git` is a FILE holding
  # `gitdir: <common>/worktrees/<name>`, and that admin directory existing IS what `worktree list
  # --porcelain` reports for a live worktree. The old `worktree prune` + O(n) `worktree list` cost TWO
  # git spawns on every lease (measured 2026-11-27), both on the reuse hot path, where neither does work.
  $isReg = $false
  $slotGit = Join-Path $path '.git'
  if (Test-Path -LiteralPath $slotGit -PathType Leaf) {
    try {
      $gd = ([IO.File]::ReadAllText($slotGit) -replace '^gitdir:\s*', '').Trim()
      if ($gd -and -not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $path $gd }
      $isReg = [bool](Test-Path -LiteralPath $gd)
    } catch { $isReg = $false }
  }
  if (-not $isReg) {
    # `worktree prune` lives HERE now: its only job is to clear a stale admin entry so that `worktree
    # add` for THIS path cannot trip over it, and this is the one branch that adds.
    & git -C $main worktree prune 2>$null
    if (Test-Path -LiteralPath $path) {
      $left = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'node_modules', '.copilot-tmp' })
      if ($left.Count) { throw "slot ${path}: directory exists but is not a worktree of $main ($($left.Count) entries) - run 'worktree.ps1 migrate' first" }
      if ($IsWindows) { cmd /c rmdir /s /q "`"$path`"" 2>$null } else { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    & git -C $main worktree add -q --detach $path $ref 2>&1 | Out-Null
    if ($LASTEXITCODE) { throw "slot ${path}: git worktree add failed" }
  } else {
    Clear-StaleIndexLock $path
    # The three --abort calls ran UNCONDITIONALLY and failed every time on a healthy slot (rc=128, ~200 ms
    # each on this machine). Measured 2026-11-27 over 46 leases: 3 of the 7 git spawns per lease were these
    # no-ops (~600 ms), and a make-believe repo in a unit suite paid them 46 times. A linked worktree's
    # `.git` is a FILE holding `gitdir: <path>`, so the in-progress state can be read with NO git spawn:
    # abort only when there is something to abort. If .git is unreadable, keep the old unconditional loop.
    $wd = ''
    try {
      $gf = Join-Path $path '.git'
      if (Test-Path -LiteralPath $gf -PathType Leaf) {
        $wd = ([IO.File]::ReadAllText($gf) -replace '^gitdir:\s*', '').Trim()
        if ($wd -and -not [IO.Path]::IsPathRooted($wd)) { $wd = Join-Path $path $wd }
      }
    } catch { $wd = '' }
    if ($wd) {
      $stateFile = @{ 'merge' = 'MERGE_HEAD'; 'cherry-pick' = 'CHERRY_PICK_HEAD'; 'rebase' = 'REBASE_HEAD' }
      foreach ($op in 'merge', 'cherry-pick', 'rebase') {
        $busy = Test-Path -LiteralPath (Join-Path $wd $stateFile[$op])
        if (-not $busy -and $op -eq 'rebase') { $busy = (Test-Path -LiteralPath (Join-Path $wd 'rebase-merge')) -or (Test-Path -LiteralPath (Join-Path $wd 'rebase-apply')) }
        if ($busy) { & git -C $path $op --abort 2>$null | Out-Null }
      }
    } else {
      foreach ($op in 'merge', 'cherry-pick', 'rebase') { & git -C $path $op --abort 2>$null | Out-Null }
    }
    # A RE-LEASE MUST NOT EAT THE OCCUPANT'S UNCOMMITTED WORK (2026-12-16). `checkout -f` discards local
    # changes and `clean -fd` removes untracked files, so on a slot that is ALREADY where the lease points
    # they cost the tree its edits without moving HEAD at all. A chat that re-leases its own slot then finds
    # a CLEAN tree at the OLD commit and reads that as "a step reverted the tracked files" - which is what a
    # fleet-wide "the manifest was reverted to 261" report actually was: origin/main kept all 267 domains,
    # only the slot's working tree had lost the uncommitted 6 written by w4.mjs. With -Preserve the
    # destructive pair is skipped whenever it could not move HEAD AND keep the work: HEAD is already the
    # lease base, or the slot is already ON the requested branch (its own topic slot). That is also the FAST
    # path - 0 git spawns instead of 2 on the reuse/return hot path.
    # Only the chat-facing New-Lease path passes -Preserve. The pre-gate / deploy / release callers keep the
    # hard reset on purpose: their slot is a dedicated ROLE that must contain exactly the leased commit, and
    # it is never a chat's working tree.
    $target = "$(& git -C $path rev-parse --verify -q "${ref}^{commit}" 2>$null)".Trim()
    $head = Get-SlotHead $path
    $curBranch = "$(& git -C $path symbolic-ref --quiet --short HEAD 2>$null)".Trim()
    $keepTree = [bool]($Preserve -and (($target -and $head -and $target -eq $head) -or ($branch -and $curBranch -eq $branch)))
    if ($keepTree) {
      if ((-not (Test-GitCleanTracked $path)) -or @(Get-UntrackedPaths $path).Count) {
        # The ref is followed by a SPACE on purpose: a bare `refs/backup/...` inside `(...)` is captured by a
        # caller's `\S+` up to the closing paren (measured: the recover suite's ref capture came back as
        # `.../20261216-211201-e234).` and eight of its checks failed on a note that was only informational).
        $script:SlotKept = "slot ${path}: LEFT AS IT IS - HEAD is already $(Short $head 12)$(if ($branch) { " on $branch" }) and the tree holds uncommitted work, so nothing was reset$(if ($BackupRef) { ". The copy made before this lease is at $BackupRef - list it with 'agentq recover'" })."
      }
    } else {
      if ($Preserve -and ((-not (Test-GitCleanTracked $path)) -or @(Get-UntrackedPaths $path).Count)) {
        [Console]::Error.WriteLine("agentq: slot ${path} has uncommitted work and its HEAD must move to $(Short $target 12): it is discarded from the tree$(if ($BackupRef) { " after being backed up to $BackupRef" }) - that backup is the only copy, list it with 'agentq recover'.")
      }
      # `reset --hard` + `checkout --detach` + `reset --hard $ref` was three git spawns doing what ONE forced
      # checkout does (discard local changes, then move HEAD). Measured 2026-11-27: ~450 ms per lease.
      & git -C $path checkout -q -f --detach $ref 2>$null
      if ($LASTEXITCODE) { Clear-StaleIndexLock $path; & git -C $path checkout -q -f --detach $ref 2>$null }
      if ($LASTEXITCODE) { $why = @(& git -C $path checkout -q --detach $ref 2>&1 | ForEach-Object { "$_" }) -join ' | '; throw "slot ${path}: checkout $ref failed ($why)" }
      & git -C $path clean -fdq 2>$null   # not -x: keeps node_modules and build caches (the point of reuse)
    }
  }
  if ($branch) {
    $co = if ((& git -C $path rev-parse --verify -q "refs/heads/$branch" 2>$null)) { @('checkout', '-q', $branch) }
    elseif ((& git -C $path rev-parse --verify -q "refs/remotes/origin/$branch" 2>$null)) { @('checkout', '-q', '-b', $branch, '--track', "origin/$branch") }
    else { @('checkout', '-q', '-b', $branch, $ref) }
    & git -C $path @co 2>$null
    if ($LASTEXITCODE) {
      # The error carries git's own reason. It used to guess "(checked out in another worktree?)" for
      # every failure; on 2026-12-19 the real cause was a ref D/F conflict (a branch `consolidate` makes
      # `consolidate/x` impossible), and the guess sent the caller looking for a worktree that did not exist.
      $why = @(& git -C $path @co 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' | '
      throw "slot ${path}: cannot check out branch ${branch}: $(if ($why) { $why } else { 'git gave no reason' })"
    }
  }
  if ($copyEnv) {
    $cands = @(Get-ChildItem -LiteralPath $main -File -Force -Filter '.env*' -ErrorAction SilentlyContinue)
    foreach ($d in 'apps', 'packages') { $b = Join-Path $main $d; if (Test-Path $b) { $cands += Get-ChildItem -LiteralPath $b -Directory | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Force -Filter '.env*' -ErrorAction SilentlyContinue } } }
    foreach ($f in $cands) { if ($f.Name -like '*.example') { continue }; $rel = $f.FullName.Substring($main.Length).TrimStart('\', '/'); $t = Join-Path $path $rel; New-Item -ItemType Directory -Force -Path (Split-Path -Parent $t) | Out-Null; Copy-Item -LiteralPath $f.FullName -Destination $t -Force }
  }
}

function Remove-LeaseRecord($l, [string]$event, [string]$why, [string]$backupRef) {
  # Free the agent's branch: a slot left on `feat/x` blocks `git checkout feat/x` everywhere else and
  # makes deleting the branch impossible. State is already backed up (or clean) at this point.
  $p = "$(P $l 'path')"
  if ($event -notin 'lease-failed', 'lease-expire-failed' -and $p -and (Test-Path -LiteralPath (Join-Path $p '.git'))) { & git -C $p checkout -q --detach 2>$null | Out-Null }
  # OQ-001: what the chat side looked like when the lease ended. `byChat` = the release was run by a
  # chat bound to this lease (the hook records who ran `unlease`), i.e. the worker gave its own slot back
  # from another shell; that is not a loss. chatIdleMin <= 30 on anything else is the metric to drive to 0.
  $f = Get-LeaseChatFacts $l
  $chatIdle = $f.idle
  $byChat = $f.byChat
  # OQ-004 (2026-11-28). `chatIdleMin <= 30` is only a PROXY for "the holder's chat was still alive", and it
  # is the wrong one for a reclamation that is correct by construction: the chat file ages only while a call
  # NAMES the slot, so a chat whose host process died mid-task leaves it looking fresh. The scheduled
  # dead-lease reaper proves the owner dead before it releases (pid gone, or a live pid whose start time
  # disagrees with procStart), and every one of its releases was counted as slotsLostLiveChat - 11 / 58 / 77
  # in the 24 / 168 / 336 h windows ending 2026-11-28T03:28Z, all of it the reaper's `-Force` path, none of
  # it a real steal. `alive` is the liveness Read-LeasesUncached already computed (pid + procStart), so the
  # event carries the PROOF instead of the proxy. This is deliberately `-not $alive` and NOT the 120-minute
  # `leaseOwnerGoneIdleMin` patience threshold used below for the unsaved-work guard: the question here is
  # "was the owner there at all", not "has it been gone long enough to stop protecting its tree".
  # Default $true = fail safe: a lease read that somehow lost the member still counts as a loss rather than
  # silently hiding one.
  $ownerGone = -not [bool](P $l 'alive' $true)
  # Ending the lease from the holder's own session (a sweep inside its own agentq call) resets no other
  # chat's context, so it is not a loss either.
  $bySelf = ((P $l 'session' '') -eq $Session)
  # B1 (2026-12-24): the holder is told BEFORE its record goes, so there is never a moment where the slot is
  # free and its holder has no word of it (the notice is shown on the holder's next agentq call).
  if ($event -in 'lease-expire', 'lease-break', 'lease-reap' -and (P $l 'session') -ne $Session) { Add-LeaseNotice $l $event $why $backupRef }
  # B2 (2026-12-24, ADR 0017): a lease that ends UNDER its holder while the tree still holds uncommitted work
  # quarantines the slot for that holder. Written BEFORE the record goes, so no allocator ever sees the slot free and
  # unprotected; a quarantine is only read for a slot without a lease, so writing it first changes nothing else.
  # Which ends: a holder agentq still judged ALIVE that was removed with the deliberate key (-ForceLive), or a tree
  # written within slotFreshWorkMin (a live writer agentq's clocks did not see - WS9 in codai/task-10). A holder agentq
  # judged gone (stale), or a chat-grace slot taken with -Reclaim, whose tree nobody has written for that long is taken
  # over as before: backed up (proven) before the reset, journalled, and the holder told the restore command
  # (AGENTS.md take-over contract).
  if ($event -in 'lease-expire', 'lease-break', 'lease-reap' -and -not $bySelf -and (P $l 'role' '') -in $script:QuarantineRoles -and $p -and (Test-SlotTreeDirty $p) -and ((Test-SlotFreshWork $p) -or ($ForceLive -and -not [bool](P $l 'stale' $false)))) {
    $null = Set-SlotQuarantine $l.repo $l.slot $p $l "$event while the tree held uncommitted work: $why" $backupRef @($f.chats)
  }
  if ($event -eq 'lease-expire-failed') { Remove-Item -LiteralPath "$($l.file).release" -Force -ErrorAction SilentlyContinue }
  else { Remove-Item -LiteralPath $l.file, "$($l.file).hb", "$($l.file).chat", "$($l.file).work", "$($l.file).release", "$($l.file).refused", "$($l.file).capnotice" -Force -ErrorAction SilentlyContinue }
  # Slot history (2026-11-21): the holder + the backup ref survive the lease record, so a later takeover
  # can still name whose work it just found and point at the exact ref to restore from.
  Add-SlotHistory $l.repo $l.slot $event (P $l 'session') $backupRef '' $why
  Write-Journal @{ event = $event; resource = "slot:$($l.repo):$($l.slot)"; ticket = (P $l 'leaseId'); holderSession = (P $l 'session'); purpose = (P $l 'purpose'); reason = $why; ref = $backupRef; repo = $l.repo; chats = @($f.chats).Count; chatIdleMin = $chatIdle; byChat = $byChat; ownerGone = $ownerGone; bySelf = $bySelf }
}
# A worktree with no resolvable HEAD is the ONE case Backup-Slot refuses (its guard) and it can never
# succeed on a later sweep: failing closed kept the lease for ever and re-counted the SAME directory on
# every sweep (2026-11-23: `agentq slo` reported lostWorkIncidents 6, 5 of them one broken worktree, and
# the slot stayed held). So the sweep ORPHANS it (Orphan-Slot) - and because that is TERMINAL, the verdict
# must be CONFIRMED first: one retry, and the verdict is derived from the backup attempt itself - never
# from a second, independent probe.
#
# ROOT CAUSE of the 2026-11-24 "the sweep orphaned a healthy slot" report was NOT a flaky probe. It was the
# comparison in Invoke-Sweep: `$ex -eq 'orphaned'`. In PowerShell a NON-STRING left operand coerces the
# right one, so `$true -eq 'orphaned'` is TRUE - every successful expiry ($true) printed as an orphan, and
# `agentq slo` counted lost-work incidents that never happened. Written as `'orphaned' -eq $ex` now.
function Get-SlotHead([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
  foreach ($attempt in 1, 2) {
    $head = (& git -C $path rev-parse --verify -q HEAD 2>$null)
    if (-not $LASTEXITCODE -and $head) { return "$head" }
    if ($attempt -eq 1) { Start-Sleep -Milliseconds 250 }
  }
  ''
}
# Terminal outcome for that ONE case: move the directory out of the slot pool under <wtroot>\_orphans
# (every file preserved, nothing deleted) with a MOVED.txt naming repo/slot/leaseId/session and the
# backup error, then release the lease with ref ''. Remove-LeaseRecord writes the single `lease-orphan`
# journal event, so the incident is recorded ONCE and no later sweep can find the slot again. A tree that
# cannot be moved keeps the lease and a visible failure (lease-orphan-failed), like every other failure.
function Orphan-Slot($l, [string]$why) {
  # `orph`-prefixed locals ONLY: PowerShell variable names are case-insensitive and dynamically scoped, so
  # a local `$root` here would BE the script-scope `$Root` (the coord dir) for every callee - Add-SlotHistory
  # then wrote its history into <wtroot>\_orphans\slots (seen live 2026-11-24, same trap as the `script
  # scope` suite guards).
  $orphPath = "$(P $l 'path')"
  $orphErr = "backup refused: $orphPath has no valid HEAD (broken worktree)"
  $orphRoot = Join-Path (Get-WtRoot) '_orphans'
  New-Item -ItemType Directory -Force $orphRoot | Out-Null
  $orphBase = "$($l.repo)-$($l.slot)-$((Get-Date).ToString('yyyyMMdd-HHmm'))"
  $orphDir = Join-Path $orphRoot $orphBase
  for ($i = 2; Test-Path -LiteralPath $orphDir; $i++) { $orphDir = Join-Path $orphRoot "$orphBase-$i" }
  try { Move-Item -LiteralPath $orphPath -Destination $orphDir -ErrorAction Stop }
  catch {
    Write-Journal @{ event = 'lease-orphan-failed'; resource = "slot:$($l.repo):$($l.slot)"; ticket = (P $l 'leaseId'); path = $orphPath; reason = "$why; $orphErr; move failed: $($_.Exception.Message)"; repo = $l.repo }
    [Console]::Error.WriteLine("agentq: cannot orphan broken slot ${orphPath}: $($_.Exception.Message) - lease kept (journal: lease-orphan-failed)")
    return $false
  }
  $orphNote = @(
    'agentq: this worktree was ORPHANED by the sweep - it had no valid HEAD, so no backup was possible.'
    'Every file in this directory is preserved; nothing was deleted.'
    ''
    "repo:    $($l.repo)"
    "slot:    $($l.slot)"
    "leaseId: $(P $l 'leaseId')"
    "session: $(P $l 'session')"
    "purpose: $(P $l 'purpose')"
    "moved:   $(Iso (Now))"
    "from:    $orphPath"
    "why:     $why"
    "backup:  FAILED (terminal): $orphErr"
  )
  [IO.File]::WriteAllText((Join-Path $orphDir 'MOVED.txt'), (($orphNote -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
  Remove-LeaseRecord $l 'lease-orphan' $why ''
  $true
}
# Expire = back up (proven) THEN drop the record. A failed backup keeps the lease (fail closed) - EXCEPT a
# broken worktree, which is terminal: it is orphaned above, so the lease goes and the slot comes back.
# Returns $true (expired), $false (kept: backup failed) or 'orphaned', which Invoke-Sweep prints on its own.
function Expire-Lease($l, [string]$why) {
  try { $ref = Backup-Slot (P $l 'path') $l.repo $l.slot $why -CommitsOnly:((P $l 'role') -eq 'release') }
  catch {
    # The backup attempt is the single source of truth: Backup-Slot's own guard is the one terminal case
    # (no valid HEAD -> nothing to back up, ever). Deriving it here instead of from a second probe keeps the
    # two from disagreeing. Note the string must be on the LEFT of -eq (see Invoke-Sweep): `'orphaned' -eq
    # $ex`, never `$ex -eq 'orphaned'`, which is true for any non-empty string.
    if ("$($_.Exception.Message)" -match 'has no valid HEAD') { if (Orphan-Slot $l $why) { return 'orphaned' }; return $false }
    Write-Journal @{ event = 'lease-expire-failed'; resource = "slot:$($l.repo):$($l.slot)"; reason = "$why; $($_.Exception.Message)"; repo = $l.repo }; return $false
  }
  Remove-LeaseRecord $l 'lease-expire' $why $ref
  $true
}

# ---- slot quarantine (B2, 2026-12-24, ADR 0017) ----------------------------------------------------
# A slot whose lease ENDED UNDER ITS HOLDER (break, reap, expiry, -ForceLive) while the tree still held uncommitted
# work went straight back to the pool, and every new lease handed it aborted on the branch checkout - 2026-12-24
# 07:15-07:17Z codai/task-10 three times ("Your local changes ... packages/providers/src/translate.ts"), WS9 still
# writing there after the 07:11Z break, while WS7's lands stalled with the other 12 slots held. Such a slot is now
# QUARANTINED: a record next to the lease (<LDir>/<repo>/<slot>.quarantine - NOT *.json, so no lease reader ever
# parses it) keeps it out of allocation, `status` shows it and the holder is told how to take it back. It is lifted
# when its HOLDER takes it back (a lease from the holder's session or chat hands it back AS IT IS), when the tree is
# clean, when `agentq recover -Apply` restored its backup elsewhere, by `agentq quarantine -Lift -Reason`, or - the
# pool's safety valve - when nothing was written in it and its holder session made no agentq call for
# slotQuarantineMaxHours (default 6, 0 = never) AND a fresh backup of the tree is proven. An unreadable record still
# quarantines (fail closed). Land, pre-gate and release slots are machinery that is reset by design: never quarantined.
$script:QuarantineRoles = @('task', 'pinned', 'scratch')
$script:QuarantineSkipSaid = @{}
$script:NamedQuarantine = $null
function Get-SlotQuarantineFile([string]$repoName, [string]$slot) { Join-Path (Join-Path $LDir $repoName) "$slot.quarantine" }
function Read-SlotQuarantine([string]$repoName, [string]$slot) {
  $qf = Get-SlotQuarantineFile $repoName $slot
  if (-not [IO.File]::Exists($qf)) { return $null }
  $q = Read-JsonFile $qf
  if ($null -eq $q) { return $null }
  if ($q -is [string]) { return [pscustomobject]@{ repo = $repoName; slot = $slot; path = (Get-SlotPath $repoName $slot); since = ''; cause = 'the quarantine record is unreadable - kept until it is lifted by hand'; ref = ''; holderSession = ''; chat = ''; leaseId = ''; purpose = ''; branch = ''; dirty = @(); file = $qf; unreadable = $true } }
  $q | Add-Member -NotePropertyName file -NotePropertyValue $qf -Force
  $q
}
function Get-SlotQuarantines([string]$repoName) {
  $qdirs = if ($repoName) { @(Join-Path $LDir $repoName) } else { @(Get-ChildItem -LiteralPath $LDir -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName) }
  foreach ($qd in $qdirs) {
    if (-not [IO.Directory]::Exists($qd)) { continue }
    foreach ($qf in @([IO.Directory]::EnumerateFiles($qd, '*.quarantine') | Sort-Object)) {
      $q = Read-SlotQuarantine (Split-Path $qd -Leaf) ([IO.Path]::GetFileNameWithoutExtension($qf))
      if ($q) { $q }
    }
  }
}
function Get-SlotDirtyPaths([string]$path, [int]$max = 20) {
  @(& git --no-optional-locks -C $path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ } | Select-Object -First $max | ForEach-Object { "$_".Trim() })
}
# Does the tree hold work a reset would discard? Uncommitted (tracked or untracked) work, or a directory that is not
# a readable worktree but is not empty either (a broken tree is inspected by hand, never handed out).
function Test-SlotTreeDirty([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $false }
  if (-not (Get-SlotHead $path)) {
    try { return [bool]@(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Where-Object { $_.Name -notin 'node_modules', '.copilot-tmp' }).Count } catch { return $true }
  }
  -not (Test-GitClean $path)
}
# Why the slot directory at $path can never be set up as a worktree of the shared clone, or '' when it can be (absent,
# empty, or a linked worktree whose gitdir is there). File system only - no git spawn - because the allocator asks it
# for every free candidate of every lease. A broken tree used to fail the FIRST lease handed it (Backup-Slot: "no valid
# HEAD"; Initialize-Slot: "not a worktree of <main>") and was quarantined only then; a standalone clone in a slot dir
# read as a clean tree, so it was never quarantined and failed every lease. What Initialize-Slot itself discards
# (node_modules, .copilot-tmp) does not count, exactly as there.
function Get-SlotBrokenReason([string]$path) {
  if (-not $path) { return '' }
  try {
    if (-not [IO.Directory]::Exists($path)) { return '' }
    $gitPath = Join-Path $path '.git'
    if ([IO.Directory]::Exists($gitPath)) { return 'it holds its own .git DIRECTORY - a separate clone, not a worktree of the shared clone' }
    if ([IO.File]::Exists($gitPath)) {
      $gd = ([IO.File]::ReadAllText($gitPath) -replace '^gitdir:\s*', '').Trim()
      if (-not $gd) { return 'its .git file names no gitdir' }
      if (-not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $path $gd }
      if (-not [IO.Directory]::Exists($gd)) { return "its .git names a gitdir that is gone ($gd)" }
      if (-not [IO.File]::Exists((Join-Path $gd 'HEAD'))) { return "its gitdir has no HEAD ($gd)" }
      return ''
    }
    $left = @([IO.Directory]::EnumerateFileSystemEntries($path) | Where-Object { [IO.Path]::GetFileName($_) -notin 'node_modules', '.copilot-tmp' })
    if ($left.Count) { return "it holds $($left.Count) entries but no .git - not a worktree" }
    ''
  } catch { "it cannot be read ($($_.Exception.Message))" }
}
# One journal line + one stderr line per slot per process, like Write-QuarantineSkip.
$script:BrokenSaid = @{}
function Write-SlotBroken([string]$repoName, [string]$slot, [string]$reason, [string]$purpose) {
  $k = "${repoName}/$slot"
  if ($script:BrokenSaid.ContainsKey($k)) { return }
  $script:BrokenSaid[$k] = $true
  Write-Journal @{ event = 'slot-broken'; resource = "slot:${repoName}:$slot"; by = "$Session"; purpose = $purpose; reason = $reason; repo = $repoName }
  [Console]::Error.WriteLine("agentq: $k is BROKEN - $reason. It is skipped and quarantined with its files kept: repair or remove it by hand (agentq quarantine shows it).")
}
# Write (or refresh) the quarantine of $repoName/$slot for $holder (the lease that ended, or $null when only the slot
# history knows who worked there). Never throws: the caller has already backed the tree up and goes on.
function Set-SlotQuarantine([string]$repoName, [string]$slot, [string]$path, $holder, [string]$cause, [string]$ref, [string[]]$chats = @()) {
  try {
    $qf = Get-SlotQuarantineFile $repoName $slot
    $prev = Read-SlotQuarantine $repoName $slot
    $keep = [bool]($prev -and -not (P $prev 'unreadable' $false))
    if (-not $holder) {
      $hist = @(Get-SlotHistory $repoName $slot 20 | Where-Object { "$(P $_ 'holder' '')" -and "$(P $_ 'holder' '')" -ne "$Session" })
      if ($hist.Count) { $holder = [pscustomobject]@{ session = "$(P $hist[-1] 'holder' '')"; leaseId = ''; purpose = ''; branch = ''; chat = '' } }
    }
    $pick = { param($k) $v = "$(P $holder $k '')"; if (-not $v -and $keep) { $v = "$(P $prev $k '')" }; $v }
    $hs = "$(P $holder 'session' '')"; if (-not $hs -and $keep) { $hs = "$(P $prev 'holderSession' '')" }
    $qref = if ($ref) { $ref } elseif ($keep) { "$(P $prev 'ref' '')" } else { '' }
    $qChats = @(@($chats) + $(if ($keep) { @(P $prev 'chats' @()) } else { @() }) | ForEach-Object { "$_" } | Where-Object { $_ } | Select-Object -Unique)
    $rec = [ordered]@{
      repo = $repoName; slot = $slot; path = $path
      since = $(if ($keep -and "$(P $prev 'since' '')") { "$(P $prev 'since' '')" } else { Iso (Now) })
      cause = $cause; ref = $qref; holderSession = $hs; chat = (& $pick 'chat'); chats = @($qChats); leaseId = (& $pick 'leaseId'); purpose = (& $pick 'purpose'); branch = (& $pick 'branch')
      by = "$Session"; at = (Iso (Now)); dirty = @(Get-SlotDirtyPaths $path 20)
    }
    $qParent = Split-Path -Parent $qf
    if (-not (Test-Path -LiteralPath $qParent)) { New-Item -ItemType Directory -Force $qParent | Out-Null }
    Write-JsonAtomic $qf $rec
    if (-not $keep) {
      Write-Journal @{ event = 'slot-quarantine'; resource = "slot:${repoName}:$slot"; ticket = $rec.leaseId; holderSession = $hs; reason = $cause; ref = $qref; dirty = @($rec.dirty).Count; repo = $repoName }
      if ($hs -and $hs -ne "$Session") { Add-LeaseNotice ([pscustomobject]@{ repo = $repoName; slot = $slot; leaseId = $rec.leaseId; purpose = $rec.purpose; branch = $rec.branch; session = $hs }) 'slot-quarantine' $cause $qref }
    }
    $true
  } catch { [Console]::Error.WriteLine("agentq: could not quarantine ${repoName}/${slot}: $($_.Exception.Message)"); $false }
}
function Clear-SlotQuarantine([string]$repoName, [string]$slot, [string]$why, [string]$ref = '') {
  $qf = Get-SlotQuarantineFile $repoName $slot
  if (-not [IO.File]::Exists($qf)) { return $false }
  $q = Read-SlotQuarantine $repoName $slot
  try { Remove-Item -LiteralPath $qf -Force -ErrorAction Stop } catch { [Console]::Error.WriteLine("agentq: could not lift the quarantine of ${repoName}/${slot}: $($_.Exception.Message)"); return $false }
  Write-Journal @{ event = 'slot-quarantine-lift'; resource = "slot:${repoName}:$slot"; ticket = "$(P $q 'leaseId' '')"; holderSession = "$(P $q 'holderSession' '')"; reason = $why; ref = $ref; repo = $repoName }
  $true
}
# The quarantine's holder. D7: the CHAT is the unit that works, so when both the record and the caller name a chat,
# the chat decides - a sibling chat of the same window (one `term-<pid>` session) is not the holder and must not be
# handed another chat's tree. Without a chat on either side, the session decides.
function Test-SlotQuarantineMine($q) {
  if (-not $q -or (P $q 'unreadable' $false)) { return $false }
  $qChats = @(@(P $q 'chats' @()) + @("$(P $q 'chat' '')") | ForEach-Object { "$_" } | Where-Object { $_ } | Select-Object -Unique)
  $me = "$(Get-CurrentChatId)"
  if ($me -and $qChats.Count) { return [bool]($qChats -contains $me) }
  $hs = "$(P $q 'holderSession' '')"
  [bool]($hs -and $hs -eq "$Session")
}
# $true while $repoName/$slot must stay out of allocation. Lifts the quarantine (journalled) once its reason is gone.
function Test-SlotQuarantined([string]$repoName, [string]$slot) {
  $q = Read-SlotQuarantine $repoName $slot
  if (-not $q) { return $false }
  if (P $q 'unreadable' $false) { return $true }
  $qpath = Get-SlotPath $repoName $slot
  if (-not (Test-Path -LiteralPath $qpath)) { return -not (Clear-SlotQuarantine $repoName $slot 'the slot directory is gone') }
  # A BROKEN tree stays out until it is repaired or its directory is gone: a standalone clone in a slot reads as a
  # clean tree, and lifting it here would only re-quarantine it at the next lease.
  if (Get-SlotBrokenReason $qpath) { return $true }
  $qhead = Get-SlotHead $qpath
  if ($qhead -and (Test-GitClean $qpath)) { return -not (Clear-SlotQuarantine $repoName $slot 'the tree is clean now - its holder committed, moved or discarded the work') }
  $maxH = [double](P (Get-Config) 'slotQuarantineMaxHours' 6)
  if ($maxH -le 0 -or -not $qhead) { return $true }
  $cut = (Now).AddHours(-$maxH)
  $since = ParseUtcOrNull "$(P $q 'since' '')"
  if (-not $since -or $since -gt $cut) { return $true }
  $hs = "$(P $q 'holderSession' '')"
  if ($hs) { $beat = Get-SessionBeatAt $hs; if ($beat -and $beat -gt $cut) { return $true } }
  if (Test-SlotWrittenSince $qpath $cut) { return $true }
  try { $qref = Backup-Slot $qpath $repoName $slot "quarantine lifted: nothing written for $maxH h" } catch { return $true }
  -not (Clear-SlotQuarantine $repoName $slot "abandoned: nothing written in the tree and no agentq call from its holder for $maxH h - backed up first" $qref)
}
# One journal line + one stderr line per slot per process: a waiting lease polls every 3 s.
function Write-QuarantineSkip([string]$repoName, [string]$slot, $q, [string]$purpose) {
  $k = "${repoName}/$slot"
  if ($script:QuarantineSkipSaid.ContainsKey($k)) { return }
  $script:QuarantineSkipSaid[$k] = $true
  Write-Journal @{ event = 'slot-quarantine-skip'; resource = "slot:${repoName}:$slot"; holderSession = "$(P $q 'holderSession' '')"; purpose = $purpose; reason = "$(P $q 'cause' '')"; repo = $repoName }
  [Console]::Error.WriteLine("agentq: skipping $k - QUARANTINED since $(P $q 'since' '?') for $(if ("$(P $q 'holderSession' '')") { "$(P $q 'holderSession' '')" } else { 'its last writer' }): $(P $q 'cause' ''). It holds uncommitted work, so it is never handed to a new lease (agentq quarantine lists it).")
}
function Get-TaskLeaseCount { @(Read-Leases $null | Where-Object { (P $_ 'role') -eq 'task' }).Count }
# Machine-wide scratch leases, the mirror of the line above: scratch slots are worktrees too, so they are
# claimed against the task budget (Get-TaskSlotBudget) while the task leases are claimed against the scratch
# offer (Get-ScratchOfferCeiling) - one resource budget for both pools.
# The PRE-GATE's own slot family (2026-11-30). The land pre-gate is MACHINERY with a bounded lifetime, and
# it used to lease `-Role scratch` - the same pool every agent's scratch work competes for. Measured over
# 7 days: 191 of 349 `land-pregate-skipped` events (55%) said no scratch slot was free (119x, lease exit 7)
# or that the session was at its share (39x, lease exit 3). A SKIPPED pre-gate is the expensive outcome: the
# topic then runs its whole 5-40 min gate INSIDE the cap-1 land lock, and that is where `land:codai`'s
# measured p90 = 1827 s / p99 = 11647 s / max = 23069 s come from. A dedicated family makes the pre-gate
# independent of both the scratch pool and the per-session share, at the one-time cost of a slot worktree +
# install per repo - the same cost `releaseSlots` and `pinned` already pay.
function Get-PregateSlotCount([string]$repoName) {
  $c = Get-Config
  if (-not $c -or -not $c.ContainsKey('pregateSlots') -or $null -eq $c['pregateSlots']) { return 1 }
  $v = $c['pregateSlots']
  if ($v -is [Collections.IDictionary]) { if ($v.Contains($repoName)) { return [math]::Max(0, [int]$v[$repoName]) }; return 1 }
  return [math]::Max(0, [int]$v)
}
# A pre-gate slot is a REAL worktree (it keeps its own install), so it must be charged to the same elastic
# budget the scratch pool draws on - otherwise `pregateSlots` would be disk nobody accounted for.
function Get-ScratchLeaseCount { @(Read-Leases $null | Where-Object { (P $_ 'role') -in 'scratch', 'pregate' }).Count }

# Take a slot lease (exclusive). Task role picks the first free task-N. Returns the lease object.
function New-Lease($repo, [string]$slot, [string]$role, [string]$purpose, [string]$branch, [int]$owner, [int]$timeoutMin, [bool]$noWait, [bool]$wait, $maxMin, [bool]$maxMinGiven) {
  $repoName = $repo.Name
  $cfg = Get-Config
  # TASK 2: the chats of the lease this call takes over, filled by the candidate loop BEFORE the expire
  # deletes the sidecar (StrictMode 3: initialised here so the read can never throw).
  $script:TakeoverChats = @()
  # B2: set by the candidate loop when the slot the caller NAMED is quarantined for someone else (refused at once).
  $script:NamedQuarantine = $null
  # `-Wait` (2026-11-18): the bound is -MaxMin (default 5 min) and expiry exits 7 with one stdout line.
  # Without it the legacy -TimeoutMin (default 60) applies and expiry exits 3, exactly as before.
  $boundMin = if ($wait) { if ($maxMinGiven) { [double]$maxMin } else { 5 } } else { $timeoutMin }
  # ADR 0013: a SUBAGENT must never queue. Its parent owns the work slot; the subagent works INSIDE that
  # slot (or takes a scratch slot), and if it cannot get one quickly it RETURNS to the parent with a note
  # instead of burning its session on a wait - the measured cost of the old behaviour was slots held by
  # dead chats and ~52.9 h/week of queue time, much of it subagents waiting for a pool their lead already
  # had. CODAI_SUBAGENT=1 (the harness sets it for subagents) turns every unnamed lease into a 60 s probe.
  if (($env:CODAI_SUBAGENT -eq '1' -or $env:AGENTQ_FAIL_FAST -eq '1') -and -not $slot -and -not $wait) {
    $wait = $true
    if (-not $maxMinGiven) { $maxMin = 1; $maxMinGiven = $true }
  }
  # $slotValid: ADR 0001 says only standard slots exist. An unknown -Slot is NEVER leased; it is either a
  # hard error (no -Wait) or a slot that never frees (with -Wait), so -Wait cannot invent a bogus slot.
  $slotValid = $true
  if ($slot) {
    $r = Get-SlotRole $repoName $slot
    if ($r) { $role = $r } else { $slotValid = $false }
    # -Wait: an unknown slot simply never frees; the bound decides (exit 7), so no throw.
    if (-not $r -and -not $wait) { throw "agentq lease: '$slot' is not a standard slot for $repoName (task-1..$($cfg.taskSlotsPerRepo), release$(if ((Get-ReleaseSlotCount $repoName) -gt 1) { ', release-2..' + (Get-ReleaseSlotCount $repoName) }), land$(if (Get-PinnedSlots $repoName) { ', pinned: ' + ((Get-PinnedSlots $repoName) -join ',') })) - ADR 0001" }
  }
  if (-not $role) { $role = 'task' }
  # -MaxMin 0 = give up at once: a deadline a moment in the past makes the first check expire.
  $deadline = if ($wait -and $boundMin -le 0) { (Now).AddSeconds(-1) } else { (Now).AddMinutes($boundMin) }
  $announced = $false
  $loadSaid = $false
  $limitSaid = $false
  # Auto-escalation (ADR 0012): an agent blocked on a slot must not have to ask the owner what to do.
  # After 10 minutes of waiting we run the sanctioned remedies once: propose (break a hung/STALE queue
  # holder, bump my waiting tickets) and sweep (expire stale leases and dead tickets). Journaled by both.
  $waitStart = Now
  $escalated = $false
  # elastic scratch pool + resource budget (2026-11-23): per-call flags, journalled ONCE across a -Wait poll.
  $script:ScratchDenied = $false
  $script:ScratchDeniedSaid = $false
  $slotBudgetSaid = $false
  $shareWaitSaid = $false
  # One exit for both expiry sites: -Wait prints ONE line to stdout and exits 7; otherwise the legacy
  # stderr message + exit 3 (byte-identical to what callers parsed before).
  $expire = {
    param([string]$whyWait, [string]$whyLegacy)
    $held = (@(Read-Leases $repoName) | ForEach-Object { "$($_.slot)=$($_.session) '$($_.purpose)' idle $($_.idleMin)m" }) -join '; '
    # B2: a quarantined slot is neither free nor leased - name it, or a waiter reads a free-looking slot it never gets.
    $quar = (@(Get-SlotQuarantines $repoName) | ForEach-Object { "$($_.slot)=QUARANTINED for $(if ("$(P $_ 'holderSession' '')") { "$(P $_ 'holderSession' '')" } else { 'its last writer' }) since $(P $_ 'since' '?')" }) -join '; '
    if ($quar) { $held = if ($held) { "$held; $quar" } else { $quar } }
    if ($wait) {
      Write-Output ("agentq: no free {0} in {1} within {2} min - {3}{4}" -f $(if ($slot) { "slot $slot" } else { "$role slot" }), $repoName, $boundMin, $whyWait, $(if ($held) { "; held: $held" } else { '' }))
      Write-Output "  next: agentq eval -Resource '$($role):$repoName' tells you whether a holder can be preempted (and the exact command), or agentq propose -Reason '...' breaks a hung one automatically."
      if ($env:CODAI_SUBAGENT -eq '1' -or $env:AGENTQ_FAIL_FAST -eq '1') { Write-Output "  SUBAGENT: do not wait. Hand the work back to the parent session (agentq note -Message 'blocked on <resource>: <what is left>') and end the turn." }
      Write-Journal @{ event = 'lease-timeout'; resource = "slot:${repoName}:$(if ($slot) { $slot } else { $role })"; purpose = $purpose; reason = $whyWait; repo = $repoName; waitedMin = $boundMin }
      exit 7
    }
    [Console]::Error.WriteLine("agentq: $whyLegacy. Held: $held")
    # Same event as the -Wait path so the SLO sees BOTH kinds of give-up (the legacy one was invisible:
    # the 40 lease-timeouts of 2026-11-12..19 counted only -Wait bounds, not -TimeoutMin abandons).
    Write-Journal @{ event = 'lease-timeout'; resource = "slot:${repoName}:$(if ($slot) { $slot } else { $role })"; purpose = $purpose; reason = $whyLegacy; repo = $repoName; waitedMin = $timeoutMin }
    exit 3
  }
  # A frozen/blocked slot is a hard stop (exit 3). Only -Wait checks it, so the plain lease is unchanged.
  if ($wait) {
    foreach ($mk in @("slot:${repoName}:$(if ($slot) { $slot } else { $role })", "slot:$repoName")) {
      $m = Get-Mark $mk
      if ($m) { Write-Output ("agentq: refused - {0} is {1}: {2}" -f $mk, "$($m.state)".ToUpper(), $m.reason); exit 3 }
    }
  }
  while ($true) {
    # OQ-004: a saturated machine takes no NEW task agent. Release/land/pinned slots are never gated (they
    # finish work already admitted); after admission.maxHoldMin the lease is granted anyway.
    $loadHeld = $false
    if ($role -eq 'task') {
      $ld = Get-AdmissionLoad
      if ($ld.saturated -and -not (Test-AdmissionOverride "slot:$repoName" $purpose $ld)) {
        $loadHeld = $true
        if (-not $loadSaid) { [Console]::Error.WriteLine("agentq: machine saturated (start probe median $($ld.median) ms > $($ld.thresholdMs) ms): no new task slot until it recovers or $([double](Get-AdmissionConfig).maxHoldMin) min pass (agentq status shows the probe)"); $loadSaid = $true }
      }
    }
    if ($loadHeld) {
      if ($noWait -or (Now) -gt $deadline) {
        if ($wait) { & $expire "the machine is saturated (start probe median $($ld.median) ms > $($ld.thresholdMs) ms)" '' }
        [Console]::Error.WriteLine("agentq: no task slot granted - the machine is saturated$(if (-not $noWait) { " (waited $timeoutMin min)" })"); exit 3
      }
      Start-Sleep -Seconds 5; continue
    }
    # OQ-005: the machine-wide limit on task leases in force right now (owner presence + night schedule).
    $agl = Get-AgentLimit
    # (B) the machine-wide task-slot budget is DERIVED from measured resources each poll, not a hand-raised
    # number: Get-TaskSlotBudget clamps the measurement to [floor+1, taskSlotsMachine]. $tb is $null for
    # non-task roles (release/land/pinned/scratch are never gated by it).
    $tb = if ($role -eq 'task') { Get-TaskSlotBudget } else { $null }
    # (C) the scratch pool is sized the same way, from the same measured budget minus the task slots already
    # held. Computed before the mutex, like $tb; $so is $null for every other role.
    $so = if ($role -eq 'scratch') { Get-ScratchOfferCeiling (Get-TaskLeaseCount) } else { $null }
    $got = With-Mutex "lease-$repoName" {
      $leases = @(Read-Leases $repoName)
      # D5 (ADR 0014) PER-SESSION SHARE - the owner ticket of 2026-11-26: ONE VS Code window is ONE session,
      # so a wide fan-out of subagents shared one id and took 12 of the pool's 12 slots; the land PRE-GATE
      # then found no scratch slot, was SKIPPED, and ran a 5-40 min repo gate inside the cap-1 land mutex.
      # A session may hold at most `fairShare.slotsPerSession` slots when > 0, else ceil(machine task cap /
      # competing sessions) floored at 1 - and only while ANOTHER live session holds a slot, so a lone
      # session keeps every slot (no regression). This runs BEFORE the candidate loop because the loop WRITES
      # the lease record: refusing afterwards would leave the slot taken, which is exactly the leak.
      $sw = if ($role -eq 'land') { $null } else { Test-SlotShareRefusal $repoName $role }
      if ($sw) { $script:SlotShareWhy = $sw; return 'SHARE' }
      $cands = if (-not $slotValid) { @() }
      elseif ($slot) { @($slot) }
      elseif ($role -eq 'task') { @(1..$cfg.taskSlotsPerRepo | ForEach-Object { "task-$_" }) }
      elseif ($role -eq 'scratch') {
        # Lowest free index from 1 upward. Indices 1..scratchSlots (the guaranteed floor) are always candidates;
        # above the floor the pool is sized by $so.offer = the machine's measured room minus the task slots it
        # already holds. When the offer stops at the floor, journal ONE `scratch-alloc-denied` with the numbers
        # so a caller (and the SLO) can see WHY land starved.
        if ($so.offer -lt $so.hard) {
          $script:ScratchDenied = $true
          if (-not $script:ScratchDeniedSaid) {
            $script:ScratchDeniedSaid = $true
            Write-Journal @{ event = 'scratch-alloc-denied'; reason = "the machine only offers $($so.offer) scratch slots (floor $($so.floor), ceiling $($so.hard)): room for $($so.room) more worktrees, $($so.tasksHeld) task slots held (freeGB $($so.freeGB), freeCommitGB $($so.freeCommitGB), need $(Get-ScratchMinFreeGB) GB free)"; index = ($so.offer + 1); freeGB = $so.freeGB; needGB = (Get-ScratchMinFreeGB); offer = $so.offer; room = $so.room; tasksHeld = $so.tasksHeld; repo = $repoName }
          }
        }
        @(1..[math]::Max($so.floor, $so.offer) | ForEach-Object { "scratch-$_" })
      }
      elseif ($role -eq 'release') { @('release') + @(2..([math]::Max(2, (Get-ReleaseSlotCount $repoName))) | Where-Object { $_ -le (Get-ReleaseSlotCount $repoName) } | ForEach-Object { "release-$_" }) }
      # The land pre-gate's reserved family (2026-11-30). Its own indices, so no amount of fleet scratch work
      # can take them, and Test-SlotShareRefusal exempts this role - a refused pre-gate costs the WHOLE queue a
      # full gate under the cap-1 land lock (measured: 191 of 349 skips in 7 days were this starvation).
      elseif ($role -eq 'pregate') { @(1..(Get-PregateSlotCount $repoName) | ForEach-Object { "pregate-$_" }) }
      else { @($role) }
      $capHit = $false
      $budgetHit = $false
      # 2026-12-20 (codai/task-1): an UNLEASED task slot with fresh unsaved work used to be tried LAST - its chat lost
      # the lease to the reaper and is still writing there - and was still handed out when nothing else was free.
      # B2 (2026-12-24) closes that last door: such a slot is quarantined for its writer and skipped (see below).
      $queue = [System.Collections.Generic.List[string]]::new(); foreach ($c in $cands) { $queue.Add("$c") }
      for ($qi = 0; $qi -lt $queue.Count; $qi++) {
        $s = $queue[$qi]
        $ownRelease = $false
        $cur = $leases | Where-Object { $_.slot -eq $s } | Select-Object -First 1
        # TASK 2: capture the chats of the lease we are about to take over BEFORE it is expired.
        # Expire-Lease -> Remove-LeaseRecord deletes the <lease>.json.chat sidecar, so reading it later (in
        # New-Lease, after the reset) always came back empty: measured 2026-11-27, holderChats=[] and every
        # same-session take-over announced itself as "displaced chat unknown" (5 assertions red). The chat
        # list is the ONLY record of which chat was working in the slot, so it must be read while it exists.
        $script:TakeoverChats = @()
        if ($cur) { try { $script:TakeoverChats = @((Read-LeaseChat $cur.file).chats) } catch { $script:TakeoverChats = @() } }
        # D7 invariant, restored 2026-11-29 (`lease chat` check 10d): a slot CHAT-BOUND to a DIFFERENT chat is
        # not this caller's to take over, however dead its owner looks - that chat may come back, and the whole
        # point of the chat key is that it gets its OWN slot back WITH its uncommitted tree. One process-cached
        # chat lookup (the idiom Test-LeaseChatMine uses); a slot with no chat binding - the common dead-terminal
        # case, and every fixture of the dead-takeover suite - is unaffected.
        if (-not (Get-Variable -Name MineChat -Scope Script -ErrorAction SilentlyContinue)) { $script:MineChat = @{ v = "$(Get-CurrentChatId)" } }
        # Chat-grace refinement (2026-12-01): a binding to another chat blocks the dead-owner takeover only
        # while that chat is still LIVE for this slot - its last tool call inside `leaseChatGraceMin`. Once
        # the bound chat is idle past the grace it is as gone as a dead owner, so the inline reclaim proceeds
        # instead of falling back to the slow stale/reaper path (up to leaseOwnerGoneIdleMin, ~120 min). An
        # unmeasurable chat clock keeps the conservative block. `chatIdleMin` is the NEWEST activity across
        # every chat bound to the slot, so one live sibling correctly keeps the block.
        $chatBoundElsewhere = $false
        $otherChats = @($script:TakeoverChats | Where-Object { $_ -and $_ -ne "$($script:MineChat.v)" })
        if ($otherChats.Count) {
          $ci = if ($cur) { P $cur 'chatIdleMin' $null } else { $null }
          $grace = [double](P $cfg 'leaseChatGraceMin' 30)
          $chatBoundElsewhere = ($null -eq $ci) -or ([double]$ci -le $grace)
        }
        # `-Exclusive` (2026-11-29): NEVER take over a slot whose holder is still ALIVE, however idle - an
        # idle holder has not GONE. The release slot is ONE worktree shared by every deploy target of a
        # repo, so a deploy that took a sibling's idle-but-live slot would `git reset --hard` the tree it is
        # deploying from (the ~25 min race won back only by luck on 2026-11-29). The provably-dead-owner
        # takeover below is untouched, so an exclusive lease still reclaims a slot whose pid is gone.
        $exclusiveLive = [bool]($Exclusive -and $cur -and (P $cur 'alive' $false))
        if ($cur -and $cur.stale -and -not $exclusiveLive) {
          $wasDead = -not (P $cur 'alive' $true)
          if (-not (Expire-Lease $cur "stale (idle $($cur.idleMin) min, owner alive=$($cur.alive)) - reclaimed by $Session")) { continue }
          # B1 (2026-12-24): a dead owner's lease is reclaimed HERE once agentq judges it stale - the inline branch below
          # no longer takes a lease whose slot or session is still active. Journalled as the dead takeover it is.
          if ($wasDead) { Write-Journal @{ event = 'lease-dead-takeover'; resource = "slot:${repoName}:$s"; ticket = (P $cur 'leaseId'); by = $Session; purpose = $purpose; holderSession = (P $cur 'session'); idleMin = $cur.idleMin; repo = $repoName; via = 'stale' } }
          $cur = $null
        }
        # DEAD-OWNER INLINE TAKEOVER (2026-11-29): a lease whose owner pid is PROVABLY dead is reclaimed by
        # the very `lease` call that needs the slot, in seconds - not only by the 1-minute reaper. The stale
        # model above makes a dead owner wait deadIdle (~45 min task) before `$stale`, and `$cur.unsaved` is
        # computed ONLY inside the stale branch, so it is `$false` (not trustworthy) here - we must not rely on
        # it. Read `alive` through P with default $true so a MISSING member fails SAFE as alive (NOT reclaimed),
        # and never reset a tree with unsaved work: reclaim only when the owner has been gone past
        # leaseOwnerGoneIdleMin, OR the slot provably has no unsaved work. `elseif` (not a second `if`) so the
        # stale lease above is never expired twice. The takeover-chat capture ran just above, before Expire-Lease.
        # A caller who EXPLICITLY asked to reclaim (-Reclaim -Reason) keeps the `lease-reclaim` path below: an
        # explicit request must not be silently downgraded to this no-reason takeover. (-not $Reclaim) is that guard.
        # B4 (2026-12-24): a LAND lease whose land process is dead is reclaimed at once, work or not - the land slot
        # holds nothing but picks of topics that live on their branches, and Expire-Lease backs it up first. Waiting
        # for its 3-min staleness inside the cap-1 lock is the wait the land-slot bound must never spend.
        # B1 (2026-12-24): only for a lease whose holder agentq cannot see working - a dead owner PID with recent
        # slot work or a live holder SESSION is not a dead holder (the 2026-12-24 03:10Z mass break). A LAND lease
        # is bound to its land process, so a dead land owner is reclaimed at once.
        elseif ($cur -and -not $Reclaim -and -not $chatBoundElsewhere -and -not (P $cur 'alive' $true) -and -not (P $cur 'held' $false) -and ((P $cur 'role' '') -eq 'land' -or "$(P $cur 'why' '')" -notin 'recent work', 'session alive') -and (($cur.idleMin -gt [double](P $cfg 'leaseOwnerGoneIdleMin' 120)) -or (-not (Test-SlotHasWork (P $cur 'path' ''))) -or ((P $cur 'role' '') -eq 'land'))) {
          if (-not (Expire-Lease $cur "dead owner - reclaimed inline by $Session (pid gone/reused, alive=false, idle $($cur.idleMin) min, role $((P $cur 'role' '')))")) { continue }
          Write-Journal @{ event = 'lease-dead-takeover'; resource = "slot:${repoName}:$s"; ticket = (P $cur 'leaseId'); by = $Session; purpose = $purpose; holderSession = (P $cur 'session'); idleMin = $cur.idleMin; repo = $repoName }
          $cur = $null
        }
        # -Reclaim (idea 8): a live lease whose ONLY protection is a chat grace (idle past its threshold,
        # not held) is taken for a blocked agent instead of a foreign `unlease` break. Requires -Reason.
        # B1 (2026-12-24): ONLY a chat grace - a lease kept by its holder SESSION, recent slot work or unsaved work
        # is a live holder, never reclaimable by another session.
        if ($cur -and $Reclaim -and -not (P $cur 'held' $false) -and $cur.idleMin -gt (P $cur 'thresholdMin' 0) -and "$(P $cur 'why' '')" -eq 'chat grace') {
          $rcWhy = "reclaimed by $Session for '$purpose' ($Reason): idle $($cur.idleMin) min > threshold $((P $cur 'thresholdMin' 0)) min, why='$(P $cur 'why' '')'"
          if (Expire-Lease $cur $rcWhy) {
            Write-Journal @{ event = 'lease-reclaim'; resource = "slot:${repoName}:$s"; ticket = (P $cur 'leaseId'); by = $Session; purpose = $purpose; reason = $Reason; idleMin = $cur.idleMin; repo = $repoName }
            $cur = $null
          }
        }
        # 2026-12-16: a RE-LEASE of a slot MY OWN session (or my own chat) already holds is not a contender for a
        # free slot - it is the same owner asking for the same slot again, which is how a chat renews its worktree
        # and what `-Preserve` exists for. Falling through to the `continue` below sent it into the WAIT loop, so
        # the OWNER of a slot could be told "waiting for a free task slot in <repo>" for a slot it already had and
        # wait the full bound for it (MEASURED in `test-slot-takeover-chat` G0 inside a real land gate: 5 min of
        # waiting for its own worktree, and G1-G3 then failed with that message instead of a verdict on the tree).
        # Only the OWNER is bypassed: a foreign lease still falls through to the normal allocation rules.
        # ONLY when the caller NAMED this slot ($Slot -eq $s). A caller that named no slot is asking for "a free
        # one", and reusing a slot it already holds would hand the same slot to every request: measured in the
        # `slot budget` suite (A1/A2/C1/C2 red, every lease answered scratch-1) the moment this bypass was not
        # narrowed - the fixture's five scratch leases all came back as the FIRST slot the session already held.
        if ($cur -and $Slot -and $Slot -eq $s -and ((Test-LeaseOurs $cur) -or (Test-LeaseChatMine $cur))) {
          $script:TakeoverChats = @()   # the same owner keeps its tree: this is not a takeover
          $cur = $null
          $ownRelease = $true
        }
        if ($cur) { continue }
        # B2 (2026-12-24, ADR 0017): never hand a new lease a slot whose tree still holds someone's uncommitted work.
        # A QUARANTINED slot (its lease ended under its holder with the work in it) goes back to that holder only - as
        # it is - and stays out of allocation for everyone else until Test-SlotQuarantined lifts it. An UNLEASED slot
        # whose tree is being written right now is a lost lease's live work (2026-12-20 codai/task-1; 2026-12-24
        # codai/task-10, where three leases in 80 s failed on it): it is quarantined for its last holder instead of
        # being reset. The caller's own re-lease (above) is its own tree and is never judged here.
        $handBack = $null
        if (-not $ownRelease -and $role -in $script:QuarantineRoles) {
          $sp = Get-SlotPath $repoName $s
          $q = Read-SlotQuarantine $repoName $s
          # A BROKEN tree is never handed to a new lease. Its holder gets it back AS IT IS only by naming the slot: an
          # unnamed lease asks for a slot it can work in.
          $broken = Get-SlotBrokenReason $sp
          if ($q -and (Test-SlotQuarantineMine $q) -and -not ($broken -and -not $slot)) { $handBack = $q }
          elseif ($q -and (Test-SlotQuarantined $repoName $s)) { Write-QuarantineSkip $repoName $s $q $purpose; if ($slot) { $script:NamedQuarantine = $q }; continue }
          elseif ($broken) {
            Write-SlotBroken $repoName $s $broken $purpose
            $null = Set-SlotQuarantine $repoName $s $sp $null "BROKEN: $broken - its files are kept; repair or remove it by hand" ''
            $qB = Read-SlotQuarantine $repoName $s
            if ($slot) { $script:NamedQuarantine = $(if ($qB) { $qB } else { [pscustomobject]@{ holderSession = ''; since = (Iso (Now)); cause = "BROKEN: $broken" } }) }
            continue
          }
          elseif (Test-SlotFreshWork $sp) {
            # Only work whose lease ended WITHOUT its holder giving the slot back: a holder that ran `unlease` itself
            # gave the tree up (it was backed up), so that slot is free as before - a self-release that leaves a log
            # file behind must not quarantine the slot for whoever comes next.
            $lastH = @(Get-SlotHistory $repoName $s 20 | Where-Object { "$(P $_ 'holder' '')" }) | Select-Object -Last 1
            $gaveBack = [bool]($lastH -and "$(P $lastH 'event' '')" -eq 'unlease')
            # D7: whose tree it is - the chats bound to the lease that just ended (captured before its expiry), else the
            # last holder session. A sibling chat of the same window is NOT the writer and must not be handed the tree.
            $freshChats = @($script:TakeoverChats | ForEach-Object { "$_" } | Where-Object { $_ })
            $meChat = "$($script:MineChat.v)"
            $mineFresh = if ($meChat -and $freshChats.Count) { [bool]($freshChats -contains $meChat) } else { [bool]($lastH -and "$(P $lastH 'holder' '')" -eq "$Session") }
            if ($gaveBack) { }
            elseif ($mineFresh) { $handBack = [pscustomobject]@{ since = ''; cause = "this session's own unleased tree with fresh work"; ref = '' } }
            else {
              Write-Journal @{ event = 'slot-defer-fresh-work'; resource = "slot:${repoName}:$s"; by = $Session; purpose = $purpose; repo = $repoName }
              $freshHolder = if ($lastH) { [pscustomobject]@{ session = "$(P $lastH 'holder' '')"; leaseId = ''; purpose = ''; branch = ''; chat = "$(@($freshChats) | Select-Object -First 1)" } } else { $null }
              $null = Set-SlotQuarantine $repoName $s $sp $freshHolder "no lease, but its tree holds unsaved work written within slotFreshWorkMin ($([double](P $cfg 'slotFreshWorkMin' 30)) min) - someone is still writing in it" '' $freshChats
              $qNew = Read-SlotQuarantine $repoName $s
              if ($qNew) { Write-QuarantineSkip $repoName $s $qNew $purpose; if ($slot) { $script:NamedQuarantine = $qNew } }
              continue
            }
          }
        }
        if ($role -eq 'task') {
          $taskN = Get-TaskLeaseCount
          if ($taskN -ge $agl.limit) { $capHit = $true; break }
          if ($tb -and $taskN -ge $tb.cap) { $budgetHit = $true; break }
        }
        $p = Get-SlotPath $repoName $s
        $st = Get-ProcStart $owner
        $l = [ordered]@{
          leaseId = [guid]::NewGuid().ToString('N').Substring(0, 8); repo = $repoName; slot = $s; role = $role; path = $p
          # Identity program (2026-11-30): the CHAT that RENTED this slot. `session` below is the WINDOW
          # (term-<AgentHostPid>), shared by every chat and every subagent of that window, so a lease that
          # names only the session cannot answer "which conversation asked for this slot" - and a sibling
          # chat that reads `status` sees its own session on somebody else's lease. The hook records the
          # chats that WORK in the slot separately, in <lease>.json.chat; the two are different facts.
          chat = "$(Get-CurrentChatId)"
          branch = "$branch"; purpose = $purpose; session = $Session; pid = $owner; procStart = $(if ($st) { Iso $st } else { $null }); created = (Iso (Now)); host = $env:COMPUTERNAME
          claims = @($(if ($role -in 'task', 'pinned') { $Claims } else { @() }))
        }
        $f = Get-LeaseFile $repoName $s
        # a chat binding / work clock left by a previous lease of this slot must not keep the new one alive
        # TASK 2: read the chats before deleting them - they are the only record of WHICH chats were working
        # in the slot when it was taken over, and Publish-SlotTakeover needs them to tell a sibling chat of
        # the same session from the chat that actually lost the tree. Losing this file without reading it is
        # what made the suppression session-wide in the first place. The candidate loop reads them FIRST
        # ($script:TakeoverChats, before Expire-Lease deletes the sidecar); the read below is the fallback for
        # a slot whose previous lease was already released and left its binding behind.
        $prevChats = @($script:TakeoverChats)
        if (-not $prevChats.Count) {
          try {
            if ([IO.File]::Exists("$f.chat")) {
              $cj = [IO.File]::ReadAllText("$f.chat") | ConvertFrom-Json
              if ("$(P $cj 'leaseId' '')") { $prevChats = @(P $cj 'chats' @() | ForEach-Object { "$_" } | Where-Object { $_ }) }
            }
          } catch { $prevChats = @() }
        }
        Remove-Item -LiteralPath "$f.chat", "$f.work", "$f.release" -Force -ErrorAction SilentlyContinue
        Write-JsonAtomic $f $l
        [IO.File]::WriteAllText("$f.hb", '')
        Write-Journal @{ event = 'lease'; resource = "slot:${repoName}:$s"; ticket = $l.leaseId; purpose = $purpose; branch = "$branch"; repo = $repoName; loadWaitSec = (Get-LoadWaitSec) }
        $ret = [pscustomobject]$l | Add-Member -NotePropertyName file -NotePropertyValue $f -PassThru | Add-Member -NotePropertyName prevChats -NotePropertyValue @($prevChats) -PassThru
        # B2: the holder's own quarantined tree - the quarantine ends with the hand-back, and Invoke-Lease keeps the tree.
        if ($handBack) {
          if (Read-SlotQuarantine $repoName $s) { $null = Clear-SlotQuarantine $repoName $s "handed back to its holder $Session (lease $($l.leaseId))" "$(P $handBack 'ref' '')" }
          $ret | Add-Member -NotePropertyName handBack -NotePropertyValue $true
          $ret | Add-Member -NotePropertyName quarantineSince -NotePropertyValue "$(P $handBack 'since' '')"
          $ret | Add-Member -NotePropertyName quarantineRef -NotePropertyValue "$(P $handBack 'ref' '')"
        }
        return $ret
      }
      if ($capHit) { 'MACHINE-CAP' } elseif ($budgetHit) { 'SLOT-BUDGET' } else { $null }
    }
    if ($got -and $got -isnot [string]) { return $got }
    # B2 (2026-12-24): a slot the caller NAMED is quarantined for someone else's uncommitted work. Waiting the legacy
    # 60 min for it is a hidden hang - it frees only when its holder takes it back or the work is saved elsewhere -
    # so the call is refused at once (exit 3, like a frozen slot), naming the holder and how the quarantine ends.
    if (-not $got -and $script:NamedQuarantine) {
      $nq = $script:NamedQuarantine
      $nqHolder = if ("$(P $nq 'holderSession' '')") { "$(P $nq 'holderSession' '')" } else { 'its last writer' }
      $nqMsg = if ("$(P $nq 'cause' '')" -like 'BROKEN:*') {
        "agentq: refused - $repoName/$slot is QUARANTINED as $(P $nq 'cause' '') (since $(P $nq 'since' '?')). No lease can set it up, so none is handed it; agentq quarantine shows it. Lease another slot (omit -Slot)."
      } else {
        "agentq: refused - $repoName/$slot is QUARANTINED since $(P $nq 'since' '?') for $nqHolder's uncommitted work ($(P $nq 'cause' '')). It is never handed to another lease: its holder takes it back with agentq lease -Repo $repoName -Slot $slot, or the work is restored elsewhere (agentq recover); agentq quarantine shows it. Lease another slot (omit -Slot)."
      }
      if ($wait) { Write-Output $nqMsg } else { [Console]::Error.WriteLine($nqMsg) }
      Write-Journal @{ event = 'lease-refused-quarantine'; resource = "slot:${repoName}:$slot"; purpose = $purpose; holderSession = "$(P $nq 'holderSession' '')"; reason = "$(P $nq 'cause' '')"; repo = $repoName }
      exit 3
    }
    # D5: over my session's share. This is NOT a slot shortage, so say what it is rather than blaming a holder.
    if ($got -eq 'SHARE' -and -not $shareWaitSaid) {
      [Console]::Error.WriteLine('agentq: my session is at its slot share - waiting for one of its slots to free or for the bound to expire')
      $shareWaitSaid = $true
    }
    if ($got -eq 'MACHINE-CAP' -and $agl.limit -lt $agl.base -and -not $limitSaid) {
      $limitSaid = $true
      Write-Journal @{ event = 'agent-limit-hold'; resource = "slot:$repoName"; purpose = $purpose; limit = [int]$agl.limit; base = [int]$agl.base; reason = $agl.why; repo = $repoName }
    }
    # (B) the derived machine budget refused this lease: ONE journal event + ONE stderr line per call.
    if ($got -eq 'SLOT-BUDGET' -and -not $slotBudgetSaid) {
      $slotBudgetSaid = $true
      $heldN = Get-TaskLeaseCount
      [Console]::Error.WriteLine("agentq: no new task slot - the derived machine budget ($($tb.cap)) is reached (held $heldN; freeGB $($tb.freeGB), freeCommitGB $($tb.freeCommitGB); floor $($tb.floor), ceiling $($tb.ceiling))")
      Write-Journal @{ event = 'slot-admission-denied'; repo = $repoName; slot = 'task'; freeGB = $tb.freeGB; freeCommitGB = $tb.freeCommitGB; budget = [int]$tb.cap; held = $heldN; scratchHeld = [int]$tb.scratchHeld }
    }
    if ($noWait -or (Now) -gt $deadline) {
      if ($got -eq 'SHARE' -and $script:SlotShareWhy) {
        # Deliberately exit 3, not the -Wait lease-timeout exit 7: another session's slot freeing does not
        # help MY session, only giving one of MY OWN slots back does, so this is a refusal and not a retry.
        [Console]::Error.WriteLine("agentq: $($script:SlotShareWhy)")
        exit 3
      }
      $why = if ($got -eq 'MACHINE-CAP') { "machine-wide task slot cap ($($agl.limit)) reached$(if ($agl.limit -ne $agl.base) { " - agent limit: $($agl.why); $($agl.base) otherwise" })" }
        elseif ($got -eq 'SLOT-BUDGET') { "the derived machine task-slot budget ($($tb.cap)) is reached (freeGB $($tb.freeGB), freeCommitGB $($tb.freeCommitGB))" }
        elseif ($role -eq 'scratch' -and $script:ScratchDenied) { "no free scratch slot in $repoName and the machine offers only $($so.offer) (floor $($so.floor), ceiling $($so.hard)): room for $($so.room) more worktrees, $($so.tasksHeld) task slots held (freeGB $($so.freeGB), freeCommitGB $($so.freeCommitGB); need $(Get-ScratchMinFreeGB) GB free)" }
        else { "no free $role slot in $repoName" }
      $whyWait = if ($got -eq 'MACHINE-CAP') { "the machine-wide task slot cap ($($agl.limit)) is reached" }
        elseif ($got -eq 'SLOT-BUDGET') { "the derived machine task-slot budget ($($tb.cap)) is reached (freeGB $($tb.freeGB))" }
        # 2026-11-26: 'it is still held' blamed the holder while the cause was often the shared room decided
        # BEFORE the mutex - and it is the string agents paste into complaints, so name the measured reason.
        elseif ($role -eq 'scratch' -and $script:ScratchDenied -and $so) { "the machine offers only $($so.offer) scratch slot(s) right now (room $($so.room), ceiling $($so.hard), $($so.tasksHeld) task slots held)" }
        else { 'it is still held' }
      & $expire $whyWait $why
    }
    if (-not $announced) { [Console]::Error.WriteLine("agentq: waiting for a free $role slot in $repoName ..."); $announced = $true }
    # B4 (2026-12-24): a land whose TICKET was broken while it waited here stops at once - it no longer holds
    # land:<repo>, and a ticketless land polling for the slot would jump the queue the moment it frees
    # (2026-12-24 08:40-08:43Z: two of them, stopped by hand). The hook throws; Invoke-Land maps it to exit 3.
    if ($script:LeaseAbort) { & $script:LeaseAbort }
    if (-not $escalated -and ((Now) - $waitStart).TotalMinutes -ge 10) {
      $escalated = $true
      [Console]::Error.WriteLine('agentq: waited 10 min - trying the sanctioned remedies once (propose + sweep)')
      try { $prevR = $Reason; $script:Reason = "auto-escalation: waited 10 min for a $role slot in $repoName"; $null = Invoke-Propose } catch { } finally { $script:Reason = $prevR }
      try { $null = Invoke-Sweep } catch { }
    }
    Start-Sleep -Seconds 3
  }
}

# ---- path claims (ADR 0005 / ADR 0003 W4-2) ----------------------------------------------------
# Advisory: a lease may declare the paths it will touch ('apps/hub/**,packages/ui/**'). Overlaps with other
# live leases of the repo are printed + journaled (claim-overlap); a land ticket from a claiming slot carries
# the claims, and among WAITING land tickets an overlapping younger lease ranks after the older one.
function Get-ClaimPrefix([string]$g) {
  $g = $g.Replace('\', '/').TrimStart('/')
  $i = $g.IndexOfAny([char[]]'*?[')
  $p = if ($i -ge 0) { $g.Substring(0, $i) } else { $g }
  # Only whole segments count: 'apps/hu*' -> 'apps/'; 'apps/hub/**' -> 'apps/hub/'
  if ($i -ge 0 -and -not $p.EndsWith('/')) { $j = $p.LastIndexOf('/'); $p = if ($j -ge 0) { $p.Substring(0, $j + 1) } else { '' } }
  $p
}
function Test-GlobOverlap([string]$a, [string]$b) {
  $pa = Get-ClaimPrefix $a; $pb = Get-ClaimPrefix $b
  $wa = $a -match '[*?\[]'; $wb = $b -match '[*?\[]'
  if (-not $wa -and -not $wb) { return $a.TrimStart('/') -eq $b.TrimStart('/') }
  # Literal path vs glob: the literal must lie under the glob's prefix (or equal it as a dir).
  if (-not $wa) { return ($a.TrimStart('/') + '/').StartsWith($pb) -or $a.TrimStart('/').StartsWith($pb) }
  if (-not $wb) { return ($b.TrimStart('/') + '/').StartsWith($pa) -or $b.TrimStart('/').StartsWith($pa) }
  $pa.StartsWith($pb) -or $pb.StartsWith($pa)
}
function Test-ClaimOverlap($ca, $cb) {
  $hits = @()
  foreach ($x in @($ca)) { foreach ($y in @($cb)) { if ($x -and $y -and (Test-GlobOverlap "$x" "$y")) { $hits += "$x ~ $y" } } }
  $hits
}
function Show-ClaimOverlaps($repoName, $lease, $claims) {
  if (-not @($claims).Count) { return }
  foreach ($o in @(Read-Leases $repoName | Where-Object { $_.leaseId -ne $lease.leaseId -and -not $_.stale -and @(P $_ 'claims' @()).Count })) {
    $hits = @(Test-ClaimOverlap $claims (P $o 'claims' @()))
    if (-not $hits.Count) { continue }
    Write-Journal @{ event = 'claim-overlap'; resource = "slot:${repoName}:$($lease.slot)"; ticket = $lease.leaseId; paths = $hits; reason = "overlaps $($o.slot) ($($o.session) '$($o.purpose)')"; repo = $repoName }
    [Console]::Error.WriteLine("agentq: claim overlap with $repoName/$($o.slot) ($($o.session), '$($o.purpose)', since $((P $o 'created' '?'))): $($hits -join '; '). Coordinate, or expect your land to queue after theirs.")
  }
}
# Land waiters: a ticket whose claims overlap an OLDER lease's claims ranks after that ticket.
function Sort-ByClaims([object[]]$w) {
  $list = [System.Collections.Generic.List[object]]::new(); foreach ($x in $w) { $list.Add($x) }
  for ($pass = 0; $pass -lt $list.Count; $pass++) {
    $moved = $false
    for ($i = 0; $i -lt $list.Count - 1; $i++) {
      $a = $list[$i]
      $ca = @(P $a 'claims' @()); if (-not $ca.Count) { continue }
      for ($j = $i + 1; $j -lt $list.Count; $j++) {
        $b = $list[$j]; $cb = @(P $b 'claims' @()); if (-not $cb.Count) { continue }
        $la = "$(P $a 'leaseCreated' '')"; $lb = "$(P $b 'leaseCreated' '')"
        if ($la -and $lb -and [string]::CompareOrdinal($lb, $la) -lt 0 -and @(Test-ClaimOverlap $ca $cb).Count) { $list.RemoveAt($j); $list.Insert($i, $b); $moved = $true; break }
      }
      if ($moved) { break }
    }
    if (-not $moved) { break }
  }
  @($list)
}
function Invoke-Claim {
  if (-not $LeaseId -or -not @($Claims).Count) { throw "agentq claim -LeaseId <id> -Claims 'apps/x/**,packages/y/**' (replaces the lease's claims)" }
  $l = Read-Leases $null | Where-Object { (P $_ 'leaseId') -eq $LeaseId } | Select-Object -First 1
  if (-not $l) { throw "agentq claim: no live lease $LeaseId" }
  $raw = Get-Content -LiteralPath $l.file -Raw | ConvertFrom-Json -AsHashtable
  $raw.claims = @($Claims)
  Write-JsonAtomic $l.file $raw
  Write-Journal @{ event = 'claim'; resource = "slot:$($l.repo):$($l.slot)"; ticket = $LeaseId; paths = @($Claims); repo = $l.repo }
  Write-Output "claims on $($l.repo)/$($l.slot): $(@($Claims) -join ', ')"
  Show-ClaimOverlaps $l.repo $l @($Claims)
}

function Update-LeaseOrigin([string]$main, [string]$repoName) {
  if ($env:AGENTQ_NO_FETCH -eq '1') { return }
  # NOT a hardcoded 30 s. This call was the ONLY network git verb in the file that did not inherit the
  # fleet's declared bound (`gitNetTimeoutSec`, 600 s in the live config; 180 s is Invoke-GitNet's own
  # fallback) - 20x tighter than what the config promises - and its failure is FATAL: the throw below
  # refuses the slot outright, so an agent that cannot fetch cannot work at all, not even from cached refs.
  # Measured 2026-12-16: six `lease-fetch-failed` rows with rc 124 (the timeout) in ~15 min across three
  # repositories (frontiers-index x3, codai x2, agentq x1); frontiers-index's .git is 857 MB and a
  # `fetch --prune origin` that must actually transfer objects blows 30 s under load (the same fetch took
  # 5 s when there was nothing to transfer). `-TimeoutSec 0` here means "use Get-GitNetTimeoutSec", which
  # is what every other caller already gets by omitting the parameter.
  # 2026-12-16, second half of the same lesson: the FATAL part was the real defect, and the bound goes back to
  # a LEASE-sized one. `gitNetTimeoutSec` (600 s live) is declared for a deploy/salvage whose transfer IS the
  # work; inside a lease the fetch is an optimisation - freshness of the base - and a lease that waits 10 min
  # and then REFUSES the slot is the worst of both. MEASURED 2026-12-16: `lease chat` (an isolated fixture!)
  # sat >20 min inside `agentq lease -Slot task-1 ... -Json` until the gate's 25-min cap killed the run, and an
  # agent whose fetch merely timed out could not take a slot at all - six `lease-fetch-failed` rc-124 rows in
  # ~15 min across three repos. So: a shorter bound, and a failure that WARNS and continues on cached refs.
  # A ref that is genuinely absent still fails loudly at the checkout, with git's own message; what must never
  # happen again is a lease that cannot be taken because the network was slow.
  $leaseFetchSec = 60
  try { $v = [int]($env:AGENTQ_LEASE_FETCH_SEC); if ($v -gt 0) { $leaseFetchSec = $v } } catch { }
  Invoke-GitNet @('-C', $main, 'fetch', '-q', '--prune', 'origin') -TimeoutSec $leaseFetchSec | Out-Null
  $fetchCode = $LASTEXITCODE
  if ($fetchCode) {
    $remotes = @(& git -C $main remote)
    if ($LASTEXITCODE -eq 0 -and $remotes -notcontains 'origin') { return }
    Write-Journal @{ event = 'lease-fetch-failed'; resource = "slot:$repoName"; rc = $fetchCode; repo = $repoName; nonFatal = $true; bound = $leaseFetchSec }
    [Console]::Error.WriteLine("agentq: git fetch origin failed (exit $fetchCode) for $repoName within ${leaseFetchSec}s - the lease continues on CACHED refs; a ref that is really missing fails at the checkout.")
  }
}

function Get-LeaseBaseRef([string]$main) {
  $up = "$(& git -C $main rev-parse --symbolic-full-name '@{u}' 2>$null)".Trim()
  if ($up) { return $up }
  $baseBranch = "$(& git -C $main symbolic-ref --quiet --short HEAD)".Trim()
  $remote = "$(& git -C $main config --get "branch.$baseBranch.remote" 2>$null)".Trim()
  if ($remote -and $remote -ne '.') { throw "agentq lease: configured upstream for $baseBranch is unavailable. Specify a valid -Ref." }
  'HEAD'
}

function Invoke-Lease {
  $script:TakeoverNote = ''
  $script:SlotKept = ''
  $script:ReuseMine = $null
  $repo = Get-RepoInfo $RepoArg
  Assert-ExpectedRepo $repo
  if (-not $repo) { throw 'agentq lease: not in a git repo (pass -Repo)' }
  if (-not $Purpose -and -not $Wait) { throw 'agentq lease: -Purpose is required (other agents read it)' }
  # -Reclaim (idea 8) takes another session's grace-held slot, so it needs a journalled reason like `break`.
  if ($Reclaim -and -not $Reason) { throw "agentq lease: -Reclaim needs -Reason '...' (it expires another session's slot that only a chat grace was holding)" }
  # -Wait is also a bounded "is a slot free?" probe (usually with -MaxMin 0), so a missing -Purpose is
  # not an error there: record an explicit placeholder rather than refuse. Plain lease: still required.
  if (-not $Purpose) { $script:Purpose = '(no -Purpose: agentq lease -Wait probe)' }
  # ADR 0012 (2026-11-19): ONE task slot per session per repo. 4 of the 14 live leases that day were
  # subagent slots - a subagent shares its lead's session, and "lease another task slot" is what made
  # ~160 leases/day against a pool of 11 per repo. A second task lease from the same session is refused
  # with the two sanctioned alternatives; -Slot task-N is the deliberate override.
  if ((-not $Slot) -and "$Role" -in '', 'task' -and -not $Wait) {
    # D7: chat-aware, so a chat that comes back after a window reload is measured against the slots IT
    # holds, not against a session id that no longer exists.
    $mine = @(Read-Leases $repo.Name | Where-Object { (P $_ 'role') -eq 'task' -and (Test-LeaseOurs $_) -and -not $_.stale })
    # D7: a chat coming back after a reload still HOLDS its slot on paper, so the session-keyed match above
    # would refuse the recovery. The hand-back must be forced here rather than left to the D5 reuse below:
    # D5 matches on the ROLE and a plain `lease` carries no -Role, so the match comes back empty and the
    # caller rents a second slot - measured 2026-11-28: S1 held task-1, S2 (same chat, owner pid gone)
    # rented task-2. What falls through is the CHAT arm ONLY: a slot this session merely still HOLDS keeps
    # the ADR 0012 refusal (exit 3, asserted by ps/tests/test-agentq-v2.ps1), because reusing it on a plain
    # `lease` would silently turn a documented refusal into a second hand-out of the same slot.
    if ($mine.Count) {
      # D7 ordering: a slot my CHAT was working in (recorded owner host gone) is handed back AS IT IS, dirty
      # tree included - that tree IS this conversation's own work, and a recovery that reset or refused it
      # would be worse than renting a new slot. `Test-LeaseChatMine` already requires the recorded owner host
      # to be GONE, so a LIVE holder is never overridden (ps/tests/test-lease-chat.ps1 section 11a), and the
      # D5 cleanliness rule below is untouched for the ordinary session-held case.
      $ownRecover = $mine | Where-Object { $p = Norm-Dir "$(P $_ 'path')"; $p -and (Test-Path -LiteralPath $p) -and (Test-LeaseChatMine $_) } | Select-Object -First 1
      if ($ownRecover -and (Get-FairShare).enabled) { $script:ReuseMine = $ownRecover } else {
        $heldTxt = ($mine | ForEach-Object { "$($_.slot) ($($_.leaseId), idle $($_.idleMin)m, '$($_.purpose)')" }) -join '; '
        [Console]::Error.WriteLine("agentq: this session already holds a task slot in $($repo.Name): $heldTxt`n  Subagents work in the LEAD's slot - pass them its path instead of leasing. For isolated one-off work use a scratch slot: agentq lease -Role scratch -Purpose '<why>' (not counted against the caps, reclaimed after 15 min without work). To take a second task slot on purpose, name it: -Slot task-N. If that slot is the SAME chat coming back after a reload, name it to get it back once its tree is clean: agentq lease -Slot <slot> -Purpose '<why>'.")
        exit 3
      }
    }
  }
  # D5 (ADR 0014) REUSE BEFORE RENTING - the slot-side twin of the queue's fair share. A session that
  # already holds a CLEAN slot of the requested role in this repo gets that slot back instead of renting a
  # second one, so a fan-out of subagents stops multiplying leases. Measured 2026-11-26: ONE session held
  # 12 of a pool of 8 scratch + 4 task slots, so the land PRE-GATE found no scratch slot, was SKIPPED, and
  # ran a 5-40 min repo gate inside the cap-1 land mutex. `-Wait` is the probe/pre-gate path and never
  # reuses - the pre-gate RESETS the slot it rents to origin/<onto>, so handing it a slot this session is
  # still writing in would lose that tree.
  # 2026-11-27: a NAMED slot this session already holds now reuses immediately too - the same reuse, only
  # reached through `-Slot`. Before this, `-Slot scratch-N` on my own lease skipped D5, fell into New-Lease,
  # found the slot held and NOT stale (scratch staleness is leaseScratchIdleMin = 15 min) and waited the
  # whole bound out: measured 905-906 s in ps/tests/test-lease-spawns.ps1, i.e. 87% of the devcloud pool
  # gate (1044 s) and of every land pre-gate. `-Wait` stays excluded, so the pre-gate is unaffected and
  # Test-GitClean still refuses to hand back a dirty slot.
  # D7: the owner (harness pid) is resolved BEFORE the reuse block, because a hand-back records it on the
  # lease it takes over. One Get-DefaultOwner per lease, exactly as before.
  $owner = Get-DefaultOwner
  $main = Get-MainTop $repo
  # The pre-gate must OWN its slot (2026-11-30). D5 REUSE hands a session back a CLEAN slot it already holds
  # - exactly right for a worker, exactly wrong here: two lands of one session would both be given the same
  # pre-gate tree and the second would `git reset --hard origin/<onto>` a tree the first is gating, judging
  # commits that are not the topic's. `-Role pregate` is exclusive by nature, so the reuse path is skipped
  # for it and the candidate loop below hands out the next free index (pregate-2, ...) instead.
  # The condition is deliberately unchanged: `ps/tests/test-pregate-slot.ps1` pins the literal
  # `if (-not $Wait -and $Role -ne 'pregate')` as the proof that the pre-gate role never reuses. The
  # `-Exclusive` half is applied INSIDE, on the reuse value (see below), so both contracts hold.
  if (-not $Wait -and $Role -ne 'pregate') {
    $reuseRole = $Role
    if ($Slot -and -not $reuseRole) { $reuseRole = Get-SlotRole $repo.Name $Slot }
    # `-Exclusive` (2026-11-29) is the CALLER's version of the pre-gate rule: a release slot is ONE worktree
    # shared by every deploy target of a repo (their deploy:<repo>:<target> tickets do not exclude each
    # other), so a deploy that reused the clean slot it already holds would `git reset --hard` the tree its
    # sibling is deploying from - the ~25 min race of 2026-11-29. Refusing reuse makes the candidate loop
    # hand out ANOTHER release slot (release-2) or wait, and the refusal names the holder.
    $reuse = if ($Exclusive) { $null } elseif ($script:ReuseMine) { $script:ReuseMine } elseif ($Slot) { Get-SlotReuse $repo.Name $reuseRole $Slot } else { Get-SlotReuse $repo.Name $Role }
    if ($reuse) {
      # D7: a hand-back (recovery) does not go through Get-SlotReuse, which is what normally journals
      # `slot-reuse`; record it here too so a recovery is visible in the journal next to ordinary reuse.
      if ($script:ReuseMine) { Write-Journal @{ event = 'slot-reuse'; resource = "slot:$($repo.Name):$($reuse.slot)"; ticket = "$(P $reuse 'leaseId' '')"; session = $Session; role = "$(P $reuse 'role')"; slot = "$($reuse.slot)"; repo = $repo.Name; purpose = "$(P $reuse 'purpose')"; recovery = $true } }
      # D7: a HAND-BACK moves the lease to THIS session and host - it is a transfer of the slot, not a peek.
      # Leaving the record as the reload left it made the recovery half-done: `status` named a holder that no
      # longer exists, `alive=false` kept the slot on the dead-owner threshold (45 min) while the returning
      # chat was working in it, and handing the slot back still counted as a FOREIGN break (it needed
      # -Reason, and while its chat was fresh it could be refused outright with exit 3).
      if ($script:ReuseMine) {
        try {
          $rf = "$(P $reuse 'file' '')"
          $rawL = Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json -AsHashtable
          $stL = Get-ProcStart $owner
          $rawL['session'] = "$Session"; $rawL['pid'] = $owner; $rawL['procStart'] = $(if ($stL) { Iso $stL } else { $null }); $rawL['host'] = $env:COMPUTERNAME
          Write-JsonAtomic $rf $rawL
          Touch-Lease ([pscustomobject]@{ file = $rf })
        } catch { [Console]::Error.WriteLine("agentq: the hand-back could not record the new holder: $($_.Exception.Message)") }
      }
      $rp = "$(P $reuse 'path')"
      # `head` used to be the MAIN clone's short HEAD (`P $repo 'Sha'`), a LIE whenever the reused slot sits
      # on an older base: an agent read "reusing X @ <main sha>" and believed it was at origin/<default>
      # while the tree was 120 commits behind (the reported "my slot was on an old base"). Read the slot's
      # OWN HEAD from its .git with NO git spawn - a linked worktree's `.git` is a FILE holding
      # `gitdir: <common>/worktrees/<name>`; <gitdir>/HEAD is the 40-hex sha when detached or
      # `ref: refs/heads/<b>` on a branch. test-lease-spawns pins that the reuse arm adds NO second
      # `--short HEAD` spawn, so this must stay a file read, never `git rev-parse`.
      $slotHead = ''; $slotBranch = ''
      try {
        $gf = Join-Path $rp '.git'
        $gd = if (Test-Path -LiteralPath $gf -PathType Leaf) { ([IO.File]::ReadAllText($gf) -replace '^gitdir:\s*', '').Trim() } elseif (Test-Path -LiteralPath $gf -PathType Container) { $gf } else { '' }
        if ($gd -and -not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $rp $gd }
        if ($gd) {
          $hraw = ([IO.File]::ReadAllText((Join-Path $gd 'HEAD'))).Trim()
          if ($hraw -match '^ref:\s*refs/heads/(.+)$') { $slotBranch = $Matches[1] } elseif ($hraw -match '^[0-9a-f]{7,40}$') { $slotHead = $hraw }
        }
      } catch {}
      if ($slotBranch) { $slotHead = "$(& git -C $rp rev-parse --verify HEAD 2>$null)".Trim() }
      $mainSha = "$(P $repo 'Sha' '')"
      $slotHeadShort = if ($slotHead) { $slotHead.Substring(0, [Math]::Min(12, $slotHead.Length)) } else { '' }
      # WHOSE slot it is (owner 2026-12-02). D5 reuse matches by SESSION, so the slot can be ANOTHER chat's:
      # name the bound chats and whether the reusing chat is one of them (`foreign`), and journal it. A slot
      # my own chat worked in (a D7 recovery) is NOT foreign - that tree is this conversation's own work.
      $boundChats = @(); try { $boundChats = @((Read-LeaseChat "$(P $reuse 'file' '')").chats) } catch {}
      $meChat = "$(Get-CurrentChatId)"
      $foreign = [bool]($boundChats.Count -gt 0 -and -not ($boundChats -contains $meChat) -and -not $script:ReuseMine)
      if ($foreign) {
        Write-Journal @{ event = 'slot-reuse-foreign'; resource = "slot:$($repo.Name):$($reuse.slot)"; ticket = "$(P $reuse 'leaseId' '')"; session = $Session; chat = $meChat; bound = @($boundChats); chatIdleMin = (P $reuse 'chatIdleMin' $null); repo = $repo.Name; purpose = "$(P $reuse 'purpose')" }
      }
      # Only refresh a detached slot from this chat. A non-forced checkout
      # preserves edits that appeared after the clean check.
      if (-not $script:ReuseMine -and -not $foreign -and -not $slotBranch -and $slotHead) {
        Update-LeaseOrigin $main $repo.Name
        $up = if ($Ref) { $Ref } else { Get-LeaseBaseRef $main }
        if ($up -ne 'HEAD') {
          $upSha = "$(& git -C $main log -1 --format=%H --end-of-options $up 2>$null)".Trim()
          if ($LASTEXITCODE -or -not $upSha) { throw "agentq lease: cannot verify base '$up' for $($repo.Name)." }
          if ($upSha -ne $slotHead) {
            & git -C $rp merge-base --is-ancestor $slotHead $upSha 2>$null
            if ($LASTEXITCODE -eq 0) {
              $was = $slotHeadShort
              & git -C $rp checkout -q --detach $upSha
              if ($LASTEXITCODE) { throw "agentq lease: could not refresh $rp to $up; inspect the worktree." }
              $slotHead = $upSha
              $slotHeadShort = $upSha.Substring(0,12)
              Write-Journal @{ event = 'slot-reuse-freshbase'; resource = "slot:$($repo.Name):$($reuse.slot)"; ticket = "$(P $reuse 'leaseId' '')"; upstream = $up; was = $was; now = $slotHeadShort; repo = $repo.Name }
            }
          }
        }
      }
      $res = [pscustomobject]@{ leaseId = "$(P $reuse 'leaseId')"; repo = $repo.Name; slot = "$($reuse.slot)"; role = "$(P $reuse 'role')"; path = $rp; branch = "$(P $reuse 'branch')"; head = "$(if ($slotHeadShort) { $slotHeadShort } else { $mainSha })"; reused = $true }
      if ($Json) { $res | ConvertTo-Json -Compress } else {
        Write-Output "reusing $($res.repo)/$($res.slot) ($($res.leaseId)) -> $rp @ $($res.head) - this session already holds a clean $(if ($Role) { $Role } else { 'slot' }) slot in this repo, so no second one is rented (D5, ADR 0014)"
        Write-Output "release when done: pwsh -NoProfile -File `"$(Join-Path $PSScriptRoot 'agentq.ps1')`" unlease -Repo `"$rp`" -LeaseId $($res.leaseId)"
        # Make the silent traps VISIBLE (they produced "my slot was on an old base" and "agents confuse slots").
        if ($slotBranch) { Write-Output "  note: reused slot is on branch '$slotBranch' (not detached); reuse does NOT reset it." }
        if ($foreign) {
          $age = (P $reuse 'chatIdleMin' $null)
          Write-Output "  note: this slot is NOT this chat's - bound chat(s): $(@($boundChats) -join ', ')$(if ($null -ne $age) { " (last call ${age} min ago)" }). It is a CLEAN slot reused by SESSION (D5), so another chat may still be working on this task."
        }
        if ($slotHead -and $mainSha -and -not $slotHead.StartsWith($mainSha)) {
          $prev = "$(P $reuse 'purpose')"
          Write-Output "  note: this slot is at $($res.head), NOT the main clone's HEAD $mainSha. Previous purpose on it: '$prev'. Verify with 'git -C `"$rp`" log --oneline -1'; reset only if the tree is not yours."
          if ($foreign) {
            $aheadOut = @(& git -C $rp log --oneline "$mainSha..HEAD" 2>$null | Select-Object -First 10)
            if ($aheadOut.Count) { Write-Output "  note: commits on this slot that are NOT on $mainSha (another chat's work - do not publish them as yours):"; $aheadOut | ForEach-Object { Write-Output "        $_" } }
          }
        }
      }
      return
    }
  }
  $l = New-Lease $repo $Slot $Role $Purpose $Branch $owner $TimeoutMin $NoWait $Wait $MaxMin $MaxMinGiven
  # -Hold: an explicit, bounded, journalled claim that the holder runs a long job OUTSIDE the slot.
  if ($Hold -and $l) {
    $hm = if ($HoldMin) { [double]$HoldMin } else { [double](P (Get-Config) 'holdDefaultMin' 180) }
    try {
      $raw = Get-Content -LiteralPath $l.file -Raw | ConvertFrom-Json -AsHashtable
      $raw['holdUntil'] = Iso ((Now).AddMinutes($hm))
      Write-JsonAtomic $l.file $raw
      Write-Journal @{ event = 'lease-hold'; resource = "slot:$($l.repo):$($l.slot)"; ticket = $l.leaseId; holdMin = $hm; purpose = $Purpose; repo = $l.repo }
    } catch { [Console]::Error.WriteLine("agentq: -Hold could not be recorded: $($_.Exception.Message)") }
  }
  try {
    # Verify the fetched ref before touching the slot.
    Update-LeaseOrigin $main $repo.Name
    $refToUse = if ($Ref) { $Ref } else { Get-LeaseBaseRef $main }
    $baseTip = "$(& git -C $main log -1 --format=%H --end-of-options $refToUse 2>$null)".Trim()
    if ($LASTEXITCODE -or -not $baseTip) { throw "agentq lease: cannot verify base '$refToUse' for $($repo.Name)." }
    # Anything still unique in the dir (previous holder crashed between backup and release, a legacy
    # tree) is backed up before the reset. A failed backup aborts the lease: nothing is discarded.
    # The backup used to be INVISIBLE (the ref was discarded with [void]): 2026-11-20 21:59 another session
    # leased codai/task-3 while a previous holder's unsaved work was still in it - the work WAS saved
    # (refs/backup/wt/codai/task-3/20261120-215948-8a2e) but nobody was told, so the holder concluded it was
    # lost and rebuilt it. Now the takeover is printed, journalled, notified, and `agentq recover` can list
    # and restore it. The backup still aborts the lease when it cannot be proven (fail closed).
    $prevRef = ''
    $handBack = [bool](P $l 'handBack' $false)
    $hbBranch = ''
    if ($handBack) {
      # B2 (2026-12-24): the HOLDER's own quarantined tree comes back AS IT IS - no backup round-trip (the quarantine
      # kept one), no reset, no branch switch: the uncommitted work in it is the reason it was kept for this session.
      $hbBranch = "$(& git -C $l.path symbolic-ref --quiet --short HEAD 2>$null)".Trim()
      $hbSince = "$(P $l 'quarantineSince' '')"
      $script:SlotKept = "slot $($l.path): LEFT AS IT IS - handed back to this session: it was kept out of the pool for this session's uncommitted work$(if ($hbSince) { " since $hbSince" }); nothing was reset$(if ($Branch -and $hbBranch -ne $Branch) { ". It is on '$(if ($hbBranch) { $hbBranch } else { 'a detached HEAD' })', not '$Branch' - commit, then switch" }). Commit or clean it here."
    } elseif (Test-Path -LiteralPath $l.path) {
      $prevRef = Backup-Slot $l.path $repo.Name $l.slot "pre-reset for new lease $($l.leaseId)" -CommitsOnly:($l.role -eq 'release')
      # Nothing unique left in the dir (the reclaim/expire that preceded us already saved it) is NOT
      # "nothing to report": the slot history holds the ref that path recorded, so the take-over is still
      # announced and points at the exact backup. Without this the common case - a stale reclaim - stayed silent.
      if (-not $prevRef) {
        $h = @(Get-SlotHistory $repo.Name $l.slot 20 | Where-Object { (P $_ 'holder') -and (P $_ 'holder') -ne "$Session" })
        if ($h.Count -and (P $h[-1] 'ref')) { $prevRef = "$(P $h[-1] 'ref')" }
      }
      if ($prevRef) { Publish-SlotTakeover $repo.Name $l.slot $prevRef $l.leaseId $l.path @(P $l 'prevChats' @()) }
    }
    # -Preserve: a slot that is already at $baseTip - or already on its own $Branch - is handed back
    # untouched instead of being reset away (2026-12-16, see Initialize-Slot). Granted ONLY for a tree that
    # is the CALLER's OWN work (`Test-LeaseOurs` / the chat hand-back): a FOREIGN takeover must still get a
    # clean tree, because `Backup-Slot` above has already saved the previous holder's work and left its
    # half-finished edits in place would only confuse the new occupant.
    $mineTree = (Test-LeaseOurs $l) -or (Test-LeaseChatMine $l)
    if (-not $handBack) { Initialize-Slot $main $l.path $baseTip $Branch (-not $env:AGENTQ_NO_ENV_COPY) -Preserve:$mineTree -BackupRef $prevRef }
    if ($script:SlotKept -and -not $Json) { Write-Output $script:SlotKept }
    $slotTip = if ($handBack) { Get-SlotHead $l.path } elseif ($Branch) { "$(& git -C $l.path rev-parse --verify HEAD)".Trim() } else { $baseTip }
    if ($Branch -and $slotTip -and $slotTip -ne $baseTip -and -not $handBack) {
      & git -C $l.path merge-base --is-ancestor $slotTip $baseTip 2>$null
      if ($LASTEXITCODE -eq 0) {
        & git -C $l.path merge --ff-only --quiet $baseTip
        if ($LASTEXITCODE) { throw "agentq lease: could not fast-forward '$Branch' to $refToUse." }
        $slotTip = $baseTip
      }
    }
    if ($l.role -in 'task', 'pinned', 'scratch') { [void](Prepare-Slot $main $l.path $repo.Name) }
    if (@($Claims).Count) { Show-ClaimOverlaps $repo.Name $l @($Claims) }
    Add-SlotHistory $repo.Name $l.slot 'lease' $Session '' '' $Purpose
  } catch {
    $lfErr = "$($_.Exception.Message)"
    if ($script:TakeoverNote) { Write-Output $script:TakeoverNote }
    Remove-LeaseRecord $l 'lease-failed' $lfErr ''
    # B2 (2026-12-24): a slot this lease could not set up whose tree still holds work - a writer re-dirtied it under the
    # reset ("Your local changes ... would be overwritten by checkout"), or its backup could not be proven - is
    # quarantined for its last holder, so the next lease is not handed it and does not fail the same way (codai/task-10
    # failed three leases in 80 s on 2026-12-24). A hand-back is the holder's own tree: never quarantined against it.
    if ((P $l 'role' '') -in $script:QuarantineRoles -and -not (P $l 'handBack' $false) -and (Test-SlotTreeDirty $l.path)) {
      $lastH = @(Get-SlotHistory $l.repo $l.slot 20 | Where-Object { "$(P $_ 'event' '')" -ne 'lease-failed' -and "$(P $_ 'holder' '')" }) | Select-Object -Last 1
      $qh = if ($lastH) { [pscustomobject]@{ session = "$(P $lastH 'holder' '')"; leaseId = ''; purpose = ''; branch = ''; chat = '' } } else { $null }
      $null = Set-SlotQuarantine $l.repo $l.slot $l.path $qh "a new lease ($($l.leaseId) for $Session) could not set it up and its tree still holds work: $lfErr" ''
    }
    throw
  }
  # An existing topic can have commits of its own. Report its actual checkout.
  $res = [pscustomobject]@{ leaseId = $l.leaseId; repo = $l.repo; slot = $l.slot; role = $l.role; path = $l.path; branch = "$Branch"; head = (Short $slotTip 12); base = $baseTip; keptTree = [bool]$script:SlotKept; handBack = $handBack }
  if ($slotTip -ne $baseTip -and -not $handBack) {
    & git -C $l.path merge-base --is-ancestor $baseTip $slotTip 2>$null
    if ($LASTEXITCODE) { [Console]::Error.WriteLine("agentq: branch '$Branch' does not contain $refToUse @ $(Short $baseTip 12). Reconcile in this slot before editing or publishing.") }
  }
  if ($Json) { $res | ConvertTo-Json -Compress } else {
    Write-Output "leased $($l.repo)/$($l.slot) ($($l.leaseId)) -> $($l.path) @ $($res.head)$(if ($Branch) { " on $Branch" })"
    if ($script:TakeoverNote) { Write-Output $script:TakeoverNote }
    # $PSCommandPath here is agentq-v2.ps1 (dot-sourced), which cannot be run on its own.
    Write-Output "release when done: pwsh -NoProfile -File `"$(Join-Path $PSScriptRoot 'agentq.ps1')`" unlease -Repo `"$($l.path)`" -LeaseId $($l.leaseId)"
  }
}

function Invoke-Unlease {
  $repo = Get-RepoInfo $RepoArg
  $repoName = if ($repo) { $repo.Name } else { $null }
  if (-not $Slot -and $RepoArg) { $l0 = Find-LeaseForPath $RepoArg; if ($l0) { $script:Slot = $l0.slot; $repoName = $l0.repo } }
  if (-not $Slot -or -not $repoName) { throw 'agentq unlease -Repo <slot dir> [-Slot <slot>] -LeaseId <id> [-Reason ...]' }
  $l = (Read-Leases $repoName | Where-Object { $_.slot -eq $Slot } | Select-Object -First 1)
  if (-not $l) { Write-Output "no lease on $repoName/$Slot"; return }
  # Releasing a lease needs its exact id (break-by-id, ADR 0001 section 2); a foreign one also a reason.
  if ($LeaseId -ne $l.leaseId) {
    [Console]::Error.WriteLine("agentq: $repoName/$Slot is leased by $($l.session) ($($l.leaseId), '$($l.purpose)', idle $($l.idleMin)m, alive=$($l.alive)). Pass -LeaseId $($l.leaseId)$(if (-not (Test-LeaseMine $l)) { " -Reason '...'" })")
    exit 2
  }
  # D7 (owner 2026-11-28): what decides a BREAK stays the SESSION, deliberately. A chat id must not decide a
  # lease-break vs unlease: `.chats` remembers a chat that worked in the slot ONCE, so a wrong "mine" here
  # would record a real loss as a benign release (the suite's "released by its own chat from another shell ->
  # lease-break with byChat=true" case becomes a silent `unlease` if the chat key is allowed in). What D7
  # fixes is the RECOVERY half - the chat gets its slot BACK (Test-LeaseOurs in Invoke-Lease / Invoke-Recover
  # / the land pre-gate) and, because that hand-back records the new session on the lease, it can then give
  # that slot back as a normal release.
  $foreign = -not (Test-LeaseMine $l)
  if ($foreign -and -not $Reason) { [Console]::Error.WriteLine("agentq: lease belongs to $($l.session); breaking it needs -Reason"); exit 2 }
  # OQ-001 / ADR 0009 stage 0: the one loss the SLO drives to 0 is a lease ended while its holder's chat was
  # still live (`slotsLostLiveChat` - 3 lease-break + 1 lease-expire in the 24 h to 2026-11-20, reasons like
  # "the research-reference gate is on main"). The breaker is rarely wrong about the WORK, but the holder's
  # chat still holds plan and context and the slot is reset under it. Refuse exactly what the SLO would
  # count: a break initiated by the holder's own chat (from another shell), or any break once the chat is
  # older than the window, still goes through. The override is explicit and journalled: -Force -Reason.
  $f = Get-LeaseChatFacts $l
  if ($foreign -and -not $Force -and $f.live) {
    $who = if ($f.chats.Count) { @($f.chats) -join ', ' } else { '(unknown)' }
    [Console]::Error.WriteLine("agentq: NOT released - $repoName/$Slot is held by $($l.session) ('$($l.purpose)') and its chat was active $($f.idle) min ago (chat $who). That is the loss the SLO counts as slotsLostLiveChat: the holder's context is still alive while the slot is reset under it. Coordinate with it (agentq status -All, hub /ops/agentq) or wait; if the holder is genuinely gone and only the chat file is stale-fresh, re-run with -Force -Reason '<why>' (journalled, and the holder is notified).")
    exit 3
  }
  # B1 (2026-12-24, ADR 0017): a foreign break of a lease that agentq ITSELF does not judge stale is refused,
  # -Force or not. The scheduled dead-lease reaper breaks through `unlease` ("pid N does not exist", then a
  # retry with -Force) and the pid guards below only knew the OWNER PROCESS - but the owner pid is the agent
  # host (a shared `copilot` server, or a detached task's shell that exits at once), so a restart or a detached
  # lease made every holder look dead: 2026-12-24 03:10Z 13 of 15 leases freed with holders still working
  # (idle 1-141 min, 10 of them journaled 0.5-41 min before), and 07:11Z codai/task-10 six minutes after its slot
  # was touched. `stale` is the one verdict that weighs slot work, the holder SESSION's own heartbeat and the
  # unsaved-work guard (Read-LeasesUncached); a breaker never overrules it with a pid. Not affected: the holder's
  # own chat giving the slot back (byChat), a lease whose only protection is a chat grace (the chat guard above
  # owns that), and the deliberate second key -ForceLive (journalled, the holder is notified, a dirty slot is
  # quarantined for it). Journalled `lease-break-refused` at most once an hour per lease.
  if ($foreign -and -not $ForceLive -and -not $f.byChat -and -not $l.stale -and "$(P $l 'why' '')" -ne 'chat grace') {
    $rf = "$($l.file).refused"
    if (-not (Test-Path -LiteralPath $rf) -or ((Now) - (Get-Item -LiteralPath $rf).LastWriteTimeUtc).TotalMinutes -ge 60) {
      try { [IO.File]::WriteAllText($rf, "$Session") } catch {}
      Write-Journal @{ event = 'lease-break-refused'; resource = "slot:${repoName}:$Slot"; ticket = $l.leaseId; holderSession = (P $l 'session'); pid = (P $l 'pid'); alive = [bool](P $l 'alive' $false); why = "$(P $l 'why' '')"; idleMin = $l.idleMin; sessionIdleMin = (P $l 'sessionIdleMin' $null); reason = $(if ($Reason) { $Reason } else { '' }); repo = $repoName }
    }
    $sessTxt = if ($null -ne (P $l 'sessionIdleMin' $null)) { "its session's last agentq call $(P $l 'sessionIdleMin') min ago" } else { 'no session heartbeat on record' }
    [Console]::Error.WriteLine("agentq: NOT released - $repoName/$Slot is held by $($l.session) ('$($l.purpose)') and that holder is STILL ALIVE by agentq's own verdict (why=$(P $l 'why' ''): slot activity $($l.idleMin) min ago, $sessTxt, owner pid $(P $l 'pid' '') alive=$($l.alive), stale=False). A dead owner PID is not a dead holder: the pid is the agent host, and agent tool calls run in fresh processes. The lease is released by its holder, or by the sweep once agentq itself judges it stale; a deliberate steal needs -ForceLive -Reason '<why>' (journalled; the holder is notified and a dirty slot is quarantined for it).")
    exit 3
  }
  # A LIVE OWNER PROCESS ALSO OUTRANKS A QUIET CHAT (2026-12-20). The chat guard above lets a foreign break
  # through once the holder's chat has been silent past the live window, and the process guard below only
  # looked at -Force - so a foreign `unlease -Reason` with NO -Force ended a lease whose owner process was
  # alive. Measured 2026-12-20T18:40Z: the scheduled reaper's first call (no -Force) broke agentq/task-1 and
  # codai/task-1 with chatIdleMin 37.6 / 35.0 and ownerGone=false, exit 0. The holder's own chat giving its
  # slot back from another shell (byChat) is not a loss and still goes through; anything else needs the
  # owner gone, or the deliberate second key -ForceLive.
  if ($foreign -and -not $Force -and -not $ForceLive -and -not $f.byChat -and (P $l 'alive' $true)) {
    [Console]::Error.WriteLine("agentq: NOT released - $repoName/$Slot is held by $($l.session) ('$($l.purpose)', pid $(P $l 'pid' ''), idle $($l.idleMin)m) and that owner PROCESS is STILL ALIVE. A quiet chat is not proof the holder stopped (a long command ages the chat clock to nothing). A live holder is ended from its own session, or by waiting; stealing it deliberately - the slot is reset and the holder loses its context - needs -ForceLive -Reason '<why>'.")
    exit 3
  }
  # A LIVE OWNER PROCESS OUTRANKS -Force (2026-12-16). The chat clock above is a PROXY and it ages to
  # nothing while a long command runs, so "-Force" used to end a lease whose session was still working -
  # that is how a force-release handed a slot (uncommitted work included) to the next lease, and its owner
  # then read the reset tree as "a step reverted my files". The owner's PROCESS liveness is the fact the
  # scheduled dead-lease reaper already requires before it releases, so -Force keeps exactly that power and
  # a deliberate steal needs the second key: -ForceLive. Both are journalled.
  if ($foreign -and $Force -and -not $ForceLive -and (P $l 'alive' $true)) {
    [Console]::Error.WriteLine("agentq: NOT released - $repoName/$Slot is held by $($l.session) ('$($l.purpose)', pid $(P $l 'pid' ''), idle $($l.idleMin)m) and that owner PROCESS is STILL ALIVE. -Force is for a holder that is GONE (pid + start time); a live one is ended from its own session, or by waiting (it is released the moment that session unleases). Stealing it deliberately - the slot is reset and the holder loses its context - needs -ForceLive -Reason '<why>'.")
    exit 3
  }
  $why = if ($Reason) { $Reason } else { 'released by holder' }
  if ($foreign -and $ForceLive -and ((P $l 'alive' $true) -or -not $l.stale)) { Write-Journal @{ event = 'lease-forcelive'; resource = "slot:$repoName/$Slot"; ticket = $l.leaseId; holderSession = (P $l 'session'); pid = (P $l 'pid'); stale = [bool]$l.stale; why = "$(P $l 'why' '')"; reason = $why } }
  try { $ref = Backup-Slot (P $l 'path') $repoName $Slot $why -CommitsOnly:((P $l 'role') -eq 'release') }
  catch { [Console]::Error.WriteLine("agentq: NOT released - backup failed: $($_.Exception.Message)"); exit 3 }
  Remove-LeaseRecord $l $(if ($foreign) { 'lease-break' } else { 'unlease' }) $why $ref
  Write-Output "released $repoName/$Slot$(if ($ref) { " (unsaved state backed up to $ref)" } else { ' (clean, nothing to back up)' })"
}

# `agentq reap` (owner 2026-12-01): release the leases `status` ALREADY LISTS under REAPABLE - the ones that
# are STALE (`$l.stale`), or (with `-All`) merely IDLE past the idle bound - in ONE step, and LOSSLESSLY:
# every release goes through the SAME `Backup-Slot` + `Remove-LeaseRecord` path `unlease` uses, so an
# unsaved tree is published to `refs/backup/wt/<repo>/<slot>/<ts>` first and a failed backup keeps the lease.
# DRY RUN unless `-Apply` (the same flag `recover` reuses). A lease whose bound chat is still LIVE is SKIPPED
# - breaking it is exactly the `slotsLostLiveChat` loss the SLO drives to 0 - unless `-Force -Reason '<why>'`.
function Invoke-Reap {
  $only = if ($RepoArg) { $r0 = Get-RepoInfo $RepoArg; if ($r0) { $r0.Name } } else { $null }
  $idleMin = [double](P (Get-Config) 'leaseIdleMin' 45)
  $rows = @(Read-Leases $only | Where-Object { $_.stale -or ($All -and ([double]$_.idleMin -ge $idleMin)) } | Sort-Object -Property idleMin -Descending)
  if (-not $rows.Count) { Write-Output $(if ($only) { "nothing to reap in $only" } else { 'nothing to reap' }); return }
  if ($Json) {
    $rows | ForEach-Object { [pscustomobject]@{ repo = $_.repo; slot = $_.slot; leaseId = $_.leaseId; session = $_.session; purpose = $_.purpose; idleMin = $_.idleMin; stale = $_.stale; alive = $_.alive } } | ConvertTo-Json -Compress
    return
  }
  $n = 0; $skipped = 0
  foreach ($l in $rows) {
    # B1 (2026-12-24): `reap -All` also lists leases that are idle but NOT stale - a holder agentq still judges
    # alive (its session beat, slot work, unsaved work). Those are listed, never released, unless the caller
    # turns the second key (-ForceLive), exactly as a foreign `unlease` of them is refused.
    if (-not $l.stale -and -not $ForceLive) {
      $skipped++
      Write-Output "SKIP $($l.repo)/$($l.slot): idle $($l.idleMin)m but NOT stale (why=$(P $l 'why' ''), holderAlive=$(P $l 'holderAlive' '')) - its holder is alive by agentq's own verdict; -ForceLive -Reason '<why>' releases it deliberately"
      continue
    }
    $f = Get-LeaseChatFacts $l
    if ($f.live -and -not $Force) {
      $skipped++
      $who = if ($f.chats.Count) { @($f.chats) -join ', ' } else { '(unknown)' }
      Write-Output "SKIP $($l.repo)/$($l.slot): holder chat was active $($f.idle) min ago ($who) - a break would be a slotsLostLiveChat; re-run with -Force -Reason '<why>' if the holder is genuinely gone"
      continue
    }
    if (-not $Apply) {
      Write-Output "reapable $($l.repo)/$($l.slot) ($($l.session) '$($l.purpose)', idle $($l.idleMin)m, stale=$($l.stale), alive=$($l.alive))"
      Write-Output "  release: agentq unlease -Repo `"$(P $l 'path')`" -LeaseId $($l.leaseId)$(if (-not (Test-LeaseMine $l)) { " -Force -Reason 'reap idle/stale'" })"
      continue
    }
    $why = if ($Reason) { $Reason } else { 'reap idle/stale (agentq reap -Apply)' }
    try { $ref = Backup-Slot (P $l 'path') $l.repo $l.slot $why -CommitsOnly:((P $l 'role') -eq 'release') }
    catch { Write-Output "KEPT $($l.repo)/$($l.slot): backup failed - $($_.Exception.Message) (journal: lease-expire-failed)"; continue }
    Remove-LeaseRecord $l 'lease-reap' $why $ref
    Write-Output "reaped $($l.repo)/$($l.slot)$(if ($ref) { " (unsaved state backed up to $ref)" } else { ' (clean, nothing to back up)' })"
    $n++
  }
  Write-Output "reap: released=$n skipped=$skipped$(if (-not $Apply) { ' (dry run - pass -Apply to release)' })"
}

function Invoke-Renew {
  $p = if ($WtPath) { $WtPath } else { (Get-Location).Path }
  $l = if ($LeaseId) { Read-Leases $null | Where-Object { (P $_ 'leaseId') -eq $LeaseId } | Select-Object -First 1 } else { Find-LeaseForPath $p }
  if ($l) { Touch-Lease $l; Write-Output "renewed $($l.repo)/$($l.slot)" } else { Write-Output "no lease covers $p" }
}

# ---- slot history & recovery (2026-11-21) ---------------------------------------------------
# Every take-over resets the worktree (`reset --hard` + `clean -fd`), and every reset is preceded by
# Backup-Slot (which fails closed), so work is never actually discarded. It was invisible: 2026-11-20
# 21:59 a new lease on codai/task-3 found the previous holder's unsaved work, backed it up to
# refs/backup/wt/codai/task-3/20261120-215948-8a2e and told NOBODY - the holder concluded the work was
# lost and rebuilt it. Three additions close that: a slot HISTORY that outlives the lease record, a loud
# take-over notice (new holder + previous holder), and `agentq recover` to list and restore any backup.
function Get-SlotHistoryFile([string]$repoName, [string]$slot) {
  $d = Join-Path $Root 'slots'; if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force $d | Out-Null }
  Join-Path $d ((Safe "$repoName--$slot") + '.jsonl')
}
function Add-SlotHistory([string]$repoName, [string]$slot, [string]$event, [string]$holder, [string]$ref, [string]$sha, [string]$why) {
  try {
    $r = [ordered]@{ ts = (Iso (Now)); event = $event; repo = $repoName; slot = $slot; holder = "$holder"; by = "$Session"; ref = "$ref"; sha = "$sha"; why = "$why" }
    [IO.File]::AppendAllText((Get-SlotHistoryFile $repoName $slot), (($r | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
  } catch { }
}
function Get-SlotHistory([string]$repoName, [string]$slot, [int]$last = 40) {
  $f = Get-SlotHistoryFile $repoName $slot
  if (-not (Test-Path -LiteralPath $f)) { return @() }
  $rows = @()
  foreach ($line in @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) {
    if (-not "$line".Trim()) { continue }
    try { $rows += ($line | ConvertFrom-Json) } catch { }
  }
  @($rows | Select-Object -Last $last)
}
# The repo's MAIN clone, resolved from a repo NAME: a slot may not exist yet, the shared clone always does.
function Get-RepoMainFor([string]$repoName) {
  $gh = Split-Path -Parent (Get-WtRoot)
  $p = Join-Path $gh $repoName
  if (Test-Path -LiteralPath (Join-Path $p '.git')) { return $p }
  foreach ($s in @(@(1..4 | ForEach-Object { "task-$_" }) + @('land', 'release'))) {
    $c = Get-SlotPath $repoName $s
    if (Test-Path -LiteralPath (Join-Path $c '.git')) { return $c }
  }
  $null
}
function Get-SlotBackups([string]$repoName, [string]$slot, [int]$last = 8, [switch]$Fetch) {
  $main = Get-RepoMainFor $repoName
  if (-not $main) { return @() }
  if ($Fetch) { Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', 'refs/backup/wt/*:refs/backup/wt/*') | Out-Null }
  # `for-each-ref` matches with FNM_PATHNAME, so a single `*` never crosses a `/`: `refs/backup/wt/<repo>/*`
  # matches 0 refs (measured 2026-11-21 - 1607 refs under codai, 0 hits) while `<repo>/<slot>/*` works by
  # accident. `/**` crosses the slash; the slot is then selected in PowerShell.
  $pat = "refs/backup/wt/$repoName/**"
  $rows = @()
  foreach ($line in @(& git -C $main for-each-ref --sort=-creatordate --sort=-refname '--format=%(refname)|%(objectname)|%(creatordate:iso-strict)|%(subject)' $pat 2>$null)) {
    if (-not "$line") { continue }
    $f = "$line" -split '\|', 4
    if (@($f).Count -lt 4) { continue }
    $nm = @($f[0] -split '/')
    $slotName = if ($nm.Count -ge 6) { $nm[4] } else { '' }
    if ($slot -and $slotName -ne $slot) { continue }
    $rows += [pscustomobject]@{
      Ref = $f[0]; Sha = $f[1]; At = $f[2]; Subject = $f[3]
      Slot = $slotName
      Kind = $(if ($f[3] -like 'agentq backup *') { 'files' } else { 'commits' })
    }
  }
  @($rows | Select-Object -First $last)
}
# A backup is accepted as a full ref, a sha, or a '<slot>/<stamp>' suffix.
function Resolve-BackupRef([string]$repoName, [string]$what) {
  if (-not $what) { return $null }
  $main = Get-RepoMainFor $repoName; if (-not $main) { return $null }
  $full = if ($what -like 'refs/*') { $what } else { "refs/backup/wt/$repoName/$what" }
  foreach ($cand in @($what, $full)) {
    $obj = "$(& git -C $main rev-parse --verify -q $cand 2>$null)".Trim()
    if ($obj) { return [pscustomobject]@{ Ref = $cand; Sha = $obj } }
  }
  # 2026-11-28: a well-known SALVAGE ref (refs/heads/salvage/<repo>/<ts>) lives on origin, not under
  # refs/backup/*; fetch that namespace, then accept the ref itself, its refs/salvage mirror, a bare
  # <ts>, or the commit sha recorded in a SALVAGE.json.
  # Bounded like every other network verb (see Invoke-GitNet): a wedged salvage fetch must fail, never
  # hold the recover/land path. It stays best-effort - a timeout just leaves the candidate list short.
  Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', "refs/heads/salvage/${repoName}/*:refs/salvage/${repoName}/*") | Out-Null
  $mirror = if ($what -match '^refs/heads/salvage/(.+)$') { "refs/salvage/$($Matches[1])" } else { $null }
  foreach ($cand in @($what, $mirror, "refs/salvage/$repoName/$what")) {
    if (-not $cand) { continue }
    $obj = "$(& git -C $main rev-parse --verify -q $cand 2>$null)".Trim()
    if ($obj) { return [pscustomobject]@{ Ref = $cand; Sha = $obj } }
  }
  $null
}

# The root shared-clone-janitor (SALVAGE.json) and git-autosync (MANIFEST.tsv / bundles) write under.
function Get-ParkRoot {
  if ($env:AGENTQ_PARK) { return $env:AGENTQ_PARK }
  if ($env:GIT_AUTOSYNC_PARK) { return $env:GIT_AUTOSYNC_PARK }
  Join-Path $HOME '.codai\parked'
}

# 2026-11-28: an unowned shared-clone file is MOVED out (shared-clone-janitor publishes it to a salvage
# ref; git-autosync parks a colliding one), and the commit/backup lands somewhere a later agent cannot
# guess - the file READ as vanished. These readers surface every such record so `agentq recover` (list
# mode) always points at the salvaged work, whatever tool moved it.
function Get-SalvageRecords([string]$repoName) {
  $rows = [Collections.Generic.List[object]]::new()
  $park = Join-Path (Get-ParkRoot) $repoName
  if (Test-Path -LiteralPath $park) {
    # 1. shared-clone-janitor SALVAGE.json - the salvage commit for unowned shared-clone debris.
    foreach ($f in @(Get-ChildItem -LiteralPath $park -Recurse -Filter 'SALVAGE.json' -File -ErrorAction SilentlyContinue)) {
      try {
        $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        $rows.Add([pscustomobject]@{
            Kind = 'salvage'; At = "$(P $j 'at')"; Ref = "$(P $j 'salvageRef')"; Topic = "$(P $j 'topic')"
            Sha = "$(P $j 'sha')"; Paths = @(@(P $j 'paths') | ForEach-Object { "$_" } | Where-Object { $_ })
            Backup = "$(P $j 'backup')"; Source = $f.FullName
          })
      } catch { }
    }
    # 2. git-autosync park MANIFEST.tsv - a colliding file parked before a fast-forward (backup_ref last col).
    foreach ($f in @(Get-ChildItem -LiteralPath $park -Recurse -Filter 'MANIFEST.tsv' -File -ErrorAction SilentlyContinue)) {
      try {
        $paths = [Collections.Generic.List[string]]::new(); $ref = ''
        foreach ($ln in @(Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() } | Select-Object -Skip 1)) {
          $c = "$ln" -split "`t"
          if ($c.Count -ge 1 -and $c[0]) { $paths.Add($c[0]) }
          if ($c.Count -ge 8 -and $c[7]) { $ref = $c[7] }
        }
        $rows.Add([pscustomobject]@{
            Kind = 'park'; At = (Split-Path $f.Directory -Leaf); Ref = $ref; Topic = ''; Sha = ''
            Paths = @($paths); Backup = $f.DirectoryName; Source = $f.FullName
          })
      } catch { }
    }
  }
  # 3. shared-clone-janitor backup manifests - byte copies kept even when the ref push failed.
  $bkRoot = if ($env:SHARED_CLONE_JANITOR_BACKUP) { $env:SHARED_CLONE_JANITOR_BACKUP } else { Join-Path $HOME '.codai\backups\shared-clone' }
  $bk = Join-Path $bkRoot $repoName
  if (Test-Path -LiteralPath $bk) {
    foreach ($f in @(Get-ChildItem -LiteralPath $bk -Recurse -Filter 'manifest.json' -File -ErrorAction SilentlyContinue)) {
      try {
        $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        $rows.Add([pscustomobject]@{
            Kind = 'backup'; At = "$(P $j 'at')"; Ref = ''; Topic = ''; Sha = ''
            Paths = @(@(P $j 'paths') | ForEach-Object { "$(P $_ 'path')" } | Where-Object { $_ })
            Backup = $f.DirectoryName; Source = $f.FullName
          })
      } catch { }
    }
  }
  @($rows | Sort-Object At -Descending)
}
# A take-over is loud now: journal + slot history + a notice to the previous holder + the note the new
# holder reads on stdout. The note is also printed when the lease FAILS after the backup, so it cannot be lost.
# TASK 2: the previous holder is matched by CHAT, not by session, and `$prevChats` is the chat list the
# previous lease left in <lease>.json.chat (captured by New-Lease before it removed that sidecar). A
# sibling chat of the same session is a DIFFERENT worker: it can lose the other chat's unsaved work, so it
# must be told. The notice keeps the session as its key (notices are per session, and both chats of a
# session read that session's notices).
function Publish-SlotTakeover([string]$repoName, [string]$slot, [string]$ref, [string]$leaseId, [string]$path, [string[]]$prevChats = @()) {
  $sha = ''
  try { $sha = "$(& git -C $path rev-parse --short $ref 2>$null)".Trim() } catch { }
  # No `-ne $Session` filter: the slot history records the holder SESSION, and excluding my own session hid
  # the exact case this task is about (a sibling chat of my session was the previous holder). The history
  # is the fallback source of the holder name when no chat sidecar survived.
  $prev = @(Get-SlotHistory $repoName $slot 20 | Where-Object { (P $_ 'event') -eq 'lease' -and (P $_ 'holder') })
  $holder = if ($prev.Count) { "$(P $prev[-1] 'holder')" } else { '' }
  $prevChats = @($prevChats | Where-Object { $_ })
  $current = Get-CurrentChatId
  # Suppress ONLY when the current chat is provably one of the chats that was working in the slot: then the
  # work never left this chat's hands and the note would be noise. An unknown chat id never suppresses.
  $sameChat = [bool]($current -and ($prevChats -contains $current))
  Add-SlotHistory $repoName $slot 'takeover-backup' $holder $ref $sha "taken by $Session for lease $leaseId"
  Write-Journal @{ event = 'lease-takeover'; resource = "slot:${repoName}:$slot"; ticket = $leaseId; holderSession = $holder; holderChats = @($prevChats); by = $Session; byChat = "$current"; sameChat = $sameChat; ref = $ref; sha = $sha; repo = $repoName }
  if (-not $sameChat -and ($holder -or $prevChats.Count)) {
    # The same notice channel a holder already reads (any agentq call prints its notices).
    $displaced = if ($prevChats.Count) { " (chats displaced: $(@($prevChats) -join ', '))" } elseif ($holder -ne "$Session") { '' } else { ' (displaced chat unknown)' }
    Add-LeaseNotice ([ordered]@{ repo = $repoName; slot = $slot; leaseId = $leaseId; purpose = "slot taken over by $Session$(if ($current) { " (chat $current)" })"; branch = ''; session = $holder }) 'lease-takeover' "another chat/session leased $repoName/$slot while your unsaved work was still in it$displaced; it was backed up BEFORE the reset" $ref
  }
  $who = if ($holder) { " (last holder: $holder)" } else { '' }
  # TASK 2: the NEW holder's note is suppressed on the SAME per-CHAT condition as the notice. This is the
  # bug's other half: the old code suppressed it on `$holder -eq $Session`, so a sibling chat was told
  # nothing, and a same-chat re-lease (where the note really is noise) has to stay quiet to keep the
  # suppression meaningful. An unknown current chat ($sameChat false) NEVER suppresses - an extra note is
  # cheap, a silent clobber is not.
  if (-not $sameChat) {
    # Name the displaced CHATS too: the session alone no longer identifies who lost the tree (a sibling chat
    # of the same session re-leases without changing $holder), and the note is the only place that says so.
    $chatTxt = if ($prevChats.Count) { " (chats displaced: $(@($prevChats) -join ', '))" } else { '' }
    # "another session's" stays the wording for a genuine cross-session take-over (the recover suite pins that
    # literal); a same-session sibling says "another chat's", which is what actually happened.
    $rel = if ($holder -and $holder -ne "$Session") { "another session's" } else { "another chat's" }
    # 2026-12-19: the restore hint names the 3-way form. The slot was just reset to YOUR base, which is
    # usually newer than the backup's parent - writing the whole snapshot tree (`checkout <sha> -- .`) there
    # silently reverts every file the work never touched; `recover -Apply` / `cherry-pick --no-commit`
    # apply only that work's own change.
    $pick = if ($sha) { $sha } else { $ref }
    $script:TakeoverNote = "agentq: this slot still held $rel unsaved work$who$chatTxt - it was backed up BEFORE the reset, nothing was discarded.`n  ref      $ref  ($sha)`n  see it   agentq recover -Repo $repoName -Slot $slot`n  restore  agentq recover -Repo $repoName -Ref $ref -To `"<path of YOUR slot>`" -Apply   (3-way: only that work's own change, onto your slot's base)`n  by hand  git -C `"<path of YOUR slot>`" cherry-pick --no-commit $pick   (never checkout <sha> -- . - it reverts every file the work did not touch)"
  }
}
# The commits of a file snapshot's history that are on NO remote and not in $head: the previous holder's
# UNPUSHED commits. `recover -Apply` writes only <parent>..<sha> - the unsaved work made ON TOP of them - so a
# restore without them must say so (the old whole-tree write carried their content). Count + newest 20 rows
# (oldest first); Count 0 when the repo has no remote-tracking ref (then "on no remote" means nothing).
function Get-BackupUnpushed([string]$dir, [string]$parent, [string]$head) {
  $none = [pscustomobject]@{ Count = 0; Rows = @() }
  if (-not $parent) { return $none }
  if (-not @(& git -C $dir for-each-ref --count=1 --format='%(refname)' refs/remotes 2>$null | Where-Object { $_ }).Count) { return $none }
  $rev = @($parent, '--not', '--remotes'); if ($head) { $rev += $head }
  $n = 0; [void][int]::TryParse("$(& git -C $dir rev-list --count @rev 2>$null)".Trim(), [ref]$n)
  if ($n -le 0) { return $none }
  $rows = @(& git -C $dir log --max-count=20 '--format=%h %s' @rev 2>$null | Where-Object { $_ })
  [array]::Reverse($rows)
  [pscustomobject]@{ Count = $n; Rows = $rows }
}
function Write-BackupUnpushed($u, [string]$p8, [string]$dir) {
  if (-not $u -or $u.Count -le 0) { return }
  $where = if ($dir) { "`"$dir`"" } else { '"<slot>"' }
  Write-Output "WARNING the backup's parent $p8 carries $($u.Count) commit(s) on NO remote$(if ($dir) { ' that this slot does not have' }) - the previous holder's UNPUSHED commits. -Apply restores only the unsaved work made on top of them, NOT these commits (they stay safe in the backup's history):"
  foreach ($r in $u.Rows) { Write-Output "    $r" }
  if ($u.Count -gt @($u.Rows).Count) { Write-Output "    ... and $($u.Count - @($u.Rows).Count) older (git -C $where log --oneline $p8 --not --remotes)" }
  $shas = @($u.Rows | ForEach-Object { ("$_" -split ' ', 2)[0] }) -join ' '
  $how = if ($u.Count -le @($u.Rows).Count) { "git -C $where cherry-pick $shas" } else { "every commit of: git -C $where log --oneline $p8 --not --remotes" }
  Write-Output "  to restore them as well, apply them to a clean slot BEFORE -Apply: $how"
}
function Invoke-Recover {
  $repoName = $null
  if ($RepoArg) { $r = Get-RepoInfo $RepoArg; $repoName = if ($r) { $r.Name } else { (Split-Path -Leaf $RepoArg).ToLowerInvariant() } }
  elseif ($To) { $r = Get-RepoInfo $To; if ($r) { $repoName = $r.Name } }
  else { $r = Get-RepoInfo $null; if ($r) { $repoName = $r.Name } }
  if (-not $repoName) { throw 'agentq recover: pass -Repo <name|path> (or run it inside the repo)' }
  $main = Get-RepoMainFor $repoName
  if (-not $main) { throw "agentq recover: no clone found for '$repoName' under $(Split-Path -Parent (Get-WtRoot))" }
  $what = if ($Sha) { $Sha } elseif ($Ref) { $Ref } else { $null }
  if (-not $what) {
    $rows = @(Get-SlotBackups $repoName $Slot -Fetch)
    # A file moved out of a shared clone (janitor salvage / autosync park) is exactly the work an agent
    # fears "vanished"; list it here too so `agentq recover` is the one place to look.
    $salv = @(Get-SalvageRecords $repoName)
    if ($Json) { @{ repo = $repoName; slot = $Slot; backups = $rows; salvage = $salv } | ConvertTo-Json -Depth 6; return }
    if (-not $rows.Count -and -not $salv.Count) { Write-Output "no backups for $repoName$(if ($Slot) { "/$Slot" }) - a reset is always preceded by one, so there is nothing to recover"; return }
    if ($rows.Count) {
      Write-Output "backups for $repoName$(if ($Slot) { "/$Slot" })$(if (-not $Slot) { ' (every slot)' }), newest first. A reset is always preceded by one of these - nothing here was discarded."
      foreach ($b in $rows) { Write-Output ("  {0,-58} {1,-9} {2,-25} {3,-8} {4}" -f $b.Ref, $b.Sha.Substring(0, 8), $b.At, $b.Kind, $b.Subject) }
    }
    $h = @(Get-SlotHistory $repoName $Slot 12)
    if ($h.Count) {
      Write-Output "who was there (slot history - outlives the lease record):"
      foreach ($x in $h) {
        $rf = "$(P $x 'ref')"; if ($rf.Length -gt 44) { $rf = $rf.Substring(0, 44) }
        Write-Output ("  {0}  {1,-16} holder={2,-13} by={3,-13} {4}  {5}" -f (P $x 'ts'), (P $x 'event'), (P $x 'holder'), (P $x 'by'), $rf, (P $x 'why'))
      }
    }
    if ($salv.Count) {
      Write-Output "salvaged / parked OUT of the shared clone (the work is NOT gone - it is here):"
      foreach ($s in $salv) {
        $label = if ($s.Ref) { $s.Ref } elseif ($s.Topic) { $s.Topic } else { '(local backup)' }
        Write-Output ("  {0,-8} {1,-15} {2,-46} {3} path(s)" -f $s.Kind, $s.At, $label, $s.Paths.Count)
        foreach ($p in @($s.Paths | Select-Object -First 6)) { Write-Output "           $p" }
        if ($s.Sha) {
          Write-Output ("           sha {0}   restore: agentq recover -Repo {1} -Ref {0}" -f $s.Sha.Substring(0, [math]::Min(10, $s.Sha.Length)), $repoName)
          Write-Output "           or copy the file(s) from $($s.Backup)"
        }
        else { Write-Output "           copy the file(s) from: $($s.Backup)" }
      }
    }
    Write-Output "restore: agentq recover -Repo $repoName -Ref <ref|sha|slot/stamp> [-To <path of your own slot> -Apply]"
    return
  }
  $res = Resolve-BackupRef $repoName $what
  if (-not $res) { throw "agentq recover: '$what' is not a ref/sha in $repoName (agentq recover -Repo $repoName lists them)" }
  $subj = "$(& git -C $main log -1 --format=%s $($res.Sha) 2>$null)".Trim()
  $kind = if ($subj -like 'agentq backup *') { 'files' } else { 'commits' }
  $s8 = $res.Sha.Substring(0, 8)
  # A file snapshot (Backup-Slot) is the slot's HEAD at backup time + the unsaved work, so the WORK is the
  # change <parent>..<sha>. 2026-12-19: -Apply used to write the snapshot's WHOLE tree (`checkout <sha> -- .`),
  # which also rewrote every file the work never touched to its version at <parent> - a silent revert of all
  # upstream work whenever the target slot sits on a newer base, the normal take-over case (a new lease at
  # origin/main after main moved; measured on the reaper's backups of a crashed session's 9 codai slots).
  $parent = if ($kind -eq 'files') { "$(& git -C $main rev-parse --verify -q "$($res.Sha)^1" 2>$null)".Trim() } else { '' }
  $p8 = if ($parent) { $parent.Substring(0, 8) } else { '?' }
  $stat = @(& git -C $main show --stat --format='%h %s' $res.Sha 2>$null | ForEach-Object { "$_" })
  Write-Output "backup $s8  kind=$kind  $subj"
  $stat | Select-Object -First 25 | ForEach-Object { Write-Output "  $_" }
  if (-not $To) {
    Write-Output "nothing written. To restore into a slot YOU hold:"
    Write-Output "  agentq recover -Repo $repoName -Ref $($res.Sha) -To `"<path of your slot>`" -Apply"
    if ($kind -eq 'files') {
      Write-Output "  (3-way: writes ONLY this backup's own change $p8..$s8 onto your slot's base - files it did not touch keep your slot's version)"
      Write-Output "  (or by hand: git -C `"<slot>`" cherry-pick --no-commit $s8   - never checkout $s8 -- ., which reverts every file the work did not touch)"
      Write-BackupUnpushed (Get-BackupUnpushed $main $parent '') $p8 ''
    } else { Write-Output "  (or by hand: git -C `"<slot>`" cherry-pick $s8   # a real commit)" }
    return
  }
  $rt = Get-RepoInfo $To
  if (-not $rt) { throw "agentq recover: -To '$To' is not a git worktree" }
  if ((Norm-Dir $rt.Top) -eq (Norm-Dir (Get-MainTop $rt)) -and -not $Force) {
    throw "agentq recover: -To '$To' is the SHARED clone - restoring there mixes another session's draft into shared state. Restore into a leased slot (agentq lease -Purpose recover), or pass -Force."
  }
  $lease = Find-LeaseForPath $rt.Top
  # D7: my CHAT's slot counts as mine, so a chat can restore its own tree after a window reload (the session
  # id is new; the lease still records the chat). Another LIVE session's slot is still refused.
  if ($lease -and -not (Test-LeaseOurs $lease) -and -not $Force) {
    throw "agentq recover: '$To' is leased by $($lease.session) ('$($lease.purpose)') - do not write into another session's slot. Lease your own: agentq lease -Purpose recover"
  }
  $top = $rt.Top
  $head = "$(& git -C $top rev-parse --verify -q HEAD 2>$null)".Trim()
  $h8 = if ($head) { $head.Substring(0, 8) } else { '?' }
  if (-not $Apply) {
    Write-Output "dry run - nothing written. Re-run with -Apply to restore $s8 into $top"
    if ($kind -eq 'files' -and $parent -and $head) {
      if ($head -eq $parent) { Write-Output "  your slot is AT the backup's parent ($p8): -Apply restores it exactly (3-way apply of its own change; -WholeTree gives the same result)" }
      else {
        $own = @(& git -C $top diff --name-only --no-renames $parent $res.Sha 2>$null | Where-Object { $_ }).Count
        Write-Output "  your slot is at $h8, the backup's parent is ${p8}: -Apply writes ONLY the backup's own change ($own path(s)), 3-way - files it did not touch keep your slot's version; a path both sides changed is a conflict (exit 5, paths named). -WholeTree is refused here."
      }
      Write-BackupUnpushed (Get-BackupUnpushed $top $parent $head) $p8 $top
    }
    return
  }
  if ($kind -eq 'commits') { Write-Output "the ref is a real commit (not a file snapshot): apply it with the strategy you want, e.g. git -C `"$top`" cherry-pick $($res.Sha)"; return }
  if (-not $parent) { throw "agentq recover: cannot resolve the parent of backup $s8 - its own change cannot be computed; nothing written" }
  if (-not $head) { throw "agentq recover: $top has no valid HEAD; nothing written" }
  # The restore leaves its result UNSTAGED (the slot convention: agents stage explicit paths at commit time),
  # so it needs an index equal to HEAD - then a mixed reset afterwards drops exactly what the restore staged.
  if (@(& git -C $top ls-files -u 2>$null | Where-Object { $_ }).Count) {
    throw "agentq recover: $top has UNRESOLVED conflicts (an earlier recover?) - resolve them (git add) or undo them (git -C `"$top`" reset --merge) first; nothing written"
  }
  $staged = @(& git -C $top -c core.quotepath=off diff --cached --name-only 2>$null | Where-Object { $_ })
  if ($staged.Count) {
    throw "agentq recover: $top has $($staged.Count) STAGED path(s) ($(@($staged | Select-Object -First 5) -join ', ')) - the restore leaves its result unstaged and must not mix with them. Commit them, or unstage them (git -C `"$top`" reset -q), first; nothing written"
  }
  $before = @(& git -C $top status --porcelain 2>$null | Where-Object { $_ })
  $mode = if ($WholeTree) { 'whole-tree' } else { '3-way' }
  $resource = "slot:${repoName}:$(Split-Path $top -Leaf)"
  $unp = Get-BackupUnpushed $top $parent $head
  Write-BackupUnpushed $unp $p8 $top
  if ($WholeTree) {
    if ($head -ne $parent) {
      throw "agentq recover: -WholeTree REFUSED - $top is at $h8, not at the backup's parent ${p8}: writing the whole snapshot tree there would revert every file changed since $p8. Drop -WholeTree - the default writes only the backup's own change, 3-way; nothing written"
    }
    if ($before.Count) {
      throw "agentq recover: -WholeTree REFUSED - $top is not clean ($($before.Count) changed/untracked path(s)) and the whole-tree write overwrites every path of the snapshot. Use a clean slot, or drop -WholeTree; nothing written"
    }
    # --no-overlay: a file the work DELETED is deleted here too (an overlay checkout left it in place).
    $cio = @(& git -C $top checkout --no-overlay $res.Sha -- . 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE) { throw "agentq recover: checkout --no-overlay $s8 into $top failed: $($cio -join ' | ')" }
  } else {
    # 3-way apply of <parent>..<sha> with the index as "ours". git refuses BEFORE writing anything when a local
    # edit or an untracked file sits on a path the backup touches; a real conflict leaves markers.
    $cp = @(& git -C $top cherry-pick --no-commit $res.Sha 2>&1 | ForEach-Object { "$_" })
    $cpCode = $LASTEXITCODE
    if ($cpCode) {
      $why = @($cp | Where-Object { $_ -and $_ -notmatch '^hint:' }) -join ' | '
      $conf = @(& git -C $top -c core.quotepath=off diff --name-only --diff-filter=U 2>$null | Where-Object { $_ })
      $nowSt = @(& git -C $top status --porcelain 2>$null | Where-Object { $_ })
      if ($conf.Count -or (($nowSt -join "`n") -ne ($before -join "`n"))) {
        # HALF-APPLIED: say so, name every conflicted path, and give the exact way forward and back.
        $applied = @(& git -C $top -c core.quotepath=off diff --cached --name-only --diff-filter=ACDMRT 2>$null | Where-Object { $_ })
        $verdict = if ($conf.Count) { 'CONFLICT' } else { 'FAILED' }
        Write-Output "agentq recover: $verdict - $s8 is HALF-APPLIED in $top (3-way onto HEAD $h8; the backup's parent is $p8). git: $why"
        Write-Output "  conflicted: $($conf.Count) path(s) - each holds <<<<<<< markers (HEAD = your slot, the other side = the backup) and is unmerged in the index:"
        foreach ($c in $conf) { Write-Output "    $c" }
        Write-Output "  applied cleanly and STAGED: $($applied.Count) path(s)"
        Write-Output "  resolve  edit the conflicted file(s), then: git -C `"$top`" add -- <path>"
        Write-Output "  undo     git -C `"$top`" reset --merge   (puts the slot back as it was before this recover; your unstaged edits elsewhere are kept)"
        Write-Journal @{ event = 'recover-conflict'; resource = $resource; ref = $res.Ref; sha = $res.Sha; repo = $repoName; by = $Session; mode = $mode; head = $head; parent = $parent; conflicts = @($conf); applied = $applied.Count; unpushedNotApplied = $unp.Count }
        exit 5
      }
      throw "agentq recover: nothing written - git refused to apply $s8 onto $top (exit $cpCode): $why. Usually a local edit or an untracked file on a path the backup touches: commit or move it, or restore into a clean slot"
    }
  }
  # Unstage: the restored work reads as freshly edited and its new files are untracked again, exactly like
  # the work was before the backup (the index was == HEAD before, checked above).
  $rs = @(& git -C $top reset -q 2>&1 | ForEach-Object { "$_" })
  if ($LASTEXITCODE) { [Console]::Error.WriteLine("agentq recover: WARNING restored, but could not unstage the result (git reset: $($rs -join ' | ')) - it is STAGED; review with git status") }
  $after = @(& git -C $top status --porcelain 2>$null | Where-Object { $_ })
  $own = @(& git -C $top diff --name-only --no-renames $parent $res.Sha 2>$null | Where-Object { $_ }).Count
  $how = if ($head -eq $parent) { "exact - your slot is at the backup's parent $p8" } else { "only the backup's own change ($own path(s)) onto HEAD $h8 - files it did not touch keep your slot's version" }
  Write-Output "recovered $s8 into $top ($mode, $how): $($after.Count) changed path(s), unstaged (was $($before.Count)). Review: git -C `"$top`" status"
  Write-Journal @{ event = 'recover'; resource = $resource; ref = $res.Ref; sha = $res.Sha; repo = $repoName; by = $Session; mode = $mode; head = $head; parent = $parent; unpushedNotApplied = $unp.Count }
  # B2 (2026-12-24): restoring a quarantined slot's backup into another slot is the documented way its work moves on, so
  # the source slot's quarantine is lifted - after a FRESH backup of whatever that tree holds now (it may be newer than
  # the ref restored), and never while someone is still writing there.
  if ("$($res.Ref)" -match '^refs/backup/wt/[^/]+/([^/]+)/') {
    $srcSlot = $Matches[1]
    if ((Norm-Dir (Get-SlotPath $repoName $srcSlot)) -ne (Norm-Dir $top) -and (Read-SlotQuarantine $repoName $srcSlot)) {
      $srcPath = Get-SlotPath $repoName $srcSlot
      if (Test-SlotFreshWork $srcPath) { Write-Output "  $repoName/$srcSlot stays QUARANTINED: its tree was written within slotFreshWorkMin - someone is still working there (agentq quarantine shows it)." }
      else {
        $liftRef = try { Backup-Slot $srcPath $repoName $srcSlot "quarantine lifted by agentq recover into $top" } catch { "FAILED: $($_.Exception.Message)" }
        if ("$liftRef" -like 'FAILED:*') { Write-Output "  $repoName/$srcSlot stays QUARANTINED: its tree could not be backed up before the lift ($liftRef)." }
        elseif (Clear-SlotQuarantine $repoName $srcSlot "its work was restored into $top by agentq recover ($s8)" $liftRef) { Write-Output "  lifted the quarantine of $repoName/$srcSlot - its work is restored here$(if ($liftRef) { "; the tree it held is also saved to $liftRef" })." }
      }
    }
  }
}

function Invoke-Sweep {
  $n = 0; $kept = 0; $orph = 0
  foreach ($l in Read-Leases $null) {
    if (-not $l.stale) {
      # AUDITABLE "why not stale" (idea 3): a lease past its threshold that a chat grace or -Hold keeps is
      # exactly the case that made `sweep: expired=0` opaque (2026-11-19: 17 leases, 0 stale, several idle
      # 5-7 h because a bound chat was fresh). One journal line per such lease, keyed to the sweep.
      if ($l.idleMin -gt (P $l 'thresholdMin' 0)) {
        Write-Journal @{ event = 'lease-kept'; resource = "slot:$($l.repo):$($l.slot)"; ticket = (P $l 'leaseId'); idleMin = $l.idleMin; thresholdMin = (P $l 'thresholdMin' 0); chatIdleMin = (P $l 'chatIdleMin' $null); graceMin = (P $l 'graceMin' 0); held = [bool](P $l 'held' $false); why = "$(P $l 'why' '')"; sessionIdleMin = (P $l 'sessionIdleMin' $null); repo = $l.repo }
      }
      # B1 (2026-12-24, ADR 0017, D2): a lease kept ONLY by its live holder session past the leaseMaxIdleMin cap
      # is never reaped (its session is alive), but the holder is TOLD once - a slot it may have forgotten.
      if ("$(P $l 'why' '')" -eq 'session alive' -and [double]$l.idleMin -gt [double](P (Get-Config) 'leaseMaxIdleMin' 360)) {
        $cn = "$($l.file).capnotice"
        if (-not (Test-Path -LiteralPath $cn)) {
          try { [IO.File]::WriteAllText($cn, "$Session") } catch {}
          Add-LeaseNotice $l 'lease-idle-cap' "your session is alive, so this slot is kept, but nothing has touched it for $([math]::Round([double]$l.idleMin / 60.0, 1)) h (past leaseMaxIdleMin). Give it back if you are done: agentq unlease -Repo `"$(P $l 'path' '')`" -LeaseId $(P $l 'leaseId' '')" ''
          Write-Journal @{ event = 'lease-idle-cap-notice'; resource = "slot:$($l.repo):$($l.slot)"; ticket = (P $l 'leaseId'); idleMin = $l.idleMin; holderSession = (P $l 'session'); repo = $l.repo }
        }
      }
      continue
    }
    $ex = Expire-Lease $l "stale (idle $($l.idleMin) min, owner alive=$($l.alive))"
    # The string goes on the LEFT: PowerShell coerces the RIGHT operand to the LEFT operand's type, so
    # `$ex -eq 'orphaned'` was TRUE for every non-empty string - including the boolean `$true` that
    # Expire-Lease returns on an ordinary expiry. Every successful expiry printed "orphaned" and `agentq
    # slo` counted lost-work incidents that never happened (root-caused 2026-11-24 with a probe of $ex).
    if ('orphaned' -eq $ex) { $orph++; Write-Output "orphaned $($l.repo)/$($l.slot): no valid HEAD to back up - moved under _orphans (lease released, files kept)" }
    elseif ($ex) { $n++; Write-Output "expired $($l.repo)/$($l.slot) ($($l.session) '$($l.purpose)')" }
    else { $kept++; Write-Output "KEPT $($l.repo)/$($l.slot): backup failed (journal: lease-expire-failed)" }
  }
  [void](Read-Releases $null)   # side effect: dead runs are recorded as failed
  # OQ-007: `status` no longer reaps; dead tickets of resources nobody queues on are reaped here.
  $reaped = 0
  foreach ($qd in @(Get-ChildItem $QDir -Directory -ErrorAction SilentlyContinue)) {
    foreach ($tf in @(Get-ChildItem -LiteralPath $qd.FullName -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'adaptive.json', 'burst.json' })) {
      try {
        $t = Get-Content -LiteralPath $tf.FullName -Raw | ConvertFrom-Json -DateKind String
        if (-not (P $t 'resource' '') -or (Test-Alive $t)) { continue }
        $t | Add-Member -NotePropertyName file -NotePropertyValue $tf.FullName -Force
        Remove-Ticket $t "holder pid $($t.pid) is gone"; $reaped++
      } catch {}
    }
  }
  # 2026-11-29 (crash-recovery): reap a STALLED holder on ANY resource, not only land. The same crash that
  # wedged land:codai for 195 min parked a brivio pre-gate on gate:machine the same way: a script whose
  # console died with its VS Code window blocks on the next write while still holding the resource, so the
  # whole lane stays shut to every other agent. A dead PID was already covered just above; this covers the
  # ALIVE-but-parked case, and only with a positive proof: no journal event on that resource since it took
  # the lock, AND a process tree that burns ~no CPU. One holder per resource per sweep.
  if ($env:AGENTQ_NO_LAND_WEDGE_REAP -ne '1') {
    $stallMin = Get-LandStallMin
    $seenRes = @{}
    foreach ($qd in @(Get-ChildItem $QDir -Directory -ErrorAction SilentlyContinue)) {
      foreach ($tf in @(Get-ChildItem -LiteralPath $qd.FullName -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'adaptive.json', 'burst.json' })) {
        try {
          $t = Get-Content -LiteralPath $tf.FullName -Raw | ConvertFrom-Json -DateKind String
          $tRes = "$(P $t 'resource' '')"
          if (-not $tRes -or $seenRes.ContainsKey($tRes)) { continue }
          $liveT = @(Get-Live $tRes); if (-not $liveT) { continue }
          $capT = Get-Capacity $tRes
          foreach ($h in @($liveT | Where-Object { Test-Held $_ $liveT $capT })) {
            $why = Get-StalledHolderReason $h $tRes $stallMin
            if (-not $why) { continue }
            Write-Journal @{ event = 'holder-reap'; resource = $tRes; ticket = $h.id; holderSession = "$(P $h 'session' '')"; staleMin = $h.beatAgeMin; reason = $why }
            Remove-Ticket $h "holder-reap: $why" 'break'
            Write-Output "reaped STALLED holder $($h.id) on ${tRes} - $why"
            $reaped++; $seenRes[$tRes] = $true
            break
          }
        } catch {}
      }
    }
  }
  try { Invoke-RotateJournal } catch { Write-Output "rotate skipped: $_" }
  # OQ-006: prune state nobody needs (agents, jobs, notices, releases, idle queue folders).
  $pruned = 0
  if ($env:AGENTQ_NO_PRUNE -ne '1') {
    try { . (Join-Path $PSScriptRoot 'agentq-prune.ps1'); $pr = Invoke-Prune -Quiet; if ($pr -and $pr.ContainsKey('total')) { $pruned = [int]$pr.total } } catch { Write-Output "prune skipped: $_" }
  }
  Write-Output "sweep: expired=$n orphaned=$orph kept=$kept reaped=$reaped pruned=$pruned"
}

# `agentq who [<repo>]` (ADR 0012): one line per lease answering "is this slot really in use?" - who holds
# it, for what, how long the SLOT has been idle (the work clock) and whether the next sweep takes it.
# Read-only: it never expires or renews anything, so it is safe to run from any session.
# `agentq quarantine` (B2, 2026-12-24, ADR 0017): list the slots kept out of allocation, or lift one by hand. A lift
# backs the tree up first (a failed backup lifts nothing), is refused while the tree is being written (someone is still
# working there) unless -Force, and the holder is told. The HOLDER never needs it: its own lease hands the slot back.
function Invoke-Quarantine {
  $repoName = $null
  if ($RepoArg) { $r = Get-RepoInfo $RepoArg; $repoName = if ($r) { $r.Name } else { (Split-Path -Leaf $RepoArg).ToLowerInvariant() } }
  if ($Lift) {
    if (-not $repoName -or -not $Slot -or -not $Reason) { [Console]::Error.WriteLine("agentq quarantine: -Lift needs -Repo <repo> -Slot <slot> -Reason '<why>'"); exit 2 }
    $q = Read-SlotQuarantine $repoName $Slot
    if (-not $q) { Write-Output "$repoName/$Slot is not quarantined"; return }
    $qp = Get-SlotPath $repoName $Slot
    if (-not $Force -and -not (Test-SlotQuarantineMine $q) -and (Test-SlotFreshWork $qp)) {
      [Console]::Error.WriteLine("agentq quarantine: NOT lifted - $repoName/$Slot was written within slotFreshWorkMin: someone is still working in it (holder $(if ("$(P $q 'holderSession' '')") { "$(P $q 'holderSession' '')" } else { 'unknown' })). Its holder takes it back with agentq lease -Repo $repoName -Slot $Slot; lift it anyway only if you know the writer is gone: -Force -Lift -Reason '<why>'.")
      exit 3
    }
    $liftRef = ''
    if (Test-Path -LiteralPath $qp) {
      try { $liftRef = Backup-Slot $qp $repoName $Slot "quarantine lifted by $($Session): $Reason" }
      catch { [Console]::Error.WriteLine("agentq quarantine: NOT lifted - the tree could not be backed up first: $($_.Exception.Message)"); exit 3 }
    }
    if (-not (Clear-SlotQuarantine $repoName $Slot "lifted by hand ($Session): $Reason" $liftRef)) { exit 3 }
    $hs = "$(P $q 'holderSession' '')"
    if ($hs -and $hs -ne "$Session") { Add-LeaseNotice ([pscustomobject]@{ repo = $repoName; slot = $Slot; leaseId = "$(P $q 'leaseId' '')"; purpose = "$(P $q 'purpose' '')"; branch = "$(P $q 'branch' '')"; session = $hs }) 'slot-quarantine-lift' "lifted by $($Session): $Reason" $liftRef }
    Write-Output "lifted the quarantine of $repoName/$Slot$(if ($liftRef) { " - the tree it held is saved to $liftRef (agentq recover -Repo $repoName -Ref $liftRef)" } else { ' - the tree held nothing that was not already saved' }). The next lease that is handed it backs it up again and resets it."
    return
  }
  $rows = @(Get-SlotQuarantines $repoName)
  if ($Json) { @{ quarantine = @($rows | ForEach-Object { $_ | Select-Object * -ExcludeProperty file }) } | ConvertTo-Json -Depth 5; return }
  if (-not $rows.Count) { Write-Output "no quarantined slots$(if ($repoName) { " in $repoName" })"; return }
  foreach ($q in $rows) {
    $hs = "$(P $q 'holderSession' '')"
    Write-Output ("{0}/{1}  QUARANTINED since {2}  holder {3}  {4} dirty path(s){5}" -f $q.repo, $q.slot, (P $q 'since' '?'), $(if ($hs) { $hs } else { '(unknown - last writer)' }), @(P $q 'dirty' @()).Count, $(if ("$(P $q 'ref' '')") { "  backup $(P $q 'ref' '')" } else { '' }))
    Write-Output "  cause: $(P $q 'cause' '')"
    Write-Output "  holder takes it back AS IT IS: agentq lease -Repo $($q.repo) -Slot $($q.slot) -Purpose '<why>'   |   lift by hand: agentq quarantine -Repo $($q.repo) -Slot $($q.slot) -Lift -Reason '<why>'"
  }
  $maxH = [double](P (Get-Config) 'slotQuarantineMaxHours' 6)
  Write-Output "$($rows.Count) quarantined. A quarantine also ends when the tree is clean, when agentq recover -Apply restored its backup into another slot, or $(if ($maxH -gt 0) { "after $maxH h with no write in the tree and no agentq call from its holder (backed up first)" } else { 'never on its own (slotQuarantineMaxHours = 0)' })."
}

function Invoke-Who {
  $only = $null
  if ($RepoArg) { $r = Get-RepoInfo $RepoArg; if ($r) { $only = $r.Name } }
  $rows = @(Read-Leases $only | Sort-Object -Property idleMin -Descending)
  if (-not $rows.Count) { Write-Output $(if ($only) { "no leases in $only" } else { 'no leases' }); return }
  # filters (idea 5): --stale-only for triage, --idle-hours N for "what has been idle at least N hours".
  if ($StaleOnly) { $rows = @($rows | Where-Object { $_.stale }) }
  if ($IdleHours -gt 0) { $rows = @($rows | Where-Object { $_.idleMin -ge ([double]$IdleHours * 60) }) }
  if (-not $rows.Count) { if ($Json) { @{ leases = @() } | ConvertTo-Json -Depth 4 } else { Write-Output "no leases match the filter$(if ($only) { " in $only" })" }; return }
  # NOT $json: PowerShell variable names are case-insensitive, so a local $json would shadow the -Json
  # flag ($Json) and `who -Json` would silently print the table (found by test-agentq-lease-liveness.ps1).
  $jsonRows = @()
  foreach ($l in $rows) {
    $purp = "$(P $l 'purpose' '')"; if ($purp.Length -gt 46) { $purp = $purp.Substring(0, 46) }
    # D8 (owner 2026-11-28): the CHAT the lease belongs to AND that chat's age, so a single window's many
    # leases (all under one `term-<pid>` session) can be told apart - the session id alone implied one holder.
    # chatId = the FIRST chat binding ('' when the lease has none); chatAgeMin = how long that chat has run.
    $ci = Get-LeaseChatInfo $l
    $chatId = $(if ($ci.key -eq 'chat') { $ci.id } else { '' })
    # why the next sweep takes it or not (idea 4): held | recent work | chat grace | stale.
    $row = [ordered]@{ repo = $l.repo; slot = $l.slot; role = (P $l 'role' ''); session = (P $l 'session' ''); idleMin = $l.idleMin; chatIdleMin = (P $l 'chatIdleMin' $null); chatId = $chatId; chatAgeMin = $ci.ageMin; alive = [bool]$l.alive; stale = [bool]$l.stale; why = "$(P $l 'why' '')"; purpose = (P $l 'purpose' ''); path = (P $l 'path' ''); sessionIdleMin = (P $l 'sessionIdleMin' $null); holderAlive = [bool](P $l 'holderAlive' $false); sessionVia = "$(P $l 'sessionVia' '')" }
    if ($Json) { $jsonRows += $row; continue }
    Write-Output ("{0,-10} {1,-10} {2,-8} {3,-13} idle {4,7}m  chat {5,-40} alive {6,-5} {7,-5} why={8,-12} {9}{10}" -f `
      $l.repo, $l.slot, (P $l 'role' ''), (P $l 'session' ''), $l.idleMin, (Format-LeaseChatCell $l), [bool]$l.alive, $(if ($l.stale) { 'STALE' } else { '' }), "$(P $l 'why' '')", $purp, $(if ($null -ne (P $l 'sessionIdleMin' $null)) { "  [session beat $(P $l 'sessionIdleMin')m ago]" } else { '' }))
  }
  if ($Json) { @{ leases = $jsonRows; quarantine = @(Get-SlotQuarantines $only | ForEach-Object { [ordered]@{ repo = "$(P $_ 'repo' '')"; slot = "$(P $_ 'slot' '')"; since = "$(P $_ 'since' '')"; holderSession = "$(P $_ 'holderSession' '')"; cause = "$(P $_ 'cause' '')" } }) } | ConvertTo-Json -Depth 4 }
  else {
    $stale = @($rows | Where-Object stale).Count
    Write-Output ""
    Write-Output "total $($rows.Count) lease(s), $stale stale (the next sweep backs them up and takes them). idle = work clock: minutes since anyone touched that SLOT (a tool call naming it, an agentq call for its repo, or git activity in it)."
    # B2: a quarantined slot has no lease row, so it is listed under the table (agentq quarantine shows the detail).
    foreach ($q in @(Get-SlotQuarantines $only)) { Write-Output ("QUARANTINED {0}/{1} since {2} for {3}: {4}" -f $q.repo, $q.slot, (P $q 'since' '?'), $(if ("$(P $q 'holderSession' '')") { "$(P $q 'holderSession' '')" } else { 'its last writer' }), (P $q 'cause' '')) }
  }
}

# For scripts and guards: exit 3 + holder when -Path is (inside, or a parent of) a leased slot.
function Invoke-LeaseCheck {
  $l = Find-LeaseForPath $WtPath
  if ($l) { Write-Output "LEASED $($l.repo)/$($l.slot) by $($l.session) ($($l.leaseId)) '$($l.purpose)' idle $($l.idleMin)m stale=$($l.stale)"; exit 3 }
  Write-Output 'FREE'; exit 0
}

# Back up an arbitrary worktree (migration of legacy, non-standard trees). Prints the ref or ''.
function Invoke-Backup {
  if (-not $WtPath) { throw 'agentq backup -Path <worktree> [-Slot <name>] -Reason "..."' }
  $l = Find-LeaseForPath $WtPath
  if ($l) { [Console]::Error.WriteLine("agentq: $WtPath is leased by $($l.session) ($($l.leaseId)) - refusing"); exit 3 }
  $ri = Get-RepoInfo $WtPath
  if (-not $ri) { throw "agentq backup: $WtPath is not a git worktree" }
  $name = if ($Slot) { $Slot } else { Split-Path $WtPath -Leaf }
  Write-Output (Backup-Slot $WtPath $ri.Name $name $(if ($Reason) { $Reason } else { 'manual backup' }))
}

# ---- release runs -------------------------------------------------------------------------
function Get-ReleaseFile([string]$repoName, [string]$target) { Join-Path $RDir "$(Safe $repoName)__$(Safe $target.ToLowerInvariant()).json" }
function Read-Releases([string]$repoName) {
  $out = @()
  foreach ($f in Get-ChildItem $RDir -Filter '*.json' -File -ErrorAction SilentlyContinue) {
    if ($repoName -and -not $f.Name.StartsWith("$(Safe $repoName)__")) { continue }
    $r = Read-JsonFile $f.FullName
    if (-not $r -or $r -eq 'UNREADABLE') { continue }
    $alive = Test-Alive ([pscustomobject]@{ pid = [int](P $r 'pid' 0); procStart = (P $r 'procStart' $null) })
    if (-not $alive -and (P $r 'state') -in 'running', 'preempting') {
      # The release process died without release-end: record it as failed (never auto-restarted).
      $r.state = 'failed'; $r | Add-Member -NotePropertyName endedReason -NotePropertyValue 'process died' -Force
      # A read-only verb (status) reports it as failed without recording it; sweep and working verbs record.
      if (-not $script:ReadOnly) {
        Write-JsonAtomic $f.FullName $r
        Write-Journal @{ event = 'release-dead'; resource = "deploy:$($r.repo):$($r.target)"; sha = $r.sha; reason = 'release process died'; repo = $r.repo }
      }
    }
    $r | Add-Member -NotePropertyName file -NotePropertyValue $f.FullName -Force
    $r | Add-Member -NotePropertyName alive -NotePropertyValue $alive -Force
    $out += $r
  }
  $out
}
function Get-ReleaseRecord {
  $f = $null
  if ($env:AGENTQ_RELEASE_FILE -and (Test-Path -LiteralPath $env:AGENTQ_RELEASE_FILE)) { $f = $env:AGENTQ_RELEASE_FILE }
  elseif ($Target) { $ri = Get-RepoInfo $RepoArg; if ($ri) { $c = Get-ReleaseFile $ri.Name $Target; if (Test-Path -LiteralPath $c) { $f = $c } } }
  if (-not $f) { return $null }
  $r = Read-JsonFile $f
  if (-not $r -or $r -eq 'UNREADABLE') { return $null }
  $r | Add-Member -NotePropertyName file -NotePropertyValue $f -Force -PassThru
}
function Save-Release($r) { Write-JsonAtomic $r.file ($r | Select-Object * -ExcludeProperty file, alive) }

function Invoke-ReleaseBegin {
  $repo = Get-RepoInfo $RepoArg
  if (-not $repo -or -not $Target -or -not $Sha) { throw 'agentq release-begin -Repo <r> -Target <t> -Sha <sha> [-Ref r] [-Follow branch] [-OwnerPid n]' }
  $f = Get-ReleaseFile $repo.Name $Target
  $owner = Get-DefaultOwner
  $script:rbOut = $null
  With-Mutex "release-$($repo.Name)-$Target" {
    $cur = (Read-Releases $repo.Name | Where-Object { $_.file -eq $f } | Select-Object -First 1)
    if ($cur -and $cur.alive -and (P $cur 'state') -in 'running', 'preempting') { [Console]::Error.WriteLine("agentq: release $($repo.Name)/$Target already running: $($cur.runId) @ $($cur.sha)"); exit 3 }
    $st = Get-ProcStart $owner
    $r = [ordered]@{
      runId = $(if ($RunId) { $RunId } else { [guid]::NewGuid().ToString('N').Substring(0, 8) }); repo = $repo.Name; target = $Target.ToLowerInvariant()
      sha = $Sha; ref = "$Ref"; follow = "$Follow"; phase = 'prepare'; preemptible = $true; committed = $false; phaseAt = (Iso (Now))
      state = 'running'; supersedeSha = ''; pendingSha = ''; session = $Session; pid = $owner; procStart = $(if ($st) { Iso $st } else { $null }); started = (Iso (Now)); purpose = "$Purpose"
    }
    Write-JsonAtomic $f $r
    Write-Journal @{ event = 'release-begin'; resource = "deploy:$($repo.Name):$($r.target)"; sha = $Sha; ticket = $r.runId; purpose = "$Purpose"; branch = "$Follow"; repo = $repo.Name }
    $script:rbOut = $f
  }
  Write-Output $script:rbOut
}

# Checkpoint. Exit 0 = continue; exit 4 = SUPERSEDED: stop NOW, without further side effects.
# No-op (exit 0) outside a release run, so release scripts also work standalone.
function Invoke-ReleasePhase {
  $r = Get-ReleaseRecord
  if (-not $r) { exit 0 }
  if (-not $Phase) { throw 'agentq release-phase -Phase <name> [-Unsafe]' }
  $script:phaseCode = 0
  With-Mutex "release-$($r.repo)-$($r.target)" {
    $x = Read-JsonFile $r.file | Add-Member -NotePropertyName file -NotePropertyValue $r.file -Force -PassThru
    if ($x.state -eq 'preempting' -and -not $x.committed) {
      $x.state = 'superseded'; $x.phase = "stopped-before:$Phase"; $x.phaseAt = (Iso (Now))
      Save-Release $x
      Write-Journal @{ event = 'release-superseded'; resource = "deploy:$($x.repo):$($x.target)"; sha = $x.sha; reason = "superseded by $($x.supersedeSha) before phase $Phase"; repo = $x.repo }
      [Console]::Error.WriteLine("agentq: release $($x.runId) @ $(Short $x.sha 12) SUPERSEDED by $($x.supersedeSha) - stopping before '$Phase'")
      $script:phaseCode = 4
      return
    }
    if ($x.state -eq 'superseded') { $script:phaseCode = 4; return }
    $x.phase = $Phase; $x.phaseAt = (Iso (Now))
    if ($Unsafe) { $x.committed = $true }
    $x.preemptible = -not $x.committed
    Save-Release $x
    Write-Journal @{ event = 'release-phase'; resource = "deploy:$($x.repo):$($x.target)"; sha = $x.sha; state = $Phase; reason = $(if ($Unsafe) { 'unsafe' } else { 'safe' }); repo = $x.repo }
  }
  exit $script:phaseCode
}

# Ends a run; prints {state, next} - next = sha to release next (supersede tip / pending), or ''.
function Invoke-ReleaseEnd {
  $r = Get-ReleaseRecord
  if (-not $r) { Write-Output '{}'; return }
  if (-not $State) { throw 'agentq release-end -State done|failed|superseded' }
  $script:reOut = $null
  With-Mutex "release-$($r.repo)-$($r.target)" {
    $x = Read-JsonFile $r.file | Add-Member -NotePropertyName file -NotePropertyValue $r.file -Force -PassThru
    if ($x.state -ne 'superseded') { $x.state = $(if ($State -eq 'superseded' -and $x.committed) { 'failed' } else { $State }) }
    $x.phaseAt = (Iso (Now))
    # The run's exit code, recorded SEPARATELY from `phase`. `phase` is the last checkpoint the run
    # ENTERED (release-phase); it is never an attribution of which step failed, and an exit code cannot
    # honestly be mapped onto a phase: the failure happens somewhere in the wrapped command, which may
    # be inside, after, or entirely outside any named checkpoint. 2026-11-21: a release exited 1 (its
    # post-deploy gate returned `incomplete`) while `phase` still read `github`, and `phase=github` was
    # read as "the GitHub step failed". Additive field; old readers ignore it, the display shows it as
    # `exit=<n>` next to `last-phase=<p>`.
    if ($null -ne $Code) { $x | Add-Member -NotePropertyName exitCode -NotePropertyValue ([int]$Code) -Force }
    $next = switch ($x.state) { 'superseded' { $x.supersedeSha } 'done' { $x.pendingSha } default { '' } }
    if ($next -eq 'cancel') { $next = '' }
    Save-Release $x
    Write-Journal @{ event = 'release-end'; resource = "deploy:$($x.repo):$($x.target)"; sha = $x.sha; state = $x.state; reason = "next=$next"; repo = $x.repo }
    $script:reOut = [pscustomobject]@{ runId = $x.runId; state = $x.state; next = $next; follow = $x.follow } | ConvertTo-Json -Compress
  }
  Write-Output $script:reOut
}

# A landing (sha now on origin/<branch>) during a running release of that branch: preempt if the run
# has not crossed an unsafe phase, else coalesce into ONE pending run at the newest tip.
# -OnlyTarget restricts to one target (deploy-clean coalescing). Returns 'target:action' strings.
function Notify-Landing([string]$repoName, [string]$branch, [string]$sha, [string]$onlyTarget) {
  $script:notifyActs = @()
  foreach ($r in Read-Releases $repoName) {
    if (-not $r.alive -or (P $r 'state') -notin 'running', 'preempting') { continue }
    if ($onlyTarget -and $r.target -ne $onlyTarget.ToLowerInvariant()) { continue }
    if ((P $r 'follow') -ne $branch -or $r.sha -eq $sha) { continue }
    With-Mutex "release-$($r.repo)-$($r.target)" {
      $x = Read-JsonFile $r.file | Add-Member -NotePropertyName file -NotePropertyValue $r.file -Force -PassThru
      if ($x.state -notin 'running', 'preempting') { return }
      if ($x.committed) { $x.pendingSha = $sha; $act = 'pending' } else { $x.state = 'preempting'; $x.supersedeSha = $sha; $act = 'preempt' }
      Save-Release $x
      Write-Journal @{ event = "release-$act"; resource = "deploy:$($x.repo):$($x.target)"; sha = $sha; reason = "landing on $branch during run $($x.runId) @ $(Short $x.sha 12) phase $($x.phase)"; repo = $x.repo }
      $script:notifyActs += "$($x.target):$act"
    }
  }
  $script:notifyActs
}
function Invoke-NotifyLanding {
  $repo = Get-RepoInfo $RepoArg
  if (-not $repo -or -not $Branch) { throw 'agentq notify-landing -Repo <r> -Branch <b> [-Sha <sha>] [-Target <t>]' }
  $s = if ($Sha) { $Sha } else { "$(& git -C $repo.Top rev-parse "origin/$Branch")".Trim() }
  $acts = @(Notify-Landing $repo.Name $Branch $s $Target)
  if ($Json) { @{ sha = $s; actions = $acts } | ConvertTo-Json -Compress; return }
  Write-Output "notify-landing $($repo.Name) $Branch @ $(Short $s 12): $(if ($acts) { $acts -join ', ' } else { 'no running release follows it' })"
  if ($Target -and -not $acts) { exit 1 }
}
function Invoke-ReleaseCancel {
  $repo = Get-RepoInfo $RepoArg
  if (-not $repo -or -not $Target -or -not $Reason) { throw 'agentq release-cancel -Target <t> -Reason "..."' }
  $f = Get-ReleaseFile $repo.Name $Target
  $script:rcCode = 0
  With-Mutex "release-$($repo.Name)-$Target" {
    $r = Read-JsonFile $f
    if (-not $r -or $r -eq 'UNREADABLE' -or $r.state -ne 'running') { Write-Output "no running release $($repo.Name)/$Target"; return }
    if ($r.committed) { [Console]::Error.WriteLine("agentq: release $($r.runId) is past an unsafe phase ($($r.phase)); it cannot be preempted. Freeze deploy:$($repo.Name):$Target to stop the NEXT run."); $script:rcCode = 3; return }
    $r.state = 'preempting'; $r.supersedeSha = 'cancel'
    Write-JsonAtomic $f $r
    Write-Journal @{ event = 'release-cancel'; resource = "deploy:$($repo.Name):$Target"; sha = $r.sha; reason = $Reason; repo = $repo.Name }
    Write-Output "release $($r.runId) will stop at its next checkpoint"
  }
  exit $script:rcCode
}

# ---- landing queue ------------------------------------------------------------------------
# Union-merge one conflicted path IN BYTES: git writes the three stages to files and merges them in
# place; nothing is decoded by PowerShell. The old resolver piped `git show :N:path` through the
# pipeline (native output decoded with the console code page, CP437 under pwsh) and re-wrote it as
# UTF-8, so every non-ASCII byte became 2-3 bytes on each land - brivio's CHANGELOG went 24 -> 124 MB
# and GitHub refused the push (GH001, 2026-10-15). Order: ours (onto) then theirs (the pick).
function Merge-UnionBytes([string]$wt, [string]$p) {
  $line = "$(& git -C $wt checkout-index --stage=all --temp -- $p 2>$null)".Trim()
  if ($LASTEXITCODE -or -not $line) { return $false }
  $names = ($line -split "`t")[0] -split ' '
  if ($names.Count -lt 3) { return $false }
  $tmps = @($names | Where-Object { $_ -ne '.' } | ForEach-Object { Join-Path $wt $_ })
  try {
    if ($names[1] -eq '.' -or $names[2] -eq '.') { return $false }   # delete/modify: not a union case
    $base = if ($names[0] -eq '.') { $e = Join-Path $wt ('.aq-empty-' + [guid]::NewGuid().ToString('N')); [IO.File]::WriteAllBytes($e, [byte[]]@()); $tmps += $e; $e } else { Join-Path $wt $names[0] }
    $ours = Join-Path $wt $names[1]; $theirs = Join-Path $wt $names[2]
    & git -C $wt merge-file --union $ours $base $theirs 2>$null | Out-Null
    if ($LASTEXITCODE) { return $false }   # --union never leaves conflicts; non-zero = error
    Copy-Item -LiteralPath $ours -Destination (Join-Path $wt $p) -Force
    & git -C $wt add -- $p
    return (-not $LASTEXITCODE)
  } finally { foreach ($x in $tmps) { Remove-Item -LiteralPath $x -Force -ErrorAction SilentlyContinue } }
}

# A CHANGELOG blob that grows past 1.5x its size on origin is a resolver bug, never a real entry
# (a real one adds KBs to a 24 MB file). Returns 'path: old -> new' strings for offenders.
function Get-OversizedChangelogs([string]$wt, [string]$baseRef, [double]$factor = 1.5, [int]$floorBytes = 4096) {
  $out = @()
  foreach ($p in @(& git -C $wt diff --name-only $baseRef HEAD 2>$null | Where-Object { $_ -match '(^|/)CHANGELOG\.md$' })) {
    $old = "$(& git -C $wt cat-file -s "${baseRef}:$p" 2>$null)".Trim()
    if ($LASTEXITCODE -or -not $old) { continue }   # new file: nothing to compare against
    $new = "$(& git -C $wt cat-file -s "HEAD:$p" 2>$null)".Trim()
    if ($LASTEXITCODE -or -not $new) { continue }   # deleted
    # The factor alone is calibrated for the multi-MB root CHANGELOG. Small per-package changelogs
    # (200-300 bytes) exceed 1.5x on every legitimate release entry, so the allowance is the LARGER of
    # the factor and a fixed floor: a resolver duplicating a small file still blows past both
    # (github 2026-11-17: five kit packages of ~200 bytes could not land a one-line entry).
    $limit = [Math]::Max($factor * [double]$old, [double]$old + $floorBytes)
    if ([double]$new -gt $limit) { $out += "${p}: $old -> $new bytes" }
  }
  $out
}
# ADR 0003 W2-3: a push refused by the pre-push hook ONLY because of machine load (vitest worker start
# timeouts, hook timeouts, EBUSY/EPERM on Windows temp files) is retried once; the journal records it
# as a flake. Real failures (assertions, type errors, lint) never match these patterns.
$InfraFlakePatterns = @(
  'Failed to start (forks|threads) worker', 'Timeout starting (forks|threads) runner', 'Hook timed out in \d+ms',
  'Test timed out in \d+ms', 'EBUSY: resource busy or locked', 'EPERM: operation not permitted, (rename|unlink|open)',
  'ENOTEMPTY: directory not empty, rmdir .*vitest', 'spawn .* ENOMEM', 'JavaScript heap out of memory', 'Worker exited unexpectedly'
)
function Test-InfraFlake([string[]]$out) {
  $txt = $out -join "`n"
  if ($txt -match '(AssertionError|error TS\d+|✗ .*lint|Expected .* to (be|equal))') { return $null }
  foreach ($p in $InfraFlakePatterns) { if ($txt -match $p) { return $Matches[0] } }
  $null
}
# ADR 0003 W2-3 flake ledger (agentq-flakes.mjs, <AGENTQ_HOME>/flakes/<repo>.json): every pre-push
# failure in land is recorded per tree hash; a test that failed and then passed on the same tree is
# quarantined (14 d). A push whose only failures are quarantined tests is retried once and, if the
# retry fails the same way, pushed with --no-verify (journal 'flake-quarantined'). AGENTQ_NO_FLAKES=1 off.
$LandRaceRe = 'non-fast-forward|fetch first|Updates were rejected|cannot lock ref .* but expected'
function Invoke-Flakes([string]$repoName, [string[]]$argv) {
  if ($env:AGENTQ_NO_FLAKES) { return $null }
  $ledger = Join-Path (Join-Path $Root 'flakes') "$repoName.json"
  try {
    $j = @(& node (Join-Path $PSScriptRoot 'agentq-flakes.mjs') @argv --ledger $ledger 2>$null)
    if ($LASTEXITCODE -or -not $j) { return $null }
    $j[-1] | ConvertFrom-Json
  } catch { $null }
}
function Record-Flakes([string]$repoName, [string]$wt, [string[]]$out, [int]$attempt) {
  $tree = "$(& git -C $wt rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if (-not $tree) { return $null }
  $log = Join-Path ([IO.Path]::GetTempPath()) ("aq-flk-" + [guid]::NewGuid().ToString('N') + '.log')
  try { [IO.File]::WriteAllLines($log, [string[]]$out); Invoke-Flakes $repoName @('record', '--tree', $tree, '--log', $log, '--attempt', "$attempt") }
  finally { Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue }
}
function Pass-Flakes([string]$repoName, [string]$wt) {
  $tree = "$(& git -C $wt rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if (-not $tree) { return }
  $r = Invoke-Flakes $repoName @('pass', '--tree', $tree)
  if ($r -and @($r.flipped).Count) { Write-Journal @{ event = 'flake-flip'; resource = "land:$repoName"; paths = @($r.flipped); reason = "failed then passed on tree $(Short $tree)"; repo = $repoName } }
}
function Invoke-FlakesVerb {
  $repo = Get-RepoInfo $RepoArg
  if (-not $repo) { throw 'agentq flakes: not in a git repo (or pass -Repo <path>)' }
  if ($Id) {
    if (-not $Reason) { throw 'agentq flakes -Id <test key or substring> -Reason "why" lifts a quarantine' }
    $r = Invoke-Flakes $repo.Name @('clear', '--test', $Id)
    Write-Journal @{ event = 'flake-clear'; resource = "land:$($repo.Name)"; paths = @($r.cleared); reason = $Reason; repo = $repo.Name }
    Write-Output "flakes: lifted $(@($r.cleared).Count) quarantine(s)"; @($r.cleared) | ForEach-Object { Write-Output "  $_" }; return
  }
  $r = Invoke-Flakes $repo.Name @('list')
  if ($Json) { $r | ConvertTo-Json -Depth 5; return }
  Write-Output "== quarantined tests ($($repo.Name)) - they still run; a land fails only on other failures"
  if (-not $r -or -not @($r.quarantined).Count) { Write-Output '  (none)' }
  foreach ($q in @($r.quarantined)) { Write-Output ("  {0}  flips={1} until={2}  ({3})" -f $q.test, $q.flips, "$($q.until)".Substring(0, 10), $q.reason) }
  Write-Output '== recent land trees'
  foreach ($t in @($r.trees) | Select-Object -First 10) { Write-Output ("  {0} {1} green={2} attempts={3} lastFailed={4}" -f "$($t.ts)".Substring(0, 16), (Short $t.tree), $t.green, $t.attempts, $t.lastFailed) }
}
# How long a land ticket waits for its turn. The generic -TimeoutMin default (60) was made for builds; on
# land it was the queue's attrition engine (2026-11-23: 10 x "timed out after 60 min" in 90 min, 11
# waiters, main still for 90+ min - each timed-out agent re-queued at the BACK). A dead waiter is already
# reaped by pid, so a long bound only keeps live agents in line. Config `landWaitMin` (default 360);
# an explicit -TimeoutMin still wins.
function Get-LandWaitMin {
  if ($TimeoutGiven) { return $TimeoutMin }
  $c = Get-Config
  if ($c -and $c.ContainsKey('landWaitMin') -and [int]$c['landWaitMin'] -gt 0) { return [int]$c['landWaitMin'] }
  360
}
# How long a LAND waits for the per-repo `land` slot before giving up (exit 3). The bound used to be a
# literal 10 minutes, which lost the race whenever a sibling chat of the same window held the slot:
# measured 2026-12-03 a MUX-0024 flip waited exactly 10 min for slot:brivio:land, exited 3 with "no free
# land slot in brivio", and the ticket went to the next waiter. A land is already bounded end-to-end by
# landWaitMin (the ticket) and landMergeWaitMin (the merge mutex), so this bound only has to outlast a
# neighbour's hold. Config `landSlotWaitMin`; an explicit value <= 0 falls back to the default.
# B4 (2026-12-24): the default is 2 min (was 30). This wait runs INSIDE the cap-1 land lock, so every land of
# the repo waits with it: measured 2026-12-24 07:22-07:52Z a land held land:codai for the whole 30 min and
# exited 3. A dead land owner is now reclaimed at once and a live one is not admitted to the lock at all
# (Test-LandSlotBusy, the admission gate), so the bound only covers a race - wait <= 120 s, then give the lock
# back (exit 3) naming the holder.
function Get-LandSlotWaitMin {
  $c = Get-Config
  if ($c -and $c.ContainsKey('landSlotWaitMin') -and [int]$c['landSlotWaitMin'] -gt 0) { return [int]$c['landSlotWaitMin'] }
  2
}
# B4 ext (b), 2026-12-24 (coordinator): NO waiter takes land:<repo> while ANOTHER live land process still holds
# the repo's `land` slot. Measured 08:38-08:43Z: a waiter took the lock from a holder that had been reaped but
# was still alive and still in the slot, waited in New-Lease for that slot, and was reaped in turn - a chain.
# Config `landSlotAdmission` (default true) turns the gate off. Applied at land capacity 1 (the default): at
# capacity 2 the merge mutex is the designed serialiser.
function Get-LandSlotAdmission { $c = Get-Config; if ($c -and $c.ContainsKey('landSlotAdmission')) { return [bool]$c['landSlotAdmission'] }; $true }
# The live OTHER holder of the repo's `land` slot, or $null when the slot is free, ours, held by a DEAD process
# (reclaimed at once by New-Lease) or stale (no heartbeat for the land lease's 3 min - reclaimed, backed up).
# Runs under the scheduler mutex (Wait-All's admission gate), so it reads ONE file and its heartbeat, no git.
# An unreadable lease file holds (fail closed): one poll later it is readable again.
function Test-LandSlotBusy([string]$repoName) {
  $lf = Get-LeaseFile $repoName 'land'
  if (-not [IO.File]::Exists($lf)) { return $null }
  $l = Read-JsonFile $lf
  if ($null -eq $l) { return $null }
  if ($l -is [string]) { return [pscustomobject]@{ pid = 0; session = '?'; purpose = 'unreadable land lease'; leaseId = '?'; idleSec = 0 } }
  $lpid = [int](P $l 'pid' 0)
  if ($lpid -eq $PID) { return $null }
  if (-not (Test-Alive ([pscustomobject]@{ pid = $lpid; procStart = (P $l 'procStart' $null) }))) { return $null }
  $hbf = "$lf.hb"
  $beat = if ([IO.File]::Exists($hbf)) { [IO.File]::GetLastWriteTimeUtc($hbf) } else { [IO.File]::GetLastWriteTimeUtc($lf) }
  $idle = ((Now) - $beat).TotalSeconds
  if ($idle -gt 180) { return $null }
  [pscustomobject]@{ pid = $lpid; session = "$(P $l 'session' '')"; purpose = "$(P $l 'purpose' '')"; leaseId = "$(P $l 'leaseId' '')"; idleSec = [int]$idle }
}
# The admission GATE Invoke-Land hands to Wait-Turn (evaluated under the scheduler mutex, only when the ticket
# could otherwise take the lock): $true admits. A script function, so its notes reach the script scope.
function Test-LandSlotAdmitGate([string]$repoName) {
  $busy = Test-LandSlotBusy $repoName
  if (-not $busy) { $script:AdmitGateWhy = $null; return $true }
  $script:AdmitGateWhy = "the land slot is still held by pid $($busy.pid) (session $($busy.session), '$($busy.purpose)', heartbeat $($busy.idleSec) s ago) - the lock is not taken until that land process ends or goes stale"
  if (-not $script:LandSlotGateSaid) {
    $script:LandSlotGateSaid = $true
    Write-Journal @{ event = 'land-slot-wait'; resource = "land:$repoName"; ticket = "$($script:LandTicketId)"; holderPid = $busy.pid; holderSession = "$($busy.session)"; lease = "$($busy.leaseId)"; reason = 'the cap-1 land lock is not granted while another live land process still holds the land slot'; repo = $repoName }
  }
  $false
}
# B4 ext (c), 2026-12-24 (coordinator): a land whose TICKET is gone - reaped, broken - no longer holds
# land:<repo> and must STOP at its next step instead of merging, pushing or polling without a ticket. Measured
# 08:38-08:43Z: reaped holders kept going (one bisected and pushed) and two ticketless ones kept polling for
# the land slot. Throws OperationCanceledException with the whole story; Invoke-Land maps it to exit 3.
function Get-TicketBreakText([string]$id, [string]$res = '') {
  # Read FRESH (not the per-process journal-tail cache): a land runs for many minutes, and the row that broke
  # its ticket was written after any tail this process may have cached.
  try {
    $jf = Get-JournalFor @{ resource = $res }
    if ($jf -and (Test-Path -LiteralPath $jf)) {
      # Read-JournalTail returns its list as ONE pipeline object (`, $out`): enumerate it, never pipe it.
      $lines = [System.Collections.Generic.List[string]]::new()
      foreach ($s in (Read-JournalTail $jf 4000)) { if ($s -and $s.Contains("`"$id`"")) { $lines.Add($s) } }
      $hit = @(ConvertFrom-JournalLines $lines | Where-Object { "$(P $_ 'ticket' '')" -eq $id -and "$(P $_ 'event' '')" -in 'break', 'holder-reap', 'land-autoreap', 'reap', 'timeout', 'giveup' } | Select-Object -Last 1)
      if ($hit.Count) { return "$(P $hit[0] 'event' '') by $(P $hit[0] 'session' '?') at $(P $hit[0] 'ts' ''): $(P $hit[0] 'reason' '')" }
    }
  } catch {}
  'removed by another process (agentq log shows who)'
}
function Assert-LandTicketHeld($t, [string]$step) {
  if (-not $t) { return }
  $tf = "$(P $t 'file' '')"
  if (-not $tf -or [IO.File]::Exists($tf)) { return }
  $byTxt = Get-TicketBreakText "$(P $t 'id' '')" "$(P $t 'resource' '')"
  Write-Journal @{ event = 'land-ticket-lost'; resource = "$(P $t 'resource' '')"; ticket = "$(P $t 'id' '')"; step = $step; reason = $byTxt; repo = "$(Get-ResourceRepo "$(P $t 'resource' '')")" }
  throw [System.OperationCanceledException]::new("land: this land's ticket $(P $t 'id' '') on $(P $t 'resource' '') is gone ($byTxt). It no longer holds the lock, so it stops before $step - nothing more is merged or pushed, and its land slot is given back. Re-run the land (a green pre-gate stays in the ledger).")
}
# ---- land batching (ADR 0003 W2-5) ----------------------------------------------------------------
# Opt-in per repo (config landBatch { repo: true }; defaults codai + brivio; AGENTQ_LAND_BATCH=0 off).
# The land holder absorbs up to landBatchMax-1 waiting land tickets for the same -Onto and the same
# -Gate whose topic merges cleanly onto origin/<onto> (merge-tree, no working tree), picks all topics
# in queue order, runs ONE gate and ONE push. landBatchMax defaults to 3 (2026-11-27): one holder
# absorbs up to TWO waiters, so two extra 43-suite land gates (~11 min of pool wall-clock each) fold
# into the holder's single gate instead of running back to back; an explicit `landBatchMax` in the
# config still wins (clamped 2..4). A failed batch (gate 6, push 7, oversize 8, finalize 9)
# is bisected: each half is rebuilt on the then-current tip and gated again, so a half that passes is
# accepted (optimistic) and only the culprit fails. A topic that conflicts with an earlier topic of
# the batch is dropped back to the queue and lands on its own turn. Absorbed waiters learn their
# result from <AGENTQ_HOME>/batches/<repo>/<ticket>.json while still in Wait-Turn. Batch size drops to
# 2 when more than 30 % of the last 10 batches of the repo needed a bisection.
function Get-LandBatchOn([string]$repoName) {
  if ($env:AGENTQ_LAND_BATCH -eq '0') { return $false }
  $c = Get-Config
  $b = if ($c.ContainsKey('landBatch')) { $c['landBatch'] } else { @{ codai = $true; brivio = $true } }
  if ($b -isnot [System.Collections.IDictionary]) { return [bool]$b }
  [bool]($b -is [System.Collections.IDictionary] -and $b.Contains($repoName) -and $b[$repoName])
}
function Get-LandBatchSize([string]$repoName) {
  $c = Get-Config
  $max = if ($c.ContainsKey('landBatchMax')) { [int]$c.landBatchMax } else { 3 }
  $max = [math]::Max(2, [math]::Min(4, $max))
  $recent = @(Get-Content -LiteralPath (Get-JournalFor @{ repo = $repoName }) -Tail 4000 -ErrorAction SilentlyContinue | Where-Object { $_ -like '*"land-batch"*' } |
      ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq 'land-batch' -and "$($_.repo)" -eq $repoName } | Select-Object -Last 10)
  if ($recent.Count -ge 4 -and (@($recent | Where-Object { $_.bisected }).Count / $recent.Count) -gt 0.3) { return 2 }
  $max
}
# B3 (2026-12-24): WHICH tip of <topic> a land merges. The old rule was "refs/heads/<b> always wins", so after
# `agentq publish` pushed the real commit to origin ONLY, the stale local branch `lease -Branch` had created at
# an old main made the land a silent no-op ("nothing to pick", exit 0) - measured on WS9's P7a c8fe61a42668
# and P7b fce777446384. Now:
#   one side only, or both equal                       -> that tip (the local NAME when equal, as before)
#   one side is an ANCESTOR of the other               -> the DESCENDANT (origin ahead = the published tip)
#   diverged, one side's unlanded commits all have a patch-equivalent on the other side (a rebase in the
#   slot, or an old topic name reused after it landed)  -> the side that carries everything
#   diverged with unlanded work on BOTH sides          -> kind 'diverged', ref $null: the caller refuses
#                                                         (exit 5) and names `-Ref` - never a silent pick.
# "Unlanded" is Get-LandPicks (the very list the land picks), so the rule and the land cannot disagree.
function Get-LandSideOnly([string]$dir, [string]$other, [string]$ref) {
  $unl = @(Get-LandPicks $dir $ref | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
  if (-not $unl.Count) { return @() }
  $notInOther = @{}
  foreach ($c in @(& git -C $dir rev-list --no-merges --cherry-pick --right-only "$other...$ref" 2>$null | Where-Object { $_ })) { $notInOther["$c".Trim()] = $true }
  @($unl | Where-Object { $notInOther.ContainsKey($_) })
}
function Resolve-LandTopic([string]$main, [string]$b) {
  $loc = "$(& git -C $main rev-parse --verify -q "refs/heads/$b^{commit}" 2>$null)".Trim()
  $rem = "$(& git -C $main rev-parse --verify -q "refs/remotes/origin/$b^{commit}" 2>$null)".Trim()
  $r = [ordered]@{ ref = $null; kind = 'none'; local = $loc; remote = $rem; note = ''; localOnly = 0; remoteOnly = 0 }
  if (-not $loc -and -not $rem) { return [pscustomobject]$r }
  if (-not $rem) { $r.ref = "refs/heads/$b"; $r.kind = 'local'; return [pscustomobject]$r }
  if (-not $loc) { $r.ref = "refs/remotes/origin/$b"; $r.kind = 'remote'; return [pscustomobject]$r }
  if ($loc -eq $rem) { $r.ref = "refs/heads/$b"; $r.kind = 'same'; return [pscustomobject]$r }
  & git -C $main merge-base --is-ancestor $loc $rem 2>$null
  if ($LASTEXITCODE -eq 0) {
    $n = "$(& git -C $main rev-list --count "$loc..$rem" 2>$null)".Trim()
    $r.ref = "refs/remotes/origin/$b"; $r.kind = 'remote-ahead'
    $r.note = "origin/$b ($(Short $rem 12)) is $n commit(s) ahead of the local branch $b ($(Short $loc 12)) - landing the published tip"
    return [pscustomobject]$r
  }
  & git -C $main merge-base --is-ancestor $rem $loc 2>$null
  if ($LASTEXITCODE -eq 0) { $r.ref = "refs/heads/$b"; $r.kind = 'local-ahead'; return [pscustomobject]$r }
  $remOnly = @(Get-LandSideOnly $main "refs/heads/$b" "refs/remotes/origin/$b")
  $locOnly = @(Get-LandSideOnly $main "refs/remotes/origin/$b" "refs/heads/$b")
  $r.localOnly = $locOnly.Count; $r.remoteOnly = $remOnly.Count
  if (-not $remOnly.Count) {
    $r.ref = "refs/heads/$b"; $r.kind = 'diverged-local'
    $r.note = "the local branch $b ($(Short $loc 12)) and origin/$b ($(Short $rem 12)) diverged, but every unlanded commit of origin/$b has an equivalent on the local branch - landing the local tip"
    return [pscustomobject]$r
  }
  if (-not $locOnly.Count) {
    $r.ref = "refs/remotes/origin/$b"; $r.kind = 'diverged-remote'
    $r.note = "the local branch $b ($(Short $loc 12)) and origin/$b ($(Short $rem 12)) diverged, but every unlanded commit of the local branch has an equivalent on origin/$b - landing the published tip"
    return [pscustomobject]$r
  }
  $r.kind = 'diverged'
  [pscustomobject]$r
}
# The ref every land path merges: an explicit `land -Ref <ref>` for the land's own topic, else the rule above
# ($null when the topic is missing or diverged - the callers say which).
function Resolve-LandRef([string]$main, [string]$b) {
  if ($Ref -and $b -eq $Branch) { return $Ref }
  (Resolve-LandTopic $main $b).ref
}
function Write-LandDivergedRefusal([object]$rt, [string]$b, [string]$onto, [string]$repoName, [string]$res) {
  Write-Journal @{ event = 'land-topic-diverged'; resource = $res; branch = $b; local = "$($rt.local)"; remote = "$($rt.remote)"; reason = "the local branch and origin/$b each carry unlanded work the other lacks ($($rt.localOnly) local-only, $($rt.remoteOnly) published-only)"; repo = $repoName }
  [Console]::Error.WriteLine("land: REFUSED - $b has DIVERGED: the local branch refs/heads/$b ($(Short $rt.local 12), $($rt.localOnly) unlanded commit(s) origin/$b lacks) and origin/$b ($(Short $rt.remote 12), $($rt.remoteOnly) unlanded commit(s) the local branch lacks). Landing either one silently would drop the other's work. Nothing queued, nothing pushed.`n  Choose the tip explicitly:  agentq land -Branch $b -Onto $onto -Ref refs/heads/$b   (the local tip)`n                          or  agentq land -Branch $b -Onto $onto -Ref refs/remotes/origin/$b   (the published tip)`n  or reconcile them first (push the local branch, or 'git branch -f $b origin/$b' to take the published tip).")
}
# B3: a land that would pick NOTHING while origin/<topic> still has unlanded commits must never report success
# ("already on origin") - that is exactly the silent no-op of a stale local tip. Returns the published tip and
# its unlanded count, or $null when the land is honestly empty (or the published tip IS the ref).
function Get-LandEmptyRefusal([string]$dir, [string]$b, [string]$ref) {
  if (-not $b -or -not $ref -or "$ref" -eq "refs/remotes/origin/$b") { return $null }
  $rem = "$(& git -C $dir rev-parse --verify -q "refs/remotes/origin/$b^{commit}" 2>$null)".Trim()
  if (-not $rem) { return $null }
  $mine = "$(& git -C $dir rev-parse --verify -q "$ref^{commit}" 2>$null)".Trim()
  if ($mine -and $mine -eq $rem) { return $null }
  if (@(Get-LandPicks $dir $ref).Count) { return $null }
  $n = @(Get-LandPicks $dir "refs/remotes/origin/$b").Count
  if (-not $n) { return $null }
  [pscustomobject]@{ remote = $rem; count = $n }
}
function Write-LandEmptyRefusal([object]$er, [string]$b, [string]$ref, [string]$onto, [string]$repoName, [string]$res) {
  Write-Journal @{ event = 'land-empty-refused'; resource = $res; branch = $b; ref = "$ref"; remote = "$($er.remote)"; count = [int]$er.count; reason = "$ref has nothing to land on origin/$onto but origin/$b still has $($er.count) unlanded commit(s)"; repo = $repoName }
  [Console]::Error.WriteLine("land: REFUSED - $ref has nothing to land on origin/$onto, but origin/$b ($(Short $er.remote 12)) still has $($er.count) unlanded commit(s). Reporting success here would silently drop published work. Nothing queued, nothing pushed.`n  Land the published tip:  agentq land -Branch $b -Onto $onto -Ref refs/remotes/origin/$b")
}
# The land slot is rebased and the topic merged onto it, but its node_modules are whatever the previous
# land left: when the merged result changes a lockfile the slot's deps are stale, and only the pre-push
# typecheck notices, with type errors that look like code errors (brivio 2026-11-18/19, CS-56: stripe
# 23.0.0 in the slot vs 23.1.0 in the branch -> TS2322 on the ApiVersion literal; the land gate does not
# typecheck, so it ran 103/103 green). Install the merged lockfile in the land slot before the gate.
# AGENTQ_NO_LAND_INSTALL=1 opts out (journaled), like the other land escapes.
#
# F3 (2026-12-25, coordinator ba444d3f; ADR 0024 section 2): the install is decided by a STAMP, not only by the
# topic's diff. Every successful install writes `git rev-parse --git-path agentq-deps.json` in the land slot:
# {lockfiles: {path: blob}, at, session, cmd}. A stamp that names other blobs than HEAD's lockfiles means the
# slot's deps lag (an opted-out or env-blocked install, a hand edit) and the install runs even when the topic
# changed no lockfile. A repo with no stamp yet keeps the old trigger (a lockfile in the topic's diff), so the
# change never adds an install a restricted process could fail on - except a repo that declares
# landInstallInGate, which installs on no stamp because a 448 is skipped for it anyway.
# Under os error 448 (Windows RedirectionGuard: a restricted process cannot start pnpm) an install is SKIPPED only
# for a repo whose config landInstallInGate.<repo> is a JSON true - its gate installs the exact lockfile itself
# (codai's cloud gate does). The skip is journalled (land-install-envblocked), the stamp is left stale so the next
# unrestricted land resyncs, and $script:LandDepsStale makes the gate's PASS count only from a cloud run that
# attested the exact tree (a gate run here would judge stale deps): otherwise exit 10.
$script:LandLockRx = '(^|/)(pnpm-lock\.yaml|package-lock\.json|yarn\.lock)$'
function Get-LandLockBlobs([string]$wt) {
  $m = [ordered]@{}
  foreach ($l in @(& git -C $wt ls-files -s -- ':(glob)**/pnpm-lock.yaml' ':(glob)**/package-lock.json' ':(glob)**/yarn.lock' 2>$null)) {
    if ("$l" -match '^\d+ ([0-9a-f]{40,64}) 0\t(.+)$') { $m[$Matches[2]] = $Matches[1] }
  }
  $m
}
function Get-LandDepsStampFile([string]$wt) {
  $rel = "$(& git -C $wt rev-parse --git-path agentq-deps.json 2>$null)".Trim()
  if (-not $rel) { return '' }
  if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $wt $rel }
}
# Only a JSON true declares it: "true", 1 or a global flag do not.
function Test-LandInstallInGate([string]$repoName) {
  $c = Get-Config
  $m = if ($c -and $c.ContainsKey('landInstallInGate')) { $c['landInstallInGate'] } else { $null }
  if (-not ($m -is [Collections.IDictionary]) -or -not $m.Contains($repoName)) { return $false }
  ($m[$repoName] -is [bool]) -and $m[$repoName]
}
function Restore-LandDeps([object]$repo, [string]$wt, [string]$baseRev) {
  $script:LandDepsStale = $null
  $res = "land:$($repo.Name)"
  $want = Get-LandLockBlobs $wt
  if (-not $want.Count) { return $true }
  $changed = @(if ($baseRev) { & git -C $wt diff --name-only "$baseRev" HEAD 2>$null | Where-Object { $_ -match $script:LandLockRx } })
  $declared = Test-LandInstallInGate $repo.Name
  $stampFile = Get-LandDepsStampFile $wt
  $stamp = $null
  if ($stampFile -and [IO.File]::Exists($stampFile)) { try { $stamp = [IO.File]::ReadAllText($stampFile) | ConvertFrom-Json -AsHashtable -DateKind String } catch { $stamp = $null } }
  $had = if ($stamp -and ($stamp['lockfiles'] -is [Collections.IDictionary])) { $stamp['lockfiles'] } else { $null }
  $stale = @()
  if ($had) { $stale = @(@($want.Keys | Where-Object { "$($had[$_])" -ne "$($want[$_])" }) + @($had.Keys | Where-Object { -not $want.Contains($_) })) }
  $why = if ($changed.Count) { "lockfile changed ($($changed -join ', '))" }
    elseif ($stale.Count) { "the land slot's deps were installed for another lockfile ($($stale -join ', '); install stamp of $($stamp['at']))" }
    elseif (-not $had -and $declared) { 'the land slot has no install stamp yet' }
    else { '' }
  if (-not $why) { return $true }
  $locks = @($(if ($changed.Count) { $changed } elseif ($stale.Count) { @($stale | Where-Object { $want.Contains($_) }) } else { @($want.Keys) }))
  if (-not $locks.Count) { $locks = @($want.Keys) }
  if ($env:AGENTQ_NO_LAND_INSTALL -eq '1') {
    Write-Journal @{ event = 'land-install-skipped'; resource = $res; reason = "AGENTQ_NO_LAND_INSTALL=1 - $why; the install stamp stays stale"; paths = @($locks); repo = $repo.Name }
    return $true
  }
  $argv = if (@($locks | Where-Object { $_ -match '(^|/)pnpm-lock\.yaml$' }).Count) { @('pnpm', 'install', '--frozen-lockfile', '--prefer-offline') }
    elseif (@($locks | Where-Object { $_ -match '(^|/)package-lock\.json$' }).Count) { @('npm', 'ci') }
    else { @('yarn', 'install', '--immutable') }
  $cmd = $argv -join ' '
  [Console]::Out.WriteLine("land: $why - running '$cmd' in the land slot before the gate")
  Write-Journal @{ event = 'land-install'; resource = $res; reason = "$cmd ($($locks -join ', ')): $why"; repo = $repo.Name }
  $exe = $argv[0]; $rest = @($argv | Select-Object -Skip 1)
  $sw = [Diagnostics.Stopwatch]::StartNew(); $code = 0; $out = @()
  Push-Location -LiteralPath $wt
  try { $out = @(& $exe @rest 2>&1 | ForEach-Object { "$_" }); $code = [int]$LASTEXITCODE } finally { Pop-Location }
  $sec = [int][math]::Round($sw.Elapsed.TotalSeconds)
  if ($code) {
    $tail = (@($out | Select-Object -Last 8) -join ' | ')
    if ($declared -and (($out -join "`n") -match 'untrusted mount point|os error 448')) {
      $script:LandDepsStale = [pscustomobject]@{ lockfiles = $want; why = $why }
      Write-Journal @{ event = 'land-install-envblocked'; resource = $res; exit = $code; durSec = $sec; lockfiles = $want; reason = "$cmd could not run in this process (os error 448): $($tail.Substring(0, [math]::Min(400, $tail.Length)))"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: '$cmd' cannot run in this process (os error 448, a host mitigation) - the land slot's deps stay STALE and the install stamp is not advanced. landInstallInGate.$($repo.Name): its gate installs the exact lockfile itself, so the land goes on, and the gate's PASS counts only from a cloud run that attested this tree.")
      return $true
    }
    Write-Journal @{ event = 'land-install-failed'; resource = $res; exit = $code; durSec = $sec; reason = $tail.Substring(0, [math]::Min(500, $tail.Length)); repo = $repo.Name }
    [Console]::Error.WriteLine("land: '$cmd' failed ($code) in the land slot - nothing gated, nothing pushed. Fix the lockfile on the topic and land again (AGENTQ_NO_LAND_INSTALL=1 skips this).")
    $out | Select-Object -Last 8 | ForEach-Object { [Console]::Error.WriteLine("  install: $_") }
    return $false
  }
  if ($stampFile) { try { Write-JsonAtomic $stampFile ([ordered]@{ lockfiles = $want; at = (Iso (Now)); session = $Session; cmd = $cmd }) } catch {} }
  Write-Journal @{ event = 'land-install-ok'; resource = $res; durSec = $sec; reason = $cmd; repo = $repo.Name }
  return $true
}
# ---- green trees + land pre-gate (ADR 0009 stage 0, OQ-002 / OQ-003) -------------------------------
# Baseline, busiest repo, 7 days: the land ticket was HELD 80.8 h, 41.8 h of it running the land gate
# (p50 7.2 min), 12.8 h in the 45 gate runs that then failed - every one of them made the whole queue
# wait. Two changes:
#  * Green ledger (<AGENTQ_HOME>/green/<repo>.json): a tree that passed a gate command is remembered by
#    (tree hash, gate command) for greenTtlHours (168). The in-queue gate is skipped for such a tree
#    (journal `land-gate-skipped-green`). The key is the exact tree, so a land whose result differs by
#    one byte runs the gate as before.
#  * Pre-gate: `agentq land` run from a leased slot the caller STANDS IN (task, pinned or scratch - the
#    tree only has to be clean and installed; 2026-11-23 measured that excluding `scratch` sent the gate
#    back into the cap-1 queue for 49 min in a single land) - or from the shared clone, which takes a
#    scratch slot for the length of the gate - first builds the REBASED result (merge-tree of
#    the topic onto the current origin/<onto>, no working tree involved), puts it in the slot (a
#    temporary detached checkout of a local, never-pushed merge commit; the slot's branch and HEAD are
#    restored afterwards), runs the gate there through run-build and records the tree as green. Only
#    then is the land ticket taken. A failing gate ends the land with exit 6 BEFORE the queue
#    (`land-pregate-failed`). When origin moved while the gate ran, one more round is tried
#    (landPregateRounds, default 2); after that the land queues anyway and the in-queue gate decides.
#    Skipped, with the reason journaled (`land-pregate-skipped`), when: not run from a leased slot and no
#    scratch slot could be taken or its install is known to have failed (`land-pregate-slot-released`
#    records the slot it took and gave back), or `landPregateFromMain` is off for the repo; in a slot,
#    when the slot has uncommitted or untracked files, the merge needs the land resolver, or a lockfile
#    differs between the slot and the rebased result (its node_modules would be stale).
#    Config `landPregate`: true | false | { <repo>: bool } (default true); AGENTQ_LAND_NO_PREGATE=1 off.
#    Config `landPregateFromMain`: true | false | { <repo>: bool } (default true) - whether the shared
#    clone may take a scratch slot for the gate. Cost of the default: one of `scratchSlots` is held for
#    the length of the gate; the alternative is a red tree discovered only by the in-queue gate, which
#    holds the whole land queue for a gate duration (measured baseline: p50 7.2 min).
#    Config `landPregateScratchWaitMin`: how long to wait for a free scratch slot (default 1; 0 = skip at
#    once instead of waiting).
# The gate runs in a different directory (the slot) than the in-queue gate did (the land slot); the
# repo's pre-push hook still runs at the push, in the land slot, as before.
function Get-GateKey([string]$tree, [string]$gate) {
  $h = [BitConverter]::ToString([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes("$gate"))).Replace('-', '').Substring(0, 12).ToLowerInvariant()
  "$tree|$h"
}
function Get-GreenFile([string]$repoName) { Join-Path (Join-Path $Root 'green') ((Safe $repoName) + '.json') }
# How long a gate may run before the land SAYS SO (2026-12-16). Owner ask: a gate over ~15 min must be
# visible from the machinery, not from another agent's report. Config `gateSlowSec` (default 900); a value
# of 0 or less disables the note; a map { <repo>: sec, "*": sec } sets it per repo. Two pure functions rather than an inline comparison, because a decision
# that lives inside `Invoke-LandSet` cannot be pinned without running a whole land - and this one shipped
# unhitched once already.
function Get-GateSlowSec([string]$repoName = '') {
  $c = Get-Config
  $v = if ($c -and $c.ContainsKey('gateSlowSec')) { $c['gateSlowSec'] } else { 900 }
  if ($v -is [Collections.IDictionary]) { $v = if ($repoName -and $v.Contains($repoName)) { $v[$repoName] } elseif ($v.Contains('*')) { $v['*'] } else { 900 } }
  if ($null -eq $v) { return 900.0 }
  [double]$v
}
function Test-GateSlow([double]$sec, [string]$repoName = '') {
  $limit = Get-GateSlowSec $repoName
  [bool]($limit -gt 0 -and $sec -gt $limit)
}
# The surfaces the repo's LAND RESOLVER/FINALIZER REGENERATES, where a merge conflict is not a conflict:
# the land rewrites the file anyway, so refusing before the queue sends the topic away from the very code
# that would have fixed it. Built-ins: CHANGELOG.md, package.json (the version bump) and changes/** (the
# fragments the assembler consumes). A repo whose resolver regenerates MORE must DECLARE it - agentq cannot
# know a repo's generated surfaces, and a wrong guess either refuses a land the resolver would have fixed
# or skips a real conflict. In bin/agentq-config.json (a plain path is exact; `*` inside one entry is a
# wildcard, e.g. "docs/generated/*.md"):
#   "landResolverPaths": { "frontiers-index": ["research/problems.jsonl", "research/atlas.html"] }
# MEASURED cost of NOT declaring them (2026-12-16): frontiers-index refused EVERY concurrent land at the
# precheck - LAND_EXIT=5 with only the gate banner, journal `land-precheck-conflict`, paths
# research/atlas.html + research/problems.jsonl - and never reached scripts/land-resolve.ps1, whose own
# header names those two files as the surfaces it folds and re-renders (`$surfaces = @(...)`). Proof it was
# the precheck and not the content: with AGENTQ_LAND_NO_PRECHECK=1 the SAME branch landed exit 0 first try.
function Get-LandResolverPatterns([string]$repoName) {
  $pats = @('(^|/)CHANGELOG\.md$', '(^|/)package\.json$', '^changes/')
  $c = Get-Config
  $m = if ($c -and $c.ContainsKey('landResolverPaths')) { $c['landResolverPaths'] } else { $null }
  if ($m -is [Collections.IDictionary] -and $repoName -and $m.Contains("$repoName")) {
    foreach ($g in @($m["$repoName"])) {
      $s = "$g".Trim()
      if (-not $s) { continue }
      # exact by default; `*` in the entry is the only wildcard, so a declaration cannot accidentally
      # match by substring (a bare regex from config would be a foot-gun: one bad entry skips every path)
      $rx = ([regex]::Escape($s)) -replace '\\\*', '.*'
      $pats += "(^|/)$rx$"
    }
  }
  @($pats)
}
function Test-LandResolverPath([string]$path, [string[]]$Patterns) {
  if (-not $path) { return $false }
  # `Where-Object { $_ }`: a null/empty entry must not become a pattern - `-match $null` is a silent
  # no-match (or worse, matches everything on some hosts), and one bad entry would decide every path
  foreach ($rx in @($Patterns | Where-Object { $_ })) { if ("$path" -match $rx) { return $true } }
  $false
}
# The TREE the PRE-GATE already gated for a branch, or ''. `Invoke-LandPregate` records `land-pregate-ok`
# with branch + tree, and the in-queue gate is narrowed against exactly that tree: the only inputs NEW
# since the pre-gate are the ones a diff against it shows, so every other suite's verdict must still hold
# and need not be paid for a second time (2026-12-16; measured: a topic touching the agentq engine selects
# 60 of 70 suites, so the second run was ~74 min and the land ~2 h). Read straight from the journal - the
# ONE durable record of the pre-gate - and the LAST match wins, because the log is append-only.
function Get-PregateTree([string]$repoName, [string]$branch) {
  if (-not $repoName -or -not $branch) { return '' }
  $tree = ''
  try {
    $f = Join-Path $Root 'journal.jsonl'
    if (-not [IO.File]::Exists($f)) { return '' }
    $needle = '"branch":"' + $branch + '"'
    foreach ($ln in [IO.File]::ReadLines($f)) {
      if ($ln.IndexOf('"land-pregate-ok"', [StringComparison]::Ordinal) -lt 0) { continue }
      if ($ln.IndexOf($needle, [StringComparison]::Ordinal) -lt 0) { continue }
      # the journal carries the repo on the same line; a same-named BRANCH in another repo must not match
      if ($ln.IndexOf('"repo":"' + $repoName + '"', [StringComparison]::Ordinal) -lt 0) { continue }
      # P1 (ADR 0023): only a pre-gate whose evidence was checked against its tree (`verified`) may narrow the
      # in-queue gate. An older line may name a tree its gate never judged; narrowing against it skips suites.
      if ($ln.IndexOf('"verified"', [StringComparison]::Ordinal) -lt 0) { continue }
      try { $j = $ln | ConvertFrom-Json -AsHashtable } catch { continue }
      $t = "$(P $j 'tree' '')"
      if ($t -and "$(P $j 'verified' '')") { $tree = $t }
    }
  } catch { return '' }
  $tree
}
function Test-GreenTree([string]$repoName, [string]$tree, [string]$gate) {
  if (-not $tree -or -not $gate -or $env:AGENTQ_NO_GREEN -eq '1') { return $null }
  try {
    $f = Get-GreenFile $repoName
    if (-not [IO.File]::Exists($f)) { return $null }
    $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String
    $k = Get-GateKey $tree $gate
    if (-not $j -or -not $j.ContainsKey($k)) { return $null }
    $e = $j[$k]
    $c = Get-Config
    $ttl = if ($c.ContainsKey('greenTtlHours')) { [double]$c['greenTtlHours'] } else { 168.0 }
    if (((Now) - (ParseUtc $e['at'])).TotalHours -gt $ttl) { return $null }
    # P1 (ADR 0023): a PRE-GATE entry counts only when its gate's evidence was checked against this tree. Entries
    # written before that check existed may name a tree no gate judged (2026-12-25: 23f233c2 was credited while
    # the cloud run attested main's 31dec912), so they no longer skip anything; the land gates once more.
    if ("$($e['where'])" -eq 'pre-gate' -and -not "$($e['verified'])") { return $null }
    $e
  } catch { $null }
}
function Set-GreenTree([string]$repoName, [string]$tree, [string]$gate, [int]$sec, [string]$where, [string]$verified = '') {
  if (-not $tree -or -not $gate -or $env:AGENTQ_NO_GREEN -eq '1') { return }
  try {
    With-Mutex "green-$repoName" {
      $f = Get-GreenFile $repoName
      $j = @{}
      if ([IO.File]::Exists($f)) { try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String } catch { $j = @{} } }
      if (-not $j) { $j = @{} }
      $e = [ordered]@{ at = (Iso (Now)); sec = $sec; where = $where; by = $Session; gate = "$gate" }
      if ($verified) { $e.verified = $verified }
      $j[(Get-GateKey $tree $gate)] = $e
      # keep the 300 newest (ISO strings sort by time)
      if ($j.Count -gt 300) { foreach ($old in @($j.Keys | Sort-Object { "$($j[$_]['at'])" } | Select-Object -First ($j.Count - 300))) { $j.Remove($old) } }
      Write-JsonAtomic $f $j
    }
  } catch {}
}
# 2026-11-23: the land auto-reap needs "did SOMEONE pass a gate for this repo recently", not "is MY tree
# green": the waiter's tree is the rebased merge result, which it cannot reconstruct before it holds the
# lock. Set-GreenTree stamps `by` = the session that ran the gate, so a holder that ran a gate has an entry.
function Test-GreenBySession([string]$repoName, [string]$session) {
  if (-not $session -or $env:AGENTQ_NO_GREEN -eq '1') { return $false }
  try {
    $f = Get-GreenFile $repoName
    if (-not [IO.File]::Exists($f)) { return $false }
    $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String
    if (-not $j) { return $false }
    $c = Get-Config
    $ttl = if ($c.ContainsKey('greenTtlHours')) { [double]$c['greenTtlHours'] } else { 168.0 }
    foreach ($e in $j.Values) {
      if ("$(P $e 'by' '')" -eq $session -and (((Now) - (ParseUtc "$(P $e 'at' '')")).TotalHours -le $ttl)) { return $true }
    }
  } catch {}
  $false
}
# ---- land quarantine (ADR 0009 stage 0; 2026-11-23) -----------------------------------------------
# A topic whose PRE-GATE failed is remembered per repo (<AGENTQ_HOME>/land/<repo>.json - the NEGATIVE
# mirror of the green ledger) for `landQuarantineHours` (default 6). The batch picker SKIPS such a topic
# (journal `land-topic-quarantined`), so one red topic can no longer be absorbed into a holder's cap-1
# batch and hold land:<repo> for a whole gate: measured 2026-11-23, that is how a single red topic kept
# the queue for 60+ minutes with 12 waiters (the gate failed under the mutex, the batch bisected, and
# every waiter paid for the round). It is NOT a ban: an explicit `agentq land -Branch <b>` runs a FRESH
# pre-gate and CLEARS the entry on success (journal `land-quarantine-cleared`) - the topic comes back the
# moment its own tree is green. Keyed by BRANCH (not tree): a fix that changes the tree keeps the branch.
# Config `landQuarantineHours` (default 6); AGENTQ_NO_LAND_QUARANTINE=1 turns it off (read side).
function Get-LandQuarantineFile([string]$repoName) { Join-Path (Join-Path $Root 'land') ((Safe $repoName) + '.json') }
function Get-LandQuarantineHours { $c = Get-Config; if ($c -and $c.ContainsKey('landQuarantineHours')) { [double]$c['landQuarantineHours'] } else { 6.0 } }
# 2026-11-29: a land HOLDER looping a gate that FAILS is not a "long gate" and must be bounded. This is
# the budget after which such a holder is broken by Invoke-LandWedgeReap. Default 25 min is ~2.5x the
# measured p90 hold of land:codai (~10 min). Config `landFutileMin`.
function Get-LandFutileMin { $c = Get-Config; if ($c -and $c.ContainsKey('landFutileMin')) { [double]$c['landFutileMin'] } else { 25.0 } }
# 2026-11-29 (crash-recovery): the STALLED class, which the two branches below both miss.
#   * the stale+green branch needs a STALE heartbeat - but the heartbeat is refreshed by ANY agentq
#     reader, including `status`, so while the fleet is busy it never goes stale and this branch can
#     never fire for a holder that is alive;
#   * the futile branch needs >=2 land-gate-failed/land-push-failed events - a land wedged BEFORE its
#     gate never produces one.
# Measured: a land held land:codai 195 min (p90 21.8) burning 0.03 s CPU over 20 s with NO land:codai
# journal event for 6 h. Its stack was a scratch .ps1 that runs `agentq land`: its console died with the
# VS Code window, so the next Write-Host parked the process on a console write while it still held the
# cap-1 lock - blocking every other land in the fleet until it was killed by hand.
# Detect it POSITIVELY (never by CPU alone): past the stall budget, with no journal event on this
# resource since the ticket took the lock, AND a process tree that provably burns ~no CPU.
function Get-LandStallMin { $c = Get-Config; if ($c -and $c.ContainsKey('landStallMin')) { [double]$c['landStallMin'] } else { 30.0 } }
# How many CONSECUTIVE idle CPU samples prove a stall. 2 is the production default (the probe is throttled
# to one a minute, so the second reading is >=60 s after the first). Lower it only for a test fixture: a
# single idle reading is a legitimate wait, not a stall.
function Get-LandStallStreak { $c = Get-Config; if ($c -and $c.ContainsKey('landStallStreak')) { [int]$c['landStallStreak'] } else { 2 } }
# Events that prove a resource is being WORKED. Deliberately a whitelist: the machinery writes noise on
# every poll (queued, bump, acquired, perf, reap, land-requeue), so "any event" is useless and "the
# holder's session" is too strict (several gate events carry no session at all).
# 2026-12-11: a FAILURE event is the ABSENCE of progress, not progress. `land-gate-failed`,
# `land-push-failed`, `land-pregate-failed` and `land-finalize-failed` used to be in this whitelist, so a
# holder whose gate failed ONCE and then sat idle kept `$prog` non-empty and MASKED the STALLED branch
# below, while the FUTILE branch requires >=2 failures: none of the three reap branches fired and it held
# cap-1 land:<repo> until a manual break (measured: holder 823f1b87, gate failed 11:41, then idle 24+ min
# at ~0 CPU - 0.06 s/15 s - with 5 land waiters stalled behind it). Failures stay OUT; the CPU-idle proof
# and the stall budget still protect a genuinely long gate.
function Test-ProgressEvent([string]$e) {
  return $e -in @('land', 'land-batch', 'land-pregate-ok', 'land-pregate-conflict',
    'land-gate-skipped-green', 'land-install', 'land-install-ok',
    'land-oversized', 'flake', 'post-land', 'start', 'done', 'conflict')
}
# A RUNNING GATE IS PROGRESS (2026-12-16). `Invoke-GateRun` journals `land-gate-progress` with an `until`
# stamp when it starts a gate, because a gate writes its suite lines to the slot's build log and NOTHING to
# the journal while it works - so a legitimate 45 min gate on land:<repo> looked EXACTLY like a wedged
# holder to the stall reaper, and the reaper KILLED it: measured live, "held 45.6 min with no step event on
# land:agentq for 30 min and a process tree idle for 2 consecutive samples", the land's process tree died
# with the ticket and the topic never landed (a guard killing the very work it exists to protect).
# Why the CPU check cannot save it: a gate is heavily I/O bound (git, pnpm, node), so a 12 s CPU sample can
# legitimately read ~0 while the gate makes progress.
# The declaration is TIME-BOUNDED, so a crashed or wedged gate cannot hide behind it for ever, and the
# stale/futile branches of the reaper are untouched: this suppresses only the "no step event" reading.
function Test-GateDeclaredActive([string]$repoName, [string]$res, [object]$holder = $null, [string[]]$events = @('land-gate-progress', 'land-push-progress')) {
  if (-not $res) { return $false }
  # B4 (2026-12-24): scoped to THIS holder when one is given - its own gate (or push, `land-push-progress`)
  # declared by its own process (holderPid) or for its own ticket. A sibling's pre-gate declares on the same
  # resource every few minutes, so an unscoped read would shield a PARKED holder for as long as anyone else
  # gates, which is the 2026-11-29 wedge this reaper exists for.
  $hp = if ($holder) { [int](P $holder 'pid' 0) } else { 0 }
  $hid = if ($holder) { "$(P $holder 'id' '')" } else { '' }
  try {
    foreach ($ln in @(Read-Journal 0 (Now).AddHours(-6) $repoName)) {
      $ev = "$(JProp $ln 'event')"
      if ($events -notcontains $ev) { continue }
      if ("$(JProp $ln 'resource')" -ne $res) { continue }
      if ($holder) {
        $lt = "$(JProp $ln 'ticket')"; $lp = 0; [void][int]::TryParse("$(JProp $ln 'holderPid')", [ref]$lp)
        if (-not (($lt -and $hid -and $lt -eq $hid) -or ($hp -gt 0 -and $lp -eq $hp))) { continue }
      }
      $u = ParseUtc "$(JProp $ln 'until' '')"
      if ($u -and $u -gt (Now)) { return $true }
    }
  } catch { return $true }   # B4: an unreadable journal must never read as "no gate in flight" - fail CLOSED
  $false
}
# B4 (2026-12-24): the repo NAME a reaper filters the journal by. Every journal line names a repo by its NAME
# (`repo = codai`, `resource = land:codai`), while a ticket's `repo` is the clone or slot PATH (New-Ticket's
# $repoTop, e.g. E:\gh\codai) - so Get-StalledHolderReason, which filtered by the ticket's `repo`, read NOTHING
# for every real ticket: no step event, no gate declaration, and only the 12 s CPU sample decided. A holder
# waiting in verify:<repo> for its gate burns ~0.3 s per 12 s and was reaped as STALLED (2026-12-24 08:38Z,
# 47d7fe6e, its own `until` 09:09:20Z ignored). The test fixture planted `repo = 'repo'` (a name) and hid it.
function Get-HolderRepoName([object]$h, [string]$res) {
  $n = Get-ResourceRepo $res
  if ($n) { return "$n" }
  $p = "$(P $h 'repo' '')"
  if (-not $p) { return '' }
  if ($p -match '[\\/]') { return (Split-Path -Leaf ($p.TrimEnd('\', '/'))) }
  $p
}
# B4 (2026-12-24): how long a ticket has HELD its resource - since Wait-All GRANTED it (`acquired`), not since
# it was queued (`created`). Measured from `created`, a waiter that queued 35 min and took the lock 2 min ago
# was "held 37.2 min" and reaped at once (2026-12-24 08:40:53Z, cb8b0c4d). A ticket with no `acquired` (an
# old writer) keeps the old reading.
function Get-HolderSince([object]$h) {
  $a = "$(P $h 'acquired' '')"
  if ($a) { $t = ParseUtcOrNull $a; if ($t) { return $t } }
  ParseUtcOrNull "$(P $h 'created' '')"
}
# Throughput 1 (coordinator 56d6cfca, 2026-12-26): every reader shows a HOLD as "held Xm, waited Ym" - held from the
# grant, waited = the queue before it. The status row printed the ticket's AGE there, and a 90-min wait plus a 4-min
# hold read as "FLEET has held land:codai for 94 min".
function Format-HoldText([object]$t) {
  $since = Get-HolderSince $t
  if (-not $since) { return 'held ?' }
  $hm = [math]::Round(((Now) - $since).TotalMinutes, 1)
  $cr = ParseUtcOrNull "$(P $t 'created' '')"
  $wm = if ($cr) { [math]::Round([math]::Max(0, ($since - $cr).TotalMinutes), 1) } else { 0 }
  "held ${hm}m, waited ${wm}m"
}
# ---- long-hold alert (throughput 2, coordinator 56d6cfca 2026-12-26) ----------------------------------------------
# A land holder past `landHoldAlert.minutes` (default 30) of HOLD - from the grant, never the queue - is announced
# every `everyMin` (default 15): one `land-hold-long` journal line plus a notice to the holder's session and to every
# `notify` session (`session:<id>`). Any waiter's poll may raise it; a stamp per ticket, written under a mutex, makes
# it one alert per interval for the whole queue. It never breaks anything: a long hold may be a long gate.
function Get-LandHoldAlertCfg {
  $c = Get-Config
  $o = @{ minutes = 30.0; everyMin = 15.0; notify = @() }
  if ($c -and $c.ContainsKey('landHoldAlert') -and $c['landHoldAlert'] -is [Collections.IDictionary]) {
    $a = $c['landHoldAlert']
    if ($a.Contains('minutes')) { $o.minutes = [double]$a['minutes'] }
    if ($a.Contains('everyMin')) { $o.everyMin = [double]$a['everyMin'] }
    if ($a.Contains('notify')) { $o.notify = @($a['notify'] | ForEach-Object { "$_" } | Where-Object { $_ }) }
  }
  $o
}
function Invoke-LandHoldAlert([string]$res, [string]$repoName, [object[]]$live, [int]$cap) {
  if ($env:AGENTQ_NO_LAND_HOLD_ALERT -eq '1') { return 0 }
  $a = Get-LandHoldAlertCfg
  if ($a.minutes -le 0) { return 0 }
  $n = 0
  foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
    $since = Get-HolderSince $h
    if (-not $since) { continue }
    $heldMin = ((Now) - $since).TotalMinutes
    if ($heldMin -lt $a.minutes) { continue }
    $created = ParseUtcOrNull "$(P $h 'created' '')"
    $waitedMin = if ($created) { [math]::Max(0, ($since - $created).TotalMinutes) } else { 0 }
    $stampDir = Join-Path $Root 'land'
    $stamp = Join-Path $stampDir ('hold-alert-' + (Safe "$res-$($h.id)") + '.json')
    $every = $a.everyMin
    $due = With-Mutex "landhold-$(Safe $res)" {
      if ([IO.File]::Exists($stamp)) {
        $last = $null
        try { $last = ParseUtcOrNull "$(([IO.File]::ReadAllText($stamp) | ConvertFrom-Json -DateKind String).at)" } catch {}
        if ($last -and ((Now) - $last).TotalMinutes -lt $every) { return $false }
      }
      if (-not (Test-Path -LiteralPath $stampDir)) { New-Item -ItemType Directory -Force $stampDir | Out-Null }
      [IO.File]::WriteAllText($stamp, (@{ at = (Iso (Now)); ticket = "$($h.id)" } | ConvertTo-Json -Compress))
      return $true
    }
    if (-not $due) { continue }
    $sess = "$(P $h 'session' '')"; $purpose = "$(P $h 'purpose' '')"
    $hm = [math]::Round($heldMin, 1); $wm = [math]::Round($waitedMin, 1)
    $why = "$res HELD $hm min by $sess '$purpose' (ticket $($h.id); it waited $wm min before the grant). A hold past $($a.minutes) min is long: if its gate is stuck, stop it and land again."
    Write-Journal @{ event = 'land-hold-long'; resource = $res; repo = $repoName; ticket = "$($h.id)"; holderSession = $sess; heldMin = $hm; waitedMin = $wm; thresholdMin = $a.minutes; purpose = $purpose }
    $targets = @(@($sess) + @($a.notify | ForEach-Object { "$_" -replace '^session:', '' }) | Where-Object { $_ } | Sort-Object -Unique)
    foreach ($s in $targets) { Add-LeaseNotice ([pscustomobject]@{ repo = $repoName; slot = ''; leaseId = ''; purpose = $purpose; branch = "$(P $h 'landBranch' '')"; session = $s }) 'land-hold-long' $why '' }
    $n++
  }
  $n
}
# ---- hold timeout (throughput 3, coordinator 56d6cfca 2026-12-26; ADR 0029) - DEFAULT OFF --------------------------
# Past `landHoldTimeoutMin` of HOLD (from the grant, never the queue) a land holder gives land:<repo> up so the queue
# moves. Its gate is no shield - a gate that has run that long is the case this is for - but its PUSH is: a push in
# flight (its own `land-push-progress`) is never cut, and an unreadable journal reads as "push in flight" (fail
# closed). The break is journaled `land-hold-timeout`, then `break`; the holder stops at its next checkpoint
# (Assert-LandTicketHeld, exit 3: nothing more merged or pushed) and the RE-RUN of the same topic re-queues at the
# HEAD (Invoke-LandRequeueHead) - one marker per timed-out topic carries its first queue time to that re-run.
# 0 = off, the default: switch it on only after a day of `land-hold-long` data. AGENTQ_NO_LAND_HOLD_TIMEOUT=1 turns
# it off for one call.
function Get-LandHoldTimeoutMin {
  if ($env:AGENTQ_NO_LAND_HOLD_TIMEOUT -eq '1') { return 0.0 }
  $c = Get-Config
  if ($c -and $c.ContainsKey('landHoldTimeoutMin') -and $null -ne $c['landHoldTimeoutMin']) { return [math]::Max(0.0, [double]$c['landHoldTimeoutMin']) }
  0.0
}
function Get-LandRequeueMarker([string]$repoName, [string]$branch) {
  Join-Path (Join-Path $Root 'land') ('hold-timeout-' + (Safe "$repoName-$branch") + '.json')
}
function Invoke-LandHoldTimeout([string]$res, [string]$repoName, [object[]]$live, [int]$cap) {
  $tmo = Get-LandHoldTimeoutMin
  if ($tmo -le 0) { return 0 }
  $n = 0
  foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
    $since = Get-HolderSince $h
    if (-not $since) { continue }
    $heldMin = ((Now) - $since).TotalMinutes
    if ($heldMin -lt $tmo) { continue }
    if (-not (Test-Alive $h)) { continue }                                              # a dead holder is Get-Live's
    if (Test-GateDeclaredActive $repoName $res $h @('land-push-progress')) { continue }  # never mid-push
    $created = ParseUtcOrNull "$(P $h 'created' '')"
    $waitedMin = if ($created) { [math]::Max(0, ($since - $created).TotalMinutes) } else { 0 }
    $hid = "$($h.id)"; $sess = "$(P $h 'session' '')"; $purpose = "$(P $h 'purpose' '')"
    $br = "$(P $h 'landBranch' '')"; $onto = "$(P $h 'landOnto' '')"
    $hm = [math]::Round($heldMin, 1); $wm = [math]::Round($waitedMin, 1)
    $why = "land-hold-timeout: held $hm min, past landHoldTimeoutMin $tmo (it waited $wm min before the grant), and no push in flight - the lock goes to the next waiter. Re-run the land: it re-queues at the HEAD (ranked from its first queue time), nothing is lost."
    # One verdict per holder for the whole queue: every waiter polls this, so the break is decided under the mutex
    # and only while the ticket is still there.
    $broke = With-Mutex "landhold-$(Safe $res)" {
      if (-not [IO.File]::Exists("$($h.file)")) { return $false }
      $null = Write-Journal @{ event = 'land-hold-timeout'; resource = $res; repo = $repoName; ticket = $hid; holderSession = $sess; branch = $br; onto = $onto; created = "$(P $h 'created' '')"; bump = [int](P $h 'bump' 0); heldMin = $hm; waitedMin = $wm; timeoutMin = $tmo; purpose = $purpose }
      if ($br) {
        $mk = Get-LandRequeueMarker $repoName $br
        $md = Split-Path -Parent $mk
        if (-not (Test-Path -LiteralPath $md)) { New-Item -ItemType Directory -Force $md | Out-Null }
        [IO.File]::WriteAllText($mk, (@{ at = (Iso (Now)); ticket = $hid; branch = $br; onto = $onto; created = "$(P $h 'created' '')"; bump = [int](P $h 'bump' 0); heldMin = $hm; session = $sess } | ConvertTo-Json -Compress))
      }
      $null = Remove-Ticket $h $why 'break'
      return $true
    }
    if (-not $broke) { continue }
    [Console]::Error.WriteLine("agentq: land-hold-timeout - broke holder $hid (session $sess, held $hm min > $tmo) on ${res}; its re-run of $br re-queues at the head")
    $targets = @(@($sess) + @((Get-LandHoldAlertCfg).notify | ForEach-Object { "$_" -replace '^session:', '' }) | Where-Object { $_ } | Sort-Object -Unique)
    foreach ($s in $targets) { Add-LeaseNotice ([pscustomobject]@{ repo = $repoName; slot = ''; leaseId = ''; purpose = $purpose; branch = $br; session = $s }) 'land-hold-timeout' "$res ticket $hid ($sess '$purpose') $why" '' }
    $n++
  }
  $n
}
# The re-run of a topic whose land was timed out (above) re-queues at the HEAD: its new ticket RANKS from the first
# ticket's queue time (`rankFrom`, read by Get-EffPrio's aging and Get-EffClass's promotion - `created` stays the true
# enqueue time, so no wait metric is inflated), keeps the first ticket's bump and takes seq 0 (first among equals, as
# `land-requeue` does). Used once (the marker is consumed), only for the same repo, branch and target, and only within
# `landHoldRequeueMin` (default 120) of the timeout. No marker - every land unless one was timed out - costs one
# File.Exists.
function Invoke-LandRequeueHead($t, [string]$repoName, [string]$branch, [string]$onto, [string]$res) {
  if (-not $t -or -not $branch) { return $null }
  $mk = Get-LandRequeueMarker $repoName $branch
  if (-not [IO.File]::Exists($mk)) { return $null }
  $win = 120.0
  try { $c = Get-Config; if ($c.ContainsKey('landHoldRequeueMin') -and $null -ne $c['landHoldRequeueMin']) { $win = [double]$c['landHoldRequeueMin'] } } catch {}
  $m = With-Mutex "landhold-$(Safe $res)" {
    if (-not [IO.File]::Exists($mk)) { return $null }
    $o = $null
    try { $o = [IO.File]::ReadAllText($mk) | ConvertFrom-Json -DateKind String } catch { $o = $null }
    $at = if ($o) { ParseUtcOrNull "$(P $o 'at' '')" } else { $null }
    if (-not $at -or ((Now) - $at).TotalMinutes -gt $win) { Remove-Item -LiteralPath $mk -Force -ErrorAction SilentlyContinue; return $null }
    if ("$(P $o 'onto' '')" -ne $onto) { return $null }
    Remove-Item -LiteralPath $mk -Force -ErrorAction SilentlyContinue
    $o
  }
  if (-not $m) { return $null }
  $rankFrom = "$(P $m 'created' '')"
  if (-not (ParseUtcOrNull $rankFrom)) { return $null }
  $bump = [math]::Max([int](P $t 'bump' 0), [int](P $m 'bump' 0))
  Update-Ticket $t @{ rankFrom = $rankFrom; seq = [long]0; bump = $bump }
  $t | Add-Member -NotePropertyName rankFrom -NotePropertyValue $rankFrom -Force
  $t | Add-Member -NotePropertyName seq -NotePropertyValue ([long]0) -Force
  $t | Add-Member -NotePropertyName bump -NotePropertyValue $bump -Force
  $from = "$(P $m 'ticket' '')"
  Write-Journal @{ event = 'land-requeue-head'; resource = $res; repo = $repoName; ticket = "$($t.id)"; from = $from; branch = $branch; onto = $onto; rankFrom = $rankFrom; bump = $bump; timedOutAt = "$(P $m 'at' '')"; reason = 'the re-run of a land that was timed out re-queues at the head' }
  "land: re-queued at the HEAD - this topic's land $from was timed out at $(P $m 'at' '') after $(P $m 'heldMin' '?') min of hold; this ticket ranks from its first queue time ($rankFrom)"
}
# B4 (2026-12-24): the holder's OWN gate (or push) is alive - a live ticket anywhere whose `gateFor` names this
# holder (Invoke-GateRun links the in-lock gate's tickets to the land ticket), queued or running. A holder whose
# gate waits in verify:<repo> is not parked, however quiet its own process tree is.
function Test-HolderGateTicketLive([object]$h) {
  $hid = "$(P $h 'id' '')"
  if (-not $hid) { return $false }
  try {
    foreach ($d in @(Get-ChildItem -LiteralPath $QDir -Directory -ErrorAction SilentlyContinue)) {
      foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $raw = $null
        try { $raw = [IO.File]::ReadAllText($f.FullName) } catch { continue }
        if (-not $raw -or -not $raw.Contains($hid)) { continue }
        $gt = $null
        try { $gt = $raw | ConvertFrom-Json -DateKind String } catch { continue }
        if ("$(P $gt 'gateFor' '')" -ne $hid) { continue }
        if (Test-Alive $gt) { return $true }
      }
    }
  } catch { return $true }   # unreadable queue store: fail CLOSED (no reap)
  $false
}
# B4 (2026-12-24): a live holder is never reaped while its gate or its push is in flight (coordinator ask,
# 2026-12-24): its own declaration (`land-gate-progress` / `land-push-progress`, bounded by `until`) or a live
# gate ticket of its own. The stalled, futile and stale branches all ask this one question.
function Test-HolderBusy([object]$h, [string]$res) {
  $rn = Get-HolderRepoName $h $res
  if ($rn -and (Test-GateDeclaredActive $rn $res $h)) { return $true }
  Test-HolderGateTicketLive $h
}
# CPU seconds burned by the WHOLE process tree rooted at $RootPid over $Sec seconds. A working tree runs
# gates/turbo/git and burns CPU; a wedged one is parked on a wait. Returns -1 when it cannot be measured,
# and the caller then does NOT reap (fail closed).
function Measure-TreeCpu([int]$RootPid, [int]$Sec = 12) {
  $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
  if (-not $all) { return -1 }
  $kids = @{}
  foreach ($p in $all) {
    $pp = [int]$p.ParentProcessId
    if (-not $kids.ContainsKey($pp)) { $kids[$pp] = @() }
    $kids[$pp] += [int]$p.ProcessId
  }
  $tree = New-Object System.Collections.Generic.List[int]
  $stack = New-Object System.Collections.Generic.Stack[int]
  $seen = New-Object 'System.Collections.Generic.HashSet[int]'
  $stack.Push($RootPid)
  while ($stack.Count) {
    $cur = $stack.Pop()
    if (-not $seen.Add($cur)) { continue }
    $tree.Add($cur)
    if ($kids.ContainsKey($cur)) { foreach ($c in $kids[$cur]) { $stack.Push($c) } }
  }
  $before = @{}
  foreach ($tp in $tree) { $pr = Get-Process -Id $tp -ErrorAction SilentlyContinue; if ($pr) { $before[$tp] = [double]$pr.CPU } }
  Start-Sleep -Seconds $Sec
  $delta = 0.0; $n = 0
  foreach ($tp in $tree) {
    $pr = Get-Process -Id $tp -ErrorAction SilentlyContinue
    if ($pr -and $before.ContainsKey($tp)) { $delta += ([double]$pr.CPU - $before[$tp]); $n++ }
  }
  if (-not $n) { return -1 }
  return [math]::Round($delta, 2)
}
# Fail-closed LIVENESS for the advisory break lines (2026-12-15). A ticket's `stale` flag means its
# HEARTBEAT file has not been touched for StaleMin - it says NOTHING about the process. A land whose
# pre-gate runs in the CLOUD touches no heartbeat for many minutes while its pwsh is ALIVE (measured:
# `status` read STALE(13.6m) on pid 118268 - alive, 51.9 s CPU, its pre-gate running in the cloud - and a
# sibling chat ran the printed `agentq break ... -Reason 'stale 15.1m'`, so a CORRECT land applied
# NOTHING). So an advisory `agentq break` may only be printed once the holder is provably DEAD: read the
# pid from the ticket JSON on disk (falling back to the in-memory ticket), then Get-Process. $true only
# when the pid is alive AND - when the ticket records procStart - it is the SAME process (a recycled pid
# is not our holder). Anything unreadable returns $false, so the caller stays fail-closed and never
# advises a break on a holder it could not prove dead.
function Test-HolderPidAlive([object]$t) {
  if (-not $t) { return $false }
  $pid0 = 0; $start = ''
  $file = "$(P $t 'file' '')"
  if ($file -and [IO.File]::Exists($file)) {
    try {
      $raw = [IO.File]::ReadAllText($file)
      try { $raw = $raw | ConvertFrom-Json -DateKind String } catch { $raw = $raw | ConvertFrom-Json }
      $pid0 = [int](P $raw 'pid' 0); $start = "$(P $raw 'procStart' '')"
    } catch { $pid0 = 0 }
  }
  if ($pid0 -le 0) { $pid0 = [int](P $t 'pid' 0); $start = "$(P $t 'procStart' '')" }
  if ($pid0 -le 0) { return $false }
  $p = $null
  try { $p = Get-Process -Id $pid0 -ErrorAction Stop } catch { return $false }
  if (-not $p) { return $false }
  if ($start) {
    $st = $null
    try { $st = $p.StartTime.ToUniversalTime() } catch { $st = $null }
    if ($st -and [math]::Abs(($st - (ParseUtc $start)).TotalSeconds) -ge 3) { return $false }
  }
  return $true
}
# The shared stalled-holder test. Returns a REASON string when the holder is provably parked - alive, held
# past the budget, NOTHING journaled on $Res since it took the lock, and a process tree that burns ~no CPU -
# or '' when it may still be a long gate. Fail closed at every step: an unreadable ticket, an empty repo
# (the journal cannot be filtered), an unmeasurable tree, or any CPU use all return ''.
function Get-StalledHolderReason([object]$h, [string]$Res, [double]$StallMin) {
  if (-not ($StallMin -gt 0)) { return '' }
  if ($h.stale) { return '' }                                  # the stale path owns that case
  if (-not (Test-Alive $h)) { return '' }                      # a dead pid is reaped by the dead-pid path
  # B4: the repo NAME the journal uses (see Get-HolderRepoName - the ticket's `repo` is a PATH), and the hold
  # measured from the GRANT (see Get-HolderSince), not from the queue.
  $hnRepo = Get-HolderRepoName $h $Res; if (-not $hnRepo) { return '' }
  $since = Get-HolderSince $h
  if (-not $since) { return '' }
  $heldMin = ((Now) - $since).TotalMinutes
  if ($heldMin -lt $StallMin) { return '' }
  # PROGRESS: any whitelisted STEP event on this resource inside the budget means the lane is alive - the
  # holder, a sibling pre-gate, or the run machinery. A resource with activity is never touched. This is
  # what makes the test safe for a busy queue: the wedged holder it must catch shows a MULTI-HOUR silence
  # in step events, not a quiet minute.
  $cut = (Now).AddMinutes(-$StallMin)
  $prog = @(Read-Journal 0 $cut $hnRepo | Where-Object { "$(JProp $_ 'resource')" -eq $Res -and (Test-ProgressEvent "$(JProp $_ 'event')") })
  if (-not (Get-Variable -Name StallStreak -Scope Script -ErrorAction SilentlyContinue)) { $script:StallStreak = @{} }
  if ($prog.Count) { $script:StallStreak["$($h.id)"] = 0; return '' }
  # ...and a gate that DECLARED itself in flight (bounded, see Test-GateDeclaredActive) is not a wedged
  # holder either. Checked BEFORE the CPU sample on purpose: a gate is I/O bound, so a quiet 12 s sample
  # says nothing, and the declared window is what bounds the exemption.
  if (Test-GateDeclaredActive $hnRepo $Res $h) { $script:StallStreak["$($h.id)"] = 0; return '' }
  # B4: the holder's own gate tickets (queued or running in verify:<repo>) are alive - not parked.
  if (Test-HolderGateTicketLive $h) { $script:StallStreak["$($h.id)"] = 0; return '' }
  # One CPU sample per minute at most: callers poll often and the tree walk is not cheap.
  if (-not (Get-Variable -Name StallProbeAt -Scope Script -ErrorAction SilentlyContinue)) { $script:StallProbeAt = [datetime]::MinValue }
  if (((Now) - $script:StallProbeAt).TotalSeconds -lt 60) { return '' }
  $script:StallProbeAt = (Now)
  $cpu = Measure-TreeCpu ([int](P $h 'pid' 0)) 12
  if ($cpu -lt 0) { return '' }                                # unmeasurable -> fail closed
  # SUSTAINED idleness only. One idle reading is a legitimate wait (a cloud submit, a lock, a fetch) -
  # measured while writing this: the land:codai holder read 0.02 s in one 20 s sample and 5.92 s in the
  # next. So the first idle reading ARMS the ticket and only the next one (>=60 s later, because the probe
  # is throttled) reaps it. A busy reading always disarms.
  $key = "$($h.id)"
  if ($cpu -gt 0.5) { $script:StallStreak[$key] = 0; return '' }
  $streak = 1 + [int]$script:StallStreak[$key]
  $script:StallStreak[$key] = $streak
  if ($streak -lt (Get-LandStallStreak)) { return '' }         # armed, not yet proven
  return "held $([math]::Round($heldMin, 1)) min with no step event on $Res for $([math]::Round($StallMin, 1)) min and a process tree idle for $streak consecutive samples ($cpu s CPU in the last 12 s) - a stalled holder (a dead console parks the script on a write), not a long gate"
}
# 2026-11-29 (crash recovery): the WAITER-side caller for Get-StalledHolderReason, so a stalled holder is
# reaped on EVERY resource a waiter waits for - not only on land:$repo (Invoke-LandWedgeReap) and not only
# when somebody runs `agentq sweep` by hand. The scheduler only reaps LEASES, so without this caller the
# stall test would have no automatic trigger at all. Wait-All's poll loop in agentq.ps1 calls it with
# `$null =`, so it returns a COUNT and never writes to stdout. The resource set is taken from the tickets
# the waiter is actually blocked on, which bounds the work to what matters to this waiter.
# Fail closed at every step: Test-Held excludes a waiter, Get-Live drops dead pids (and reaps them by its
# own path), and Get-StalledHolderReason re-checks liveness, the step-event whitelist and the whole-tree
# CPU - an unreadable ticket, an empty repo, an unmeasurable tree or any CPU use all return ''.
function Invoke-StalledHolderReap([object[]]$Tickets) {
  # Priority preemption (2026-11-30) rides the SAME per-poll call Wait-All already makes for every waiter,
  # so it needs no second hook. It is a no-op unless config `preemptRunning` is on; it fails open.
  # `Get-Command` guards a CLEAN no-op when the preemptor is not loaded at all (the stalled-reap suite
  # extracts THIS function and runs it in isolation, where Get-PreemptRunning/Invoke-PriorityPreempt do
  # not exist): without it the call raised a CommandNotFoundException, the catch journalled a
  # `priority-preempt-error`, and the suite's "the journal names the RESOURCE that was stalled" check read
  # that error line and failed (measured 2026-12-01). The catch still records a REAL failure of a loader
  # preemptor, which is what the observability comment below is for.
  try { if ((Get-Command Get-PreemptRunning -ErrorAction SilentlyContinue) -and (Get-PreemptRunning)) { $null = Invoke-PriorityPreempt $Tickets } } catch {
    # fail open, but observable: a broken preemptor must never be a silent no-op (it would look like
    # "preemption is on and nothing happens"). Once per poll is fine - the journal is the reader.
    try { Write-Journal @{ event = 'priority-preempt-error'; error = "$($_.Exception.Message)" } } catch {}
  }
  if ($script:ReadOnly) { return 0 }
  if ($env:AGENTQ_NO_LAND_WEDGE_REAP -eq '1') { return 0 }
  $n = 0
  $stallMin = Get-LandStallMin
  $res = @($Tickets | ForEach-Object { "$($_.resource)" } | Where-Object { $_ } | Sort-Object -Unique)
  foreach ($r in $res) {
    $live = @(Get-Live $r); if (-not $live) { continue }
    $cap = Get-Capacity $r
    foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
      $why = Get-StalledHolderReason $h $r $stallMin
      if (-not $why) { continue }
      $heldSec = [int][math]::Round(((Now) - (ParseUtc $h.created)).TotalSeconds)
      Write-Journal @{ event = 'holder-reap'; resource = $r; ticket = $h.id; holderSession = "$(P $h 'session' '')"; heldSec = $heldSec; staleMin = $h.beatAgeMin; reason = $why }
      Remove-Ticket $h "holder-reap: $why" 'break'
      [Console]::Error.WriteLine("agentq: holder-reap - broke STALLED holder $($h.id) on ${r} - $why")
      $n++
      break
    }
  }
  return $n
}
$script:HasStalledReap = $true
# Live map branch -> { at, tree, reason }, expired entries dropped (never returned; pruned on the next write).
function Get-LandQuarantine([string]$repoName) {
  $out = @{}
  if ($env:AGENTQ_NO_LAND_QUARANTINE -eq '1') { return $out }
  try {
    $f = Get-LandQuarantineFile $repoName
    if (-not [IO.File]::Exists($f)) { return $out }
    $j = $null
    try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String } catch { return $out }
    if (-not $j) { return $out }
    $ttl = Get-LandQuarantineHours
    foreach ($k in @($j.Keys)) {
      $e = $j[$k]; $at = "$(P $e 'at' '')"
      if ($at -and ((Now) - (ParseUtc $at)).TotalHours -le $ttl) { $out[$k] = $e }
    }
  } catch {}
  $out
}
function Test-LandQuarantined([string]$repoName, [string]$branch) {
  if (-not $branch) { return $null }
  $q = Get-LandQuarantine $repoName
  if ($q.ContainsKey($branch)) { $q[$branch] } else { $null }
}
function Set-LandQuarantine([string]$repoName, [string]$branch, [string]$tree, [string]$reason) {
  if (-not $branch) { return }
  try {
    With-Mutex "landq-$repoName" {
      $f = Get-LandQuarantineFile $repoName
      $j = @{}
      if ([IO.File]::Exists($f)) { try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String } catch { $j = @{} } }
      if (-not $j) { $j = @{} }
      $ttl = Get-LandQuarantineHours
      foreach ($k in @($j.Keys)) { $at = "$(P $j[$k] 'at' '')"; if ($at -and ((Now) - (ParseUtc $at)).TotalHours -gt $ttl) { $j.Remove($k) } }
      $j[$branch] = [ordered]@{ at = (Iso (Now)); tree = "$tree"; reason = "$reason" }
      if ($j.Count -gt 200) { foreach ($old in @($j.Keys | Sort-Object { "$($j[$_]['at'])" } | Select-Object -First ($j.Count - 200))) { $j.Remove($old) } }
      Write-JsonAtomic $f $j
    }
  } catch {}
}
function Clear-LandQuarantine([string]$repoName, [string]$branch) {
  if (-not $branch) { return $false }
  $removed = $false
  try {
    $removed = With-Mutex "landq-$repoName" {
      $f = Get-LandQuarantineFile $repoName
      if (-not [IO.File]::Exists($f)) { return $false }
      $j = $null
      try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String } catch { $j = $null }
      if (-not $j -or -not $j.Contains($branch)) { return $false }
      $j.Remove($branch); Write-JsonAtomic $f $j; return $true
    }
  } catch {}
  [bool]$removed
}
function Get-LandPregateOn([string]$repoName) {
  if ($env:AGENTQ_LAND_NO_PREGATE -eq '1') { return $false }
  $c = Get-Config
  if (-not $c.ContainsKey('landPregate')) { return $true }
  $v = $c['landPregate']
  if ($v -is [Collections.IDictionary]) { if ($v.Contains($repoName)) { return [bool]$v[$repoName] }; return $true }
  [bool]$v
}
# ---- P1 (2026-12-25, coordinator ba444d3f; ADR 0023): a gate verdict is credited only to the tree its evidence names --
# 15:34Z the codai pre-gate detached the LANDER'S OWN slot onto its merge commit (tree 23f233c2); 7 s later the lander
# itself checked out a new branch at origin/main in that slot, the cloud gate ran there and ATTESTED main's tree 31dec912,
# and agentq credited 23f233c2 on the exit code alone: land-pregate-ok, the green ledger, land-gate-skipped-green and
# AGENTQ_LAND_GREEN_TREE - on which .husky/pre-push skips every gate it would have run. Only the 448-restricted push's
# own exact-tree lookup stopped it. Two pieces of evidence decide now, and either one failing voids the verdict:
#  * the cloud jobs the gate ran: for each `[agentq-cloud] queued <id>` (agentq-cloud.ps1) the FIRST
#    `[devcloud] attest sha S delta D tree T` after it (runner-agent.mjs prints it right after the checkout, before the
#    command's own output, so an attest-shaped line a test echoes later cannot stand in for it) must name the tree;
#  * the slot itself: its HEAD (commit, and the length of its HEAD reflog - a checkout that comes back still appends)
#    must be the gated tree's commit when the gate starts and must not have moved when it ends.
function Get-GateAttest([string[]]$Lines) {
  $jobs = New-Object System.Collections.Generic.List[object]
  $cur = $null
  foreach ($raw in @($Lines)) {
    $ln = "$raw".TrimEnd()
    if ($ln -match '^\[agentq-cloud\] queued (\S+)') { $cur = [pscustomobject]@{ id = $Matches[1]; sha = ''; delta = ''; tree = '' }; $jobs.Add($cur); continue }
    if ($cur -and -not $cur.tree -and $ln -match '^\[devcloud\] attest sha ([0-9a-f]{40,64}) delta ([0-9a-f]+) tree ([0-9a-f]{40,64})\b') { $cur.sha = $Matches[1]; $cur.delta = $Matches[2]; $cur.tree = $Matches[3] }
  }
  $jobs.ToArray()
}
function Get-SlotHeadMark([string]$path) {
  $gd = "$(& git -C $path rev-parse --absolute-git-dir 2>$null)".Trim()
  $rl = if ($gd) { Join-Path $gd 'logs\HEAD' } else { '' }
  [pscustomobject]@{
    head = "$(& git -C $path rev-parse -q --verify HEAD 2>$null)".Trim()
    tree = "$(& git -C $path rev-parse -q --verify 'HEAD^{tree}' 2>$null)".Trim()
    log  = $(if ($rl -and [IO.File]::Exists($rl)) { ([IO.FileInfo]$rl).Length } else { -1 })
  }
}
# Is a gate's outcome evidence about $Tree? -Pre/-Post are Get-SlotHeadMark of the gated slot before/after the gate;
# -NoSlot skips that half (the land slot, which agentq alone writes). -ExactPaths are the land's paths that need an
# exact-tree verdict (Get-LandExactPaths): with any of them, a gate that ran NO cloud job is not credited.
# Returns @{ ok; how; why; attested; jobs; moved }.
function Test-GateEvidence([string]$Tree, [object[]]$Jobs, $Pre, $Post, [switch]$NoSlot, [string[]]$ExactPaths = @()) {
  $js = @($Jobs | Where-Object { $_ })
  $att = @($js | ForEach-Object { "$($_.tree)" } | Where-Object { $_ } | Select-Object -Unique)
  $ids = @($js | ForEach-Object { "$($_.id)" })
  $r = @{ ok = $false; how = ''; why = ''; attested = $att; jobs = $ids; moved = $false }
  if (-not $NoSlot) {
    if (-not $Pre -or -not $Post -or -not $Pre.head -or -not $Post.head) { $r.why = 'the gated slot''s HEAD could not be read'; $r.moved = $true; return $r }
    if ($Pre.tree -ne $Tree) { $r.why = "the gated slot was on tree $(Short $Pre.tree 12), not $(Short $Tree 12), when the gate started"; $r.moved = $true; return $r }
    if ($Post.head -ne $Pre.head) { $r.why = "the gated slot moved while the gate ran ($(Short $Pre.head 12) -> $(Short $Post.head 12)): something checked out or committed in it"; $r.moved = $true; return $r }
    if ($Pre.log -ge 0 -and $Post.log -ne $Pre.log) { $r.why = 'the gated slot moved while the gate ran and came back (its HEAD reflog grew)'; $r.moved = $true; return $r }
  }
  $un = @($js | Where-Object { -not "$($_.tree)" })
  if ($un.Count) { $r.why = "cloud job(s) $(@($un | ForEach-Object { $_.id }) -join ', ') left no attest line, so nothing binds the run to a tree"; return $r }
  $other = @($att | Where-Object { $_ -ne $Tree })
  if ($other.Count) { $r.why = "the cloud run attested tree $(Short $other[0] 12), not $(Short $Tree 12)"; return $r }
  $exact = @($ExactPaths | Where-Object { $_ })
  if (-not $att.Count -and $exact.Count) { $r.why = "no cloud run attested this tree (a local run or an own-tree reuse), and the land touches $($exact[0])$(if ($exact.Count -gt 1) { " and $($exact.Count - 1) more path(s)" }) outside the paths an own-tree verdict may credit (landExactTree): an exact-tree verdict is required"; return $r }
  $r.ok = $true
  $r.how = $(if ($att.Count) { 'attest' } elseif ($NoSlot) { 'land-slot' } else { 'slot-intact' })
  $r
}
# The coordinator's path rule (2026-12-25): for a repo in config `landExactTree` ({ "<repo>": [globs] }), only a land
# whose every changed path matches one of the globs may be credited without a cloud attest of its exact tree. Globs:
# `**` crosses directories, `*` does not - so "*.md" is a ROOT-level markdown file only (a .md under apps/, packages/,
# .github/ or scripts/ can be bundled or read by a gate). Returns the land's paths that are NOT exempt; @() when the
# repo is not configured or every path is exempt. A diff that cannot be listed is one non-exempt "path" (fail closed).
function Get-LandExactPaths([string]$repoName, [string]$dir, [string]$from, [string]$to) {
  $c = Get-Config
  $m = if ($c -and $c.ContainsKey('landExactTree')) { $c['landExactTree'] } else { $null }
  if (-not ($m -is [Collections.IDictionary]) -or -not $m.Contains($repoName)) { return @() }
  $rxs = @(@($m[$repoName]) | Where-Object { "$_".Trim() } | ForEach-Object { '^' + (([regex]::Escape("$_".Trim()) -replace '\\\*\\\*', '.*' -replace '\\\*', '[^/]*')) + '$' })
  $paths = @(& git -C $dir diff --name-only --no-renames $from $to 2>$null | Where-Object { $_ })
  if ($LASTEXITCODE) { return @("(the diff $(Short $from 12)..$(Short $to 12) could not be listed)") }
  @($paths | Where-Object { $p = "$_"; -not @($rxs | Where-Object { $p -match $_ }).Count })
}
# Runs the land gate through run-build in $dir. Sets $script:GateExit / $script:GateSec; output flows on.
# P1 (2026-12-25, ADR 0023): -ExpectTree is the tree agentq means this gate to judge. It is handed to the gate command
# as AGENTQ_GATE_TREE (a wrapper can refuse to judge any other HEAD), and $script:GateAttest lists the trees this run's
# cloud jobs attested in the gate's own log (Get-GateAttest) - the evidence a PASS is credited on.
function Invoke-GateRun([string]$dir, [string]$purpose, [string]$repoName, [string]$ExpectTree = '') {
  $rb = if ($env:AGENTQ_RUN_BUILD) { $env:AGENTQ_RUN_BUILD } else { Join-Path $env:USERPROFILE '.copilot\hooks\run-build.ps1' }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $gateStartUtc = [DateTime]::UtcNow
  # Placement of the gate WRAPPER (see Get-GateRunWhere for why `auto` was reverted). A gate whose work
  # runs on the pool still waits for a local gate slot, because the wrapper itself - the process that
  # submits to the pool - is Windows-only: that is the price of not shipping it to Linux, where it died
  # with exit 64 in 0.1 s. Measured 2026-11-26: the codai pre-gate queued on `build:codai [gate] cap 1`
  # and ran; before the fix the same gate was escalated to ws-codai, answered 64, and quarantined the
  # topic before the land ticket existed. An explicit -Where or AGENTQ_WHERE from the caller is left
  # alone, and the wrapper's own `agentq run -Where cloud` still wins over the env it inherits
  # (agentq.ps1: explicit -Where beats AGENTQ_WHERE), so pool work still lands on the pool.
  $prevWhere = $env:AGENTQ_WHERE
  # A WINDOWS-ONLY gate wrapper must never be shipped to the pool, whatever the machine's cloud default:
  # `e95218f` added `cloudDefaultWhere: cloud` ("cloud-default placement policy"), and with it the agentq
  # land gate was placed on the Linux pool where ~10 suites (slot-relative imports, a Windows fake gcloud,
  # hook/install suites) go red, so NO land could pass (measured 2026-12-01: `placement cloud:agentq
  # (-Where cloud)`, `TOTAL sec=583 suites=67 failed=10`). Get-GateRunWhere already returns 'local' for
  # pwsh/powershell/cmd, but only when `$prevWhere` is empty AND `$Gate` is non-empty - so an inherited
  # WHERE or a missing -Gate let it escalate. Force local whenever the wrapper is Windows-only (or the gate
  # is unknown, the SAFE answer for a command that runs on this box).
  $gateWhere = Get-GateRunWhere $Gate
  if ($gateWhere -eq 'local' -or -not $Gate) { $env:AGENTQ_WHERE = 'local' }
  elseif (-not $prevWhere) { $env:AGENTQ_WHERE = $gateWhere }
  # The gate WRAPPER queues on `verify:<repo>`, NOT `build:<repo>` (owner decision 2026-11-26). A land's
  # gate and that repo's ordinary builds are different kinds of work and must not serialise against each
  # other: measured 2026-11-26, a codai pre-gate sat on `build:codai [gate] cap 1` behind ordinary builds
  # (one pre-gate measured 7242 s of which seconds were the gate itself). `verify:<repo>` is a first-class
  # resource - Resolve-Resource returns a one-colon string literally and Get-Capacity falls back to 1 - and
  # it is what the fifteen frontiers repositories already use for their land gate ("submitted on the
  # 'verify' resource because a land already holds build:<repo>", agentq-config.json landGate comment).
  # run-build still does the execution, the per-repo lock, the log and the wedge watch: AGENTQ_HELD is
  # pre-seeded with `build:<repo>` so its own re-entry sees that resource already held and runs the command
  # DIRECTLY instead of taking a second ticket in the build queue (run-build.ps1: `AGENTQ_HELD -notmatch
  # '(^|,)build:'`). Without a repo name (or without agentq) the old path is used unchanged.
  $agentqExe = Join-Path $PSScriptRoot 'agentq.ps1'
  $prevHeld = $env:AGENTQ_HELD
  # A gate CHILD must not inherit the caller's fair-share override (measured 2026-12-02). With
  # AGENTQ_NO_FAIRSHARE=1 the gate's own `land precheck` suite admits its inner land immediately, so no
  # `land-share-admitted` event is ever journaled and two of its assertions fail - the catch-22 that made
  # a GREEN topic unable to land for hours. The override is the CALLER's business, never the gate's.
  $prevNoFairshare = $env:AGENTQ_NO_FAIRSHARE
  Remove-Item Env:\AGENTQ_NO_FAIRSHARE -ErrorAction SilentlyContinue
  $viaVerify = [bool]($repoName -and (Test-Path $agentqExe))
  if ($viaVerify) { $env:AGENTQ_HELD = (@($prevHeld, "build:$repoName") | Where-Object { $_ }) -join ',' }
  # B4 (2026-12-24): the IN-LOCK gate (this process holds land:<repo>; a pre-gate does not) tells its
  # `agentq run` which land ticket it gates for and to rank at least `high` - ONE hop only (Invoke-Run clears
  # both before it starts the command). The link is what lets the stall reaper see a holder whose gate is
  # waiting in verify:<repo>: 2026-12-24 08:38Z a holder was reaped as STALLED while its gate sat in that queue.
  $prevGateFor = $env:AGENTQ_GATE_FOR; $prevGateClass = $env:AGENTQ_GATE_CLASS
  $inLock = [bool]($repoName -and (@("$prevHeld" -split ',') -contains "land:$repoName"))
  if ($inLock) {
    if ($script:LandTicketId) { $env:AGENTQ_GATE_FOR = "$($script:LandTicketId)" }
    $env:AGENTQ_GATE_CLASS = 'high'
  }
  # DECLARE THE GATE IN FLIGHT, bounded (2026-12-16). A gate journals nothing while it works (its suite
  # lines go to the slot's build log), and agentq's own gate legitimately runs 22-26 min (measured; a
  # full-list run over 45), so the stall reaper read a healthy land as WEDGED and killed it mid-gate - its
  # tree died with the ticket and the topic never landed. `gateDeclareMin` (default 45) bounds the
  # exemption, and each gate phase re-declares (pre-gate and the in-queue gate are separate calls), so a
  # crashed gate cannot hide behind a stale declaration for ever.
  if ($repoName) {
    $dm = [double](P (Get-Config) 'gateDeclareMin' 45)
    Write-Journal @{ event = 'land-gate-progress'; resource = "land:$repoName"; until = (Iso ((Now).AddMinutes($dm))); declareMin = $dm; gate = "$Gate"; holderPid = $PID; ticket = "$(if ($inLock) { $script:LandTicketId })"; repo = $repoName }
  }
  $prevGateTree = $env:AGENTQ_GATE_TREE
  if ($ExpectTree) { $env:AGENTQ_GATE_TREE = $ExpectTree } else { Remove-Item Env:\AGENTQ_GATE_TREE -ErrorAction SilentlyContinue }
  try {
    if ($viaVerify) {
      # `-Purpose` goes to BOTH: agentq uses it for the queue ticket, run-build for the log file name
      # (and the test double for its own record). Dropping it from the inner call renamed/blanked the
      # gate's own log and broke ps/tests/test-land-pregate.ps1 case 1 (measured 2026-11-26).
      & pwsh -NoProfile -File $agentqExe run -Resource "verify:$repoName" -Purpose $purpose -TimeoutMin 120 -Repo $dir -Lane gate -Where $env:AGENTQ_WHERE '--' pwsh -NoProfile -File $rb -Root $dir -Purpose $purpose -Command $Gate
    } else {
      & pwsh -NoProfile -File $rb -Root $dir -Wait -TimeoutMin 120 -Purpose $purpose -Command $Gate
    }
  } finally {
    if ($prevHeld) { $env:AGENTQ_HELD = $prevHeld } else { Remove-Item Env:AGENTQ_HELD -ErrorAction SilentlyContinue }
    if ($prevWhere) { $env:AGENTQ_WHERE = $prevWhere } else { Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue }
    if ($prevNoFairshare) { $env:AGENTQ_NO_FAIRSHARE = $prevNoFairshare } else { Remove-Item Env:\AGENTQ_NO_FAIRSHARE -ErrorAction SilentlyContinue }
    if ($prevGateFor) { $env:AGENTQ_GATE_FOR = $prevGateFor } else { Remove-Item Env:\AGENTQ_GATE_FOR -ErrorAction SilentlyContinue }
    if ($prevGateClass) { $env:AGENTQ_GATE_CLASS = $prevGateClass } else { Remove-Item Env:\AGENTQ_GATE_CLASS -ErrorAction SilentlyContinue }
    if ($prevGateTree) { $env:AGENTQ_GATE_TREE = $prevGateTree } else { Remove-Item Env:\AGENTQ_GATE_TREE -ErrorAction SilentlyContinue }
  }
  $script:GateExit = [int]$LASTEXITCODE
  $script:GateSec = [int][math]::Round($sw.Elapsed.TotalSeconds)
  # The cloud evidence of THIS run (P1): the log(s) run-build wrote for this gate command since it started.
  $script:GateAttest = @()
  try {
    $ld = Join-Path $dir '.copilot-tmp\build-logs'
    $mine = @(Get-ChildItem -LiteralPath $ld -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.CreationTimeUtc -ge $gateStartUtc.AddSeconds(-2) } | Sort-Object CreationTimeUtc)
    foreach ($lf in $mine) {
      $lines = @([IO.File]::ReadAllLines($lf.FullName))
      if (-not $lines.Count -or "$($lines[0])".TrimEnd() -ne "=== $Gate") { continue }
      $script:GateAttest += @(@(Get-GateAttest $lines) | ForEach-Object { $_ | Add-Member -NotePropertyName log -NotePropertyValue $lf.FullName -Force -PassThru })
    }
  } catch {}
  # WHICH member failed (2026-11-26). The verdict used to be only the exit code, and the journal line
  # carried the COMMAND as its reason, so a red pre-gate took four slot scans and two 300 KB logs to
  # attribute (gate:tracker-k2; bench:evidence-suites + bench:tokenizer-suites). run-build writes the
  # gate's own log under <dir>/.copilot-tmp/build-logs; read the newest one and name the members that
  # reported `fail`, so the journal answers "why" without a dig.
  $script:GateFailedMembers = @()
  $script:GateLog = $null
  if ($script:GateExit -ne 0) {
    try {
      $ld = Join-Path $dir '.copilot-tmp\build-logs'
      $last = @(Get-ChildItem -LiteralPath $ld -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
      if ($last) {
        $script:GateLog = $last[0].FullName
        $txt = Get-Content -LiteralPath $last[0].FullName -Raw -ErrorAction SilentlyContinue
        if ($txt) { $script:GateFailedMembers = @([regex]::Matches($txt, 'gate-run:\s+[\d.]+s\s+(\S+)\s+fail\b') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique) }
      }
    } catch {}
  }
}
# WHAT a non-zero pre-gate exit MEANS (2026-11-30). Until now ANY non-zero exit was read as "the topic is
# red": the branch was quarantined for `landQuarantineHours` and the land never queued, so a topic the gate
# never judged paid six hours and a fresh lease. Two narrower mitigations already existed (an exit 64 in
# <=5 s is retried once, forced local; a caller slot carrying foreign untracked paths hands the verdict to
# the clean land slot), but the classification itself was still "exit != 0". Measured over 7 days: 204
# `land-topic-quarantined` events, and 1007 of 1062 `cloud-fail` journal rows with an EMPTY reason - the
# operator could not tell the two cases apart either. The discriminator that survives every wrapper in the
# chain is the gate's OWN member list: a gate that RAN and judged a tree reports `gate-run: <n>s <member>
# fail` lines, and never does when the runner died first (a Linux pool answering 64 to a Windows-only
# wrapper, a queue timeout, a VM that rebooted, an install that never happened). Members therefore WIN over
# the exit code; the code and the log are only consulted when no member was named. Pure, so a test can
# drive the real text instead of a re-implementation.
function Get-GateFailureKind([int]$ExitCode, [int]$DurSec, [string[]]$FailedMembers, [string]$LogText) {
  $members = @($FailedMembers | Where-Object { $_ })
  if ($members.Count) {
    return @{ kind = 'red'; why = "$($members.Count) gate member(s) reported fail: $(@($members | Select-Object -First 4) -join ', ')" }
  }
  # Runners and queues, not content: each of these is a verdict about the MACHINERY. 64 is the documented
  # one (a PowerShell-only gate wrapper shipped to a Linux pool executed nothing and answered in 0.1 s), and
  # it is classified here at ANY duration - the old rule only excused it when it arrived in <=5 s.
  $infraCodes = @{}
  $infraCodes[2] = 'the gate could not start (usage or refusal)'
  $infraCodes[3] = 'the gate never got its turn (timed out in the queue)'
  $infraCodes[7] = 'no slot was free for the gate'
  $infraCodes[64] = 'the runner could not execute the gate at all'
  # 65 (lane spec v2, 2026-12-19): the runner refused a checkout that was not the submitted sha/delta/tree,
  # or the client rejected a result.json that was not this submission's - the gate never judged this tree.
  $infraCodes[65] = 'the lane could not attest the submitted work (refused checkout or a stale result)'
  # 66 (F1/F3, 2026-12-25): the cloud run's EVIDENCE is incomplete - result.json reported an exit but the log never got
  # the runner's own `[devcloud] exit` trailer (an unserialized final upload was overtaken: run 20261225-101415-437f97,
  # cut inside build-perf). Nothing proved a verdict, so it is the machinery: re-run, never quarantine.
  $infraCodes[66] = 'the cloud run''s evidence is incomplete (the runner''s final log upload did not land) - re-run'
  $infraCodes[124] = 'the gate exceeded its deadline'
  $infraCodes[137] = 'the gate was killed'
  # `git diff --check` answers 2 FOR the whitespace errors it lists, so that list is a content verdict
  # (measured 2026-12-20, codai ws6-tracker-mm42: two `trailing whitespace` rows read as "could not start").
  if ($ExitCode -eq 2 -and $LogText -and $LogText -match '(?m)^\S[^\r\n:]*:\d+: (trailing whitespace|space before tab in indent|indent with spaces|new blank line at EOF|leftover conflict marker)\.?\s*$') {
    return @{ kind = 'red'; why = 'git diff --check listed whitespace errors (its exit 2 is a content verdict)' }
  }
  if ($infraCodes.ContainsKey($ExitCode)) { return @{ kind = 'infra'; why = "exit $ExitCode - $($infraCodes[$ExitCode])" } }
  # MEASURED 2026-12-16: the platform gate RAN, executed its members and reported a real failure -
  # `gate-run: FAILED` / `✗ gate:land: FAILED in the platform gate` - and the verdict still came back
  # `kind: infra` ("the runner could not start the command"), because a 1 MB gate log mentions the phrase
  # "no such file or directory" somewhere inside the output of the members themselves. That is the
  # expensive direction the note below warns about: an infra verdict tells the agent its TOPIC is fine and
  # the machine is at fault, so it re-lands instead of fixing the red member. A positive marker that the
  # gate itself produced a content verdict therefore WINS over any coincidental substring: the machinery
  # demonstrably worked, so whatever failed is content. Kept narrow (the platform runner's own lines).
  # 2026-12-20: the marker names WHICHEVER stage failed (`gate:land: FAILED in the build-perf artifact sizes`).
  if ($LogText -and ($LogText -match '(?m)^gate-run:\s*FAILED\s*$' -or $LogText -match '(?i)FAILED in the platform gate' -or $LogText -match '\bgate:[\w-]+: FAILED in \S' -or $LogText -match '(?m)^CLOUD-LAND-GATE: FAILED \(remote exit 1\)')) {
    return @{ kind = 'red'; why = 'the platform gate ran and reported FAILED (a member is red; no member name was parsed)' }
  }
  # The agentq land gate is run-all.ps1 itself, and its summary names the red suites (`FAILED: a, b` after
  # `TOTAL sec=.. suites=.. failed=N`). That is a content verdict as much as the platform marker above.
  # MEASURED 2026-12-19: two red suites (session key, shared janitor) were read as infra because a healthy
  # suite printed "timed out" in the 21-min log, so the land re-ran the whole gate in the queue on the same
  # tree and held agentq's land queue for it.
  $raFailed = [regex]::Match("$LogText", '(?m)^FAILED:\s*(\S.*?)\s*$')
  if ($raFailed.Success -and "$LogText" -match '(?m)^TOTAL sec=\d+ suites=\d+ failed=[1-9]') {
    return @{ kind = 'red'; why = "run-all reported failed suite(s): $($raFailed.Groups[1].Value)" }
  }
  # No member was named: a signature in the log can still tell the two apart (an exit 1 whose gate log says
  # "Cannot find module" is not the topic's defect). The patterns are deliberately SPECIFIC: a bare `ENOENT`
  # or a `timeout`-looking word appears in too many healthy logs, and a pattern that over-matches turns a
  # real content failure into an "infra" verdict - the expensive direction.
  $sigs = @(
    @{ re = '(?i)cannot find module|ERR_MODULE_NOT_FOUND|MODULE_NOT_FOUND'; why = 'a required file or module is missing (an install that did not happen)' }
    @{ re = '(?i)is not recognized as a name of a cmdlet|is not recognized as an internal|command not found'; why = 'the runner could not execute the command (wrong platform or missing host)' }
    @{ re = '(?i)\btimed out\b|\bSTALLED\b'; why = 'the gate or its queue timed out' }
    # NARROWED 2026-12-16: the bare phrase `no such file or directory` matched ANY member's output (a gate
    # that legitimately probes a missing file, a checker naming the path it wants), so it reclassified real
    # content failures as infra - measured on the codai platform gate. Only the SHELL-level forms mean "the
    # runner could not start the command", and each is anchored to the interpreter/exec failure itself.
    @{ re = '(?i): bad interpreter\b|"/usr/bin/env:" .*no such file or directory|(?m)^[^\r\n]{0,200}:\s*not found\s*$|cannot execute binary file|Exec format error'; why = 'the runner could not start the command' }
    @{ re = '(?i)out of memory|cannot allocate memory|\bOOM\b'; why = 'the runner ran out of memory' }
    @{ re = '(?i)authentication failed|could not read from remote|not on the remote|non-fast-forward'; why = 'a git network step failed' }
  )
  foreach ($s in $sigs) { if ($LogText -and $LogText -match $s.re) { return @{ kind = 'infra'; why = "an infrastructure signature in the log: $($s.why)" } } }
  # Everything else stays 'red' - DELIBERATELY, and the duration is NOT consulted: a plain `exit 1` is the
  # documented "the topic is red" signal every fixture and every real gate relies on (the pre-gate suite
  # pins exit 6 + a quarantined branch on it), and a fast exit is not proof of a machine fault - the fake
  # gate fails in ~1 s with a real content verdict. Reclassifying only the enumerated codes and the specific
  # log signatures above is what makes this change safe: it can never turn a content failure into an infra
  # one. `$DurSec` is kept in the signature so a caller can journal it, not to decide.
  return @{ kind = 'red'; why = "exit $ExitCode after ${DurSec}s with no member named; read the gate log" }
}
# Placement for a GATE wrapper (2026-11-26). `auto` lets Resolve-Placement escalate to a cloud workspace
# when `build:machine` is saturated - right for a command the pool can run, fatal for the gate wrappers
# that are actually declared. Every `landGate.<repo>` entry is `pwsh -NoProfile -File <script>`, and
# run-build ships THAT STRING to the workspace, so the pool is asked to run `pwsh -NoProfile -File
# C:\Users\...\run-build.ps1`: a Linux pool answers 64 in 0.1 s having executed nothing. agentq reads the
# 64 as a pre-gate failure, fails the land BEFORE the queue and QUARANTINES the topic, so no later batch
# absorbs it either - the lane looks held and the exit code describes the runner, not the gate. Measured
# 2026-11-26: `cloud:codai` `{"exit":64,"event":"cloud-fail","phases":{"sync":0.4,"install":0,"run":0.1},
# "host":"ws-codai"}` for the codai land pre-gate, `reason: auto: build:machine full (3 held)`, then
# `land-topic-quarantined` on every subsequent land of that branch. A PowerShell host command is
# Windows-only, so it stays local; its real work still runs on the pool because the wrapper submits it
# there itself (run-build.ps1 carries no platform knowledge of the workspace, so the rule lives here).
function Get-GateRunWhere([string]$GateCommand) {
  $first = @("$GateCommand".Trim() -split '\s+' | Where-Object { $_ })[0]
  if (-not $first) { return 'auto' }
  # The LEAF of a possibly absolute or extension-qualified token, so the rule survives the forms a
  # gate is actually written in: 'pwsh', 'pwsh.exe', 'C:\Program Files\PowerShell\7\pwsh.exe'.
  # Matching the bare token only let a fully-qualified pwsh - and every other Windows-only command -
  # escalate to the pool and die with exit 64 before the queue, which is the defect the bare name fixed.
  $leaf = ($first -replace '(?i)\.(exe|cmd|bat|ps1)$', '').ToLowerInvariant()
  # @() is load-bearing: without it a single-segment result stays a scalar String and [-1] indexes its
  # last CHARACTER ('pwsh' -> 'h'), so the pwsh rule silently stopped matching. Measured 2026-11-26.
  $leaf = @($leaf -split '[\\/]' | Where-Object { $_ })[-1]
  # `cmd` is in this list for the same reason as a PowerShell host: `cmd /c ...` is a Windows-only
  # interpreter and the pool answers 64 for it identically. A fully-qualified `C:\...\cmd.exe` is already
  # caught by the drive-letter rule below, but the BARE token is not.
  if (@('pwsh', 'powershell', 'powershell_ise', 'cmd') -contains $leaf) { return 'local' }
  # A Windows executable path (drive letter or UNC) cannot exist on a Linux workspace at all.
  if ($first -match '^[A-Za-z]:[\\/]' -or $first -match '^\\\\') { return 'local' }
  'auto'
}
# Whether the pre-gate may take a scratch slot when `agentq land` is started from the shared clone.
# Config: `landPregateFromMain` = true (default) or a map per repo name. The cost of the change is that a
# land from the shared clone now occupies one of the `scratchSlots` for as long as the gate runs.
function Get-LandPregateFromMain([string]$repoName) {
  $c = Get-Config
  if (-not $c.ContainsKey('landPregateFromMain')) { return $true }
  $v = $c['landPregateFromMain']
  if ($v -is [Collections.IDictionary]) { if ($v.Contains($repoName)) { return [bool]$v[$repoName] }; return $true }
  [bool]$v
}
# May the pre-gate run in a slot whose dependency install is known to be unfinished? Only "unknown" passes.
# `Prepare-Slot` writes <AGENTQ_HOME>/prep/<repo--slot>.json when it ran; no file means either it was
# skipped (AGENTQ_NO_PREP=1, or the repo has no lockfile) or the slot was built by hand - in both cases the
# gate is the honest answer, and refusing to run it would silently restore the queue-side gate. A file that
# says `ready:false` means the install FAILED: gating that tree would fail for a reason that is not the
# topic's, which is worse than skipping.
function Test-SlotPrepReady([string]$repoName, [string]$slot) {
  $f = Join-Path (Join-Path $Root 'prep') ((Safe "$repoName--$slot") + '.json')
  if (-not [IO.File]::Exists($f)) { return $true }
  try { return [bool](P (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable) 'ready' $false) } catch { return $true }
}
# The pre-gate needs a tree of its OWN - it checks the rebased result out and runs the gate there, and the
# caller's tree must not be moved. Until 2026-11-22 that meant `agentq land` had to be started INSIDE a
# leased task slot, so a land from the shared clone skipped the pre-gate and spent a whole gate in the land
# queue to discover a red tree (that is how the land-gate slice found the broken install map: the defect was
# on main, and only the in-slot land could see it before queueing). A land from the shared clone now TAKES a
# scratch slot for the duration of the gate and gives it back (Release-PregateSlot).
# The lease runs as a CHILD process on purpose: New-Lease EXITS the process on every refusal path (exit 3
# frozen/at capacity, exit 7 bound), so an in-process call would end the land instead of only skipping the
# pre-gate. Returns the lease (path / slot / leaseId), or $null with the reason in $script:PregateScratchWhy.
function Get-PregateScratchSlot($repo, [string]$onto) {
  $script:PregateScratchWhy = ''
  $aq = Join-Path $PSScriptRoot 'agentq.ps1'
  $c = Get-Config
  # `-MaxMin 0` gives up at once (a deadline a moment in the past); a land should not sit and wait long.
  $waitMin = if ($c.ContainsKey('landPregateScratchWaitMin')) { [math]::Max(0, [int]$c['landPregateScratchWaitMin']) } else { 1 }
  # PREFER the pre-gate's OWN family, then FALL BACK to the shared scratch pool (2026-11-30). The own family
  # is what removes the two refusals measured as the top cause of `land-pregate-skipped` (191 of 349 in 7
  # days: 119x lease exit 7 "no scratch slot was free", 39x exit 3 "my session is at its slot share"), and a
  # skipped pre-gate runs the whole 5-40 min gate inside the cap-1 land lock. The fallback is deliberate: a
  # repo that sets `pregateSlots: 0` (or a machine that never had the family) behaves EXACTLY as before, so
  # this is additive - and if every pre-gate slot is busy, the old scratch path is still tried before giving
  # up, which is strictly more attempts than before, never fewer.
  $roles = @()
  if ((Get-PregateSlotCount $repo.Name) -gt 0) { $roles += 'pregate' }
  $roles += 'scratch'
  $out = @(); $code = 1
  # 2026-12-15: the pre-gate slot is a SYSTEM requirement, not a fan-out, so it is admitted with the
  # fair-share override. A refusal here is the most expensive one in the whole bus: the land then runs the
  # 5-40 min gate INSIDE the cap-1 land lock, so every OTHER land waits for it (measured: 39 of 349
  # `land-pregate-skipped` in 7 days were lease exit 3 "my session is at its slot share", each adding a full
  # gate to the queue). The excess is bounded - at most one pre-gate slot per repo, released in the land's
  # `finally` - and the override is journaled (`fair-share-override`) exactly like the suite's inner land.
  $prevNoFair = $env:AGENTQ_NO_FAIRSHARE
  $env:AGENTQ_NO_FAIRSHARE = '1'
  try {
    foreach ($rl in $roles) {
      $out = @(& pwsh -NoProfile -File $aq lease -Role $rl -Json -Wait -MaxMin $waitMin -Ref "origin/$onto" -Purpose "land pre-gate for $Branch (held for the gate only)" 2>&1 | ForEach-Object { "$_" })
      $code = [int]$LASTEXITCODE
      if (-not $code) { break }
    }
  } finally {
    if ($prevNoFair) { $env:AGENTQ_NO_FAIRSHARE = $prevNoFair } else { Remove-Item Env:\AGENTQ_NO_FAIRSHARE -ErrorAction SilentlyContinue }
  }
  if ($code) {
    $why = @($out | Where-Object { $_ -match 'agentq:' } | Select-Object -First 1)
    $txt = if ($why) { ": " + "$why".Trim() } else { '' }
    $script:PregateScratchWhy = "no scratch slot was free for the pre-gate (lease exit $code$txt)"
    return $null
  }
  $line = @($out | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1)
  if (-not $line) { $script:PregateScratchWhy = 'the scratch lease printed no lease JSON'; return $null }
  $l = try { "$line" | ConvertFrom-Json -AsHashtable } catch { $null }
  if (-not $l -or -not (P $l 'path') -or -not (P $l 'leaseId')) { $script:PregateScratchWhy = 'the scratch lease JSON carried no path or leaseId'; return $null }
  # 2026-11-23 leak: a land killed mid-gate (timeout, Stop-Process) never reaches its `finally`, and the
  # rented lease then inherits the SESSION heartbeat, so sweep kept it forever and the pool saturated.
  # Stamp the lease with THIS land process and a deadline; Read-Leases treats it as stale the moment either
  # the land process is gone or the deadline passes (docs/ops/2026-11-23-pregate-scratch-slot-leak.md).
  try {
    $lf = Get-LeaseFile $repo.Name "$(P $l 'slot')"
    $raw = Get-Content -LiteralPath $lf -Raw | ConvertFrom-Json -AsHashtable
    if ("$(P $raw 'leaseId')" -eq "$(P $l 'leaseId')") {
      $pgMin = if ($c.ContainsKey('landPregateLeaseMin')) { [math]::Max(5, [int]$c['landPregateLeaseMin']) } else { 45 }
      $pst = Get-ProcStart $PID
      $raw['pregatePid'] = $PID; $raw['pregateProcStart'] = $(if ($pst) { Iso $pst } else { $null }); $raw['pregateUntil'] = Iso ((Now).AddMinutes($pgMin))
      Write-JsonAtomic $lf $raw
    }
  } catch { [Console]::Error.WriteLine("land: WARNING could not stamp the pre-gate lease: $($_.Exception.Message)") }
  # A) 2026-11-23: the rented scratch slot was NOBODY's to clean. `Release-PregateSlot` handed it back
  # still dirty, the next land rented the SAME poisoned slot, hit the generic `Test-GitClean` skip below,
  # and pushed the whole gate back into the cap-1 land mutex - measured: 21 of the `land-pregate-skipped`
  # lines in one day said "the slot has uncommitted or untracked files". This is the slot JUST RENTED for
  # the gate, never the caller's tree and never a slot this session already holds, so resetting it is safe
  # by construction: re-initialise it to origin/<onto> (the ref it was leased at) with the repo's own
  # idiom. If it is STILL dirty after that, the tree cannot be trusted for a gate, so give it back and
  # skip with a reason that names the slot instead of the generic one. A clean slot is left untouched.
  $sp0 = "$(P $l 'path')"
  if (-not (Test-GitClean $sp0)) {
    $resetErr = ''
    try { Initialize-Slot (Get-MainTop $repo) $sp0 "origin/$onto" '' $false }
    catch { $resetErr = "$($_.Exception.Message)" }
    $dirty0 = @(& git --no-optional-locks -C $sp0 status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ })
    Write-Journal @{ event = 'land-pregate-slot-reset'; resource = "land:$($repo.Name)"; branch = $Branch; slot = "$(P $l 'slot')"; repo = $repo.Name; reason = $(if ($resetErr) { "reset to origin/$onto threw: $resetErr" } elseif ($dirty0.Count) { "reset to origin/$onto left $($dirty0.Count) dirty path(s)" } else { 'rented scratch slot was dirty when leased; reset to origin/$onto before the gate' }) }
    if ($resetErr -or $dirty0.Count) {
      [void](Release-PregateSlot @{ path = $sp0; slot = (P $l 'slot'); leaseId = (P $l 'leaseId') } $repo.Name 'rented scratch slot is still dirty after a reset')
      $script:PregateScratchWhy = "the rented scratch slot $sp0 is still dirty after a reset to origin/$onto$(if ($resetErr) { " ($resetErr)" } else { " ($($dirty0.Count) path(s))" }), so the gate would judge files that are not the topic's"
      return $null
    }
  }
  if (-not (Test-SlotPrepReady $repo.Name (Split-Path "$(P $l 'path')" -Leaf))) {
    [void](Release-PregateSlot @{ path = (P $l 'path'); slot = (P $l 'slot'); leaseId = (P $l 'leaseId') } $repo.Name "prep not ready for $Branch")
    $script:PregateScratchWhy = 'the scratch slot it got has a failed install (prep not ready), so the gate would fail for a reason that is not the topic''s'
    return $null
  }
  $l
}
# Gives back the slot the pre-gate took. Always a CHILD process: Invoke-Unlease exits the process on its
# refusal paths (exit 2 a foreign lease, exit 3 the live-chat guard) and an in-process call would end the
# land instead of only losing the slot. Never throws: the land must not fail because a slot was not freed.
function Release-PregateSlot($lease = $null, [string]$repoName = '', [string]$why = '') {
  if (-not $lease) { $lease = $script:PregateOwnedSlot }
  $script:PregateOwnedSlot = $null
  if (-not $lease) { return }
  $sp = "$(P $lease 'path')"
  $uo = @(& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'agentq.ps1') unlease -Repo $sp -LeaseId "$(P $lease 'leaseId')" 2>&1 | ForEach-Object { "$_" })
  $exit = [int]$LASTEXITCODE
  if ($exit) { [Console]::Error.WriteLine("land: WARNING could not release the scratch slot $sp (lease $(P $lease 'leaseId'), exit $exit): $($uo -join ' ')") }
  Write-Journal @{ event = 'land-pregate-slot-released'; resource = "land:$repoName"; branch = $Branch; slot = "$(P $lease 'slot')"; leaseId = "$(P $lease 'leaseId')"; path = $sp; exit = $exit; reason = $why; repo = $repoName }
}
# Result in $script:PregateResult: ok | failed | skipped. Uses $Gate, $Onto, $Branch from Invoke-Land.
function Invoke-LandPregate($repo, [string]$main, [string]$topicRef) {
  $script:PregateResult = 'skipped'
  $script:PregateOwnedSlot = $null
  # Foreign untracked paths present in the tree the gate ran in (set only by the last-resort fallback in
  # the dirty-slot block below). Non-empty means the verdict is UNTRUSTED: a failure must not quarantine
  # the topic and must not fail the land, because the clean land slot can give the honest answer.
  $script:PregateUntracked = @()
  $res = "land:$($repo.Name)"
  if (-not (Get-LandPregateOn $repo.Name)) { return }
  $skip = {
    param([string]$why)
    Write-Journal @{ event = 'land-pregate-skipped'; resource = $res; branch = $Branch; reason = $why; repo = $repo.Name }
    Write-Output "land: pre-gate skipped ($why); the gate runs in the queue as before"
  }
  $cwdN = Norm-Dir (Get-Location).Path
  # ANY leased slot the caller is standing in is a valid pre-gate tree: what the gate needs is a clean tree
  # with a current dependency install, and `Prepare-Slot` installs for `task`, `pinned` AND `scratch`. The
  # filter used to be task/pinned only, so a land started from a scratch slot was treated as a land "from
  # the shared clone", then could not take a SECOND scratch slot (all of them were leased), and skipped the
  # pre-gate entirely - the ~10 min gate then ran INSIDE the cap-1 land mutex. Measured 2026-11-23: 6 of the
  # last ~10 lands skipped with "no scratch slot was free", and the queue holder (landing from scratch-3)
  # spent 49 of its 99 min running gates under the mutex. `land` stays excluded (agentq manages that slot's
  # HEAD while a land is in flight) and so does `release` (deploy-clean owns it for the length of a deploy).
  $slot = Read-Leases $repo.Name | Where-Object { $_.role -in 'task', 'pinned', 'scratch' -and -not $_.stale -and $cwdN.StartsWith((Norm-Dir "$(P $_ 'path')")) } | Select-Object -First 1
  if ($slot) { Write-Output "land: pre-gate in the slot the caller stands in ($($repo.Name)/$(P $slot 'slot'), role $(P $slot 'role'))" }
  # A land is usually started from the SHARED CLONE ROOT, not from inside the slot the same chat already
  # holds - so the containment test above missed the one tree that was ready, and the land fell through to
  # renting a fourth slot that did not exist. Measured 2026-11-23: three scratches permanently leased, so
  # every land from the clone root skipped the pre-gate and ran the ~21 min gate INSIDE the cap-1 mutex.
  # Prefer a slot this SESSION holds (any role a `Prepare-Slot` installs, excluding `land`/`release`), and
  # only among the CLEAN ones: a dirty slot would have been skipped a few lines below anyway.
  # This IS the "from the shared clone" path, so `landPregateFromMain` gates it exactly as it gates the
  # scratch rental below: a repo with the flag off must not pre-gate from outside its own slot at all.
  if (-not $slot -and (Get-LandPregateFromMain $repo.Name)) {
    $mine = @(Read-Leases $repo.Name | Where-Object { $_.role -in 'task', 'pinned', 'scratch' -and -not $_.stale -and (Test-LeaseOurs $_) })
    $slot = @($mine | Where-Object { Test-GitClean (Norm-Dir "$(P $_ 'path')") }) | Select-Object -First 1
    if ($slot) { Write-Output "land: pre-gate in the slot this session already holds ($($repo.Name)/$(P $slot 'slot'), role $(P $slot 'role')) - the gate does not need the queue" }
  }
  if (-not $slot) {
    if (-not (Get-LandPregateFromMain $repo.Name)) { & $skip 'not run from a leased task slot'; return }
    $slot = Get-PregateScratchSlot $repo $Onto
    if (-not $slot) { & $skip "not run from a leased task slot, and $($script:PregateScratchWhy)"; return }
    $script:PregateOwnedSlot = $slot
    Write-Output "land: pre-gate from the shared clone - took $($repo.Name)/$(P $slot 'slot') for the gate, released when it is done"
  }
  $sp = "$(P $slot 'path')"
  # 2026-11-25: resolve the topic the way the LAND does. `Invoke-Land` refreshes EVERY ref immediately before
  # it resolves the topic (`& git -C $main fetch -q origin`, ~L2762). This pre-gate fetched only
  # `origin/$Onto`, so on any path that does NOT lease a slot it resolved the topic from whatever this clone
  # had fetched last - and `Invoke-Lease` does its own full fetch (~L1085), which is why the RENTED-scratch
  # path was always current and hid the defect. Round 7 landed from a slot the session already held:
  # `Resolve-LandRef` answered with a remote-tracking topic ref 1737 commits behind origin/main, the gate
  # judged THAT tree, `gate:knip` (a ratchet against the baselines IN the tree) failed on it, and the
  # diagnosis chased a defect the slice did not have - while the same slice passed in the land slot, which
  # had fetched everything and merged the real tip. A pre-gate verdict about a tree the land will not merge
  # is worse than no pre-gate, so mirror the land: refresh every ref before resolving the topic.
  Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin') | Out-Null
  $topicSha = "$(& git -C $main rev-parse --verify -q "$topicRef^{commit}" 2>$null)".Trim()
  if (-not $topicSha) { & $skip 'the topic does not resolve to a commit'; return }
  # 2026-11-23: a dirty tree was the TOP cause of the gate running INSIDE the cap-1 land mutex - measured
  # 171 of the `land-pregate-skipped` lines in 48 h said exactly this (138 codai + 33 brivio), and every
  # one of them pushed a 5-40 min gate (p90; 3 h max) under the mutex and made the whole queue wait. The
  # tree we picked was the one the CALLER (or its session) holds, dirty because the agent is still working
  # in it. A dirty tree only disqualifies the GATE, not the pre-gate: rent the resettable scratch slot
  # instead (Get-PregateScratchSlot re-initialises it to origin/<onto>, so it never judges foreign files)
  # and skip only when no scratch can be had either. A rented scratch is reset above and never reaches here.
  if (-not (Test-GitClean $sp)) {
    if (-not $script:PregateOwnedSlot -and (Get-LandPregateFromMain $repo.Name)) {
      $alt = Get-PregateScratchSlot $repo $Onto
      if ($alt) {
        $slot = $alt; $script:PregateOwnedSlot = $alt; $sp = "$(P $slot 'path')"
        Write-Output "land: pre-gate in a rented scratch slot ($($repo.Name)/$(P $slot 'slot')) - the slot the caller stands in has uncommitted files; released when the gate is done"
      }
    }
    # Last resort (2026-11-24): no scratch slot was free and this is the slot the CALLER STANDS IN - its
    # own tree, owned by the agent that is landing. A TRACKED modification still disqualifies the gate (it
    # would judge files that are not the topic's, and `git checkout --detach` could carry or refuse them);
    # the caller's own non-ignored UNTRACKED files do not: checkout never removes them, the branch is
    # restored by the finally below, and the agent that runs this land already runs its own gate in this
    # very tree. The verdict is marked UNTRUSTED, so a failure here is neither quarantined nor fatal - the
    # clean land slot gives the honest answer in the queue. Measured 2026-11-24: of ~198
    # `land-pregate-skipped` lines in 48 h, 164 were "no pre-gate tree obtainable" (136 of them printed
    # "the slot has uncommitted or untracked files" AFTER the rental had already failed, hiding it), and
    # each one ran the whole 5-40 min repo gate (p90 ~30 min) INSIDE the cap-1 land mutex.
    if (-not $script:PregateUntracked.Count -and (Test-GitCleanTracked $sp)) {
      $standHere = @(Read-Leases $repo.Name | Where-Object { -not $_.stale -and (Test-LeaseOurs $_) -and $cwdN.StartsWith((Norm-Dir "$(P $_ 'path')")) })
      if ($standHere.Count) {
        $script:PregateUntracked = @(Get-UntrackedPaths $sp)
        if ($script:PregateUntracked.Count) {
          Write-Output "land: pre-gate in the caller's own slot ($($repo.Name)/$(P $slot 'slot')) - no scratch slot was free and it carries only untracked files ($($script:PregateUntracked.Count)); the verdict is untrusted, so a failure here is not quarantined and the queue decides"
          Write-Journal @{ event = 'land-pregate-foreign-untracked'; resource = $res; branch = $Branch; slot = "$(P $slot 'slot')"; paths = @($script:PregateUntracked | Select-Object -First 40); untracked = $script:PregateUntracked.Count; scratch = "$($script:PregateScratchWhy)"; repo = $repo.Name }
        }
      }
    }
    if (-not $script:PregateUntracked.Count -and -not (Test-GitClean $sp)) {
      $whyDirty = 'the slot has uncommitted or untracked files'
      if ($script:PregateScratchWhy) { $whyDirty = "$whyDirty; $($script:PregateScratchWhy)" }
      & $skip $whyDirty
      return
    }
  }
  $c = Get-Config
  $rounds = if ($c.ContainsKey('landPregateRounds')) { [math]::Max(1, [int]$c['landPregateRounds']) } else { 2 }
  for ($round = 1; $round -le $rounds; $round++) {
    Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', $Onto) | Out-Null
    $tip = "$(& git -C $main rev-parse "origin/$Onto" 2>$null)".Trim()
    $mt = @(& git -C $main merge-tree --write-tree --no-messages "origin/$Onto" $topicSha 2>$null | ForEach-Object { "$_" })
    if ($LASTEXITCODE -or -not $mt.Count) { & $skip 'the merge onto the tip needs the land resolver'; return }
    $tree = $mt[0].Trim()
    if ($tree -eq "$(& git -C $main rev-parse "$tip^{tree}" 2>$null)".Trim()) { $script:PregateResult = 'ok'; return }   # nothing to land
    $green = Test-GreenTree $repo.Name $tree $Gate
    if ($green) {
      Write-Journal @{ event = 'land-pregate-ok'; resource = $res; branch = $Branch; tree = $tree; durSec = 0; cached = $true; reason = "tree $(Short $tree 12) already passed this gate at $($green['at'])"; verified = $(if ("$($green['verified'])") { "$($green['verified'])" } else { "$($green['where'])" }); repo = $repo.Name }
      Write-Output "land: pre-gate not needed - tree $(Short $tree 12) already passed '$Gate' ($($green['where']), $($green['at']))"
      $script:PregateResult = 'ok'; return
    }
    $head = "$(& git -C $sp rev-parse HEAD 2>$null)".Trim()
    $headTree = "$(& git -C $sp rev-parse 'HEAD^{tree}' 2>$null)".Trim()
    $branchNow = "$(& git -C $sp symbolic-ref -q --short HEAD 2>$null)".Trim()
    $moved = $false
    if ($headTree -ne $tree) {
      $locks = @(& git -C $sp diff --name-only $headTree $tree 2>$null | Where-Object { $_ -match '(^|/)(pnpm-lock\.yaml|package-lock\.json|yarn\.lock|bun\.lockb?|Cargo\.lock|uv\.lock|poetry\.lock|gradle\.lockfile)$' })
      if ($locks.Count) { & $skip "a lockfile differs between the slot and the rebased result ($($locks -join ', ')): rebase the slot on origin/$Onto and install to get the pre-gate"; return }
      $m = "$(& git -C $sp -c user.name=agentq -c user.email=agentq@localhost commit-tree $tree -p $tip -p $topicSha -m "agentq pre-gate: $Branch onto $Onto (local only)" 2>$null)".Trim()
      if ($LASTEXITCODE -or -not $m) { & $skip 'could not build the rebased result'; return }
      & git -C $sp checkout -q --detach $m 2>$null
      if ($LASTEXITCODE) { & $skip 'could not check out the rebased result in the slot'; return }
      $moved = $true
    }
    Write-Output "land: pre-gate round $round - '$Gate' on $Branch rebased onto origin/$Onto @ $(Short $tip) (tree $tree) in $sp, before the land ticket. Leave that slot alone until the pre-gate ends: a checkout or commit in it voids the verdict"
    $script:GateExit = 1; $script:GateSec = 0
    # Ask the cloud client to ALSO write the gate's own ledger row into the tree the caller stands in
    # (2026-12-03). The land publishes exactly the tree the gate judged, so that row cannot be part of
    # this land and would otherwise strand in the rented slot. Only a WORKTREE (`.git` is a FILE) is
    # eligible: writing an uncommitted file into the SHARED CLONE is what git-autosync reclaims, and the
    # whole point is that the agent can fold the row in with a docs-only commit from its own slot.
    $also = ''
    if ($cwdN -and (Test-Path -LiteralPath (Join-Path $cwdN '.git') -PathType Leaf) -and (Norm-Dir $cwdN) -ne (Norm-Dir $sp)) { $also = $cwdN }
    $prevAlso = $env:AGENTQ_JOURNAL_ALSO
    if ($also) { $env:AGENTQ_JOURNAL_ALSO = $also }
    $gateEv = $null
    try {
      $mark0 = Get-SlotHeadMark $sp
      Invoke-GateRun $sp "land pregate $Branch" $repo.Name $tree
      # A gate that EXPLODED in under 5 s never judged the tree: 2026-11-26 four DIFFERENT topics were
      # quarantined in one morning by `exit 64` in 0.1 s (a PowerShell wrapper handed to a Linux pool).
      # The exit code describes the RUNNER, not the content, so it must not quarantine the topic nor fail
      # the land: retry ONCE, forced local, and judge only the second verdict. Pre-setting AGENTQ_WHERE is
      # what forces it - Invoke-GateRun only fills that variable when the caller left it empty.
      # P1 (2026-12-25): the retry runs HERE, before the slot is put back. Run after the restore it judged the
      # caller's own branch, and its PASS was credited to the merge tree the land pushes.
      if ($script:GateExit -eq 64 -and $script:GateSec -le 5) {
        Write-Journal @{ event = 'land-pregate-infra-64'; resource = $res; exit = $script:GateExit; branch = $Branch; tree = $tree; durSec = $script:GateSec; reason = "the gate died with 64 in $($script:GateSec)s (a runner/platform failure - nothing of the gate executed); retried once forced local; the topic is not quarantined on this verdict"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: the pre-gate answered 64 in $($script:GateSec)s - that is the runner, not the tree, so the topic is NOT quarantined on it. Retrying once with the wrapper forced LOCAL.")
        $prevWhere64 = $env:AGENTQ_WHERE
        $env:AGENTQ_WHERE = 'local'
        try { Invoke-GateRun $sp "land pregate $Branch (retry after exit 64)" $repo.Name $tree }
        finally { if ($prevWhere64) { $env:AGENTQ_WHERE = $prevWhere64 } else { Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue } }
      }
      $gateEv = Test-GateEvidence -Tree $tree -Jobs $script:GateAttest -Pre $mark0 -Post (Get-SlotHeadMark $sp) -ExactPaths (Get-LandExactPaths $repo.Name $main $tip $tree)
    }
    finally {
      if ($also) { if ($prevAlso) { $env:AGENTQ_JOURNAL_ALSO = $prevAlso } else { Remove-Item Env:AGENTQ_JOURNAL_ALSO -ErrorAction SilentlyContinue } }
      $nowHead = if ($moved) { "$(& git -C $sp rev-parse HEAD 2>$null)".Trim() } else { '' }
      if ($moved -and $nowHead -ne $m) {
        # P1: the slot is not on the pre-gate commit any more - its lander checked out or committed in it while the
        # gate ran. Putting it back would move it again under whoever moved it (15:36:52Z codai/task-5 was switched
        # back to waitlist-leave-link under b0b362b5), so it stays where it is; the caller's branch was never touched.
        Write-Journal @{ event = 'land-pregate-slot-moved'; resource = $res; branch = $Branch; slot = "$(P $slot 'slot')"; head = $nowHead; expected = $m; restore = $(if ($branchNow) { $branchNow } else { $head }); reason = 'the slot was moved while its pre-gate ran; it is left where it was put, not checked out again'; repo = $repo.Name }
        [Console]::Error.WriteLine("land: $sp was moved while its pre-gate ran (HEAD $(Short $nowHead 12), not the pre-gate commit $(Short $m 12)) - it is left where it is, and $(if ($branchNow) { "branch $branchNow" } else { "commit $(Short $head 12)" }) is untouched.")
      } elseif ($moved) {
        if ($branchNow) { & git -C $sp checkout -q $branchNow 2>$null } else { & git -C $sp checkout -q --detach $head 2>$null }
        if ($LASTEXITCODE -or "$(& git -C $sp rev-parse HEAD 2>$null)".Trim() -ne $head) {
          # The usual cause is the gate's OWN ledger row (2026-12-03). The cloud runner appends one row to
          # the repo's run journal after the run; that file is tracked, so the checkout above refuses to
          # discard the modification. A bare "could not put the slot back" reads as a broken slot, and the
          # row is the one artefact of the gate nobody can reproduce afterwards - so name the file, say why
          # it cannot ride into THIS land, and journal it under its own event.
          # Why it cannot ride: the land publishes exactly the tree the gate judged (that is what makes
          # Set-GreenTree sound). Adding the row changes that tree, and the gate would then have to judge
          # the row-bearing tree - whose own run appends one more row. The ledger is therefore always
          # exactly one gate row behind, by construction, and the fix is to fold the row into a later
          # docs-only commit, not to publish an ungated tree.
          $jRow = ''
          foreach ($jc in @((Join-Path $sp 'docs/RUNS.md'), (Join-Path $sp 'RUNS.md'))) {
            if (-not (Test-Path -LiteralPath $jc)) { continue }
            if (@(& git -C $sp status --porcelain -- $jc 2>$null | Where-Object { $_ }).Count) { $jRow = $jc; break }
          }
          if ($jRow) {
            Write-Journal @{ event = 'land-pregate-journal-row-stranded'; resource = $res; branch = $Branch; slot = "$(P $slot 'slot')"; file = $jRow; reason = 'the gate appended its own ledger row; it cannot ride into the published tree because the land publishes exactly the tree the gate judged'; repo = $repo.Name }
            [Console]::Error.WriteLine("land: the gate wrote its OWN ledger row to '$jRow' in $sp and left it uncommitted - that is also why the slot could not be put back. It cannot ride into THIS land by design: the land publishes exactly the tree the gate judged, and adding the row would change that tree. Fold it into your branch as a docs-only commit in a later land if you want it in the ledger; the journal file is the only thing that changed.")
          }
          Write-Journal @{ event = 'land-pregate-restore-failed'; resource = $res; branch = $Branch; sha = $head; reason = "slot $sp was left on the pre-gate commit"; repo = $repo.Name }
          [Console]::Error.WriteLine("land: WARNING could not put $sp back on $(if ($branchNow) { $branchNow } else { $head }). Run: git -C `"$sp`" checkout $(if ($branchNow) { $branchNow } else { "--detach $head" })")
        }
      }
    }
    # P1 (ADR 0023): the verdict - pass OR fail - is credited only when the evidence is about $tree. A PASS judged on
    # another tree must not skip a single gate, and a FAILURE judged on another tree is not the topic's to be
    # quarantined for: hand the land to the queue, where the land slot (which agentq alone writes) gates the real tree.
    if (-not $gateEv -or -not $gateEv.ok) {
      $whyU = if ($gateEv) { "$($gateEv.why)" } else { 'the gate''s evidence could not be read' }
      Write-Journal @{ event = 'land-pregate-untrusted'; resource = $res; branch = $Branch; tree = $tree; exit = $script:GateExit; durSec = $script:GateSec; attested = $(if ($gateEv) { @($gateEv.attested) } else { @() }); jobs = $(if ($gateEv) { @($gateEv.jobs) } else { @() }); moved = [bool]($gateEv -and $gateEv.moved); why = $whyU; reason = $Gate; repo = $repo.Name }
      [Console]::Error.WriteLine("land: the pre-gate's verdict (exit $($script:GateExit)) is NOT credited to tree $(Short $tree 12): $whyU. Nothing is quarantined; the gate re-runs in the queue, in the land slot, on the tree that is pushed.")
      $script:PregateResult = 'skipped'
      return
    }
    if ($script:GateExit) {
      # Classify BEFORE anything is written, quarantined or failed (Get-GateFailureKind): a gate that never
      # judged the tree must not cost the topic six hours of quarantine. The log is read only on a failure.
      $kindLog = $null
      if ($script:GateLog) { try { $kindLog = Get-Content -LiteralPath $script:GateLog -Raw -ErrorAction SilentlyContinue } catch { $kindLog = $null } }
      $gkind = Get-GateFailureKind -ExitCode $script:GateExit -DurSec $script:GateSec -FailedMembers $script:GateFailedMembers -LogText $kindLog
      Write-Journal @{ event = 'land-pregate-failed'; resource = $res; exit = $script:GateExit; branch = $Branch; tree = $tree; durSec = $script:GateSec; members = @($script:GateFailedMembers); log = $script:GateLog; reason = $Gate; kind = $gkind.kind; why = $gkind.why; repo = $repo.Name }
      if ($script:GateFailedMembers.Count) { [Console]::Error.WriteLine("land: the pre-gate failed ($($script:GateExit)) in: $($script:GateFailedMembers -join ', ') - log $(if ($script:GateLog) { $script:GateLog } else { '(not found)' })") }
      # The gate ran in the caller's own tree, which carried untracked paths that are not the topic's, so
      # the failure may not be the topic's either. Quarantining on it would block a green topic for 6 h and
      # failing the land would make the agent chase a defect it does not have: hand the verdict to the
      # clean land slot instead (it runs the same gate on the same tree without the foreign files).
      if ($script:PregateUntracked.Count) {
        Write-Journal @{ event = 'land-pregate-untrusted-fail'; resource = $res; exit = $script:GateExit; branch = $Branch; tree = $tree; durSec = $script:GateSec; paths = @($script:PregateUntracked | Select-Object -First 40); reason = "the gate failed in the caller's own slot while it carried $($script:PregateUntracked.Count) foreign untracked path(s); not quarantined - the clean land slot decides in the queue"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: the pre-gate failed ($($script:GateExit)) in a tree that carried $($script:PregateUntracked.Count) untracked path(s) that are not the topic's, so this is NOT treated as the topic's failure: nothing is quarantined, nothing pushed, and the clean land slot re-gates the same tree in the queue.")
        $script:PregateResult = 'skipped'
        return
      }
      # An INFRA failure (the gate never judged the tree: a runner that could not execute it, a queue
      # timeout, a missing install, a git-network step) is a verdict about the MACHINERY, not the topic.
      # Quarantining on it blocked green topics for six hours each time a pool mis-ran - the same class of
      # bug as the exit-64 retry above, only wider. So: do not quarantine, do not fail the land; hand the
      # verdict to the queue, where the pre-push gate re-runs the same gate on the committed tree and a real
      # content failure still stops the push.
      if ($gkind.kind -eq 'infra') {
        Write-Journal @{ event = 'land-pregate-infra'; resource = $res; exit = $script:GateExit; branch = $Branch; tree = $tree; durSec = $script:GateSec; why = $gkind.why; log = $script:GateLog; reason = $Gate; repo = $repo.Name }
        [Console]::Error.WriteLine("land: the pre-gate could not run ($($gkind.why)) - that is the runner, not the topic, so the topic is NOT quarantined: the land continues and the pre-push gate decides on the committed tree.")
        $script:PregateResult = 'skipped'
        return
      }
      # B) Quarantine the topic so no later land re-absorbs it into the cap-1 mutex batch (see the block
      # above Get-LandQuarantineFile). A fresh, passing pre-gate clears it (Invoke-Land).
      Set-LandQuarantine $repo.Name $Branch $tree "$Gate (exit $($script:GateExit))"
      Write-Journal @{ event = 'land-pregate-quarantined'; resource = $res; branch = $Branch; tree = $tree; members = @($script:GateFailedMembers); log = $script:GateLog; reason = "$Gate failed (exit $($script:GateExit))$(if ($script:GateFailedMembers.Count) { " in $($script:GateFailedMembers -join ', ')" }); the topic is quarantined so a batch will not absorb it"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: gate failed ($($script:GateExit)) for $Branch rebased onto origin/$Onto running '$Gate', BEFORE the queue - nothing queued, nothing pushed. Fix it in the slot and land again. (AGENTQ_LAND_NO_PREGATE=1 runs the gate in the queue instead.)")
      $script:PregateResult = 'failed'; return
    }
    Set-GreenTree $repo.Name $tree $Gate $script:GateSec 'pre-gate' $gateEv.how
    Write-Journal @{ event = 'land-pregate-ok'; resource = $res; branch = $Branch; tree = $tree; durSec = $script:GateSec; cached = $false; reason = $Gate; verified = $gateEv.how; attested = @($gateEv.attested); jobs = @($gateEv.jobs); repo = $repo.Name }
    $script:PregateResult = 'ok'
    Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', $Onto) | Out-Null
    if ("$(& git -C $main rev-parse "origin/$Onto" 2>$null)".Trim() -eq $tip) { return }
    if ($round -lt $rounds) { Write-Output "land: origin/$Onto moved while the pre-gate ran - checking the new tip" }
  }
}
# Commits of $ref not yet upstream: patch-id dedupe (--cherry-pick) plus `(cherry picked from commit X)`
# trailers upstream (a pick whose CHANGELOG conflict was resolved has a different patch-id).
function Get-LandPicks([string]$wt, [string]$ref) {
  $picks = @(& git -C $wt rev-list --reverse --no-merges --cherry-pick --right-only "origin/$Onto...$ref" 2>$null | Where-Object { $_ })
  $mb = "$(& git -C $wt merge-base "origin/$Onto" $ref 2>$null)".Trim()
  $range = if ($mb) { "$mb..origin/$Onto" } else { "origin/$Onto" }
  $done = @{}; foreach ($m in [regex]::Matches((@(& git -C $wt log --format=%B $range 2>$null) -join "`n"), 'cherry picked from commit ([0-9a-f]{40})')) { $done[$m.Groups[1].Value] = $true }
  @($picks | Where-Object { -not $done.ContainsKey($_) })
}
# Cherry-picks $picks into the land slot, resolving the documented conflicts. Sets $script:PickBad to
# @{ sha; paths } on an unresolvable conflict (pick aborted), else $null. Emits resolver output.
function Add-LandPicks([string]$wt, [string[]]$picks) {
  $script:PickBad = $null
  foreach ($c in $picks) {
    & git -C $wt cherry-pick -x --allow-empty $c 2>&1 | Out-Null
    if (-not $LASTEXITCODE) { continue }
    $conf = @(& git -C $wt diff --name-only --diff-filter=U 2>$null | Where-Object { $_ })
    if (-not $conf.Count) { & git -C $wt cherry-pick --skip 2>$null | Out-Null; continue }   # became empty
    $resolver = Join-Path $wt 'scripts\land-resolve.ps1'
    if (Test-Path -LiteralPath $resolver) { & pwsh -NoProfile -File $resolver -Paths ($conf -join ',') -Worktree $wt 2>&1 | ForEach-Object { Write-Output "  resolver: $_" } }
    foreach ($p in @(& git -C $wt diff --name-only --diff-filter=U 2>$null | Where-Object { $_ -match '(^|/)CHANGELOG\.md$' })) {
      if (-not (Merge-UnionBytes $wt $p)) { break }
    }
    $left = @(& git -C $wt diff --name-only --diff-filter=U 2>$null | Where-Object { $_ })
    $markers = @(& git -C $wt diff --cached --name-only 2>$null | Where-Object { $_ } | Where-Object { $f = Join-Path $wt $_; (Test-Path -LiteralPath $f -PathType Leaf) -and (Select-String -LiteralPath $f -Pattern '^(<{7}|>{7})( |$)' -Quiet) })
    if ($left.Count -or $markers.Count) {
      & git -C $wt cherry-pick --abort 2>$null | Out-Null
      $script:PickBad = @{ sha = $c; paths = @($left + $markers) }
      return
    }
    # Resolution can make the pick empty (its change is already upstream, e.g. a union-merged
    # CHANGELOG from an earlier landing): skip it instead of failing --continue.
    & git -C $wt diff --cached --quiet 2>$null
    if (-not $LASTEXITCODE) { & git -C $wt cherry-pick --skip 2>&1 | Out-Null; continue }
    & git -C $wt -c core.editor=true cherry-pick --continue 2>&1 | Out-Null
    if ($LASTEXITCODE) { & git -C $wt cherry-pick --abort 2>$null | Out-Null; throw "land: cherry-pick --continue failed for $c" }
  }
}
# ---- post-land hook (ADR 0008; brivio ADR-0339 D14) -------------------------------------------------
# After a land has PUSHED, the pushed tree's scripts/post-land.ps1 (when it has one) is started with
# PowerShell 7, detached and hidden, and never waited for: its exit code, its output, an exception or a
# hang cannot change the land. Called from the one `if ($pushed)` block of Invoke-LandSet, so it runs
# once per push (a batch of absorbed lands is one push) with the pushed tip.
#  - Which copy: the blob of the PUSHED commit, read from the object database and written byte for byte
#    to <AGENTQ_HOME>/post-land/<repo>/<run>/post-land.ps1. The land slot is reset by the next landing and
#    the main clone's working tree can lag behind origin. Run directories older than a day are removed
#    here, on the next run, instead of racing the detached process.
#  - A generated launcher (run.ps1, same directory) sets AGENTQ_POSTLAND_REPO (main clone),
#    AGENTQ_POSTLAND_BRANCH (-Onto) and AGENTQ_POSTLAND_SHA (pushed tip), makes the main clone the working
#    directory and keeps the script's output and exit code in output.log.
#  - Windows: the process is created by WMI (Win32_Process.Create, ShowWindow 0 = no visible window), so
#    it is a child of the WMI provider host and in none of our job objects. A land that runs under
#    `agentq run` sits in a kill-on-close job (W2-4): a normal child - also one started the way job-start
#    does it, ShellExecute + Hidden - died the moment that run returned, and CREATE_BREAKAWAY_FROM_JOB is
#    refused (win32 5) by a job without BREAKAWAY_OK (both measured 2026-11-11). The hook gets the user's
#    logon environment, not the land's. Other systems: nohup + background through /bin/sh.
# Journal: `post-land` (repo, branch, sha, pid) when started; `post-land-failed` (reason) when it could
# not be started; nothing when the tree has no such script. AGENTQ_NO_POSTLAND=1 skips the hook.
$PostLandLauncher = @'
# Generated by agentq (post-land hook, ADR 0008). Runs scripts/post-land.ps1 of the pushed commit; nothing waits for it.
$env:AGENTQ_POSTLAND_REPO = @@REPO@@
$env:AGENTQ_POSTLAND_BRANCH = @@BRANCH@@
$env:AGENTQ_POSTLAND_SHA = @@SHA@@
# Tickets and purpose of the land that started this process are not ours (inherited where the OS passes them on).
foreach ($v in 'AGENTQ_HELD', 'AGENTQ_PURPOSE', 'AGENTQ_LANE', 'AGENTQ_TICKET_FILES') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$log = Join-Path $PSScriptRoot 'output.log'
$code = 0
try {
  Set-Location -LiteralPath $env:AGENTQ_POSTLAND_REPO -ErrorAction Stop
  & (Join-Path $PSScriptRoot 'post-land.ps1') *>> $log
  $code = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
} catch { "post-land: $($_.Exception.Message)" >> $log; $code = 1 }
"EXIT=$code" >> $log
exit $code
'@
function Start-PostLand([string]$repoName, [string]$main, [string]$branch, [string]$sha) {
  if ($env:AGENTQ_NO_POSTLAND -eq '1' -or -not $sha) { return }
  try {
    $spec = "${sha}:scripts/post-land.ps1"
    $kind = "$(& git -C $main cat-file -t $spec 2>$null)".Trim()
    if ($LASTEXITCODE -or $kind -ne 'blob') { return }
    $plRoot = Join-Path $Root 'post-land'
    $cut = (Now).AddDays(-1)
    foreach ($rd in @(Get-ChildItem -LiteralPath $plRoot -Directory -ErrorAction SilentlyContinue)) {
      foreach ($old in @(Get-ChildItem -LiteralPath $rd.FullName -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt $cut })) {
        Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue
      }
    }
    $dir = Join-Path (Join-Path $plRoot $repoName) ('{0}-{1}-{2}' -f (Now).ToString('yyyyMMdd-HHmmss'), (Short $sha 12), (Short ([guid]::NewGuid().ToString('N')) 4))
    New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
    # The blob, byte for byte (PowerShell's pipeline would re-encode it and rewrite its line ends).
    $script = Join-Path $dir 'post-land.ps1'
    $psi = [Diagnostics.ProcessStartInfo]::new('git')
    foreach ($a in '-C', $main, 'cat-file', 'blob', $spec) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $pr = [Diagnostics.Process]::Start($psi)
    $errTask = $pr.StandardError.ReadToEndAsync()
    $fs = [IO.File]::Create($script)
    try { $pr.StandardOutput.BaseStream.CopyTo($fs) } finally { $fs.Dispose() }
    $pr.WaitForExit()
    if ($pr.ExitCode) { throw "git cat-file blob $spec failed ($($pr.ExitCode)): $($errTask.Result)" }
    $lit = { param([string]$s) "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($s) + "'" }
    $launcher = Join-Path $dir 'run.ps1'
    $text = $PostLandLauncher.Replace('@@REPO@@', (& $lit $main)).Replace('@@BRANCH@@', (& $lit $branch)).Replace('@@SHA@@', (& $lit $sha))
    [IO.File]::WriteAllText($launcher, ($text -replace "`r`n", "`n") + "`n", [Text.UTF8Encoding]::new($false))
    $pw = (Get-Process -Id $PID).Path
    $childPid = 0
    if ($IsWindows) {
      $cmd = '"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}"' -f $pw, $launcher
      $su = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
      $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = $main; ProcessStartupInformation = $su } -OperationTimeoutSec 30 -ErrorAction Stop
      if ([int]$r.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($r.ReturnValue)" }
      $childPid = [int]$r.ProcessId
    } else {
      $so = @(& /bin/sh -c 'nohup "$0" -NoProfile -NonInteractive -File "$1" </dev/null >/dev/null 2>&1 & echo $!' $pw $launcher)
      $childPid = [int]"$($so | Select-Object -Last 1)".Trim()
    }
    if ($childPid -le 0) { throw 'the process was not created (no pid)' }
    Write-Journal @{ event = 'post-land'; resource = "land:$repoName"; sha = $sha; branch = $branch; pid = $childPid; reason = "scripts/post-land.ps1 of $(Short $sha 12) started detached; its output goes to $(Join-Path $dir 'output.log')"; repo = $repoName }
  } catch {
    try {
      $why = "$($_.Exception.Message)"
      Write-Journal @{ event = 'post-land-failed'; resource = "land:$repoName"; sha = $sha; branch = $branch; reason = $why.Substring(0, [math]::Min(500, $why.Length)); repo = $repoName }
    } catch {}
  }
}
# One attempt to land a set of topics as ONE push (up to 3 rounds when origin moves). Uses $repo,
# $main, $wt, $res from Invoke-Land. Result in $script:LandSetOut:
#   results[branch] = @{ exit; sha; nothing }, failExit (whole-set failure), failSet, dropped, sha.
# The land conflict error must be self-sufficient (2026-11-23): the conflicted paths (de-duplicated - a
# file lands in both the unmerged and the marker list), WHY a queued branch re-conflicts (the merge is
# computed when the ticket reaches the head of the queue, not when it was queued), and the exact fix.
# Advice that cannot be followed while a long queue wait is still ahead is not actionable.
function Write-LandConflictNote([hashtable]$bad, [string]$branch, [string]$onto, [string]$note) {
  $paths = @(@($bad.paths) | Where-Object { $_ } | Select-Object -Unique)
  $rl = $script:LandSrcReleased
  # A slot this land released at queue time is no longer the caller's: the recipe starts with taking one back.
  $slot = if ($rl) { '<the path agentq lease printed>' } elseif ($script:LandSrcSlot) { "$($script:LandSrcSlot)" } else { '<your task slot>' }
  $resName = if ($repo) { "$($repo.Name)" } else { '<repo>' }
  $q = [char]34
  [Console]::Error.WriteLine("land: CONFLICT picking $(Short $bad.sha) onto origin/${onto}: $($paths -join ', '). Nothing pushed.")
  [Console]::Error.WriteLine("  The merge is computed at ACQUIRE time (when this land reaches the head of land:${resName}), not when it was queued, so a branch that waited behind a long queue can conflict with an origin/$onto that moved underneath it - rebasing before you queued is not enough.$note")
  if ($rl) {
    [Console]::Error.WriteLine("  This land released your slot $($rl.repo)/$($rl.slot) when it queued (landReleaseSlot; $branch is on origin). Lease a slot on the topic first:")
    [Console]::Error.WriteLine("    agentq lease -Repo $($rl.repo) -Branch $branch -Purpose $q<why>$q")
  }
  [Console]::Error.WriteLine("  Rebase onto the CURRENT origin/$onto and land again:")
  [Console]::Error.WriteLine("    git -C $q$slot$q fetch origin $onto")
  [Console]::Error.WriteLine("    git -C $q$slot$q rebase origin/$onto")
  [Console]::Error.WriteLine("    agentq land -Branch $branch -Onto $onto -Purpose $q<why>$q")
  [Console]::Error.WriteLine("  (or re-run land with -RebaseOnConflict and it tries that rebase in its own slot and retries the pick once)")
  # A third cause, and the one that recurred four times on 2026-12-04: the topic's RANGE CONTAINS A MERGE
  # COMMIT (a sibling topic earned on an OLD base merged in instead of linearised). land picks commits ONE
  # BY ONE, so the merge is replayed onto a base it was never computed against - and -RebaseOnConflict
  # cannot help either, because rebasing a range that contains a merge conflicts the same way. Name the
  # flatten recipe: it is the only repair that always applies and it never force-pushes anything.
  $merges = @(& git -C $wt rev-list --merges "origin/$onto..$branch" 2>$null)
  if ($LASTEXITCODE -eq 0 -and $merges.Count -gt 0) {
    [Console]::Error.WriteLine("  $branch carries $($merges.Count) MERGE commit(s) in origin/${onto}..${branch}. FLATTEN it (the tree is kept, a NEW branch name is published, nothing is force-pushed):")
    [Console]::Error.WriteLine("    git -C $q$slot$q rev-parse $branch^{tree}")
    [Console]::Error.WriteLine("    git -C $q$slot$q commit-tree <tree> -p origin/$onto -F <message-file>   # prints the new sha")
    [Console]::Error.WriteLine("    git -C $q$slot$q push origin <sha>:refs/heads/$branch-flat")
    [Console]::Error.WriteLine("    agentq land -Branch $branch-flat -Onto $onto -Purpose $q<why>$q")
  }
}
# -RebaseOnConflict: rebase the topic's tip onto origin/<onto> in the LAND slot on a throwaway branch, so
# the topic branch itself is never checked out or moved and nothing is ever force-pushed. Clean -> HEAD is
# left on the throwaway branch for a single retry of the pick (the caller detaches back to origin/<onto>
# and re-picks); a conflict -> the rebase is aborted and reported and no rebase is left in progress.
# Returns 'rebased' or 'failed'.
function Invoke-LandRebaseOnConflict([string]$wt, [string]$ref, [string]$onto, [string]$tmp) {
  & git -C $wt checkout -q -B $tmp $ref 2>&1 | Out-Null
  if ($LASTEXITCODE) { [Console]::Error.WriteLine("land: -RebaseOnConflict: cannot check out $ref in the land slot"); return 'failed' }
  & git -C $wt -c core.editor=true rebase "origin/$onto" 2>&1 | ForEach-Object { Write-Output "  rebase: $_" }
  if ($LASTEXITCODE) {
    & git -C $wt rebase --abort 2>$null | Out-Null
    Write-Journal @{ event = 'land-rebase-conflict'; resource = $res; ref = $ref; branch = $onto; reason = "rebasing onto origin/$onto conflicts as well - aborted, land slot clean"; repo = $repo.Name }
    [Console]::Error.WriteLine("land: -RebaseOnConflict: rebasing $ref onto origin/$onto conflicts too - the rebase was aborted and the land slot left clean.")
    return 'failed'
  }
  Write-Journal @{ event = 'land-rebase-clean'; resource = $res; ref = $ref; branch = $onto; reason = "rebased onto origin/$onto in the land slot; the pick is retried once"; repo = $repo.Name }
  return 'rebased'
}
# 2026-11-25: name the gate the way the repo's .husky/pre-push compares it. codai's hook skips its own
# `pnpm gate:platform` ONLY when $env:AGENTQ_LAND_GREEN_GATE is that exact literal, but codai's DEFAULT
# land gate is the cloud wrapper `pwsh -NoProfile -File scripts/ops/cloud-land-gate.ps1` - which runs
# EXACTLY `pnpm gate:platform` on the very worktree being pushed (scripts/ops/cloud-land-gate.ps1:
# $tokens = @('pnpm','gate:platform'), and $Repo resolves to this worktree). Exporting the wrapper string
# made the handshake unmatchable, so EVERY codai land re-ran the whole platform gate LOCALLY on top of the
# cloud run and could fail on an already-green tree (the real land that died this way had passed the cloud
# gate seconds earlier). Map ONLY that exact wrapper name -> the equivalent literal; any other gate keeps
# its real string, and a mismatched tree still gates (the hook compares HEAD^{tree}). Never lie to the hook.
function Resolve-HookGateName([string]$RepoName, [string]$Gate) {
  # 2026-11-29: the wrapper now runs `pnpm gate:land` ($tokens = @('pnpm','gate:land'),
  # scripts/ci/gate-land.mjs = the cheap gates + gate:platform + the turbo block + the pre-push tail), so
  # the honest handshake names THAT, not the 2026-11-25 pre-seam string. The hook still accepts
  # `pnpm gate:platform` too (it is what any not-yet-updated caller in the fleet exports), so this change
  # cannot strand an older hook - and the check stays tree-exact either way. Never lie to the hook.
  if ($RepoName -eq 'codai' -and $Gate -eq 'pwsh -NoProfile -File scripts/ops/cloud-land-gate.ps1') { return 'pnpm gate:land' }
  return $Gate
}
# 2026-11-25: a land's push output used to be tailed only on failure, so a rejected land's pre-push hook
# log was unrecoverable from the job log. Persist the FULL captured push output to the slot and name the
# file in the land-push-failed message; exit-code semantics are untouched (5/6/7 stay as they were).
function Write-LandPushLog([string]$Slot, [object[]]$Lines) {
  try {
    $dir = Join-Path $Slot '.copilot-tmp\build-logs'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $file = Join-Path $dir ("{0}-land-push.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    @($Lines) | Set-Content -LiteralPath $file -Encoding utf8
    return $file
  } catch { return $null }
}
# 2026-11-29: a rejected push journaled only the LAST 6 lines of the hook's output. For a build-perf or
# bundle-budget failure those lines are blank or the fix HINT (never the failing step), so 21 of the 131
# codai `land-push-failed` reasons in the 7 days to 2026-11-29 were EMPTY - no step named at all, and
# `agentq-slo.mjs`'s pre-push classifier counted them with no cause. The hook prints its own verdict as
# `pre-push failed: <why>`; carry THAT text to the front of the reason so the journal, the SLO report and
# the next agent all see which step rejected the push.
function Get-PushFailureVerdict([object[]]$Lines) {
  $hit = @($Lines | ForEach-Object { "$_" } | Where-Object { $_ -match 'pre-push failed:\s*\S' } | Select-Object -Last 1)
  if (-not $hit.Count) { return '' }
  $m = [regex]::Match("$($hit[0])", 'pre-push failed:\s*(.+)')
  if (-not $m.Success) { return '' }
  return ($m.Groups[1].Value -replace '\s+', ' ').Trim()
}
# B5 (2026-12-24): did the push fail because THIS PROCESS could not run the hook's toolchain? The signatures are
# the hooks' OWN words (codai's build-perf: "environment, not a budget verdict" / "environment error, not a
# typecheck result ... os error 448, restricted token"; a tool the hook could not execute: "xargs: rustfmt:
# Permission denied"), plus config `landPushEnvPatterns` (regexes) for another repo's hook. Returns the matched
# text, '' when the failure is a real hook verdict. Pure, so a suite drives it with the measured text.
function Get-PushFailureEnvHit([object[]]$Lines) {
  $txt = (@($Lines) | ForEach-Object { "$_" }) -join "`n"
  if (-not $txt) { return '' }
  $pats = @('environment, not a (budget|typecheck) ', 'environment error, not a ', 'os error 448', 'restricted token', 'ERR_INVALID_PACKAGE_CONFIG', 'xargs: \S+: [Pp]ermission denied')
  $c = Get-Config
  if ($c -and $c.ContainsKey('landPushEnvPatterns') -and $c['landPushEnvPatterns']) { $pats += @($c['landPushEnvPatterns'] | ForEach-Object { "$_" } | Where-Object { $_ }) }
  foreach ($p in $pats) {
    $m = $null
    try { $m = [regex]::Match($txt, $p) } catch { continue }
    if ($m -and $m.Success) { return $m.Value.Trim() }
  }
  ''
}
# B5 (2026-12-24): can THIS process run the repo's pre-push toolchain? Some agent processes on this machine run
# with a restricted token (Windows RedirectionGuard, os error 448 - a HOST mitigation, never bypassed): they
# cannot traverse pnpm's links, so a hook that typechecks fails with an environment error. The probe is an
# in-process read of node_modules/<landToolchainProbe> (default typescript)/package.json in the given dirs: a
# link that EXISTS but cannot be READ means restricted. No such link anywhere = nothing to judge ('' = OK).
# Returns '' when the toolchain resolves, else the reason. AGENTQ_LAND_TOOLCHAIN_PROBE=0 turns it off.
function Test-LandToolchainRestricted([string[]]$dirs) {
  if ($env:AGENTQ_LAND_TOOLCHAIN_PROBE -eq '0') { return '' }
  # Test seam: a restricted token is a property of a PROCESS, and a fixture cannot give one process a token the
  # next does not have - so a suite marks the land process it wants restricted. Never set it outside a test.
  if ($env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED) { return "$env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED" }
  $c = Get-Config
  $pkg = if ($c -and $c.ContainsKey('landToolchainProbe') -and "$($c['landToolchainProbe'])") { "$($c['landToolchainProbe'])" } else { 'typescript' }
  foreach ($d in @($dirs | Where-Object { $_ })) {
    $link = Join-Path (Join-Path $d 'node_modules') $pkg
    $item = $null
    try { $item = Get-Item -LiteralPath $link -Force -ErrorAction Stop } catch { $item = $null }
    if (-not $item) { continue }
    try { $null = [IO.File]::ReadAllText((Join-Path $link 'package.json')); return '' }
    catch { return "node_modules/$pkg in $d exists but this process cannot read it ($("$($_.Exception.Message)".Trim()))" }
  }
  ''
}
# B5: the paths whose push makes the repo's pre-push hook run the toolchain (config `landHookToolchainPaths`
# { repo: [globs] }). With -Conservative (the batch filter), a repo that declares none counts EVERY topic, so a
# restricted holder absorbs nothing rather than guessing; without it (the caller's own pre-queue refusal) an
# undeclared repo refuses nothing - the push itself then says so, classified exit 12.
function Get-LandToolchainPaths([string]$repoName, [string]$dir, [string]$onto, [string]$ref, [switch]$Conservative) {
  $c = Get-Config
  $globs = @()
  $m = if ($c -and $c.ContainsKey('landHookToolchainPaths')) { $c['landHookToolchainPaths'] } else { $null }
  if ($m -is [Collections.IDictionary] -and $m.Contains($repoName)) { $globs = @($m[$repoName] | ForEach-Object { "$_" } | Where-Object { $_ }) }
  if (-not $globs.Count) { if ($Conservative) { return @('(no landHookToolchainPaths declared for this repo)') }; return @() }
  $mb = "$(& git -C $dir merge-base "origin/$onto" $ref 2>$null)".Trim()
  if (-not $mb) { return @('(no merge base)') }
  $hits = @()
  foreach ($p in @(& git -C $dir diff --name-only $mb $ref 2>$null | Where-Object { $_ })) {
    foreach ($g in $globs) { if ("$p" -like ($g -replace '\*\*', '*')) { $hits += "$p"; break } }
  }
  @($hits | Select-Object -Unique)
}
# B5' (2026-12-25, coordinator ba444d3f): B5's up-front refusal (below, in Invoke-Land) assumed a restricted process
# can never push a toolchain topic. codai's pre-push hook accepts that push since 67b9d97d when the gate verdict is
# recorded for the EXACT pushed tree (scripts/ci/cloud-gate-verdict.mjs: a cloud gate:land PASS whose own evidence
# attests that tree), and B5 as shipped refused five such lands in 3 minutes (11:10-11:13Z). Config
# `landPushVerdictCheck` { repo: "<command with {tree}>" } names the repo's check: run in the land slot, exit 0 only
# when the hook will accept a push of tree {tree} from a process that cannot run the local toolchain. A repo that
# declares no check keeps the up-front refusal.
function Get-LandPushVerdictCheck([string]$repoName) {
  $c = Get-Config
  $m = if ($c -and $c.ContainsKey('landPushVerdictCheck')) { $c['landPushVerdictCheck'] } else { $null }
  if ($m -is [Collections.IDictionary] -and $m.Contains($repoName) -and "$($m[$repoName])".Trim()) { return "$($m[$repoName])".Trim() }
  ''
}
# Runs the repo's verdict check for $tree in $dir: @{ ok; why }. Fails closed - no check, a malformed tree, a timeout or
# an error are "not proven". Only a pass is remembered (a tree with no verdict yet may get one when the gate runs).
function Test-LandPushVerdict([string]$repoName, [string]$dir, [string]$tree) {
  $cmd = Get-LandPushVerdictCheck $repoName
  if (-not $cmd) { return @{ ok = $false; why = "no landPushVerdictCheck declared for $repoName" } }
  if ($tree -notmatch '^[0-9a-f]{40}([0-9a-f]{24})?$') { return @{ ok = $false; why = "not a tree id: '$tree'" } }
  if (-not (Get-Variable -Name LandPushVerdictOk -Scope Script -ErrorAction SilentlyContinue)) { $script:LandPushVerdictOk = @{} }
  if ($script:LandPushVerdictOk.ContainsKey($tree)) { return $script:LandPushVerdictOk[$tree] }
  $line = $cmd.Replace('{tree}', $tree)
  $psi = [Diagnostics.ProcessStartInfo]::new()
  if ($IsWindows) { $psi.FileName = $env:ComSpec; $psi.Arguments = "/d /s /c `"$line`"" }
  else { $psi.FileName = '/bin/sh'; $psi.ArgumentList.Add('-c'); $psi.ArgumentList.Add($line) }
  $psi.WorkingDirectory = $dir; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  try {
    $p = [Diagnostics.Process]::Start($psi)
    $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill($true) } catch {}; return @{ ok = $false; why = "the verdict check did not answer within 120 s: $line" } }
    $p.WaitForExit()
    $said = @("$($so.Result)`n$($se.Result)" -split "`r?`n" | Where-Object { "$_".Trim() } | Select-Object -First 3) -join ' | '
    $r = @{ ok = ($p.ExitCode -eq 0); why = $(if ($said) { $said } else { "exit $($p.ExitCode)" }) }
  } catch { return @{ ok = $false; why = "the verdict check could not run ($($_.Exception.Message))" } }
  if ($r.ok) { $script:LandPushVerdictOk[$tree] = $r }
  $r
}
# Does the push from the land slot $wt need the repo's exact-tree verdict? Only when the repo declares a check, THIS
# process cannot run the hook's toolchain, and the pushed range touches the toolchain paths. $null = not applicable
# (the push goes as before, and an environment failure is still classified exit 12 after it).
function Get-LandPushVerdictNeed([string]$repoName, [string]$wt, [string]$main, [string]$onto) {
  if (-not (Get-LandPushVerdictCheck $repoName)) { return $null }
  $restricted = Test-LandToolchainRestricted @($wt, $main)
  if (-not $restricted) { return $null }
  $hits = @(Get-LandToolchainPaths $repoName $wt $onto 'HEAD')
  if (-not $hits.Count) { return $null }
  @{ restricted = $restricted; paths = $hits }
}
function Invoke-LandSet([object[]]$set) {
  $o = @{ results = @{}; failExit = 0; failSet = @(); dropped = @(); sha = '' }
  $script:LandSetOut = $o
  $rebaseTried = @{}   # -RebaseOnConflict: a topic is rebased at most once per land attempt (the pick is retried once)
  $flakeRetried = $false
  $active = @($set)
  $label = ($set | ForEach-Object { $_.branch }) -join '+'
  for ($round = 1; $round -le 3; $round++) {
    Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', $Onto) | Out-Null
    if (Test-Path -LiteralPath $wt) { [void](Backup-Slot $wt $repo.Name 'land' 'leftover in land slot') }
    Initialize-Slot $main $wt "origin/$Onto" '' $true
    $baseRev = "$(& git -C $wt rev-parse HEAD)".Trim()
    $picked = @()
    foreach ($tp in @($active)) {
      $picks = @(Get-LandPicks $wt $tp.ref)
      if (-not $picks.Count) {
        # B3: "nothing to pick" is a success ONLY when the published tip has nothing unlanded either.
        $erSet = Get-LandEmptyRefusal $wt $tp.branch $tp.ref
        if ($erSet) {
          Write-LandEmptyRefusal $erSet $tp.branch $tp.ref $Onto $repo.Name $res
          $o.results[$tp.branch] = @{ exit = 5; sha = ''; nothing = $true; reason = "nothing to land on $($tp.ref) while origin/$($tp.branch) has $($erSet.count) unlanded commit(s)" }
          $active = @($active | Where-Object { $_.branch -ne $tp.branch }); continue
        }
        Write-Output "land: $($tp.branch) is already on origin/$Onto (nothing to pick)"
        $o.results[$tp.branch] = @{ exit = 0; sha = "$(& git -C $wt rev-parse HEAD)".Trim(); nothing = $true }
        $active = @($active | Where-Object { $_.branch -ne $tp.branch }); continue
      }
      $before = "$(& git -C $wt rev-parse HEAD)".Trim()
      Add-LandPicks $wt $picks
      $bad = $script:PickBad
      if ($bad) {
        & git -C $wt reset -q --hard $before 2>$null
        # -RebaseOnConflict (opt-in, default off): rebase the topic onto origin/<onto> in the LAND slot on
        # a throwaway branch and retry the pick ONCE. The topic branch is never checked out, nothing is
        # force-pushed, and the rebase (and the throwaway branch) is always cleared before leaving.
        $rebaseNote = ''
        if ($script:RebaseOnConflict -and -not $rebaseTried.ContainsKey($tp.branch)) {
          $rebaseTried[$tp.branch] = $true
          $tmpR = "agentq-rebase-$(Safe "$($tp.branch)")"
          if ((Invoke-LandRebaseOnConflict $wt $tp.ref $Onto $tmpR) -eq 'rebased') {
            # clean rebase: rebuild the picks from origin/<onto> and try them once more
            & git -C $wt checkout -q --detach $before 2>&1 | Out-Null
            $picks2 = @(Get-LandPicks $wt "refs/heads/$tmpR")
            if ($picks2.Count) { Add-LandPicks $wt $picks2 }
            if (-not $script:PickBad) {
              & git -C $wt branch -q -D $tmpR 2>$null | Out-Null
              if (-not $picks2.Count) {
                Write-Output "land: $($tp.branch) is already on origin/$Onto after the -RebaseOnConflict rebase (nothing to pick)"
                $o.results[$tp.branch] = @{ exit = 0; sha = "$(& git -C $wt rev-parse HEAD)".Trim(); nothing = $true }
              } else {
                Write-Output "land: -RebaseOnConflict rebased $($tp.branch) onto origin/$Onto in the land slot and the pick is clean"
                $picked += $tp
              }
              continue
            }
            $bad = $script:PickBad
            $rebaseNote = " Rebasing $($tp.branch) onto origin/$Onto in the land slot was clean, but the retried pick still conflicts."
          } else {
            $rebaseNote = " -RebaseOnConflict already rebased this pick in the land slot: rebasing onto origin/$Onto conflicts as well, so the rebase was aborted and the slot left clean."
          }
          & git -C $wt cherry-pick --abort 2>$null | Out-Null
          & git -C $wt rebase --abort 2>$null | Out-Null
          & git -C $wt checkout -q --detach $before 2>&1 | Out-Null
          & git -C $wt branch -q -D $tmpR 2>$null | Out-Null
        }
        $active = @($active | Where-Object { $_.branch -ne $tp.branch })
        if ($tp.own -or $set.Count -eq 1) {
          # B5.2 (2026-12-24): the land REPLAYS the topic commit by commit (Get-LandPicks), while the precheck and
          # a human's `merge-tree` judge the TIP. A topic whose tip merges cleanly can still conflict on an
          # intermediate commit (it edited a file in several commits, or merged origin/<onto> into itself) -
          # WS8 2026-12-24 07:53Z read "conflict" on a tip that merged clean. Still exit 5 (the replay really
          # conflicts), but classified `replay` and given the one recipe that works.
          $ckind = 'conflict'
          & git -C $wt merge-tree --write-tree --no-messages "origin/$Onto" $tp.ref *> $null
          if ($LASTEXITCODE -eq 0) { $ckind = 'replay' }
          Write-Journal @{ event = 'land-conflict'; resource = $res; sha = $bad.sha; paths = @($bad.paths); kind = $ckind; reason = "conflict picking $(Short $bad.sha) onto origin/$Onto$(if ($ckind -eq 'replay') { ' (the tip merges clean; the commit-by-commit replay conflicts)' })"; repo = $repo.Name }
          Write-LandConflictNote $bad $tp.branch $Onto $rebaseNote
          if ($ckind -eq 'replay') {
            [Console]::Error.WriteLine("land: note - the TIP of $($tp.branch) merges cleanly onto origin/$Onto; only the commit-by-commit replay conflicts (at $(Short $bad.sha 10)). Flatten the topic into ONE commit on origin/$Onto and land that:`n    git fetch origin; git checkout -B $($tp.branch)-flat origin/$Onto; git merge --squash $($tp.branch); git commit -m '<the topic message>'`n    agentq land -Branch $($tp.branch)-flat -Onto $Onto -Purpose '<why>'   (after pushing it, or land it with -Ref refs/heads/$($tp.branch)-flat)")
          }
          $o.results[$tp.branch] = @{ exit = 5; sha = ''; nothing = $false }
        } else {
          Write-Journal @{ event = 'land-batch-drop'; resource = $res; sha = $bad.sha; paths = @($bad.paths); branch = $Onto; reason = "$($tp.branch) conflicts with an earlier topic of the batch; it lands on its own turn"; repo = $repo.Name }
          Write-Output "land: $($tp.branch) conflicts with another topic of the batch - back to the queue"
          $o.dropped += $tp
        }
        continue
      }
      $picked += $tp
    }
    $o.failSet = $picked
    if (-not $picked.Count) { return }
    $names = ($picked | ForEach-Object { $_.branch }) -join '+'
    if (-not (Restore-LandDeps $repo $wt $baseRev)) { $o.failExit = 10; return }
    # Before paying for a gate: does this result UNDO work main already has? (2026-12-16, see Test-LandRevert)
    $reverts = @(Test-LandRevert $wt $Onto @($picked))
    if ($reverts.Count) {
      # B6 (2026-12-24): refuse only the member(s) whose OWN change carries the stale base, and land the rest.
      # Measured 2026-12-24 08:49Z: one absorbed member (WS7's publish/a877b9dd, stale on two files) made the
      # guard refuse ffad2294's whole batch - exit 7 for every topic, nothing pushed. An offence no member's
      # change touched cannot be charged to anyone, so it still refuses the whole pick (the old, safe answer).
      $revBy = $script:LandRevertBy
      $offenders = @($picked | Where-Object { $revBy -and $revBy.ContainsKey("$($_.branch)") })
      $unattributed = @($reverts | Where-Object { $rv = $_; -not @($revBy.Values | ForEach-Object { $_ } | Where-Object { $_ -eq $rv }).Count })
      if (-not $offenders.Count -or $unattributed.Count) { $offenders = @($picked) }
      $offNames = @($offenders | ForEach-Object { $_.branch })
      $innocent = @($picked | Where-Object { $offNames -notcontains $_.branch })
      Write-Journal @{ event = 'land-revert-refused'; resource = $res; paths = @($reverts); reason = "the result would remove lines origin/$Onto gained after the topic forked - the topic is built on a stale base"; branches = $offNames; kept = @($innocent | ForEach-Object { $_.branch }); repo = $repo.Name }
      [Console]::Error.WriteLine("land: REFUSED $($offNames -join ', ') - landing it would REVERT work already on origin/${Onto}:")
      $reverts | ForEach-Object { [Console]::Error.WriteLine("  $_") }
      [Console]::Error.WriteLine("  A topic built on a base older than origin/$Onto carries the older blob of every file it touched, so landing it deletes what main gained meanwhile (measured 2026-12-16: ps/devcloud/gate.ps1 lost two lines this way). Rebase the topic in its slot and land again:")
      foreach ($tp in $offNames) { [Console]::Error.WriteLine("    git rebase origin/$Onto          # on $tp") }
      [Console]::Error.WriteLine("  Nothing of it was pushed and the topic is NOT quarantined; it is a rebase, not a red gate. Set AGENTQ_NO_LAND_REVERT_GUARD=1 only if the removal is intended.")
      $active = @($active | Where-Object { $offNames -notcontains $_.branch })
      foreach ($tp in $offenders) {
        $mine = @($(if ($revBy -and $revBy.ContainsKey("$($tp.branch)")) { $revBy["$($tp.branch)"] } else { $reverts }))
        $o.results[$tp.branch] = @{ exit = 7; sha = ''; nothing = $false; reason = "revert refused (stale base, rebase onto origin/$Onto): $(@($mine | Select-Object -First 3) -join '; ')" }
      }
      if ($innocent.Count) {
        Write-Output "land: $($offNames -join ', ') dropped from the batch (stale base); landing the rest: $(@($innocent | ForEach-Object { $_.branch }) -join ', ')"
        # rebuilt without the dropped member(s) on a fresh round; that is not a push race, so it costs none
        $round--
      }
      continue
    }
    $greenForPush = $null
    if ($Gate) {
      # OQ-003: the exact tree about to be pushed already passed this gate (in the caller's slot, or in
      # an earlier land attempt): do not hold the land ticket for a second run of the same check.
      $gateTree = "$(& git -C $wt rev-parse 'HEAD^{tree}' 2>$null)".Trim()
      $green = Test-GreenTree $repo.Name $gateTree $Gate
      # B5': a restricted push of a toolchain tree goes only on the verdict recorded for that exact tree. A ledger
      # hit alone (e.g. a gate an unrestricted process passed, or a reused verdict) leaves none, so gate it again:
      # a passing gate records one. Skipping here would only move the failure to the push, inside the land lock.
      if ($green) {
        $needG = Get-LandPushVerdictNeed $repo.Name $wt $main $Onto
        if ($needG) {
          $pvG = Test-LandPushVerdict $repo.Name $wt $gateTree
          if (-not $pvG.ok) {
            Write-Journal @{ event = 'land-gate-green-no-verdict'; resource = $res; branch = $Onto; tree = $gateTree; paths = @($picked | ForEach-Object { $_.branch }); reason = "tree $(Short $gateTree 12) passed '$Gate' at $($green['at']), but this process cannot run the repo's hook toolchain ($($needG.restricted)) and its push needs the verdict recorded for this exact tree ($($pvG.why)) - running the gate"; repo = $repo.Name }
            Write-Output "land: tree $(Short $gateTree 12) already passed '$Gate', but its push from this process needs the gate's verdict recorded for this exact tree ($($pvG.why)) - running the gate instead of skipping it"
            $green = $null
          }
        }
      }
      # F3 (ADR 0024 section 2): with the land slot's deps stale (an env-blocked install), only a verdict a cloud run
      # attested for this exact tree may skip the gate; any other green entry could come from a run on stale deps.
      if ($green -and $script:LandDepsStale -and "$($green['verified'])" -ne 'attest') {
        Write-Journal @{ event = 'land-gate-green-stale-deps'; resource = $res; branch = $Onto; tree = $gateTree; paths = @($picked | ForEach-Object { $_.branch }); reason = "tree $(Short $gateTree 12) passed '$Gate' at $($green['at']) ($($green['where']), verified '$($green['verified'])'), but the land slot's deps are stale (os error 448) and only a cloud run that attested this tree counts - running the gate"; repo = $repo.Name }
        Write-Output "land: tree $(Short $gateTree 12) already passed '$Gate', but not in a cloud run that attested it, and this land slot's deps are stale - running the gate"
        $green = $null
      }
      if ($green) {
        Write-Journal @{ event = 'land-gate-skipped-green'; resource = $res; branch = $Onto; tree = $gateTree; paths = @($picked | ForEach-Object { $_.branch }); reason = "tree $(Short $gateTree 12) passed '$Gate' at $($green['at']) ($($green['where']))"; repo = $repo.Name }
        Write-Output "land: gate skipped for $names - tree $(Short $gateTree 12) already passed '$Gate' ($($green['where']), $($green['at']))"
      } else {
        $script:GateExit = 1; $script:GateSec = 0
        # NARROW THE IN-QUEUE GATE against the tree the PRE-GATE gated (2026-12-16). `Test-GreenTree` keys
        # on an EXACT tree, and the land's tree differs from the pre-gate's the moment origin/<onto> moves,
        # so with a busy fleet the exact hit almost never happens and the FULL gate ran a second time inside
        # the cap-1 land lock - measured 60 of 70 suites, ~74 min, the whole reason a land cost ~2 h and why
        # every sibling land of the repo waited behind it. Only a SINGLE-topic pick has a pre-gate tree to
        # narrow against (a batch has no single branch), and the tree must resolve in this worktree; when it
        # does not, the full gate runs exactly as before.
        $preGateTree = if ($picked.Count -eq 1) { Get-PregateTree $repo.Name "$($picked[0].branch)" } else { '' }
        $narrowed = ''
        if ($preGateTree) {
          if ("$(& git -C $wt cat-file -t $preGateTree 2>$null)".Trim() -eq 'tree') {
            $narrowed = $preGateTree
            $env:AGENTQ_GATE_BASE_TREE = $preGateTree
            Write-Journal @{ event = 'land-gate-narrowed'; resource = $res; branch = $picked[0].branch; base = $preGateTree; reason = 'the in-queue gate diffs against the tree the pre-gate already judged, so suites whose inputs did not move are skipped'; repo = $repo.Name }
            Write-Output "land: gate narrowed to the inputs that moved since the pre-gate (tree $(Short $preGateTree 12))"
          } else {
            Write-Journal @{ event = 'land-gate-narrow-skipped'; resource = $res; branch = $picked[0].branch; base = $preGateTree; reason = 'the pre-gate tree does not resolve in the land worktree'; repo = $repo.Name }
          }
        }
        Assert-LandTicketHeld $script:LandTicket 'the gate'
        try { Invoke-GateRun $wt "land gate $names" $repo.Name $gateTree }
        finally { if ($narrowed) { Remove-Item Env:\AGENTQ_GATE_BASE_TREE -ErrorAction SilentlyContinue } }
        $gx = $script:GateExit
        if ($script:LandAcc) { $script:LandAcc.gateRuns = [int]$script:LandAcc.gateRuns + 1; $script:LandAcc.gateSec = [int]$script:LandAcc.gateSec + [int]$script:GateSec }
        # P1 (ADR 0023): the land slot is agentq's own, so only the cloud evidence is checked here. A run that attested
        # another tree is a verdict about something else: not credited, not pushed, nobody quarantined.
        $inEv = Test-GateEvidence -Tree $gateTree -Jobs $script:GateAttest -NoSlot -ExactPaths (Get-LandExactPaths $repo.Name $wt "origin/$Onto" 'HEAD')
        if (-not $inEv.ok) {
          Write-Journal @{ event = 'land-gate-untrusted'; resource = $res; branch = $names; tree = $gateTree; exit = $gx; attested = @($inEv.attested); jobs = @($inEv.jobs); why = "$($inEv.why)"; paths = @($picked | ForEach-Object { $_.branch }); reason = $Gate; repo = $repo.Name }
          [Console]::Error.WriteLine("land: NOT pushed - the gate's verdict (exit $gx) is not about the tree this land pushes ($(Short $gateTree 12)): $($inEv.why). Nothing is quarantined; land again.")
          $o.failExit = 6; return
        }
        # F3 (ADR 0024 section 2): a gate that ran in THIS process judged the land slot's stale deps - its verdict, pass
        # or fail, proves nothing about the tree. Fail closed before the red/infra read, so nothing is quarantined.
        if ($script:LandDepsStale -and "$($inEv.how)" -ne 'attest') {
          Write-Journal @{ event = 'land-deps-stale-local-gate'; resource = $res; branch = $names; tree = $gateTree; exit = $gx; how = "$($inEv.how)"; paths = @($picked | ForEach-Object { $_.branch }); reason = "the land slot's deps are stale ($($script:LandDepsStale.why); the install could not run here: os error 448) and the gate ran without a cloud run attesting tree $(Short $gateTree 12)"; repo = $repo.Name }
          [Console]::Error.WriteLine("land: NOT pushed - the land slot's deps are stale (the install could not run in this process: os error 448), and the gate ran here instead of in a cloud run that attested tree $(Short $gateTree 12). A gate on stale deps proves nothing either way, so nothing is quarantined: land again once the gate can run in the cloud, or from an unrestricted process.")
          $o.failExit = 10; return
        }
        if ($gx) {
          # Classify the in-queue failure exactly as the pre-gate does (Get-GateFailureKind): this is the
          # SECOND place a gate verdict decides a topic's fate, so it needs the same red-vs-infra read. A
          # gate that never judged the tree must not quarantine the branch for 6 h - that was the whole
          # point of the pre-gate change, and this path fires INSIDE the cap-1 land lock, where a wrong
          # quarantine is the most expensive. The log is read only on a failure.
          $kindLog = $null
          if ($script:GateLog) { try { $kindLog = Get-Content -LiteralPath $script:GateLog -Raw -ErrorAction SilentlyContinue } catch { $kindLog = $null } }
          $gkind = Get-GateFailureKind -ExitCode $gx -DurSec $script:GateSec -FailedMembers $script:GateFailedMembers -LogText $kindLog
          Write-Journal @{ event = 'land-gate-failed'; resource = $res; exit = $gx; members = @($script:GateFailedMembers); log = $script:GateLog; reason = $Gate; kind = $gkind.kind; why = $gkind.why; paths = @($picked | ForEach-Object { $_.branch }); ticket = "$($script:LandTicketId)"; repo = $repo.Name }
          # 2026-11-29: when the pick is a SINGLE topic it is the culprit by construction (the batch was
          # already bisected down to it), so quarantine the branch. Without this a topic that fails the
          # LAND gate kept being re-absorbed into the next batch and re-failing under the cap-1 mutex:
          # measured today, one such loop held land:codai 165 min with 16 waiters, 3 land-gate-failed
          # events and nothing landed. The batch picker skips a quarantined topic, so the rest of the
          # queue proceeds; an explicit `agentq land -Branch <b>` still runs a fresh gate and clears it.
          if ($gkind.kind -eq 'infra') {
            # An infra verdict: nothing pushed (we have no verdict on the tree, so pushing blind is not an
            # option), but the topic is NOT blamed - no quarantine, so a retry re-runs the same gate.
            Write-Journal @{ event = 'land-gate-infra'; resource = $res; exit = $gx; why = $gkind.why; paths = @($picked | ForEach-Object { $_.branch }); log = $script:GateLog; repo = $repo.Name }
            [Console]::Error.WriteLine("land: the gate could not run ($($gkind.why)) - that is the runner, not the topic, so NOTHING is quarantined: fix the machinery and land again; the same gate will re-run.")
          } elseif (@($picked).Count -eq 1) {
            $qTree = "$(& git -C $wt rev-parse 'HEAD^{tree}' 2>$null)".Trim()
            $qWhy = "$Gate failed$(if (@($script:GateFailedMembers).Count) { " in $(@($script:GateFailedMembers) -join ', ')" }); the topic is quarantined so a batch will not absorb it"
            Set-LandQuarantine $repo.Name $picked[0].branch $qTree $qWhy
            Write-Journal @{ event = 'land-gate-quarantined'; resource = $res; branch = $picked[0].branch; tree = $qTree; members = @($script:GateFailedMembers); log = $script:GateLog; reason = $qWhy; repo = $repo.Name }
            [Console]::Error.WriteLine("land: quarantined $($picked[0].branch) for $(Get-LandQuarantineHours) h - it failed the gate on its own; the rest of the queue will not be blocked by it (re-land explicitly to clear)")
          }
          if ($script:GateFailedMembers.Count) { [Console]::Error.WriteLine("land: the gate failed ($gx) in: $($script:GateFailedMembers -join ', ') - log $(if ($script:GateLog) { $script:GateLog } else { '(not found)' })") }
          [Console]::Error.WriteLine("land: gate failed ($gx) for $names - '$Gate' exited non-zero; nothing pushed")
          $o.failExit = 6; return
        }
        Set-GreenTree $repo.Name $gateTree $Gate $script:GateSec 'land' $inEv.how
        # EVERY gate that ran leaves a row with its DURATION (2026-12-16). Before this, only a FAILED gate
        # was journalled (`land-gate-failed`), so "how long does this repo's gate cost" had to be dug out
        # of 1 MB build logs - and the owner learned that a land took ~2 h from ANOTHER agent's report
        # rather than from the machinery. A row per run is also what makes a slow gate answerable: compare
        # it against `gateSlowSec` and say so, naming the threshold and the tool that lists the members.
        $slowSec = Get-GateSlowSec $repo.Name
        Write-Journal @{ event = 'land-gate-ok'; resource = $res; branch = $names; durSec = $script:GateSec; narrowed = [bool]$narrowed; where = "$env:AGENTQ_WHERE"; reason = $Gate; repo = $repo.Name }
        if (Test-GateSlow $script:GateSec $repo.Name) {
          Write-Output "land: NOTE - the gate took $([int]($script:GateSec / 60)) min ($($script:GateSec) s), over the $([int]($slowSec / 60)) min budget (gateSlowSec)$(if ($narrowed) { ' even though it was narrowed against the pre-gate tree' }). Rank the members with: agentq timings -Last 3"
        }
      }
      $greenForPush = $gateTree
    }
    # F3 (ADR 0024 section 2): landInstallInGate says the GATE installs the exact lockfile; with no gate configured,
    # nothing would judge this tree on fresh deps.
    if (-not $Gate -and $script:LandDepsStale) {
      Write-Journal @{ event = 'land-deps-stale-local-gate'; resource = $res; branch = $names; how = 'no-gate'; paths = @($picked | ForEach-Object { $_.branch }); reason = "the land slot's deps are stale (os error 448) and no land gate is configured to install the exact lockfile"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: NOT pushed - the land slot's deps are stale (os error 448) and this repo has no land gate to install the exact lockfile; landInstallInGate needs one.")
      $o.failExit = 10; return
    }
    # Repo-owned land finalize (ADR 0003 W3, changelog fragments): assembles changes/*.md into ONE
    # chore(release) commit on the CURRENT origin/<onto>, so two topics never claim the same version.
    $finalizer = Join-Path $wt 'scripts\land-finalize.ps1'
    if (Test-Path -LiteralPath $finalizer) {
      $baseSha = "$(& git -C $wt rev-parse "origin/$Onto" 2>$null)".Trim()
      $fo = @(& pwsh -NoProfile -File $finalizer -Worktree $wt -Onto $Onto -Base $baseSha -Branch $picked[0].branch 2>&1 | ForEach-Object { "$_" })
      $frc = $LASTEXITCODE
      $fo | ForEach-Object { Write-Output "  finalize: $_" }
      if ($frc) {
        $why2 = "$(@($fo | Select-Object -Last 3) -join ' | ')"
        Write-Journal @{ event = 'land-finalize-failed'; resource = $res; exit = $frc; branch = $Onto; reason = $why2.Substring(0, [math]::Min(500, $why2.Length)); ticket = "$($script:LandTicketId)"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: scripts/land-finalize.ps1 exit $frc - nothing pushed. Fix the fragment(s) on $names and land again.")
        Initialize-Slot $main $wt "origin/$Onto" '' $false
        $o.failExit = 9; return
      }
    }
    $big = @(Get-OversizedChangelogs $wt "origin/$Onto")
    if ($big.Count) {
      Write-Journal @{ event = 'land-oversized'; resource = $res; exit = 8; branch = $Onto; paths = $big; reason = "CHANGELOG grew past 1.5x origin/$Onto"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: REFUSED - CHANGELOG grew past 1.5x its size on origin/${Onto}: $($big -join '; '). Nothing pushed. Rebuild $names on origin/$Onto (take its CHANGELOG, re-add your entry) and land again.")
      # Drop the bad result so the land-finished backup does not try to push it to origin.
      Initialize-Slot $main $wt "origin/$Onto" '' $false
      $o.failExit = 8; return
    }
    # 2026-12-11: refuse a SILENT no-op. If HEAD still equals origin/$Onto after the picks, the push
    # below is an "Everything up-to-date" no-op that exits 0, and the land would report
    # "landed @ <main sha>" and REAP the branch - losing the topic's content. Fail closed: nothing
    # pushed, nothing reaped, exit 11, the topic left for a human/rebase (reset the slot, re-land).
    $noopHead = "$(& git -C $wt rev-parse HEAD 2>$null)".Trim()
    $noopOnto = "$(& git -C $wt rev-parse "origin/$Onto" 2>$null)".Trim()
    if (Test-LandNoop $noopHead $noopOnto) {
      Write-Journal @{ event = 'land-noop-refused'; resource = $res; branch = $Onto; paths = @($picked | ForEach-Object { $_.branch }); head = $noopHead; base = $noopOnto; reason = "the land produced NO change (HEAD == origin/$Onto after the picks); refusing the silent no-op that otherwise reported 'landed' and reaped the branch"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: REFUSED a silent no-op for $names - HEAD == origin/$Onto after the picks, so there is nothing to push. Nothing landed and the branch is NOT reaped. The topic's change was not applied (a stale land-slot base, or every pick became empty): reset the slot and re-land.")
      Initialize-Slot $main $wt "origin/$Onto" '' $false
      $o.failExit = 11; return
    }
    $pushed = $false; $noVerify = $false; $isRace = $false
    # B4 ext (c): the push is the irreversible step - a land whose ticket was broken while it gated stops here.
    Assert-LandTicketHeld $script:LandTicket 'the push'
    # B5': a push whose hook needs a toolchain THIS process cannot run goes only on the gate verdict recorded for the
    # exact tree it pushes (the repo's landPushVerdictCheck); without one it is not attempted - the hook would refuse
    # it after its whole run - and the land ends exit 12: nothing pushed, nothing quarantined, absorbed topics back to
    # the queue unblamed (Invoke-LandBisect). The verdict it relied on is journaled with the tree.
    $needP = Get-LandPushVerdictNeed $repo.Name $wt $main $Onto
    if ($needP) {
      $pushTree = "$(& git -C $wt rev-parse 'HEAD^{tree}' 2>$null)".Trim()
      $pv = Test-LandPushVerdict $repo.Name $wt $pushTree
      if (-not $pv.ok) {
        Write-Journal @{ event = 'land-push-env-refused'; resource = $res; branch = $Onto; exit = 12; phase = 'push'; tree = $pushTree; paths = @($picked | ForEach-Object { $_.branch }); ticket = "$($script:LandTicketId)"; reason = "this process cannot run the repo's pre-push toolchain ($($needP.restricted)) and no gate verdict is recorded for the exact tree $(Short $pushTree 12): $($pv.why)"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: NOT pushed (exit 12) - this process cannot run $($repo.Name)'s pre-push toolchain ($($needP.restricted)), and its hook accepts such a push only on the gate verdict recorded for the exact pushed tree; there is none for $(Short $pushTree 12) ($($pv.why)). Nothing is quarantined or blamed; land again once the gate has recorded a verdict for this exact tree, or from a session whose process can run the toolchain. Never disable the host mitigation to get past it.")
        $o.failExit = 12; return
      }
      Write-Journal @{ event = 'land-push-env-verdict'; resource = $res; branch = $Onto; tree = $pushTree; paths = @($picked | ForEach-Object { $_.branch }); hookPaths = @($needP.paths | Select-Object -First 5); ticket = "$($script:LandTicketId)"; reason = "this process cannot run the repo's pre-push toolchain ($($needP.restricted)); the push goes on the gate verdict recorded for this exact tree: $($pv.why)"; repo = $repo.Name }
      Write-Output "land: tree $(Short $pushTree 12) touches the hook's toolchain, which this process cannot run - pushing on the gate verdict recorded for this exact tree ($($pv.why))"
    }
    # B4c (2026-12-24): a push runs the repo's pre-push hook for minutes and journals nothing meanwhile, so it
    # DECLARES itself in flight (bounded by the push timeout), like a gate does: a live holder is never reaped
    # while its push runs (Test-HolderBusy).
    Write-Journal @{ event = 'land-push-progress'; resource = $res; until = (Iso ((Now).AddSeconds((Get-GitPushTimeoutSec)))); holderPid = $PID; ticket = "$($script:LandTicketId)"; paths = @($picked | ForEach-Object { $_.branch }); repo = $repo.Name }
    # The pre-push hook may re-run the land gate (codai .husky/pre-push runs `pnpm gate:platform`): tell it
    # which tree just passed which gate so it can skip a second run of the same check on the SAME tree. A
    # finalize commit changes the tree, so the hook compares HEAD^{tree} and gates anything else.
    if ($greenForPush) { $env:AGENTQ_LAND_GREEN_TREE = $greenForPush; $env:AGENTQ_LAND_GREEN_GATE = (Resolve-HookGateName $repo.Name $Gate) }
    $out = @(Invoke-GitNet @('-C', $wt, 'push', 'origin', "HEAD:$Onto") -TimeoutSec (Get-GitPushTimeoutSec))
    if (-not $LASTEXITCODE) { $pushed = $true } else {
      $isRace = [bool]($out -match $LandRaceRe)
      # B5: an ENVIRONMENT failure is not retried in the same process - it would fail the same way.
      if (-not $isRace -and -not $flakeRetried -and -not (Get-PushFailureEnvHit $out)) {
        $fr = Record-Flakes $repo.Name $wt $out 1
        $flake = Test-InfraFlake $out
        $retryWhy = if ($flake) { "infra: $flake" } elseif ($fr -and $fr.allQuarantined) { "only quarantined tests failed: $(@($fr.failed) -join '; ')" } else { $null }
        if ($retryWhy) {
          $flakeRetried = $true
          Write-Journal @{ event = 'flake'; resource = $res; exit = 7; branch = $Onto; reason = "pre-push failure, retrying once ($retryWhy)"; repo = $repo.Name }
          Write-Output "land: pre-push failed ($retryWhy) - retrying the push once"
          $out = @(Invoke-GitNet @('-C', $wt, 'push', 'origin', "HEAD:$Onto") -TimeoutSec (Get-GitPushTimeoutSec))
          if (-not $LASTEXITCODE) { $pushed = $true } else {
            $isRace = [bool]($out -match $LandRaceRe)
            if (-not $isRace) {
              $fr2 = Record-Flakes $repo.Name $wt $out 2
              if ($fr2 -and $fr2.allQuarantined) {
                Write-Journal @{ event = 'flake-quarantined'; resource = $res; exit = 7; branch = $Onto; paths = @($fr2.failed); reason = 'pre-push failed twice on quarantined tests only; pushed with --no-verify'; repo = $repo.Name }
                Write-Output "land: only quarantined tests failed again ($(@($fr2.failed) -join '; ')) - landing without the hook (agentq flakes lists them)"
                $out = @(Invoke-GitNet @('-C', $wt, 'push', '--no-verify', 'origin', "HEAD:$Onto") -TimeoutSec (Get-GitPushTimeoutSec))
                if (-not $LASTEXITCODE) { $pushed = $true; $noVerify = $true } else { $isRace = [bool]($out -match $LandRaceRe) }
              }
            }
          }
        }
      }
    }
    Remove-Item Env:AGENTQ_LAND_GREEN_TREE, Env:AGENTQ_LAND_GREEN_GATE -ErrorAction SilentlyContinue
    if ($pushed) {
      $o.sha = "$(& git -C $wt rev-parse HEAD)".Trim()
      if (-not $noVerify) { Pass-Flakes $repo.Name $wt }
      foreach ($tp in $picked) { $o.results[$tp.branch] = @{ exit = 0; sha = $o.sha; nothing = $false } }
      $o.failSet = @()
      # One push = one post-land hook run, at the pushed tip. Detached: it can neither fail nor delay the land.
      $null = Start-PostLand $repo.Name $main $Onto $o.sha
      return
    }
    if ($isRace) { Write-Output "land: origin/$Onto moved, retry round $($round + 1)"; continue }
    $pushLog = Write-LandPushLog $wt $out
    $out | Select-Object -Last 20 | ForEach-Object { [Console]::Error.WriteLine($_) }
    $tail = (@($out | Select-Object -Last 6) -join ' | ')
    if ($pushLog) { [Console]::Error.WriteLine("land: full push output (incl. the pre-push hook log): $pushLog") }
    # The hook's own verdict first, then the tail: the last 6 lines alone were blank for a build-perf
    # failure, so the reason named no step at all (see Get-PushFailureVerdict).
    $verdict = Get-PushFailureVerdict $out
    $why = if ($verdict) { "pre-push failed: $verdict | $tail" } else { $tail }
    $pickedNames = @($picked | ForEach-Object { $_.branch })
    # B5 (2026-12-24): a push that failed because THIS PROCESS cannot run the repo's pre-push toolchain is no
    # verdict on any topic: exit 12, journaled `land-push-env`, never bisected, never quarantined, and the
    # absorbed topics go back to the queue unblamed (Invoke-LandBisect). Measured 2026-12-24: four restricted
    # holders (os error 448) failed pushes this way and the batch was bisected and reported as exit 7.
    $envHit = Get-PushFailureEnvHit $out
    if ($envHit) {
      Write-Journal @{ event = 'land-push-env'; resource = $res; exit = 12; branch = $Onto; log = $pushLog; kind = 'env'; match = $envHit; paths = $pickedNames; ticket = "$($script:LandTicketId)"; reason = $why.Substring(0, [math]::Min(500, $why.Length)); repo = $repo.Name }
      [Console]::Error.WriteLine("land: the push of $names could not run in THIS process's environment - the pre-push hook said so ('$envHit'). That is not a verdict on the topic(s): nothing is quarantined, bisected or blamed, and nothing was pushed (exit 12). Land from a session whose process can run the repo's hook toolchain; never disable the host mitigation to get past it.")
      $o.failExit = 12; return
    }
    if ($verdict) { [Console]::Error.WriteLine("land: the hook rejected the push: $verdict") }
    Write-Journal @{ event = 'land-push-failed'; resource = $res; exit = 7; branch = $Onto; log = $pushLog; reason = $why.Substring(0, [math]::Min(500, $why.Length)); paths = $pickedNames; ticket = "$($script:LandTicketId)"; repo = $repo.Name }
    $o.failExit = 7; return
  }
  [Console]::Error.WriteLine("land: origin kept moving (3 rounds) - try again ($label)")
  $o.failExit = 3
}
# Lands $set; a whole-set failure of more than one topic is split in halves and each half retried.
function Invoke-LandBisect([object[]]$set) {
  Invoke-LandSet $set
  $r = $script:LandSetOut
  foreach ($k in @($r.results.Keys)) { $script:LandAcc.results[$k] = $r.results[$k] }
  $script:LandAcc.dropped += @($r.dropped)
  if ($r.sha) { $script:LandAcc.shas += $r.sha }
  if (-not $r.failExit) { return }
  $fs = @($r.failSet)
  # B5 (2026-12-24): an ENVIRONMENT push failure (exit 12) says nothing about any topic, so it is never bisected
  # (a bisect re-pushes from the same process and fails the same way - measured 2026-12-24 08:03-08:04Z, a
  # restricted holder split a 3-topic batch and reported exit 7 for a topic nothing was wrong with). The
  # absorbed topics get NO result here, so Invoke-Land hands them back to the queue unblamed and each lands from
  # its own session; this holder's own topic is retried ALONE once (its own push may not touch the toolchain).
  if ($r.failExit -eq 12) {
    $own12 = @($fs | Where-Object { $_.own })
    $others12 = @($fs | Where-Object { -not $_.own })
    if ($others12.Count) {
      Write-Journal @{ event = 'land-batch-env-requeue'; resource = $res; branch = $Onto; paths = @($others12 | ForEach-Object { $_.branch }); reason = 'the push failed in this process''s environment (exit 12); absorbed topics go back to the queue unblamed'; repo = $repo.Name }
      Write-Output "land: $((@($others12 | ForEach-Object { $_.branch })) -join ', ') - back to the queue unblamed (this process could not run the push hook's toolchain)"
    }
    if ($own12.Count -and $fs.Count -gt 1 -and -not $script:LandAcc.ContainsKey('envRetried')) {
      $script:LandAcc['envRetried'] = $true
      Invoke-LandBisect $own12
      return
    }
    foreach ($tp in $own12) { $script:LandAcc.results[$tp.branch] = @{ exit = 12; sha = ''; nothing = $false; reason = 'the push could not run in the holder process environment (exit 12)' } }
    return
  }
  if ($fs.Count -gt 1 -and $r.failExit -in 6, 7, 8, 9, 10) {
    $bc = Get-Config
    $maxRuns = if ($bc.ContainsKey('landGateRunsMax')) { [math]::Max(1, [int]$bc['landGateRunsMax']) } else { 4 }
    if ([int]$script:LandAcc.gateRuns -ge $maxRuns) {
      # 2026-11-23: one failing batch of 4 held land:codai for 99 min, 49 of them gate runs under the cap-1
      # mutex (journal: 13.5 + 9.9 + 9.6 + 15.9 min) - a recursive bisect costs O(N) FULL gates, and every
      # land in the queue pays for them. Past the budget the rest of the batch simply fails and goes back to
      # the queue, where each topic is pre-gated on its own turn (and a tree already in the green ledger is
      # gated for free). Days of safety net, not a normal path: a green ledger hit keeps real runs low.
      $namesLeft = (@($fs | ForEach-Object { $_.branch }) -join ', ')
      Write-Journal @{ event = 'land-bisect-budget'; resource = $res; exit = $r.failExit; runs = [int]$script:LandAcc.gateRuns; sec = [int]$script:LandAcc.gateSec; left = @($fs | ForEach-Object { $_.branch }); reason = "stopped bisecting after $($script:LandAcc.gateRuns) gate run(s) ($($script:LandAcc.gateSec) s under the land ticket) with $($fs.Count) topic(s) unresolved"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: bisect budget reached ($([int]$script:LandAcc.gateRuns) gate run(s), $([int]$script:LandAcc.gateSec) s held) - $namesLeft go back to the queue. Land them one at a time: each is pre-gated BEFORE it queues, so a red one no longer holds land:$($repo.Name).")
      foreach ($tp in $fs) { $script:LandAcc.results[$tp.branch] = @{ exit = $r.failExit; sha = ''; nothing = $false } }
    } else {
      $script:LandAcc.bisected = $true
      $h = [int][math]::Ceiling($fs.Count / 2)
      $left = @($fs[0..($h - 1)]); $right = @($fs[$h..($fs.Count - 1)])
      Write-Output "land: batch of $($fs.Count) failed (exit $($r.failExit)) - bisecting: $(($left | ForEach-Object { $_.branch }) -join '+') | $(($right | ForEach-Object { $_.branch }) -join '+')"
      Invoke-LandBisect $left
      Invoke-LandBisect $right
    }
  } else { foreach ($tp in $fs) { $script:LandAcc.results[$tp.branch] = @{ exit = $r.failExit; sha = ''; nothing = $false } } }
}
# 2026-11-23: a land HOLDER that gated GREEN but never landed, whose heartbeat went STALE, holds
# land:<repo> forever (measured: 85.9 min on one topic, gate already green, its pid healthy, released only
# by a MANUAL `agentq break -Id`). Get-Live reaps by pid liveness, so an ALIVE-but-wedged holder survives -
# and the heartbeat thread job cannot be stopped by load, so "heartbeat stale + pid alive" is the wedged
# signature. From the waiting side, while it polls (Wait-All -> $script:WaitPoll), a land waiter looks for
# such a holder whose session already has a GREEN tree for this repo and for which NO land/land-batch event
# has appeared since it took the ticket, and breaks it so this waiter can take the freed cap-1 lock.
# Journaled `land-autoreap`. A holder whose gate is NOT green is never touched: that may be a long gate.
function Invoke-LandWedgeReap($repo) {
  if ($script:ReadOnly) { return $false }
  $res = "land:$($repo.Name)"
  $live = @(Get-Live $res); if (-not $live) { return $false }
  $cap = Get-Capacity $res
  try { $null = Invoke-LandHoldAlert $res $repo.Name $live $cap } catch {}
  # Throughput 3 (ADR 0029, default OFF): a holder past landHoldTimeoutMin gives the lock up; this poll is then done.
  $tmoBroke = 0
  try { $tmoBroke = [int](Invoke-LandHoldTimeout $res $repo.Name $live $cap) } catch {}
  if ($tmoBroke -gt 0) { return $true }
  $did = $false
  foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
    if (-not $h.stale) { continue }                                # only within the stale window
    if (-not (Test-Alive $h)) { continue }                         # a dead pid is reaped by Get-Live already
    if (Test-HolderBusy $h $res) { continue }                      # B4: its own gate/push is in flight
    $sess = "$(P $h 'session' '')"; if (-not $sess) { continue }
    if (-not (Test-GreenBySession $repo.Name $sess)) { continue }   # gate not green -> could be a real long gate
    $since = ParseUtc $h.created
    $done = @(Read-Journal 0 $since $repo.Name | Where-Object { $ev = "$(JProp $_ 'event')"; ($ev -eq 'land' -or $ev -eq 'land-batch') -and ("$(JProp $_ 'resource')" -eq $res) })
    if ($done.Count) { continue }                                  # a land event exists -> the holder is progressing/finished
    $heldSec = [int][math]::Round(((Now) - $since).TotalSeconds)
    $reason = "gate is green but no land event appeared within the stale window; pid $($h.pid) is alive yet wedged ($($h.beatAgeMin) min since the last heartbeat)"
    Write-Journal @{ event = 'land-autoreap'; resource = $res; ticket = $h.id; holderSession = $sess; heldSec = $heldSec; staleMin = $h.beatAgeMin; reason = $reason; repo = $repo.Name }
    Remove-Ticket $h "land-autoreap: $reason" 'break'
    [Console]::Error.WriteLine("agentq: land-autoreap - broke wedged holder $($h.id) (session $sess, $($h.beatAgeMin) min stale, held $([math]::Round($heldSec / 60.0, 1)) min) on ${res} - its gate is green but nothing landed")
    $did = $true
  }
  # 2026-11-29: the STALE+green branch above never fires for a holder that is ALIVE, heartbeating, and
  # looping a gate that FAILS - which is indistinguishable from "a long gate" by design, so it held the
  # cap-1 lock indefinitely (measured today: 165 min, 16 waiters, 3 land-gate-failed events, nothing
  # landed; released only by a manual kill). Bound it: past the futile budget, with >=2 failed gate OR
  # push runs under this ticket and no land event, the holder is provably not making progress. A rejected
  # push counts too - since 2026-11-29 the gate is a superset of the hook, so the two are one class.
  if ($env:AGENTQ_NO_LAND_WEDGE_REAP -ne '1') {
    $futileMin = Get-LandFutileMin
    foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
      if ($h.stale) { continue }                                  # the stale branch above owns that case
      if (-not (Test-Alive $h)) { continue }
      $sess2 = "$(P $h 'session' '')"; if (-not $sess2) { continue }
      # B4c (2026-12-24): the budget runs from the GRANT, not the queue (Get-HolderSince), and only THIS
      # holder's own failures count: a failure row of THIS ticket (`ticket`), of a SINGLE topic (an absorbed
      # member's fault fails a batch, and the batch is bisected - that is not the holder looping), and never an
      # environment push failure (B5, exit 12) or an infra gate verdict (the runner, not the topic). Measured
      # 2026-12-24: 695af28f (granted 08:40:54Z) and 8334bffe (granted 08:43:18Z) were reaped as FUTILE within
      # minutes, for failures earlier holders had run while they still waited in the queue.
      $since2 = Get-HolderSince $h
      if (-not $since2) { continue }
      $heldMin = ((Now) - $since2).TotalMinutes
      if ($heldMin -lt $futileMin) { continue }
      if (Test-HolderBusy $h $res) { continue }                   # B4c: never while its gate or push runs
      $evs2 = @(Read-Journal 0 $since2 $repo.Name | Where-Object { "$(JProp $_ 'resource')" -eq $res })
      # A rejected PUSH is as fatal to progress as a failed gate, and until 2026-11-29 it was not counted
      # here: a holder whose gate stayed green while `.husky/pre-push` kept rejecting had no bound at all.
      $hid2 = "$($h.id)"
      $fails2 = @($evs2 | Where-Object {
          $e2 = "$(JProp $_ 'event')"
          ($e2 -eq 'land-gate-failed' -or $e2 -eq 'land-push-failed') -and "$(JProp $_ 'ticket')" -eq $hid2 -and
          "$(JProp $_ 'kind')" -notin 'infra', 'env' -and @(JProp $_ 'paths' | Where-Object { $_ }).Count -le 1
        }).Count
      if ($fails2 -lt 2) { continue }                             # fewer failures may still be a long gate
      if (@($evs2 | Where-Object { $e2 = "$(JProp $_ 'event')"; $e2 -eq 'land' -or $e2 -eq 'land-batch' }).Count) { continue }
      $heldSec2 = [int][math]::Round(((Now) - $since2).TotalSeconds)
      $reason2 = "held $([math]::Round($heldMin, 1)) min with $fails2 failed gate/push run(s) under this ticket and no land event - a futile loop, not a long gate"
      Write-Journal @{ event = 'land-autoreap'; resource = $res; ticket = $h.id; holderSession = $sess2; heldSec = $heldSec2; staleMin = $h.beatAgeMin; reason = $reason2; repo = $repo.Name }
      Remove-Ticket $h "land-autoreap: $reason2" 'break'
      [Console]::Error.WriteLine("agentq: land-autoreap - broke FUTILE holder $($h.id) (session $sess2, $fails2 failed gate/push run(s) in $([math]::Round($heldMin, 1)) min, no land event) on ${res}")
      $did = $true
    }
  }
  # 2026-11-29 (crash-recovery): the STALLED branch. An alive holder that journals NOTHING on this resource
  # and whose process tree burns no CPU is not "a long gate" - it is parked (a console that died with its
  # VS Code window blocks the next write, and the script holds the cap-1 lock forever). Both other branches
  # miss it for the reasons in the note above. Reap it, journaled, with the evidence that proves it.
  if ($env:AGENTQ_NO_LAND_WEDGE_REAP -ne '1') {
    $stallMin = Get-LandStallMin
    foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
      $reason3 = Get-StalledHolderReason $h $res $stallMin
      if (-not $reason3) { continue }
      $heldSec3 = [int][math]::Round(((Now) - (ParseUtc $h.created)).TotalSeconds)
      Write-Journal @{ event = 'land-autoreap'; resource = $res; ticket = $h.id; holderSession = "$(P $h 'session' '')"; heldSec = $heldSec3; staleMin = $h.beatAgeMin; reason = $reason3; repo = $repo.Name }
      Remove-Ticket $h "land-autoreap: $reason3" 'break'
      [Console]::Error.WriteLine("agentq: land-autoreap - broke STALLED holder $($h.id) on ${res} - $reason3")
      $did = $true
      break
    }
  }
  $did
}
# One land slot per repo: pick the topic's not-yet-upstream commits onto origin/<onto>, resolve the
# documented conflicts, gate, push (never forced), notify running releases. Exit 0 landed / already
# landed, 5 conflict, 6 gate failed, 7 push refused, 8 CHANGELOG grew > 1.5x (refused before push),
# 9 repo land-finalize refused, 10 the merged result's lockfile could not be installed in the land slot,
# 3 busy/remote kept moving. With batching (above) the same codes apply
# per topic; an absorbed waiter exits with its topic's code.
# After each push the pushed tree's scripts/post-land.ps1 is started detached (Start-PostLand, ADR 0008);
# it never changes these codes.
function Reap-LandedBranch {
  # Reap the SOURCE remote branch once a land PUSHED its content to $Target (2026-11-24). `agentq publish`
  # mints a `publish/<session>-<ts>` topic and nothing ever deleted it: origin held 466 of them and 201
  # were provably already merged into main (every commit's patch-id present). Reap ONLY an auto-generated
  # `publish/*` topic - a human-named branch is never touched, the land target is never touched, and a
  # branch a working slot is on is left alone. `--no-verify`: husky's CLIENT pre-push runs
  # scripts/ci/check-rollout-vm-hardening.mjs, a CODE gate that cannot apply to deleting a ref (verified:
  # the push is refused without it). Any delete failure is journaled and NEVER fails the land.
  param([string]$Top, [string]$Target, [string]$BranchName, [string]$RepoName, [string[]]$Occupied)
  if (-not $BranchName) { return }
  if ($BranchName -notmatch '^publish/') { Write-Output "kept ${BranchName}: not auto-generated"; return }
  if ($BranchName -eq $Target) { Write-Output "kept ${BranchName}: is the land target"; return }
  if (@($Occupied) -contains $BranchName) { Write-Output "kept ${BranchName}: a working slot is on it"; return }
  $out = @(Invoke-GitNet @('-C', $Top, 'push', '--no-verify', '-q', 'origin', '--delete', $BranchName) -TimeoutSec (Get-GitPushTimeoutSec))
  if ($LASTEXITCODE) {
    Write-Journal @{ event = 'land-reap-failed'; resource = "land:$RepoName"; branch = $BranchName; onto = $Target; reason = ((@($out) | Select-Object -Last 4) -join ' | ').Trim(); repo = $RepoName }
    Write-Output "kept ${BranchName}: delete failed - $((@($out) | Select-Object -Last 1))"
    return
  }
  Write-Journal @{ event = 'land-reap'; resource = "land:$RepoName"; branch = $BranchName; onto = $Target; repo = $RepoName }
  Write-Output "reaped $BranchName (landed into $Target)"
}
# 2026-11-25: one land held land:codai for 24+ min of which the gate was 67 s - the whole wait was the
# queue, and the summary said only "landed". An agent cannot tell "my tree is slow" from "the machine is
# busy" without the split, and the wrong conclusion is a bigger gate timeout or a bypass. Gate seconds and
# run count come from the accumulator (a bisect pays several), the queue wait from the ticket's own
# queued->acquired window.
function Format-LandTiming {
  param($QueuedAt, $AcquiredAt)
  if (-not $QueuedAt) { return $null }
  $gateSec = if ($script:LandAcc) { [int]$script:LandAcc.gateSec } else { 0 }
  $runs = if ($script:LandAcc) { [int]$script:LandAcc.gateRuns } else { 0 }
  $queueSec = if ($AcquiredAt) { [int][math]::Round(($AcquiredAt - $QueuedAt).TotalSeconds) } else { 0 }
  $totalSec = [int][math]::Round(((Now) - $QueuedAt).TotalSeconds)
  $qm = [math]::Round($queueSec / 60.0, 1)
  $tm = [math]::Round($totalSec / 60.0, 1)
  return "land: queue $qm min, gate $gateSec s in $runs run(s), total $tm min"
}
# 2026-12-11: a land must PRODUCE a change. If, after the picks (and the optional finalize commit),
# HEAD is still the land target, `git push HEAD:$Onto` is an "Everything up-to-date" no-op that exits
# 0 - so the land reported "landed <branch> @ <main sha>" and REAPED the branch while nothing was
# pushed: a silent loss of the topic's content (measured twice on 2026-12-11, codai: picks went
# non-empty yet the tree was unchanged). Test-LandNoop is the fail-closed predicate: both shas known
# and equal => the push would change nothing, so the land must refuse instead of "landing".
function Test-LandNoop([string]$headSha, [string]$ontoSha) {
  return [bool]($headSha -and $ontoSha -and ($headSha -eq $ontoSha))
}
# Ends a land heartbeat job WITHOUT the asynchronous stop. PowerShell 7.6 (issue #28299, open): Stop-Job stops a
# ThreadJob on a new thread, and when that stop meets a pipeline being disposed - the beat's own short-lived inner
# pipelines, or the beat ending by itself because its ticket is gone (B4) - PipelineProcessor.Stop() throws
# ObjectDisposedException there, unhandled, and the WHOLE process dies after its work: release full run #7 had a land
# that had landed and pushed exit 0xE0434352. The beat waits on $Stop instead of sleeping, so setting it ends the job
# by itself (Completed) within milliseconds; only a job that does not end in 10 s is stopped the old way.
function Stop-HeartbeatJob($Job, $Stop) {
  if (-not $Job) { return }
  try { if ($Stop) { $Stop.Set() } } catch { }
  $null = Wait-Job $Job -Timeout 10 -ErrorAction SilentlyContinue
  if ("$($Job.State)" -notin 'Completed', 'Failed', 'Stopped') { Stop-Job $Job -ErrorAction SilentlyContinue }
  Remove-Job $Job -Force -ErrorAction SilentlyContinue
}
# ---- release-slot-at-land-queue (2026-12-25, coordinator ba444d3f; ADR 0017 addendum) -----------------------
# A land queues for minutes to hours, and its source slot stayed leased the whole time although the land no longer
# needs it: the pre-gate runs before the ticket, the in-lock gate and the merge run in the `land` slot. With config
# landReleaseSlot.<repo> on (off by default; ON for codai), the caller's own TASK lease is released the moment its
# land ticket is queued - only when nothing can be lost:
#   - no -KeepSlot: an agent that keeps building a stacked branch in the same slot after `agentq land` passes it;
#   - a TASK lease of this session (never pinned, scratch or machinery);
#   - the slot is ON refs/heads/<topic>, and HEAD == origin/<topic> after a one-ref fetch: the work is on origin;
#   - the tree is clean, untracked files included.
# The release is the unlease path (Backup-Slot - nothing to save on a clean tree - then the record), journalled
# `land-slot-released` {slot, branch, sha, ticket}; when the config is on and a condition fails, `land-slot-kept`
# {slot, why}. A marker beside the lease file (<slot>.landreleased) lets B1 count a write the SAME session then
# tries in that slot within 30 min (slot-write-refused afterLandRelease): more than a handful and the default is
# revisited (coordinator).
function Get-LandReleaseSlotOn([string]$repoName) {
  # Fail closed: only a JSON boolean true turns it on - [bool]'false' is $true in PowerShell.
  $c = Get-Config
  if (-not $c.ContainsKey('landReleaseSlot')) { return $false }
  $m = $c['landReleaseSlot']
  if ($m -is [System.Collections.IDictionary]) { $m = if ($m.Contains($repoName)) { $m[$repoName] } else { $null } }
  ($m -is [bool]) -and $m
}
function Get-LandReleaseMarkFile([string]$repoName, [string]$slot) { Join-Path (Join-Path $LDir $repoName) "$slot.landreleased" }
# The marker of a land release of this slot by THIS session within the last 30 min, or $null.
function Get-LandReleaseMark([string]$repoName, [string]$slot) {
  $mf = Get-LandReleaseMarkFile $repoName $slot
  if (-not [IO.File]::Exists($mf)) { return $null }
  $m = Read-JsonFile $mf
  if (-not $m -or $m -is [string] -or "$(P $m 'session' '')" -ne "$Session") { return $null }
  $ago = ((Now) - (ParseUtc (P $m 'at' ''))).TotalMinutes
  if ($ago -lt 0 -or $ago -gt 30) { return $null }
  $m | Add-Member -NotePropertyName minAgo -NotePropertyValue ([math]::Round($ago, 1)) -Force -PassThru
}
function Invoke-LandReleaseSlot($lease, $repoInfo, [string]$branch, $ticket) {
  if (-not $lease -or -not (Get-LandReleaseSlotOn $repoInfo.Name)) { return $null }
  $p = "$(P $lease 'path' '')"; $sl = "$(P $lease 'slot' '')"
  $why = $null
  if ($KeepSlot) { $why = '-KeepSlot: the caller keeps building in this slot' }
  elseif ("$(P $lease 'role' '')" -ne 'task') { $why = "a $(P $lease 'role' '') lease is never released by a land (task leases only)" }
  elseif (-not (Test-LeaseMine $lease)) { $why = 'the source lease is not this session''s own' }
  elseif (-not $p -or -not (Test-Path -LiteralPath $p)) { $why = 'the slot directory is missing' }
  else {
    $head = "$(& git -C $p symbolic-ref -q HEAD 2>$null)".Trim()
    if ($head -ne "refs/heads/$branch") { $why = "the slot is on $(if ($head) { $head } else { 'a detached HEAD' }), not refs/heads/$branch" }
    else {
      $null = @(Invoke-GitNet @('-C', $p, 'fetch', '-q', 'origin', "+refs/heads/${branch}:refs/remotes/origin/$branch") -TimeoutSec 60)
      if ($LASTEXITCODE) { $why = "the one-ref fetch of origin/$branch failed (exit $LASTEXITCODE) - the work is not proven to be on origin" }
      else {
        $hs = "$(& git -C $p rev-parse -q --verify HEAD 2>$null)".Trim()
        $os = "$(& git -C $p rev-parse -q --verify "refs/remotes/origin/$branch" 2>$null)".Trim()
        if (-not $hs -or $hs -ne $os) { $why = "HEAD $(Short $hs 12) is not origin/$branch $(Short $os 12) - the work is not all on origin" }
        elseif (-not (Test-GitClean $p)) { $why = 'the tree is not clean (modified, staged or untracked files)' }
      }
    }
  }
  if ($why) {
    Write-Journal @{ event = 'land-slot-kept'; resource = "slot:$($repoInfo.Name):$sl"; slot = $sl; branch = $branch; ticket = "$(P $ticket 'id' '')"; why = $why; repo = $repoInfo.Name }
    return $null
  }
  $r = "released at land queue (landReleaseSlot): $branch is on origin at $(Short $hs 12), ticket $(P $ticket 'id' '')"
  try { $ref = Backup-Slot $p $repoInfo.Name $sl $r }
  catch {
    Write-Journal @{ event = 'land-slot-kept'; resource = "slot:$($repoInfo.Name):$sl"; slot = $sl; branch = $branch; ticket = "$(P $ticket 'id' '')"; why = "backup failed: $($_.Exception.Message)"; repo = $repoInfo.Name }
    return $null
  }
  $null = Remove-LeaseRecord $lease 'unlease' $r $ref
  try { Write-JsonAtomic (Get-LandReleaseMarkFile $repoInfo.Name $sl) @{ session = "$Session"; at = (Iso (Now)); ticket = "$(P $ticket 'id' '')"; branch = $branch; sha = $hs; leaseId = "$(P $lease 'leaseId' '')" } } catch { }
  Write-Journal @{ event = 'land-slot-released'; resource = "slot:$($repoInfo.Name):$sl"; slot = $sl; branch = $branch; sha = $hs; ticket = "$(P $ticket 'id' '')"; leaseId = "$(P $lease 'leaseId' '')"; repo = $repoInfo.Name }
  # Returned, not written: Invoke-Land captures this result, and a Write-Output here would be captured with it.
  [pscustomobject]@{ path = $p; slot = $sl; repo = $repoInfo.Name; branch = $branch; sha = $hs
    message = "land: released your slot $($repoInfo.Name)/$sl at queue time - $branch is on origin at $(Short $hs 12) and the tree was clean. To keep working on it: agentq lease -Repo $($repoInfo.Name) -Branch $branch -Purpose '<why>'. Stacking another branch on this one in the same slot? Pass -KeepSlot to agentq land." }
}
# A land never pushes past the repo's hooks (2026-12-25, coordinator ba444d3f). EB3's wave-2 land helper leaked HUSKY=0
# into `agentq land`; husky 9 then exits 0 before running any hook (.husky/_/h: `[ "${HUSKY-}" = "0" ] && exit 0`), so
# the push to main skipped the very pre-push gates that check the exact tree. The switches are removed from THIS
# process's environment before anything runs (the caller's shell keeps its own) and the removal is journalled:
# husky's HUSKY=0 and HUSKY_SKIP_HOOKS, SKIP_HOOKS, lefthook's LEFTHOOK=0, and a core.hooksPath injected through
# GIT_CONFIG_PARAMETERS or GIT_CONFIG_COUNT/KEY_n/VALUE_n. Returns the names removed.
function Clear-LandHookBypass([string]$repoName) {
  $gone = @()
  if ("$env:HUSKY" -eq '0') { Remove-Item Env:\HUSKY -ErrorAction SilentlyContinue; $gone += 'HUSKY=0' }
  foreach ($n in 'HUSKY_SKIP_HOOKS', 'SKIP_HOOKS') { if ([Environment]::GetEnvironmentVariable($n)) { Remove-Item "Env:\$n" -ErrorAction SilentlyContinue; $gone += $n } }
  if ("$env:LEFTHOOK" -match '^(0|false|no|off)$') { Remove-Item Env:\LEFTHOOK -ErrorAction SilentlyContinue; $gone += 'LEFTHOOK=0' }
  if ("$env:GIT_CONFIG_PARAMETERS" -match '(?i)core\.hookspath') { Remove-Item Env:\GIT_CONFIG_PARAMETERS -ErrorAction SilentlyContinue; $gone += 'GIT_CONFIG_PARAMETERS (core.hooksPath)' }
  $cnt = 0
  if ([int]::TryParse("$env:GIT_CONFIG_COUNT", [ref]$cnt) -and $cnt -gt 0) {
    $hp = @(0..($cnt - 1) | Where-Object { "$([Environment]::GetEnvironmentVariable("GIT_CONFIG_KEY_$_"))" -match '(?i)^core\.hookspath$' })
    if ($hp.Count) {
      foreach ($k in 0..($cnt - 1)) { Remove-Item "Env:\GIT_CONFIG_KEY_$k", "Env:\GIT_CONFIG_VALUE_$k" -ErrorAction SilentlyContinue }
      Remove-Item Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
      $gone += 'GIT_CONFIG_COUNT/KEY/VALUE (core.hooksPath)'
    }
  }
  if ($gone.Count) {
    Write-Journal @{ event = 'land-env-scrubbed'; resource = "land:$repoName"; vars = @($gone); reason = 'a land pushes through the repo''s real hooks; these switches would have skipped them'; repo = $repoName }
  }
  $gone
}
function Invoke-Land {
  $repo = Get-RepoInfo $RepoArg
  Assert-ExpectedRepo $repo
  if (-not $repo -or -not $Branch -or -not $Onto) { throw 'agentq land -Branch <topic> -Onto <dev|main> [-Gate "<cmd>"] -Purpose "why"' }
  $scrubbed = @(Clear-LandHookBypass $repo.Name)
  if ($scrubbed.Count) { Write-Output "land: removed $($scrubbed -join ', ') from this land's environment - its push runs the repo's real hooks (a land never skips them)" }
  Assert-SharedCloneWriteAllowed $repo 'land'
  $why = if ($Purpose) { $Purpose } else { "land $Branch -> $Onto" }
  $main = Get-MainTop $repo
  $res = "land:$($repo.Name)"
  $script:LandSrcSlot = $null; $script:LandSrcReleased = $null
  # C) 2026-11-23: the `land` slot is <wtroot>/<repoName>/land - ONE per repo NAME - and it is a worktree
  # of whichever clone created it. A land started from a DIFFERENT clone of the same repo (e.g. a scratch
  # clone at E:\gh\.r5clone\push\codai) resolves $main to that clone, and Initialize-Slot then dies inside
  # the ticket with "directory exists but is not a worktree of $main". Detect it EARLY and refuse, naming
  # the clone that owns the slot - never silently use another clone's slot. Deriving a per-clone slots root
  # is NOT safe here: leases and Get-SlotPath key slots by repo NAME, so a slot inside the other clone would
  # collide in the lease registry with this clone's land slot.
  $own = Test-LandCloneOwnsSlot $repo $main
  if ($own) {
    Write-Journal @{ event = 'land-wrong-clone'; resource = $res; branch = $Onto; clone = "$main"; owner = "$($own.owner)"; slot = "$($own.slot)"; reason = "this land resolved the clone $main, but the land slot $($own.slot) belongs to $($own.owner)"; repo = $repo.Name }
    # NB: no backticks inside this double-quoted string - a backtick starts an escape sequence there
    # (`a is BEL), so the recipes are quoted with single quotes.
    [Console]::Error.WriteLine("land: REFUSED - this land runs against the clone $main, but the land slot $($own.slot) belongs to the clone $($own.owner). Using it would move another clone's worktree. Nothing queued, nothing pushed.`n  Two working recipes:`n   (1) land from a leased slot of $($own.owner): there run 'agentq lease -Role scratch -Purpose <why>', cd into the printed path, then 'agentq land -Branch $Branch -Onto $Onto -Purpose <why>';`n   (2) publish the topic instead, from the clone you are in: 'agentq publish -Paths a,b -Message <type>(scope): msg -Purpose <why> -Base origin/main -Land'.")
    $script:LandExit = 3
    return
  }
  Assert-NotMarked $res
  # ADR-0303 A (brivio): a repo may declare its default land gate in config (`landGate: { repo: cmd }`),
  # so every land runs it without each agent remembering -Gate. `-Gate none` opts out, journaled.
  if (-not $Gate) {
    $lg = (Get-Config)['landGate']
    if ($lg -and $lg.ContainsKey($repo.Name) -and "$($lg[$repo.Name])") { $Gate = "$($lg[$repo.Name])"; Write-Output "land: default gate for $($repo.Name): $Gate" }
  } elseif ($Gate -eq 'none') {
    Write-Journal @{ event = 'land-gate-skipped'; resource = $res; branch = $Branch; reason = $why; repo = $repo.Name }
    $Gate = $null
  }
  # Visibility for the ungated majority: the 2026-11-21 readiness pass found 94 of 95 repos declare no
  # `landGate` and 80 of them have no pre-push hook either, so their lands merge and push with NO check
  # at all. Nothing is refused (an ungated land still beats a land that never happens) - but it is said
  # out loud and journaled, because a silent ungated land is how a broken tree reaches other agents.
  if (-not $Gate) {
    Write-Journal @{ event = 'land-ungated'; resource = $res; branch = $Branch; onto = $Onto; reason = $why; repo = $repo.Name }
    [Console]::Error.WriteLine("land: NO GATE for $($repo.Name) - $Branch -> $Onto will be merged and pushed unchecked. Close it once: add  `"landGate`": { `"$($repo.Name)`": `"<cmd>`" }  to bin/agentq-config.json (or pass -Gate `"<cmd>`").")
  }
  # W2-6: refuse BEFORE queueing when the topic cannot merge onto the current tip (outside the files the
  # land resolver/finalizer handle). Saves the whole queue wait + slot setup of a land that ends in exit 5.
  # The precheck MUST judge the SAME ref land will merge: Resolve-LandRef (below, used by the pre-gate and
  # the merge) prefers the LOCAL tip refs/heads/<branch>, which after a rebase in the slot is a clean
  # descendant while the PUSHED tip is still the pre-rebase, conflicting commit. Reading the remote ref
  # here refused exactly the correctly-rebased branch (brivio 2026-11-21, docs/DEV_PERFORMANCE.md) and
  # told the user to rebase what they had already rebased. Judging a ref land does not merge is worse than
  # no precheck: it either false-refuses (this bug) or false-passes and still ends in exit 5 in the slot.
  Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', $Onto) | Out-Null
  # B3 (2026-12-24): refresh the TOPIC as well - `publish` pushes the real commit to origin only, so the
  # remote-tracking ref is the one that can be stale here. A src-only refspec obeys the clone's configured
  # mapping (a narrowed remote.origin.fetch keeps its ref untouched, test-land-pregate-stale-ref S2); a topic
  # that is not on origin at all just fails the fetch, which is fine.
  Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin', $Branch) | Out-Null
  if ($Ref) {
    $refSha = "$(& git -C $main rev-parse --verify -q "$Ref^{commit}" 2>$null)".Trim()
    if (-not $refSha) { [Console]::Error.WriteLine("land: -Ref $Ref does not name a commit in $main (fetched origin/$Branch first). Nothing queued."); $script:LandExit = 2; return }
    if (-not $WhatIf) { Write-Journal @{ event = 'land-ref-explicit'; resource = $res; branch = $Branch; ref = $Ref; sha = $refSha; reason = $why; repo = $repo.Name } }
    Write-Output "land: landing the explicit tip $Ref ($(Short $refSha 12)) for $Branch"
    $preRef = $Ref
  } else {
    $preTopic = Resolve-LandTopic $main $Branch
    if ($preTopic.kind -eq 'diverged') {
      if ($WhatIf) {
        Write-Output "land -WhatIf: $Branch -> origin/$Onto"
        Write-Output "  REFUSED before the queue: the local branch ($(Short $preTopic.local 12), $($preTopic.localOnly) unlanded) and origin/$Branch ($(Short $preTopic.remote 12), $($preTopic.remoteOnly) unlanded) diverged - choose one with -Ref refs/heads/$Branch or -Ref refs/remotes/origin/$Branch"
        Write-Output '  (dry run: no ticket, no slot, no gate, nothing pushed)'
        $script:LandExit = 0; return
      }
      Write-LandDivergedRefusal $preTopic $Branch $Onto $repo.Name $res
      $script:LandExit = 5; return
    }
    $preRef = $preTopic.ref
    if ($preTopic.note) {
      Write-Output "land: $($preTopic.note)"
      if (-not $WhatIf) { Write-Journal @{ event = 'land-topic-ref'; resource = $res; branch = $Branch; chosen = $(if ("$($preTopic.ref)" -like 'refs/remotes/*') { 'remote' } else { 'local' }); kind = $preTopic.kind; local = "$($preTopic.local)"; remote = "$($preTopic.remote)"; reason = $preTopic.note; repo = $repo.Name } }
    }
  }
  if ($preRef) {
    $preEmpty = Get-LandEmptyRefusal $main $Branch $preRef
    if ($preEmpty) {
      if ($WhatIf) {
        Write-Output "land -WhatIf: $Branch ($preRef) -> origin/$Onto"
        Write-Output "  REFUSED before the queue: $preRef has nothing to land but origin/$Branch has $($preEmpty.count) unlanded commit(s) - land it with -Ref refs/remotes/origin/$Branch"
        Write-Output '  (dry run: no ticket, no slot, no gate, nothing pushed)'
        $script:LandExit = 0; return
      }
      Write-LandEmptyRefusal $preEmpty $Branch $preRef $Onto $repo.Name $res
      $script:LandExit = 5; return
    }
  }
  # B5 (2026-12-24): a caller whose PROCESS cannot run the repo's pre-push toolchain (a restricted token, os error
  # 448 - a host mitigation, never bypassed) cannot land a topic whose push makes the hook run it: the push fails
  # with an environment error after the whole queue wait (measured 2026-12-24: four sessions). Refuse up front with
  # the environment code - nothing queued, nothing quarantined. AGENTQ_LAND_TOOLCHAIN_PROBE=0 skips the probe.
  if ($preRef -and -not $WhatIf) {
    $callerEnv = Test-LandToolchainRestricted @($main, (Get-SlotPath $repo.Name 'land'), (Get-Location).Path)
    if ($callerEnv) {
      $ownTc = @(Get-LandToolchainPaths $repo.Name $main $Onto $preRef)
      if ($ownTc.Count -and (Get-LandPushVerdictCheck $repo.Name)) {
        # B5': the repo's hook accepts this push on the gate verdict recorded for the exact pushed tree, so the land
        # proceeds; the push itself is checked for that verdict (Invoke-LandSet) and goes only on it.
        Write-Journal @{ event = 'land-push-env-deferred'; resource = $res; branch = $Branch; paths = @($ownTc | Select-Object -First 5); reason = "this process cannot run the repo's pre-push toolchain ($callerEnv) and $Branch touches it; the repo's hook accepts a push on the gate verdict recorded for the exact pushed tree (landPushVerdictCheck), so the land proceeds and its push is checked for one"; repo = $repo.Name }
        Write-Output "land: this process cannot run $($repo.Name)'s pre-push toolchain ($callerEnv) and $Branch touches it - landing anyway: the push goes only on the gate verdict recorded for the exact pushed tree (landPushVerdictCheck)"
      } elseif ($ownTc.Count) {
        Write-Journal @{ event = 'land-push-env-refused'; resource = $res; branch = $Branch; exit = 12; paths = @($ownTc | Select-Object -First 5); reason = "this process cannot run the repo's pre-push toolchain ($callerEnv) and $Branch touches it"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: REFUSED (exit 12) - this process cannot run $($repo.Name)'s pre-push toolchain ($callerEnv), and $Branch touches $(@($ownTc | Select-Object -First 3) -join ', '), so its push would fail in the hook with an environment error after the whole queue wait. Nothing queued, nothing pushed, nothing quarantined. Land it from a session whose process can run the toolchain (another agent, or the coordinator); never disable the host mitigation to get past it.")
        $script:LandExit = 12; return
      }
    }
  }
  # ONE read of the repo's regenerated surfaces for BOTH filters below (the conflict list and the
  # stale-base one). Hoisted out of the precheck branch on purpose: the stale-base filter also uses it, and
  # a variable that only exists on one path is how the two copies of this rule drifted apart in the first
  # place (2026-12-16, see Get-LandResolverPatterns).
  $resolvePats = Get-LandResolverPatterns $repo.Name
  # -WhatIf (2026-12-16, owner-ticked): the PRECHECK VERDICT, printed, with nothing queued - no ticket, no
  # slot, no gate. Before this the only way to learn "would this land be refused, and on what" was to run a
  # real land and pay its whole setup: the refusing agent of the frontiers defect spent a land attempt (and
  # its explanation) on exactly that question. It also runs when AGENTQ_LAND_NO_PRECHECK=1 is set, because
  # asking is the point - the env var silences the REFUSAL, not the answer.
  if ($preRef -and ((-not $env:AGENTQ_LAND_NO_PRECHECK) -or $WhatIf)) {
    $preWhere = if ($preRef -like 'refs/heads/*') { 'local tip' } else { 'pushed tip' }
    $mt = @(& git -C $main merge-tree --write-tree --name-only --no-messages "origin/$Onto" $preRef 2>$null | ForEach-Object { "$_" })
    if ($WhatIf) {
      $mtCode = $LASTEXITCODE
      $confPaths = @($mt | Select-Object -Skip 1 | Where-Object { $_ })
      $skipped = @($confPaths | Where-Object { Test-LandResolverPath $_ $resolvePats })
      $hardWhat = @($confPaths | Where-Object { -not (Test-LandResolverPath $_ $resolvePats) })
      Write-Output "land -WhatIf: $Branch ($preWhere $preRef) -> origin/$Onto"
      if ($mtCode -ne 1) {
        Write-Output "  verdict: MERGES CLEAN (merge-tree exit $mtCode) - a real land would queue and run the gate."
      } else {
        Write-Output "  conflicts: $(if ($confPaths.Count) { $confPaths -join ', ' } else { '(none named)' })"
        if ($skipped.Count) { Write-Output "  the repo's land resolver regenerates: $($skipped -join ', ') - NOT a refusal (the land rewrites those at land time)" }
        if ($hardWhat.Count) { Write-Output "  REFUSED before the queue: $($hardWhat -join ', ') - resolve those on $Branch (rebase onto origin/$Onto), or declare them under landResolverPaths.$($repo.Name) if the resolver regenerates them" }
        else { Write-Output '  verdict: NOT refused - a real land would queue and let the resolver run.' }
      }
      Write-Output '  (dry run: no ticket, no slot, no gate, nothing pushed)'
      $script:LandExit = 0
      return
    }
    if ($LASTEXITCODE -eq 1) {
      # A conflict on a surface the repo's land RESOLVER regenerates is not a conflict to refuse: the
      # resolver rewrites that file at land time, so refusing here sends the topic AWAY from the code that
      # would have fixed it (2026-12-16, see Get-LandResolverPatterns).
      $hard = @($mt | Select-Object -Skip 1 | Where-Object { $_ -and -not (Test-LandResolverPath $_ $resolvePats) })
      if ($hard.Count) {
        Write-Journal @{ event = 'land-precheck-conflict'; resource = $res; branch = $Onto; ref = $preRef; paths = $hard; reason = "$Branch ($preWhere) conflicts with origin/$Onto before queueing"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: $Branch ($preWhere $preRef) does not merge onto origin/$Onto (conflicts: $($hard -join ', ')). Nothing queued. Resolve those files on $Branch (rebase it onto origin/$Onto if origin/$Onto moved) and land again.")
        # NAME the resolver when the repo has one: a repeated refusal on the SAME paths is usually a
        # resolver surface nobody declared, and the topic is then sent away from the code that fixes it
        # (2026-12-16 - frontiers-index refused every concurrent land this way).
        if (Test-Path -LiteralPath (Join-Path $main 'scripts\land-resolve.ps1')) {
          [Console]::Error.WriteLine("  note: $($repo.Name) has scripts/land-resolve.ps1 and this precheck only skips the surfaces it KNOWS. If the resolver regenerates any of the paths above, declare them once in bin/agentq-config.json as  `"landResolverPaths`": { `"$($repo.Name)`": [`"<path>`", ...] }  (the resolver's own surfaces array is that list) and land again - do not hand-resolve a file the land rewrites.")
        }
        $script:LandExit = 5; return
      }
    }
    # 2026-11-27: a topic whose TIP is a merge of origin/<onto> back into itself can carry a hand
    # resolution that silently REVERTS origin/<onto>'s content (dropped a file, or rolled a file back to
    # an older version) with NO conflict for the check above to see - `merge-tree` reports a clean merge
    # and the branch would land and undo origin. The naive rule - "the topic contains a merge whose parent
    # is already an ancestor of origin/<onto>" - is a FALSE POSITIVE generator: merging origin/main into a
    # branch and later letting main advance is legitimate and `merge-base --is-ancestor` is true for it.
    # Refined signal: scrutinise ONLY a merge tip; ONLY paths where origin/<onto> still agrees with the
    # merge base (main did not move that path since the two sides diverged); ONLY a RESOLUTION that
    # DEVIATED from the clean auto-merge of the tip's own parents (so an ordinary forward edit the topic
    # carried in, which the auto-merge reproduces, is not accused); and ONLY where the resolution actually
    # DROPPED origin's bytes (every line origin has is gone). AGENTQ_LAND_NO_STALEBASE=1 escapes it.
    if (-not $env:AGENTQ_LAND_NO_STALEBASE) {
      $tipLine = @(& git -C $main rev-list --no-walk --parents -1 $preRef 2>$null | ForEach-Object { "$_" })
      $tipTokens = @("$($tipLine -join ' ')".Split(' ', [StringSplitOptions]::RemoveEmptyEntries))
      if ($tipTokens.Count -ge 3) {
        $par = @($tipTokens | Select-Object -Skip 1)
        $onMain = @(); foreach ($q in $par) { & git -C $main merge-base --is-ancestor $q "origin/$Onto" 2>$null; if ($LASTEXITCODE -eq 0) { $onMain += $q } }
        if ($onMain.Count -ge 1) {
          $baseSha = @(& git -C $main merge-base "origin/$Onto" $preRef 2>$null | ForEach-Object { "$_" } | Select-Object -First 1)
          $cleanTree = @(& git -C $main merge-tree --write-tree --no-messages $par[0] $par[1] 2>$null | ForEach-Object { "$_" } | Select-Object -First 1)
          $offend = @()
          foreach ($ln in @(& git -C $main diff-tree -r --name-status "origin/$Onto" $mt[0] 2>$null | ForEach-Object { "$_" })) {
            $f = $ln -split "`t"
            if ($f.Count -lt 2) { continue }
            $st = "$($f[0])".Trim(); $p = "$($f[1])".Trim()
            if ($st -ne 'M' -and $st -ne 'D') { continue }
            if (Test-LandResolverPath $p $resolvePats) { continue }
            $oP = "$(& git -C $main rev-parse --verify -q "origin/${Onto}:$p" 2>$null)".Trim()
            if (-not $oP) { continue }
            $bP = "$(& git -C $main rev-parse --verify -q "${baseSha}:$p" 2>$null)".Trim()
            if ($bP -ne $oP) { continue }
            $rP = "$(& git -C $main rev-parse --verify -q "${preRef}:$p" 2>$null)".Trim()
            if ($rP -eq $oP) { continue }
            # $cP must ALWAYS be defined: it is read below, and without this it would survive from the previous
            # loop iteration whenever merge-tree produced no tree.
            $cP = ''; if ($cleanTree) { $cP = "$(& git -C $main rev-parse --verify -q "${cleanTree}:$p" 2>$null)".Trim(); if ($cP -eq $rP) { continue } }
            # Measured 2026-11-28/29: `& git cat-file -p <sha>` can come back as ONE multi-line string rather
            # than an array of lines, so every set below must be built by join+split. With the raw form both
            # sets held a single bogus key and the guard refused EVERY path that reached it - a pure
            # false-positive generator, not the test this block describes.
            $rLines = @{}; foreach ($l in ((& git -C $main cat-file -p $rP 2>$null) -join "`n" -split "`n")) { $t = "$l".Trim(); if ($t) { $rLines[$t] = $true } }
            # ...and only the lines the CLEAN AUTO-MERGE kept OUTSIDE a conflict hunk count. Inside a
            # `<<<<<<< ... >>>>>>>` block the merge decided NOTHING - a resolution must choose a side - so a line
            # that appears there only as a conflict side or as a diff3 base line is NOT evidence that the
            # resolution dropped origin's content. Without this, the ordinary "merge main into my topic"
            # workflow (the topic replaces a line of a file that ALSO conflicted elsewhere) was refused with
            # "drops content origin/main still has" - the 2026-11-28 false positive.
            $cLines = @{}; if ($cP) { $inConf = $false; foreach ($l in ((& git -C $main cat-file -p $cP 2>$null) -join "`n" -split "`n")) { $t = "$l".Trim(); if ($t.StartsWith('<<<<<<<')) { $inConf = $true; continue }; if ($t.StartsWith('>>>>>>>')) { $inConf = $false; continue }; if ($inConf -or -not $t) { continue }; $cLines[$t] = $true } }
            $kept = $true; foreach ($l in ((& git -C $main cat-file -p $oP 2>$null) -join "`n" -split "`n")) { $t = "$l".Trim(); if (-not $t) { continue }; if ($cLines.Count -and -not $cLines.ContainsKey($t)) { continue }; if (-not $rLines.ContainsKey($t)) { $kept = $false; break } }
            if ($kept) { continue }
            $offend += $p
          }
          $offend = @($offend | Select-Object -Unique)
          if ($offend.Count) {
            Write-Journal @{ event = 'land-stale-base'; resource = $res; branch = $Onto; ref = $preRef; paths = $offend; reason = "$Branch ($preWhere) is a merge of origin/$Onto into itself whose resolution drops content origin/$Onto still has"; repo = $repo.Name }
            [Console]::Error.WriteLine("land: REFUSED - $Branch ($preWhere $preRef) merges origin/$Onto back into itself but its resolution drops content origin/$Onto still has: $($offend -join ', '). Nothing queued. That merge reverted origin/$Onto; re-merge origin/$Onto and keep its bytes on those paths (or rebase $Branch onto origin/$Onto), then land again. To land it as-is anyway, set AGENTQ_LAND_NO_STALEBASE=1.")
            $script:LandExit = 5; return
          }
        }
      }
    }
  }
  # OQ-002: run the gate on the rebased result in the caller's slot BEFORE taking the land ticket.
  if ($Gate) {
    $pgRef = Resolve-LandRef $main $Branch
    if ($pgRef) {
      # finally, not a release at the end of Invoke-LandPregate: it has several return paths (skips, a green
      # ledger hit, a red gate).
      try { Invoke-LandPregate $repo $main $pgRef } finally { Release-PregateSlot $null $repo.Name 'pre-gate done' }
      if ($script:PregateResult -eq 'failed') { $script:LandExit = 6; return }
      # B) A fresh, PASSING pre-gate lifts the quarantine: the topic comes back on its own turn the moment
      # its tree is green. Only a real pre-gate run clears it (a skip, or -Gate none, leaves it set).
      if ($script:PregateResult -eq 'ok') {
        $qprev = Test-LandQuarantined $repo.Name $Branch
        if ($qprev) {
          [void](Clear-LandQuarantine $repo.Name $Branch)
          Write-Journal @{ event = 'land-quarantine-cleared'; resource = $res; branch = $Branch; reason = "a fresh pre-gate passed ($Gate); was quarantined at $(P $qprev 'at') for: $(P $qprev 'reason')"; repo = $repo.Name }
          Write-Output "land: quarantine cleared for $Branch (a fresh pre-gate passed)"
        }
      }
    }
  }
  # D6 (owner 2026-11-28, proposal LANDTICKETBEFORESLOT): PROBE THE FAIR SHARE BEFORE TAKING THE CAP-1 LAND
  # TICKET. The share refusal used to surface inside New-Lease - i.e. AFTER `land:<repo>` (cap 1) was taken -
  # and New-Lease waits its own bound first (10 min for a land): measured 2026-11-28 a land held the repo's
  # only land ticket for 10 min 34 s to then push nothing, and every sibling land of that window serialised
  # behind it. The verdict cannot improve by waiting - `held` counts THIS caller's own leases and the share
  # only moves when other sessions go away - so the refusal is honest at once. Same function, same lease read
  # as New-Lease uses, so the two can never disagree. Nothing is queued, no slot is taken, and the pre-gate's
  # green ledger entry survives, so the re-run after the share frees skips the gate.
  # (e) owner 2026-11-28: a LAND is charged per repo - the only scope in which it can take a slot. The share's
  # divisor stays machine-wide, so the machine task budget is unchanged; what changes is that a land is no
  # longer billed for leases this session holds in OTHER repos. Measured 2026-11-28: 12 leases across four repos
  # (agentq/brivio/marcai/codai) against a share of 4 refused a codai land that needed one codai scratch.
  # 2026-12-15 (owner): a LAND is machinery whose order is already FIFO by ticket, and `land:<repo>` (cap 1)
  # is the real serialiser - the fair-share refusal in FRONT of it only delays the repo's whole queue and makes
  # the caller re-run the land by hand (losing the green pre-gate it just paid for). Config `landTicketExempt`
  # (default true) admits it with the same fair-share override the pre-gate slot uses; `Test-SlotShareRefusal`
  # still journals `fair-share-override` with the numbers it overrode, so the evidence survives. Set it to
  # `false` to restore the 2026-11-28 behaviour (refuse, or wait - see the implicit bound below).
  $cfgLand = Get-Config
  $landExempt = $true
  if ($cfgLand.ContainsKey('landTicketExempt')) { $landExempt = [bool]$cfgLand['landTicketExempt'] }
  $prevNoFair = $env:AGENTQ_NO_FAIRSHARE
  if ($landExempt) { $env:AGENTQ_NO_FAIRSHARE = '1' }
  try {
    $swLand = Test-SlotShareRefusal $repo.Name 'land' -PerRepo
  } finally {
    if ($landExempt) {
      if ($prevNoFair) { $env:AGENTQ_NO_FAIRSHARE = $prevNoFair } else { Remove-Item Env:\AGENTQ_NO_FAIRSHARE -ErrorAction SilentlyContinue }
    }
  }
  # (b) 2026-12-15: the wait is now IMPLICIT when the exemption above is off. Config `landWaitShareMin`
  # (default 0 = refuse at once, exactly as before) is the bound a caller gets without passing `-WaitShare`;
  # an explicit `-WaitShare [-WaitShareMin n]` still wins over it.
  $effWait = [bool]$WaitShare
  $effWaitMin = [double]$WaitShareMin
  if (-not $effWait -and $cfgLand.ContainsKey('landWaitShareMin')) {
    $nWait = [int]$cfgLand['landWaitShareMin']
    if ($nWait -gt 0) { $effWait = $true; $effWaitMin = $nWait }
  }
  # (c) owner 2026-11-28: `land -WaitShare` waits for the share to ADMIT instead of refusing at once. The
  # share only moves when a competing unit goes away, and a land's whole cost is the cap-1 ticket plus a slot,
  # so a caller that is willing to wait should not have to re-run the land by hand (and lose the pre-gate's
  # green ledger entry it just paid for). Opt-in and BOUNDED: on the bound the old refusal is returned
  # verbatim, so nothing that relied on "refuse fast" changes unless it asks for the wait.
  if ($swLand -and $effWait) {
    $wsStart = Now
    Write-Journal @{ event = 'land-share-wait'; resource = $res; branch = $Onto; boundMin = [int]$effWaitMin; held = "$swLand"; reason = 'land -WaitShare: waiting for the fair share to admit a land slot instead of refusing'; repo = $repo.Name }
    [Console]::Error.WriteLine("land: the fair share refuses a land slot - waiting up to $([int]$effWaitMin) min for it to free (nothing queued, no ticket held yet): $swLand")
    $wsLast = "$swLand"
    $wsDeadline = $wsStart.AddMinutes($effWaitMin)
    while ($swLand -and (Now) -lt $wsDeadline) {
      Start-Sleep -Seconds 10
      $swLand = Test-SlotShareRefusal $repo.Name 'land' -PerRepo
      # one line per CHANGE, never one per poll (a 15 min wait would otherwise print 90 identical lines)
      if ($swLand -and "$swLand" -ne $wsLast) {
        $wsLast = "$swLand"
        [Console]::Error.WriteLine("land: still waiting for the share - $swLand")
      }
    }
    if (-not $swLand) {
      $wsWaited = [int]((Now) - $wsStart).TotalSeconds
      Write-Journal @{ event = 'land-share-admitted'; resource = $res; branch = $Onto; waitedSec = $wsWaited; reason = 'the fair share admitted a land slot while waiting (-WaitShare)'; repo = $repo.Name }
      Write-Output "land: the share admitted a land slot after ${wsWaited}s - continuing"
    } else {
      Write-Journal @{ event = 'land-share-refused'; resource = $res; branch = $Onto; waitedSec = [int]((Now) - $wsStart).TotalSeconds; boundMin = [int]$WaitShareMin; reason = "the fair share refused for the whole -WaitShare bound ($([int]$WaitShareMin) min) before the cap-1 land ticket was taken"; repo = $repo.Name }
      [Console]::Error.WriteLine("land: REFUSED after waiting $([int]$WaitShareMin) min (-WaitShare) - $swLand`n  Nothing queued, nothing pushed and no ticket held. Re-run the land once a slot is free: this refusal is not a retry loop. AGENTQ_NO_FAIRSHARE=1 lands anyway; agentq status shows the share.")
      $script:LandExit = 3; return
    }
  }
  if ($swLand) {
    Write-Journal @{ event = 'land-share-refused'; resource = $res; branch = $Onto; reason = 'the fair share refuses a land slot before the cap-1 land ticket is taken'; repo = $repo.Name }
    [Console]::Error.WriteLine("land: REFUSED before taking the cap-1 land ticket - $swLand`n  Nothing queued, nothing pushed and no ticket held. Re-run the land once a slot is free: this refusal is not a retry loop. AGENTQ_NO_FAIRSHARE=1 lands anyway; agentq status shows the share.")
    $script:LandExit = 3; return
  }
  $t = New-Ticket $res $why "land $Branch -> $Onto" $main
  # B4: this land's ticket, for the gate link (Invoke-GateRun) and the ticket-lost checkpoints.
  $script:LandTicketId = $t.id; $script:LandTicket = $t
  $cwdN = Norm-Dir (Get-Location).Path
  # The SOURCE slot is the caller's own lease, never just the slot the cwd happens to be in (2026-12-25): at 00:28:39Z
  # d2fe24a2 started a land from codai/task-10 after 9c2f8fb3 had taken that slot, and this land then carried
  # 9c2f8fb3's claims and lease time as its own. A foreign cwd lease is said and journaled, and the caller's own lease
  # is looked up instead. Its checked-out branch is still protected from the post-land reap below: a live checkout.
  $cwdLease = Read-Leases $repo.Name | Where-Object { $_.role -in 'task', 'pinned' -and $cwdN.StartsWith((Norm-Dir "$(P $_ 'path')")) } | Select-Object -First 1
  $srcLease = $null
  if ($cwdLease -and (Test-LeaseOurs $cwdLease)) { $srcLease = $cwdLease }
  elseif ($cwdLease) {
    Write-Journal @{ event = 'land-src-foreign'; resource = $res; ticket = $t.id; slot = "$(P $cwdLease 'slot' '')"; holder = "$(P $cwdLease 'session' '')"; reason = "this land runs from a slot another session holds; its claims and lease time are not this land's"; repo = $repo.Name }
    [Console]::Error.WriteLine("land: note - the current directory is $($repo.Name)/$(P $cwdLease 'slot' ''), held by $(P $cwdLease 'session' ''); this land does not take that lease as its source slot")
  }
  if (-not $srcLease) { $srcLease = Read-Leases $repo.Name | Where-Object { (Test-LeaseOurs $_) -and $_.role -in 'task', 'pinned' } | Sort-Object { "$(P $_ 'created' '')" } | Select-Object -First 1 }
  $script:LandSrcSlot = if ($srcLease) { "$(P $srcLease 'path')" } else { $null }
  $tc = if ($srcLease) { @(P $srcLease 'claims' @()) } else { @() }
  $tkSet = @{ landBranch = $Branch; landOnto = $Onto; landGate = "$Gate"; claims = $tc; leaseCreated = $(if ($srcLease) { "$(P $srcLease 'created' '')" } else { '' }) }
  if ($Ref) { $tkSet.landRef = "$Ref" }
  try { Update-Ticket $t $tkSet } catch {}
  # Throughput 3 (ADR 0029): the re-run of a topic whose land was timed out re-queues at the HEAD.
  $rqh = $null
  try { $rqh = Invoke-LandRequeueHead $t $repo.Name $Branch $Onto $res } catch {}
  if ($rqh) { Write-Output $rqh }
  Write-Journal @{ event = 'queued'; resource = $res; ticket = $t.id; purpose = $why; repo = $repo.Name }
  # release-slot-at-land-queue (ADR 0017 addendum): from here on the land needs nothing of the source slot (the
  # pre-gate ran above, the in-lock gate and the merge run in the `land` slot), so with landReleaseSlot on, a clean
  # TASK slot whose topic is on origin goes back to the pool now instead of idling through the queue wait.
  $rel = Invoke-LandReleaseSlot $srcLease $repo $Branch $t
  if ($rel) { $script:LandSrcReleased = $rel; Write-Output $rel.message }
  # Branches a working slot is on - the caller's cwd and its registered source slot - so the reap after a
  # successful land never deletes the topic out from under a live checkout (2026-11-24). Read AFTER the release:
  # a released slot is detached (Remove-LeaseRecord), so it no longer holds the topic.
  $reapOcc = @()
  foreach ($wp in @($cwdN, $script:LandSrcSlot) | Where-Object { $_ } | Select-Object -Unique) {
    $wb = "$(& git -C $wp rev-parse --abbrev-ref HEAD 2>$null)".Trim()
    if ($wb -and $wb -ne 'HEAD') { $reapOcc += $wb }
  }
  $landQueuedAt = Now
  $lease = $null; $hb = $null; $hbTicket = $null; $hbStop = $null; $hbTicketStop = $null; $set = @(); $peersDone = $false; $mergeLock = $null
  $bdir = Join-Path (Join-Path $Root 'batches') $repo.Name
  $myResult = Join-Path $bdir "$($t.id).json"
  $script:LandExit = 1
  try {
    $script:WaitAborted = $false
    $script:WaitAbort = { Test-Path -LiteralPath $myResult }.GetNewClosure()
    # A GetNewClosure() block is bound to a dynamic module linked to the GLOBAL scope. agentq's functions live in
    # agentq.ps1's script scope, which that module sees only when agentq runs as its own process (`pwsh -File`).
    # Run with `& agentq.ps1` inside a session, the closure could not resolve them: 2026-12-25 16:29Z 577ce447's
    # land died with "Test-LandSlotAdmitGate is not recognized" the moment it was admitted, and the wedge-reap
    # hook failed silently on every poll. So each closure CAPTURES the function itself (`${function:...}`) and
    # calls it through the variable - the function stays bound to agentq's scope, `$script:` included.
    # While land:<repo> is held this waiter polls Wait-All, which runs the per-poll hook below: it reaps a
    # WEDGED holder (gate green, no land event, heartbeat stale) so the cap-1 lock is not stuck forever
    # (2026-11-23). Cleared on BOTH the absorbed-in-a-batch return and the finally.
    $wedgeReap = ${function:Invoke-LandWedgeReap}
    $script:WaitPoll = { & $wedgeReap $repo }.GetNewClosure()
    # B4 ext (b): at capacity 1 the lock is not GRANTED while another live land process still holds the `land`
    # slot - the waiter keeps its place in the queue instead of holding land:<repo> while it waits for the slot.
    $slotGate = $null
    if ((Get-LandCapacity) -eq 1 -and (Get-LandSlotAdmission)) {
      # The closure only CALLS a script function: inside a GetNewClosure() block `$script:` is the closure's own
      # module scope, so the script-scope notes must be written by a function (Test-LandSlotAdmitGate).
      $gateRepo = $repo.Name
      $admitGate = ${function:Test-LandSlotAdmitGate}
      $slotGate = { & $admitGate $gateRepo }.GetNewClosure()
    }
    try { Wait-Turn $t (Get-LandWaitMin) $slotGate } finally { $script:WaitPoll = $null; $script:AdmitGateWhy = $null }
    $script:WaitAbort = $null
    $landAcquiredAt = Now
      # Priority preemption checkpoint (2026-11-30): a critical waiter SIGNALS a running land (never kills
      # it). Here, before the merge/push, the holder yields: it records `preempt-yield` and leaves with exit
      # 3; the topic and the pre-gate tree are preserved, so the caller re-runs and the cap-1 lock is free.
      # No-op unless config `preemptRunning` is on.
      if (Test-PreemptYield $t) {
        Write-Journal @{ event = 'preempt-yield'; resource = $res; ticket = $t.id; branch = $Branch; repo = $repo.Name; reason = 'a critical waiter signalled this land; yielding at the checkpoint before the merge' }
        [Console]::Error.WriteLine("land: yielding $Branch -> $Onto to a critical waiter (preemptRunning) - nothing was merged or pushed; re-run the land (the pre-gate is preserved)")
        $script:LandExit = 3; return
      }
    if ($script:WaitAborted -or (Test-Path -LiteralPath $myResult)) {
      # Absorbed into another holder's batch (W2-5): its result is ours.
      $r = Read-JsonFile $myResult
      Remove-Item -LiteralPath $myResult -Force -ErrorAction SilentlyContinue
      $x = [int](P $r 'exit' 1)
      if ($x -eq 0) { Write-Output "landed $Branch -> origin/$Onto @ $(Short (P $r 'sha' '') 12) (in a batch by $(P $r 'by' '?'))" }
      else { [Console]::Error.WriteLine("land: $Branch failed in a batch by $(P $r 'by' '?') (exit $x$(if (P $r 'reason' '') { ': ' + (P $r 'reason' '') })) - nothing of it was pushed") }
      $tl = Format-LandTiming $landQueuedAt $landAcquiredAt; if ($tl) { Write-Output $tl }
      $script:LandExit = $x; return
    }
    # TASK 1: a land that waits for the per-repo merge mutex below must keep its TICKET heartbeat moving, or
    # the wedge reaper takes the lock it already holds (Get-Live judges the ticket by this file's mtime).
    # ONLY the ticket is heartbeated before New-Lease: the `land` LEASE heartbeat file carries the exact
    # mtime the slot take-over decision reads, so renewing it here made a DEAD land lease look alive and the
    # land then waited out New-Lease's own 10 min for a holder that was already gone instead of reclaiming
    # the slot (measured 2026-11-27: test-land-reclaim red on exactly those two checks, and the suite itself
    # took 609 s ~= that 10 min wait - before the change the lease heartbeat started only AFTER New-Lease had
    # taken the slot over). The lease's own heartbeat resumes below, once the lease exists.
    # B4 (2026-12-24): at EVERY capacity, from the moment the lock is granted. At capacity 1 there was no beat
    # until New-Lease returned, so a land waiting there for its slot showed STALE(16.9m) while it held the lock
    # (2026-12-24). Both beats STOP the moment the ticket file is gone (a reap, a break): a reaped land that is
    # parked must not keep its land lease fresh for ever - its slot then goes stale and is reclaimed.
    # The beat waits on $stop, not Start-Sleep, and is ended through Stop-HeartbeatJob (PowerShell 7.6 #28299).
    $hbScript = { param($fs, $tk, $stop) while ($true) { if ($tk -and -not [IO.File]::Exists($tk)) { break }; foreach ($f in $fs) { try { [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow) } catch {} }; if ($stop.Wait(20000)) { break } } }
    $hbTicketStop = [Threading.ManualResetEventSlim]::new($false)
    $hbTicket = Start-ThreadJob -ArgumentList @(@("$($t.file).hb"), "$($t.file)", $hbTicketStop) -ScriptBlock $hbScript
    # TASK 1: only ONE land may be in its merge/push phase per repo, whatever `land:<repo>` capacity says.
    # At the default capacity 1 the ticket is already exclusive, so nothing is taken and the path is
    # byte-for-byte the old one. At capacity 2 the second land waits here (bounded) instead of racing the
    # same `land` worktree and the same origin/<onto> ref.
    if ((Get-LandCapacity) -gt 1) {
      $mergeBound = Get-LandMergeWaitSec
      $mergeLock = Enter-LandMergeMutex $repo.Name $mergeBound
      if (-not $mergeLock) {
        Write-Journal @{ event = 'land-merge-mutex-timeout'; resource = $res; branch = $Onto; boundSec = $mergeBound; reason = "another land held the per-repo merge mutex for more than $([math]::Round($mergeBound / 60.0, 1)) min"; repo = $repo.Name }
        [Console]::Error.WriteLine("land: REFUSED - another land is in its merge/push phase for $($repo.Name) and the merge mutex was not free within $([math]::Round($mergeBound / 60.0, 1)) min (config landMergeWaitMin). Nothing queued, nothing pushed, no slot taken. Re-run the land when the other one finished (agentq status -All / agentq log).")
        $script:LandExit = 3
        return
      }
      Write-Journal @{ event = 'land-merge-enter'; resource = $res; branch = $Onto; ticket = $t.id; repo = $repo.Name }
    }
    Assert-LandTicketHeld $t 'taking the land slot'
    # B4: the land role is exempt from the per-session share (New-Lease), a dead land owner is reclaimed at once,
    # and a ticket broken while this waits stops the wait (LeaseAbort, a plain scriptblock: it must see the
    # script scope). The bound (Get-LandSlotWaitMin, 2 min) only covers a race the admission gate cannot see.
    # The TICKET keeps beating through this wait ($hbTicket); the LEASE beat starts only once the lease exists.
    $script:LeaseAbort = { Assert-LandTicketHeld $script:LandTicket 'taking the land slot' }
    try { $lease = New-Lease $repo 'land' 'land' $why '' $PID (Get-LandSlotWaitMin) $false } finally { $script:LeaseAbort = $null }
    $hbStop = [Threading.ManualResetEventSlim]::new($false)
    $hb = Start-ThreadJob -ArgumentList @(@("$($t.file).hb", "$($lease.file).hb"), "$($t.file)", $hbStop) -ScriptBlock $hbScript
    if ($hbTicket) { Stop-HeartbeatJob $hbTicket $hbTicketStop; $hbTicket = $null }
    Assert-LandTicketHeld $t 'the merge'
    $env:AGENTQ_HELD = (@($env:AGENTQ_HELD, $res) | Where-Object { $_ }) -join ','
    $wt = $lease.path
    Invoke-GitNet @('-C', $main, 'fetch', '-q', 'origin') | Out-Null
    $topicRef = Resolve-LandRef $main $Branch
    if (-not $topicRef) {
      # B3: the topic may have DIVERGED while this land waited (a push to origin/<b> from elsewhere) - say so,
      # never "not found", and never pick a side silently.
      $rtNow = Resolve-LandTopic $main $Branch
      if ($rtNow.kind -eq 'diverged') { Write-LandDivergedRefusal $rtNow $Branch $Onto $repo.Name $res; $script:LandExit = 5; return }
      throw "land: branch $Branch not found locally or on origin"
    }
    $set = @(@{ branch = $Branch; ref = $topicRef; own = $true; session = $Session; purpose = $why; ticket = $null })
    if (Get-LandBatchOn $repo.Name) {
      $max = Get-LandBatchSize $repo.Name
      $cand = @(Get-Live $res | Where-Object { $_.id -ne $t.id -and -not (P $_ 'held' $false) -and "$(P $_ 'landOnto' '')" -eq $Onto -and "$(P $_ 'landGate' '')" -eq "$Gate" -and (P $_ 'landBranch' '') -and -not (P $_ 'batchedBy' '') } | Sort-Object { [long]$_.seq })
      $envRestricted = $null   # B5: probed lazily, once, when the first candidate needs it
      foreach ($w in $cand) {
        if ($set.Count -ge $max) { break }
        $wb = "$($w.landBranch)"
        if (@($set | Where-Object { $_.branch -eq $wb }).Count) { continue }
        # B) Never absorb a topic whose PRE-GATE failed: one red topic made the whole batch (and the cap-1
        # land mutex) pay a gate, then bisect, for every waiter in the queue (2026-11-23). It gates on its
        # own turn, where an explicit land re-runs its pre-gate and clears the quarantine when the tree is green.
        $qq = Test-LandQuarantined $repo.Name $wb
        if ($qq) {
          Write-Journal @{ event = 'land-topic-quarantined'; resource = $res; branch = $wb; ticket = $w.id; tree = "$(P $qq 'tree')"; reason = "previous pre-gate failed for $wb ($(P $qq 'reason'), $(P $qq 'at')); not absorbed into this batch - it gates on its own turn"; repo = $repo.Name }
          Write-Output "land: $wb is quarantined (pre-gate failed $(P $qq 'at'): $(P $qq 'reason')) - not absorbed into this batch"
          continue
        }
        # B3: a waiter that named its tip explicitly (`land -Ref`) lands on its own turn with exactly that tip,
        # and a DIVERGED topic resolves to $null here - neither is ever absorbed on a guess.
        if ("$(P $w 'landRef' '')") { continue }
        $wr = Resolve-LandRef $main $wb
        if (-not $wr) { continue }
        & git -C $main merge-tree --write-tree --name-only --no-messages "origin/$Onto" $wr 2>$null | Out-Null
        if ($LASTEXITCODE) { continue }
        # B5 (2026-12-24): a holder whose process cannot run the repo's pre-push toolchain (a restricted token,
        # os error 448) does not absorb a topic whose push makes the hook run it - that push would fail with an
        # environment error and take the batch down (WS8 2026-12-24 08:03Z). The topic lands from its own session.
        if ($null -eq $envRestricted) { $envRestricted = "$(Test-LandToolchainRestricted @($wt, $main))" }
        if ($envRestricted) {
          $tcp = @(Get-LandToolchainPaths $repo.Name $main $Onto $wr -Conservative)
          if ($tcp.Count) {
            Write-Journal @{ event = 'land-batch-skip-env'; resource = $res; branch = $wb; ticket = $w.id; paths = @($tcp | Select-Object -First 5); reason = "this holder cannot run the repo's hook toolchain ($envRestricted) and $wb touches it; it lands from its own session"; repo = $repo.Name }
            Write-Output "land: $wb not absorbed - its push runs the repo's hook toolchain, which this process cannot run ($envRestricted)"
            continue
          }
        }
        try { Update-Ticket $w @{ batchedBy = $t.id } } catch { continue }
        $set += @{ branch = $wb; ref = $wr; own = $false; session = "$($w.session)"; purpose = "$($w.purpose)"; ticket = $w }
      }
      if ($set.Count -gt 1) { Write-Output "land: batching $($set.Count) topics onto origin/${Onto}: $(($set | ForEach-Object { $_.branch }) -join ', ')" }
    }
    $script:LandAcc = @{ results = @{}; dropped = @(); bisected = $false; shas = @(); gateRuns = 0; gateSec = 0 }
    Invoke-LandBisect $set
    $acc = $script:LandAcc
    $acts = @()
    foreach ($s in @($acc.shas | Select-Object -Unique)) { $acts += @(Notify-Landing $repo.Name $Onto $s '') }
    foreach ($tp in $set) {
      $r = $acc.results[$tp.branch]
      if ($r -and $r.exit -eq 0 -and -not $r.nothing) {
        Write-Journal @{ event = 'land'; resource = $res; sha = $r.sha; branch = $Onto; purpose = $tp.purpose; session = $tp.session; reason = "$($tp.branch) -> $Onto$(if ($set.Count -gt 1) { " (batch of $($set.Count))" }); releases: $($acts -join ',')"; repo = $repo.Name }
      }
    }
    if ($set.Count -gt 1) {
      Write-Journal @{ event = 'land-batch'; resource = $res; branch = $Onto; size = $set.Count; bisected = [bool]$acc.bisected; paths = @($set | ForEach-Object { "$($_.branch)=$(if ($acc.results[$_.branch]) { $acc.results[$_.branch].exit } else { 'requeued' })" }); repo = $repo.Name }
    }
    foreach ($tp in @($set | Where-Object { -not $_.own })) {
      $r = $acc.results[$tp.branch]
      if ($r) {
        $rReason = if ($r -is [System.Collections.IDictionary] -and $r.Contains('reason') -and "$($r['reason'])") { "$($r['reason'])" } elseif ($r.exit) { 'failed on its own after bisection' } else { '' }
        Write-JsonAtomic (Join-Path $bdir "$($tp.ticket.id).json") @{ exit = [int]$r.exit; sha = "$($r.sha)"; by = $Session; holder = $t.id; reason = $rReason }
        # A batched topic that landed is reaped here: its own waiter returned early on the batch result, so
        # it never reaches its own success block - same rule, same helper (2026-11-24).
        if ($r.exit -eq 0 -and -not $r.nothing) { Reap-LandedBranch -Top $main -Target $Onto -BranchName $tp.branch -RepoName $repo.Name -Occupied $reapOcc }
      }
      else { try { Update-Ticket $tp.ticket @{ batchedBy = '' } } catch {} }
    }
    $peersDone = $true
    $own = $acc.results[$Branch]
    if (-not $own) { throw "land: internal error - no result for $Branch" }
    if ($own.exit -eq 0 -and -not $own.nothing) {
      Write-Output "landed $Branch -> origin/$Onto @ $(Short $own.sha 12)$(if ($acts) { " (releases: $($acts -join ', '))" })"
      Reap-LandedBranch -Top $main -Target $Onto -BranchName $Branch -RepoName $repo.Name -Occupied $reapOcc
    }
    $tl = Format-LandTiming $landQueuedAt $landAcquiredAt; if ($tl) { Write-Output $tl }
    $script:LandExit = [int]$own.exit
  } catch [System.OperationCanceledException] {
    # B4 ext (c): this land's ticket is gone (Assert-LandTicketHeld) - it stopped before its next step. The
    # finally below hands absorbed waiters back, releases the land slot (backed up) and records the run.
    [Console]::Error.WriteLine("$($_.Exception.Message)")
    $script:LandExit = 3
  } finally {
    $script:LeaseAbort = $null
    $script:WaitAbort = $null
    $script:WaitPoll = $null
    # A holder that dies mid-batch hands every absorbed waiter back to the queue.
    if (-not $peersDone) { foreach ($tp in @($set | Where-Object { -not $_.own })) { try { Update-Ticket $tp.ticket @{ batchedBy = '' } } catch {} } }
    if ($hbTicket) { Stop-HeartbeatJob $hbTicket $hbTicketStop; $hbTicket = $null }
    if ($hb) { Stop-HeartbeatJob $hb $hbStop }
    if ($lease) {
      $l = (Read-Leases $repo.Name | Where-Object { $_.slot -eq 'land' -and $_.leaseId -eq $lease.leaseId } | Select-Object -First 1)
      if ($l) { $landBkRef = try { Backup-Slot $l.path $repo.Name 'land' 'land finished' } catch { "backup-failed: $($_.Exception.Message)" }; Remove-LeaseRecord $l 'unlease' 'land finished' $landBkRef }
    }
    # TASK 1: the per-repo merge mutex is given back LAST, after the `land` slot lease is gone. The next land
    # that wins the mutex immediately leases the single `land` slot, and there is exactly one of those per
    # repo: releasing the mutex first would let it block on the slot this land had not yet handed back.
    # Journaled, so a repo's merge windows are readable from the log without a lock dump.
    if ($mergeLock) {
      Exit-LandMergeMutex $mergeLock
      Write-Journal @{ event = 'land-merge-exit'; resource = $res; branch = $Onto; ticket = $t.id; repo = $repo.Name }
      $mergeLock = $null
    }
    # perf (agentq-perf.ps1): land:<repo> ends here. $script:LandExit is pre-initialised to $null in
    # agentq.ps1, so this read is StrictMode-safe even when the land threw before reaching its own
    # result - and $null means "no exit code", which `[int]$null` would have reported as 0 (a success).
    $pfExit = if ($null -ne $script:LandExit) { [int]$script:LandExit } else { $script:PerfNoExit }
    Complete-TicketRun $t $(if ($pfExit -eq 0) { 'done' } elseif ($pfExit -eq $script:PerfNoExit) { 'ended' } else { 'fail' }) $pfExit
    Remove-Item -LiteralPath $t.file, "$($t.file).hb" -Force -ErrorAction SilentlyContinue
    $script:LandTicketId = $null; $script:LandTicket = $null
  }
}

# ---- publish (ADR 0003 W1-2) -------------------------------------------------------------
# The supported form of the hand-written "temp-index plumbing commit" (reinvented ~18 times, 2026-10).
# Takes ONLY -Paths from the current working tree (any clone or slot), builds a commit whose parent is
# the CURRENT origin/<Onto> tip in a throwaway index (the shared index/worktree are never touched),
# refuses when the result would delete lines in a file the caller did not change relative to its own
# base (= reverting work that landed meanwhile), pushes a fresh topic, verifies it on the remote, and
# with -Land hands it to Invoke-Land. Blobs are written from the file bytes via the repo's own
# clean filters (git hash-object --path), so EOL/attributes match what a normal commit would store.
#
# Batched (2026-10-28): the first version spawned ~6 git processes PER PATH (hash-object, ls-tree,
# update-index, then 3x rev-parse in the revert guard). A 233-path codai publish took 45+ min on a busy
# workstation (process start 0.5-4 s each). Now: one `hash-object --stdin-paths` (still applies the
# path's clean filters), one `update-index --index-info`, and one `ls-tree -r` per tree compared.
function Get-PubTreeMap([string]$top, [string]$rev) {
  # path -> "mode sha" for every blob in $rev (one process). -z: no quoting, paths may contain spaces.
  $map = @{}
  if (-not $rev) { return $map }
  $raw = (& git -C $top -c core.quotepath=off ls-tree -r -z --full-tree $rev 2>$null) -join "`n"
  foreach ($e in ($raw -split "`0")) {
    if (-not $e) { continue }
    $tab = $e.IndexOf("`t"); if ($tab -lt 0) { continue }
    $meta = $e.Substring(0, $tab).Trim() -split '\s+'
    $map[$e.Substring($tab + 1).TrimStart("`n")] = "$($meta[0]) $($meta[2])"
  }
  $map
}
# ANTI-REVERT GUARD (2026-12-16). A land whose RESULT drops lines that origin/<onto> gained AFTER the
# topic forked is undoing work the topic never saw - the topic was built on a stale base, so its diff
# reads as "delete what main has now". MEASURED live: `origin/main` lost the -LocalOnly probe skip and the
# -TimeoutMin bound from ps/devcloud/gate.ps1 (Select-String found 0 occurrences on main, 1 and 3 in a
# working copy), and the same shape had earlier "reverted" the 6 wave-4 domains of a manifest while a
# publish refused it as "would revert work that landed on origin/main after your base". `publish` has had
# exactly this check since the beginning; the LAND did not, so the same defect that a publish blocks could
# still reach main through a land. Same algorithm, same helpers (`Get-PubTreeMap`), base = the topic's own
# merge-base - the fork point is what decides which of main's lines the topic could not have intended to
# delete. Only paths where main MOVED and the result DIFFERS are examined, so a normal land pays a handful
# of git calls, and a clean result pays none.
# Returns one string per offending path ("<path> (<n> line(s) ... (<branch>)"), '' when nothing is wrong.
function Test-LandRevert([string]$wt, [string]$onto, [object[]]$picked) {
  # B6 (2026-12-24): WHICH topic of the pick each offence belongs to (branch -> offences), for Invoke-LandSet
  # to refuse only that member; offences no member's own commits touched go to LandRevertUnattributed. Reset
  # first, so an early return never leaves a previous verdict behind.
  $script:LandRevertBy = @{}
  $script:LandRevertUnattributed = @()
  if ($env:AGENTQ_NO_LAND_REVERT_GUARD -eq '1') { return @() }
  $c = Get-Config
  if ($c -and $c.ContainsKey('landRevertGuard') -and -not [bool]$c['landRevertGuard']) { return @() }
  $bad = [Collections.Generic.List[string]]::new()
  if (-not $wt -or -not $onto -or -not $picked) { return @() }
  $tip = "origin/$onto"
  $tipMap = Get-PubTreeMap $wt $tip
  $resMap = Get-PubTreeMap $wt 'HEAD'
  $blobOf = { param($m, $p) if ($m.ContainsKey($p)) { ($m[$p] -split ' ')[1] } else { '' } }
  # Attribution is by PATH: a batch compares the COMBINED result against each member's fork point, so one
  # member's stale file is seen from every member that forked before main moved it. The offence belongs to
  # the member(s) whose OWN commits touched that path (git log, not the net diff: a topic that added and later
  # removed a line touched the file even if its net diff is empty).
  $flagged = [ordered]@{}
  $touchedBy = @{}
  foreach ($tp in $picked) {
    $ref = "$(P $tp 'ref' '')"; $branch = "$(P $tp 'branch' '')"
    if (-not $ref) { continue }
    $mb = "$(& git -C $wt merge-base $tip $ref 2>$null)".Trim()
    if (-not $mb) { continue }
    # main's own blob at the fork point, needed only for paths main moved since the fork
    $mbMap = Get-PubTreeMap $wt $mb
    $movedSinceFork = @(& git -C $wt diff --name-only "$mb" $tip 2>$null)
    $touched = @{}; foreach ($x in @(& git -C $wt log --no-merges --format= --name-only "$mb..$ref" 2>$null | Where-Object { $_ })) { $touched["$x"] = $true }
    $touchedBy[$branch] = $touched
    foreach ($p in $movedSinceFork) {
      $onTip = & $blobOf $tipMap $p; $ours = & $blobOf $resMap $p; $onMb = & $blobOf $mbMap $p
      if (-not $onTip -or -not $ours -or $onTip -eq $ours) { continue }   # unchanged by the result, or gone
      if (-not $onMb) { continue }                                       # main ADDED the path after the fork; a drop is a delete, caught below
      $tipAdds = @(& git -C $wt diff --no-color --unified=0 $onMb $onTip 2>$null | Where-Object { $_ -match '^\+[^+]' } | ForEach-Object { $_.Substring(1) })
      if (-not $tipAdds.Count) { continue }
      $dropped = @(& git -C $wt diff --no-color --unified=0 $onTip $ours 2>$null | Where-Object { $_ -match '^-[^-]' } | ForEach-Object { $_.Substring(1) })
      if (-not $dropped.Count) { continue }
      $lost = @($tipAdds | Where-Object { $dropped -contains $_ })
      if ($lost.Count) { $msg = "$p ($($lost.Count) line(s) landed on $tip after $branch forked would be removed)"; $bad.Add($msg); if (-not $flagged.Contains($p)) { $flagged[$p] = @() }; $flagged[$p] += $msg }
    }
    # a path main ADDED after the fork that the result does not have at all is the same defect, worse
    foreach ($p in $movedSinceFork) {
      $onTip = & $blobOf $tipMap $p; $ours = & $blobOf $resMap $p; $onMb = & $blobOf $mbMap $p
      if ($onTip -and -not $ours -and -not $onMb) { $msg = "$p (added on $tip after $branch forked, and the result deletes it)"; $bad.Add($msg); if (-not $flagged.Contains($p)) { $flagged[$p] = @() }; $flagged[$p] += $msg }
    }
  }
  foreach ($p in @($flagged.Keys)) {
    $owners = @($touchedBy.Keys | Where-Object { $touchedBy[$_].ContainsKey($p) })
    if (-not $owners.Count) { $script:LandRevertUnattributed += @($flagged[$p]); continue }
    foreach ($ow in $owners) { if (-not $script:LandRevertBy.ContainsKey($ow)) { $script:LandRevertBy[$ow] = @() }; $script:LandRevertBy[$ow] += @($flagged[$p]) }
  }
  @($bad | Sort-Object -Unique)
}
function Invoke-GitStdin([string]$top, [string[]]$gitArgs, [string[]]$lines) {
  # PowerShell pipes native stdin with CRLF and the console code page; git plumbing needs LF + UTF-8 exactly
  # ("Ignoring path a.txt\r"). Returns stdout lines; throws on a non-zero exit.
  $psi = [Diagnostics.ProcessStartInfo]::new('git')
  foreach ($a in @('-C', $top) + $gitArgs) { $psi.ArgumentList.Add($a) }
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  $psi.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
  $pr = [Diagnostics.Process]::Start($psi)
  $errTask = $pr.StandardError.ReadToEndAsync()
  $outTask = $pr.StandardOutput.ReadToEndAsync()
  $pr.StandardInput.NewLine = "`n"
  foreach ($l in $lines) { $pr.StandardInput.Write($l + "`n") }
  $pr.StandardInput.Close()
  $pr.WaitForExit()
  if ($pr.ExitCode) { throw "git $($gitArgs -join ' ') failed ($($pr.ExitCode)): $($errTask.Result)" }
  @($outTask.Result -split "`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ })
}
# ---- bounded NETWORK git (2026-11-28) ----------------------------------------------------
# Local git is instant; a NETWORK verb (fetch/push/ls-remote) is not, and git has no wall-clock timeout
# for the transfer. Measured here: `git -C <main> fetch -q origin main` inside `agentq land` sat 10
# minutes with the child alive and ~0 CPU (the same command from another shell took 2.9 s at that
# moment), and an earlier one sat 55 minutes - the land held `land:<repo>` for the whole time, so every
# other agent waited behind a job whose log was 126 bytes and could not be told apart from a hung job.
# curl's http.lowSpeedLimit/http.lowSpeedTime do not cover a child that wedges on its own pipes, so the
# bound has to be ours. Every network verb in this file and in agentq.ps1 goes through Invoke-GitNet.
function Get-GitNetTimeoutSec {
  $v = 0
  try { $v = [int]((Get-Config)['gitNetTimeoutSec']) } catch { }
  if ($v -le 0) { $v = 180 }
  $v
}
function Get-GitPushTimeoutSec {
  # A push may legitimately run the repo's pre-push hook (codai's `pnpm gate:platform`: 145-182 s per
  # member under load, and a land can legitimately take many minutes), so its bound is a SAFETY NET
  # against a wedged transport, not a performance target. Never set it as low as gitNetTimeoutSec.
  $v = 0
  try { $v = [int]((Get-Config)['gitPushTimeoutSec']) } catch { }
  if ($v -le 0) { $v = 1800 }
  $v
}
function Invoke-GitNet {
  # Run a network git verb under a hard wall-clock bound. On timeout the child (and its remote helper)
  # is killed and $LASTEXITCODE is 124, so every existing `if ($LASTEXITCODE)` / `-eq 1` check keeps its
  # meaning: a wedged fetch is a FAILED fetch, never an unbounded wait. The lines of stdout and stderr
  # are returned merged, so `$out = @(Invoke-GitNet ...)` replaces `@(& git ... 2>&1 | ForEach-Object)`.
  param([string[]]$GitArgs, [int]$TimeoutSec = 0)
  if (-not $TimeoutSec -or $TimeoutSec -le 0) { $TimeoutSec = Get-GitNetTimeoutSec }
  $psi = [Diagnostics.ProcessStartInfo]::new('git')
  # Belt and braces: even inside the bound, make the child itself abandon a stalled transfer (-c guards
  # travel with the call, so this holds even where the machine-wide gitconfig was never installed).
  foreach ($a in @('-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=30') + $GitArgs) { $psi.ArgumentList.Add($a) }
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  # There is nobody to answer a credential prompt in a job; it would consume the whole bound.
  $psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
  $pr = [Diagnostics.Process]::Start($psi)
  $errTask = $pr.StandardError.ReadToEndAsync()
  $outTask = $pr.StandardOutput.ReadToEndAsync()
  if (-not $pr.WaitForExit($TimeoutSec * 1000)) {
    try { $pr.Kill($true) } catch { }
    try { [void]$pr.WaitForExit(5000) } catch { }
    [Console]::Error.WriteLine("agentq: 'git $($GitArgs -join ' ')' did not finish in ${TimeoutSec}s - killed. A wedged network git must never hold a land, a commit or a build: it now fails like any other git error. Raise or lower gitNetTimeoutSec in agentq-config.json to change the bound.")
    Write-Journal @{ event = 'git-net-timeout'; args = @($GitArgs); timeoutSec = $TimeoutSec }
    $global:LASTEXITCODE = 124
    return @()
  }
  $global:LASTEXITCODE = $pr.ExitCode
  @((($outTask.Result + "`n" + $errTask.Result) -split "`n") | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ })
}
function Invoke-Publish {
  $repo = Get-RepoInfo $RepoArg
  Assert-ExpectedRepo $repo
  if (-not $repo) { throw 'agentq publish: not in a git repo' }
  # B1 (2026-12-24): publishing a slot's files is publishing the holder's work - only the holder may.
  Assert-SlotWriter $repo.Top 'publish'
  if (-not $Purpose -or -not $Message) { throw 'agentq publish -Paths a,b -Message "type(scope): msg" -Purpose "why" [-Onto main] [-Base <ref>] [-Land] [-NoPush]' }
  $plist = @($Paths | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() -replace '\\', '/' } | Where-Object { $_ })
  if (-not $plist) { throw 'agentq publish: -Paths a,b,c is required' }
  $top = $repo.Top
  $onto = if ($Onto) { $Onto } else { $b = "$(& git -C $top rev-parse --abbrev-ref '@{u}' 2>$null)".Trim(); if ($b -match '^[^/]+/(.+)$') { $Matches[1] } else { 'main' } }
  Invoke-GitNet @('-C', $top, 'fetch', '-q', 'origin', $onto) | Out-Null
  if ($LASTEXITCODE) { throw "agentq publish: git fetch origin $onto failed" }
  $tip = "$(& git -C $top rev-parse "origin/$onto")".Trim()
  # Base = the commit the caller edited on top of; default HEAD. Used only for the revert guard.
  $base = if ($Base) { "$(& git -C $top rev-parse --verify "$Base^{commit}" 2>$null)".Trim() } else { "$(& git -C $top rev-parse HEAD)".Trim() }
  if (-not $base) { throw "agentq publish: -Base $Base is not a commit" }
  $idx = Join-Path ([IO.Path]::GetTempPath()) ("aq-pub-" + [guid]::NewGuid().ToString('N') + '.idx')
  $oldIdx = $env:GIT_INDEX_FILE
  $reverts = @(); $changed = @()
  # ls-tree -z output is decoded as UTF-8 (non-ASCII paths); agentq runs in its own pwsh process.
  [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
  $tipMap = Get-PubTreeMap $top $tip
  try {
    $env:GIT_INDEX_FILE = $idx
    & git -C $top read-tree $tip; if ($LASTEXITCODE) { throw 'read-tree failed' }
    $present = @($plist | Where-Object { Test-Path -LiteralPath (Join-Path $top $_) -PathType Leaf })
    $absent = @($plist | Where-Object { $present -notcontains $_ })
    # PUBLISHFORMAT20261130: `agentq publish` builds its commit with plumbing (commit-tree) and never
    # runs husky, so an unformatted file reached CI while the normal commit path refuses one - an
    # asymmetry between two ways of committing, measured 2026-11-29 (6 of 31 files in one topic) and
    # again the next day. Run the repo's OWN formatter over the paths being published, the way
    # .husky/pre-commit step 1 does, and hash the FORMATTED bytes. Best-effort by construction: a repo
    # with no prettier config, no prettier binary, or a formatter error never fails the publish - the
    # outcome is journalled (publish-format / -skipped / -failed) so a skip is visible, not silent.
    #   AGENTQ_PUBLISH_NO_FORMAT=1 opts out (for a caller that has already formatted).
    if ($present.Count -and $env:AGENTQ_PUBLISH_NO_FORMAT -ne '1') {
      try {
        $fmtCfgNames = @('.prettierrc', '.prettierrc.json', '.prettierrc.yml', '.prettierrc.yaml', '.prettierrc.js', '.prettierrc.cjs', '.prettierrc.mjs', 'prettier.config.js', 'prettier.config.cjs', 'prettier.config.mjs', '.prettierrc.toml')
        $fmtCfg = $fmtCfgNames | Where-Object { Test-Path -LiteralPath (Join-Path $top $_) } | Select-Object -First 1
        if (-not $fmtCfg) {
          $pj = Join-Path $top 'package.json'
          if (Test-Path $pj) { try { if ((Get-Content $pj -Raw | ConvertFrom-Json).PSObject.Properties.Name -contains 'prettier') { $fmtCfg = 'package.json' } } catch { } }
        }
        $fmtBin = Join-Path $top 'node_modules\.bin\prettier.cmd'
        if (-not (Test-Path $fmtBin)) { $fmtBin = Join-Path $top 'node_modules\.bin\prettier' }
        if ($fmtCfg -and (Test-Path $fmtBin)) {
          # Prettier owns only some extensions; pass those, mirroring the format step in the hooks
          # (a .ps1 / .sql / .kt passed to prettier would only produce "no parser" noise).
          $fmtExt = '\.(js|jsx|ts|tsx|mjs|cjs|json|jsonc|json5|md|mdx|css|scss|less|html|vue|svelte|ya?ml|graphql|gql)$'
          $fmtPaths = @($present | Where-Object { $_ -match $fmtExt })
          if ($fmtPaths.Count) {
            Push-Location $top
            try { $fmtOut = @(& $fmtBin '--write' '--log-level' 'warn' @fmtPaths 2>&1) } finally { Pop-Location }
            Write-Journal @{ event = 'publish-format'; resource = "commit:$($repo.Name)"; purpose = $Purpose; files = $fmtPaths.Count; out = @($fmtOut | Select-Object -Last 3); repo = $repo.Name }
          }
        } else {
          Write-Journal @{ event = 'publish-format-skipped'; resource = "commit:$($repo.Name)"; purpose = $Purpose; reason = $(if (-not $fmtCfg) { 'no prettier config in the repo' } else { 'prettier binary not found' }); repo = $repo.Name }
        }
      } catch {
        Write-Journal @{ event = 'publish-format-failed'; resource = "commit:$($repo.Name)"; purpose = $Purpose; reason = $_.Exception.Message; repo = $repo.Name }
      }
    }
    $blobs = @()
    if ($present.Count) {
      # --stdin-paths hashes each file AS its path, so .gitattributes clean filters / eol apply like --path.
      $blobs = @(Invoke-GitStdin $top @('hash-object', '-w', '--stdin-paths') $present)
      if ($blobs.Count -ne $present.Count) { throw "hash-object --stdin-paths failed ($($blobs.Count)/$($present.Count) blobs)" }
    }
    $wtModes = @{}
    if ($present | Where-Object { -not $tipMap.ContainsKey($_) }) {
      # New paths: take the mode the caller's own index has (exec bit), one process for all of them.
      $raw = (& git -C $top -c core.quotepath=off ls-files -s -z 2>$null) -join "`n"
      foreach ($e in ($raw -split "`0")) { $tab = $e.IndexOf("`t"); if ($tab -gt 0) { $wtModes[$e.Substring($tab + 1).TrimStart("`n")] = ($e.Substring(0, $tab).Trim() -split '\s+')[0] } }
    }
    if ($absent.Count -and -not $Force) {
      # -Paths names the FILES TO PUBLISH, never a set whose complement is deleted. Before 2026-11-28 a
      # listed path that Test-Path could not read was silently turned into an index deletion, and the
      # resulting commit DROPPED that file from the target branch with PUBLISH_EXIT=0 (data loss, twice
      # on 2026-11-26). Refusing is always safe: the caller fixes the path or asks for the removal.
      Write-Journal @{ event = 'publish-refused'; resource = "commit:$($repo.Name)"; purpose = $Purpose; paths = $absent; reason = 'listed path(s) not readable on disk'; repo = $repo.Name }
      [Console]::Error.WriteLine("publish: REFUSED - $($absent.Count) listed path(s) are NOT readable on disk under $top - " + ($absent -join ', ') + " - so publishing them would DELETE them. Fix the path/base, or pass -Force if the removal is intended.")
      exit 4
    }
    $lines = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $present.Count; $i++) {
      $p = $present[$i]
      $mode = if ($tipMap.ContainsKey($p)) { ($tipMap[$p] -split ' ')[0] } elseif ($wtModes.ContainsKey($p)) { $wtModes[$p] } else { '100644' }
      $lines.Add("$mode $($blobs[$i])`t$p")
    }
    foreach ($p in $absent) { $lines.Add("0 0000000000000000000000000000000000000000`t$p") }
    if ($lines.Count) { Invoke-GitStdin $top @('update-index', '--index-info') $lines | Out-Null }
    $tree = "$(& git -C $top write-tree)".Trim()
  } finally {
    if ($oldIdx) { $env:GIT_INDEX_FILE = $oldIdx } else { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $idx -Force -ErrorAction SilentlyContinue
  }
  if ($tree -eq "$(& git -C $top rev-parse "$tip^{tree}")".Trim()) { Write-Output "publish: nothing to publish - origin/$onto already has these $($plist.Count) path(s) as on disk"; return }
  # Revert guard: for every path, compare (base -> disk) with (tip -> result). Lines the tip has that
  # base did not have, and that our result drops, would be someone else's landed work being undone.
  $baseMap = if ($base -eq $tip) { $tipMap } else { Get-PubTreeMap $top $base }
  $oursMap = Get-PubTreeMap $top $tree
  # Belt and braces: a commit whose tree lacks a listed path IS a deletion of that path. Refuse it
  # unless the caller said the removal is intended, so no future change to the index building above
  # can ever publish a silent delete again.
  if (-not $Force) {
    $missing = @($plist | Where-Object { -not $oursMap.ContainsKey($_) })
    if ($missing.Count) {
      Write-Journal @{ event = 'publish-refused'; resource = "commit:$($repo.Name)"; purpose = $Purpose; paths = $missing; reason = 'result tree drops a listed path'; repo = $repo.Name }
      [Console]::Error.WriteLine("publish: REFUSED - the commit would DROP $($missing.Count) listed path(s) - " + ($missing -join ', ') + " - which is a deletion. Pass -Force if the removal is intended.")
      exit 4
    }
  }
  $blobOf = { param($m, $p) if ($m.ContainsKey($p)) { ($m[$p] -split ' ')[1] } else { '' } }
  foreach ($p in $plist) {
    $onTip = & $blobOf $tipMap $p
    $onBase = & $blobOf $baseMap $p
    $ours = & $blobOf $oursMap $p
    if ($onTip -ne $ours) { $changed += $p }
    if ($onTip -and $onBase -and $onTip -ne $onBase -and $ours -ne $onTip) {
      $tipAdds = @(& git -C $top diff --no-color --unified=0 $onBase $onTip 2>$null | Where-Object { $_ -match '^\+[^+]' } | ForEach-Object { $_.Substring(1) })
      $dropped = @(& git -C $top diff --no-color --unified=0 $onTip $ours 2>$null | Where-Object { $_ -match '^-[^-]' } | ForEach-Object { $_.Substring(1) })
      $lost = @($tipAdds | Where-Object { $dropped -contains $_ })
      if ($lost.Count) { $reverts += "$p ($($lost.Count) line(s) landed after your base would be removed)" }
    }
    if ($onTip -and -not $ours -and $onBase -ne $onTip) { $reverts += "$p (deleted, but origin/$onto changed it after your base)" }
  }
  # APPENDONLYGUARD20261215: an append-only journal (`*.ledger.jsonl`, the union-merged Codwen ledger)
  # must never lose a record that origin/<onto> already has. The revert guard ABOVE only sees lines that
  # landed BETWEEN -Base and the tip, so when -Base is taken at publish time (base == tip, the default
  # path) a worktree copy that is stale relative to the tip can drop records that were already there,
  # invisibly. MEASURED 2026-12-15: a tracker note landed on main and was then DELETED twice by later
  # sibling publishes whose worktree ledger predated the note; the ledger's LINE COUNT stayed equal (a
  # line REPLACED, which is the tell). This check is content-based and independent of -Base, and it
  # applies ONLY to ledger paths, so an ordinary file may still have lines legitimately removed.
  if (-not $Force) {
    $ledgerDrops = @()
    foreach ($lp in @($plist | Where-Object { $_ -match '\.ledger\.jsonl$' })) {
      $tipBlob = & $blobOf $tipMap $lp
      $ourBlob = & $blobOf $oursMap $lp
      if (-not $tipBlob -or -not $ourBlob) { continue }
      $ourSet = @{}
      foreach ($ln in @(& git -C $top cat-file blob $ourBlob 2>$null)) { if ($ln.Trim()) { $ourSet[$ln.Trim()] = $true } }
      $gone = @()
      foreach ($ln in @(& git -C $top cat-file blob $tipBlob 2>$null)) {
        if ($ln.Trim() -and -not $ourSet.ContainsKey($ln.Trim())) { $gone += $ln }
      }
      if ($gone.Count) {
        $sample = (@($gone | Select-Object -First 2) | ForEach-Object { $_.Substring(0, [Math]::Min(70, $_.Length)) }) -join ' || '
        $ledgerDrops += "$lp ($($gone.Count) record(s) on origin/$onto are absent from your copy, e.g. $sample)"
      }
    }
    if ($ledgerDrops.Count) {
      Write-Journal @{ event = 'publish-refused'; resource = "commit:$($repo.Name)"; purpose = $Purpose; paths = $plist; reason = 'append-only ledger would lose records'; detail = $ledgerDrops; repo = $repo.Name }
      [Console]::Error.WriteLine("publish: REFUSED - the append-only ledger(s) below would LOSE records that origin/$onto already has:" + [Environment]::NewLine + "  " + ($ledgerDrops -join ([Environment]::NewLine + "  ")) + [Environment]::NewLine + "Materialise origin/$onto's copy first, re-apply your records, then publish (or pass -Force if the removal is intended).")
      exit 6
    }
  }
  if ($reverts.Count -and -not $Force) {
    Write-Journal @{ event = 'publish-refused'; resource = "commit:$($repo.Name)"; purpose = $Purpose; paths = $plist; reason = ($reverts -join '; '); repo = $repo.Name }
    [Console]::Error.WriteLine("publish: REFUSED - would revert work that landed on origin/$onto after your base $(Short $base):`n  " + ($reverts -join "`n  ") + "`nRebase those files on origin/$onto (or pass -Force if the removal is intended).")
    exit 5
  }
  $msgFile = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($msgFile, "$Message`n`nAgent-Session: $Session`nAgent-Purpose: $Purpose", [Text.UTF8Encoding]::new($false))
  $sha = "$(& git -C $top commit-tree $tree -p $tip -F $msgFile)".Trim(); Remove-Item $msgFile -Force
  if (-not $sha) { throw 'commit-tree failed' }
  $stat = @(& git -C $top diff --numstat $tip $sha)
  Write-Output "publish: $(Short $sha 12) on origin/$onto @ $(Short $tip 12) ($($changed.Count) file(s))"
  $stat | ForEach-Object { Write-Output "  $_" }
  Write-Journal @{ event = 'publish'; resource = "commit:$($repo.Name)"; sha = $sha; branch = $onto; purpose = $Purpose; message = $Message; paths = $changed; repo = $repo.Name }
  if ($NoPush) { Write-Output "publish: -NoPush, commit $sha exists only locally"; return }
  $topic = if ($Branch) { $Branch } else { "publish/$(($Session -replace '[^A-Za-z0-9-]', '-').ToLowerInvariant())-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))" }
  $out = @(Invoke-GitNet @('-C', $top, 'push', '-q', '--no-verify', 'origin', "$($sha):refs/heads/$topic") -TimeoutSec (Get-GitPushTimeoutSec))
  $remote = "$((Invoke-GitNet @('-C', $top, 'ls-remote', 'origin', "refs/heads/$topic")) -join "`n").Trim()" -split '\s+' | Select-Object -First 1
  if ($remote -ne $sha) { $out | Select-Object -Last 10 | ForEach-Object { [Console]::Error.WriteLine($_) }; throw "publish: push of $topic not verified on origin (got '$remote')" }
  Write-Output "publish: pushed origin/$topic = $(Short $sha 12)"
  # DR3 (owner 2026-12-04): a publish FROM THE SHARED CLONE leaves its local HEAD behind origin, so the
  # just-published files linger as "dirty" until the next 15-min autosync tick (the 2026-12-04 pile).
  # Best-effort, detached: advance THIS clone's HEAD now. NEVER in a linked worktree (an agent's lease
  # slot) - there the tree belongs to the agent. A clean clone is a fast no-op.
  try {
    $gd = (@(& git -C $top rev-parse --git-dir 2>$null) -join '')
    if ($gd -and ($gd -notmatch 'worktrees[\\/]') -and -not $env:AGENTQ_NO_AUTOSYNC_NUDGE) {
      $as = Join-Path $HOME '.copilot\bin\git-autosync.ps1'
      if (Test-Path $as) { Start-Process pwsh -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $as, '-Repo', $top -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null }
    }
  } catch { }
  if (-not $DoLand) { Write-Output "publish: land it with: agentq land -Branch $topic -Onto $onto -Purpose `"$Purpose`""; return }
  $script:Branch = $topic; $script:Onto = $onto
  Invoke-Land
  # The source reap lives in Invoke-Land (Reap-LandedBranch) so it applies to `publish -Land` AND to a
  # topic absorbed into another holder's batch - a branch landed by a batch is deleted by that holder,
  # never by the waiter that returned early. Nothing to delete here (2026-11-24).
}


# ---- status sections (called from Show-Status) -------------------------------------------
function Get-V2Status([string]$repoName) {
  $leases = @(Read-Leases $repoName)
  $rels = @(Read-Releases $repoName | Where-Object { (P $_ 'state') -in 'running', 'preempting' -or ((Now) - (ParseUtc (P $_ 'phaseAt' (Iso (Now))))).TotalHours -lt 6 })
  # B2: read-only - `status` lists quarantines, it never lifts one (Test-SlotQuarantined is the allocator's job).
  $quar = @(Get-SlotQuarantines $repoName)
  [pscustomobject]@{ leases = $leases; releases = $rels; quarantine = $quar }
}
function Format-V2Status($v) {
  # The machine-wide task-slot cap IN FORCE is a measurement since 2026-11-23 - min(agent limit, derived
  # budget) - not the configured ceiling `taskSlotsMachine`. Without this line an operator reads
  # `== AGENTS limit 26 of 26 task slots` and cannot see why a task lease was refused; the same numbers are in
  # the refusal message and in the journal `slot-admission-denied`. Get-TaskSlotBudget is one PSDrive read plus
  # one CIM read, cheap enough for `status` (and it is NOT called by agentq-sync, which reads the raw files).
  $tb = Get-TaskSlotBudget
  $chatWin = [double](P (Get-Config) 'leaseChatGraceMin' 30)
  Write-Output ("== SLOT BUDGET cap {0} of {1} task slots in force (floor {2}, measured {3}; free {4} GB on the slot volume, {5} GB commit headroom)" -f $tb.cap, $tb.ceiling, $tb.floor, $tb.derived, $tb.freeGB, $tb.freeCommitGB)
  if ($v.releases) {
    # `phase` in the record is the LAST checkpoint the run entered (release-phase), and `state` is the
    # run's own outcome. The two are independent: a FAILED run is NOT a failed phase, and nothing in the
    # record attributes a failing exit code to a phase (the failure happens somewhere in the wrapped
    # command, which is not tied to a checkpoint). So the column is labelled `last-phase` = the last
    # checkpoint recorded, NOT the step that failed, and the run's exit code (only when recorded) is
    # printed NEXT TO it, never as though it belonged to the phase. 2026-11-21: a release exited 1 (its
    # post-deploy gate returned `incomplete`) while last-phase still read `github`, and `phase=github`
    # was read by a human as "the GitHub step failed".
    Write-Output "== RELEASES   (state = the run outcome; last-phase = the last checkpoint recorded, NOT the step that failed; exit = the run's own exit code when recorded)"
    foreach ($r in $v.releases) {
      $extra = @(); if ($r.supersedeSha) { $extra += "supersede->$(Short $r.supersedeSha)" }; if ($r.pendingSha) { $extra += "pending->$(Short $r.pendingSha)" }
      $exitCode = (P $r 'exitCode' $null)
      $exitTxt = if ($null -ne $exitCode) { "exit=$exitCode" } else { 'exit=?' }
      Write-Output ("{0,-28} {1,-11} {2,-10} {3} last-phase={4}{5} follow={6} {7} {8}" -f "$($r.repo)/$($r.target)", "$($r.state)".ToUpper(), (Short $r.sha), $exitTxt, $r.phase, $(if ($r.committed) { ' (committed)' } else { ' (preemptible)' }), $r.follow, $r.session, ($extra -join ' '))
    }
  }
  $lost = @(Get-RecentLeaseLosses 24)
  if ($lost.Count) {
    Write-Output '== LEASES LOST (24 h) - restore from the ref'
    $lost | Format-Table @{n = 'when'; e = { "$($_.ts)".Substring(0, 16) } }, event, resource, holderSession, purpose, ref -AutoSize | Out-String -Width 220 | Write-Output
  }
  if ($v.leases) {
    Write-Output '== SLOTS (leases)'
    # chatMin = minutes since the last tool call of a chat bound to the slot (OQ-001); '-' = no chat bound.
    # 'chat' state = the owner shell is gone and a live chat is what keeps the lease.
    # `chat` = the chat that RENTED the slot (lease.chat); `chatMin` = minutes since a chat bound to it last
    # made a tool call. Without the first column, 18 leases under one `term-<pid>` are indistinguishable rows.
    $v.leases | Sort-Object repo, slot | Format-Table @{n = 'slot'; e = { "$($_.repo)/$($_.slot)" } }, role, @{n = 'state'; e = { if ($_.stale) { 'STALE' } elseif (-not $_.alive -and (P $_ 'sessionAlive' $false)) { 'session' } elseif (-not $_.alive -and $null -ne $_.chatIdleMin -and $_.chatIdleMin -le $chatWin) { 'chat' } elseif (-not $_.alive) { 'owner-gone' } else { 'ok' } } }, idleMin, @{n = 'chat'; e = { $c = "$(P $_ 'chat' '')"; if ($c) { ($c -split '-')[0] } else { '' } } }, @{n = 'chatMin'; e = { if ($null -ne $_.chatIdleMin) { $_.chatIdleMin } else { '-' } } }, branch, session, purpose, leaseId -AutoSize | Out-String -Width 230 | Write-Output
  }
  # B2 (2026-12-24, ADR 0017): slots kept OUT of allocation because they hold a lost lease's uncommitted work.
  if (@(P $v 'quarantine' @()).Count) {
    Write-Output '== SLOT QUARANTINE (uncommitted work of a lease that ended under its holder - never handed to a new lease; the holder takes it back with agentq lease -Slot <slot>)'
    # The cause is capped so the column always fits: -AutoSize DROPS a column that does not, and a long cause (a deep
    # path in a BROKEN reason) took the BROKEN label with it. `agentq quarantine` and `who` print it whole.
    @(P $v 'quarantine' @()) | Sort-Object repo, slot | Format-Table @{n = 'slot'; e = { "$($_.repo)/$($_.slot)" } }, @{n = 'since'; e = { "$(P $_ 'since' '')".Substring(0, [math]::Min(16, "$(P $_ 'since' '')".Length)) } }, @{n = 'holder'; e = { "$(P $_ 'holderSession' '')" } }, @{n = 'dirty'; e = { @(P $_ 'dirty' @()).Count } }, @{n = 'ref'; e = { "$(P $_ 'ref' '')" } }, @{n = 'cause'; e = { $qc = "$(P $_ 'cause' '')"; if ($qc.Length -gt 110) { $qc.Substring(0, 107) + '...' } else { $qc } } } -AutoSize | Out-String -Width 260 | Write-Output
  }
}
function ConvertTo-V2Json($v) {
  $chatWin = [double](P (Get-Config) 'leaseChatGraceMin' 30)
  @{
    leases = @($v.leases | ForEach-Object { [pscustomobject]@{
        leaseId = $_.leaseId; repo = $_.repo; slot = $_.slot; role = $_.role
        # state mirrors Format-V2Status' == SLOTS column (the table and the JSON must agree).
        # `chat` and `chatIdleMin` are OPTIONAL: `chat` is written when the lease is created (D7,
        # 2026-11-28) and is absent on every lease written before that, and reading a missing property
        # under Set-StrictMode -Version 3 THROWS instead of returning $null. `agentq status -Json` died
        # with "The property 'chat' cannot be found on this object" at the MCP client while the human
        # table was fine, because the table already read it through P. Read both through P here too.
        state = $(if ($_.stale) { 'STALE' } elseif (-not $_.alive -and (P $_ 'sessionAlive' $false)) { 'session' } elseif (-not $_.alive -and $null -ne (P $_ 'chatIdleMin' $null) -and (P $_ 'chatIdleMin' $null) -le $chatWin) { 'chat' } elseif (-not $_.alive) { 'owner-gone' } else { 'ok' })
        idleMin = (P $_ 'idleMin' $null); chatIdleMin = (P $_ 'chatIdleMin' $null); chat = (P $_ 'chat' ''); branch = $_.branch; session = $_.session; purpose = $_.purpose
        path = $_.path; pid = $_.pid; created = $_.created; beat = (Iso $_.beat); alive = $_.alive; stale = $_.stale
        # B1 (2026-12-24): the engine's own liveness verdict, so a consumer (agentq-reclaim, the hub, a reaper) judges a
        # holder the way agentq does - `alive` above is only the owner PID. Additive; read through P (StrictMode).
        why = "$(P $_ 'why' '')"; holderAlive = [bool](P $_ 'holderAlive' $false); sessionIdleMin = (P $_ 'sessionIdleMin' $null); sessionVia = "$(P $_ 'sessionVia' '')" } })
    releases = @($v.releases | ForEach-Object { $_ | Select-Object * -ExcludeProperty file })
    slotBudget = (Get-TaskSlotBudget)
    # B2: optional, so a reader written before 2026-12-24 is unaffected.
    slotQuarantine = @(@(P $v 'quarantine' @()) | ForEach-Object { [pscustomobject]@{ repo = "$(P $_ 'repo' '')"; slot = "$(P $_ 'slot' '')"; since = "$(P $_ 'since' '')"; holderSession = "$(P $_ 'holderSession' '')"; leaseId = "$(P $_ 'leaseId' '')"; purpose = "$(P $_ 'purpose' '')"; cause = "$(P $_ 'cause' '')"; ref = "$(P $_ 'ref' '')"; dirty = @(P $_ 'dirty' @()); path = "$(P $_ 'path' '')"; unreadable = [bool](P $_ 'unreadable' $false) } })
  }
}

# ================================================================================================
# PRIORITY CLASSES (2026-11-30)
# ------------------------------------------------------------------------------------------------
# agentq's queue is ALREADY non-FIFO (ADR 0002): a waiter is ranked by lane base + -Priority + bump +
# aging, and `seq` survives only as the tie-break. This adds a CLASS layer ON TOP of that, so an
# incident fix can outrank routine work on any lane with any bump, WITHOUT starving a normal waiter.
#
# WHERE: this file, not agentq.ps1. agentq.ps1 dot-sources agentq-v2.ps1 into its own script scope at
# the bottom, so a function defined HERE replaces the same-named one it defined earlier (Get-EffPrio)
# for every call made during the run dispatch - the class layer therefore lands without touching
# agentq.ps1. New-Ticket is WRAPPED (the original is captured first), never copied, so it cannot drift.
#
# BACKWARD COMPATIBILITY: a ticket with no `pclass` is `normal` (offset 0) and contributes NOTHING to
# Get-EffPrio, so every in-flight and legacy ticket ranks EXACTLY as before; only cross-class order
# changes, and only for a ticket that declared a class.
#
# THE FLAG: `-PriorityClass`/`-Critical` cannot be added here - agentq.ps1's argument parser refuses an
# unknown flag BEFORE this file is loaded, and phase 1 is not allowed to edit that parser. A class is
# therefore derived from the environment (`AGENTQ_PRIORITY_CLASS`), a hotfix/incident branch name, or an
# `incident` mark on the resource; $script:PClass exists as the extension point a future parser arm sets.
# ================================================================================================
$script:PriorityClassOrder = @('low', 'normal', 'high', 'critical')
$script:PriorityClassBase = [ordered]@{ critical = 1000; high = 200; normal = 0; low = -100 }
# Set by a parser arm / hook; read by Resolve-PriorityClass. A class offset dominates any lane (max 100)
# and any bump (bumpMax 50), so a `critical` outranks every non-critical waiter on every lane - that IS
# the "jump ahead" guarantee, and it is additive, so a `normal` ticket is unchanged.
$script:PClass = $null
$script:Critical = $false
$script:Preemptible = $false
$script:__CwdBranch = $null

# The class offsets, overridable by config `priorityClasses` (a partial map keeps the other defaults).
function Get-PriorityClassBase {
  $c = Get-Config
  if (-not ($c.ContainsKey('priorityClasses') -and $c['priorityClasses'] -is [Collections.IDictionary])) { return $script:PriorityClassBase }
  $pc = $c['priorityClasses']
  $o = [ordered]@{}
  foreach ($k in @('critical', 'high', 'normal', 'low')) {
    $o[$k] = if ($pc.Contains($k) -and $null -ne $pc[$k]) { [int]$pc[$k] } else { $script:PriorityClassBase[$k] }
  }
  $o
}

# A waiter is PROMOTED one class for every `starvationPromoteMin` minutes it has waited, capped at
# `critical`. Age -> infinity therefore reaches `critical`, where the `seq` tie-break (older first)
# decides - so a normal waiter is only ever overtaken by YOUNGER criticals: a bounded wait, no
# starvation. 0 disables promotion (the legacy ordering). Default 30.
function Get-StarvationPromoteMin {
  $c = Get-Config
  if ($c.ContainsKey('starvationPromoteMin') -and $null -ne $c['starvationPromoteMin']) { return [double]$c['starvationPromoteMin'] }
  30.0
}

# Normalise a class token, case-insensitively. An unknown non-empty token THROWS: a typo must never
# silently become `normal` (that would look like working priority that never fires).
function ConvertTo-PriorityClass([string]$v) {
  if (-not $v) { return 'normal' }
  $x = "$v".Trim().ToLowerInvariant()
  if ($script:PriorityClassOrder -contains $x) { return $x }
  if ($x -in 'crit', 'p1') { return 'critical' }
  if ($x -in 'med', 'medium') { return 'normal' }
  throw "unknown priority class '$v' (one of $($script:PriorityClassOrder -join '|'))"
}

# The class a NEW ticket carries, in order: the -Critical shorthand, the flag var, AGENTQ_PRIORITY_CLASS,
# a hotfix/incident branch, an `incident` mark on the resource, else `normal`.
function Resolve-PriorityClass([string]$res, [string]$branch, [string]$explicit) {
  if ($script:Critical) { return 'critical' }
  if ($explicit) { return (ConvertTo-PriorityClass $explicit) }
  if ($env:AGENTQ_PRIORITY_CLASS) { return (ConvertTo-PriorityClass $env:AGENTQ_PRIORITY_CLASS) }
  if ($branch -match '(?i)^(hotfix|incident|p1)/') { return 'critical' }
  if ($res) {
    try { $m = Get-Mark $res; if ($m -and "$(P $m 'state' '')" -match '(?i)incident') { return 'critical' } } catch {}
  }
  'normal'
}

# The EFFECTIVE class of a waiting ticket: its stored class plus age-based promotion.
function Get-EffClass($t) {
  $base = "$(P $t 'pclass' 'normal')"
  if ($script:PriorityClassOrder -notcontains $base) { $base = 'normal' }
  $idx = [array]::IndexOf($script:PriorityClassOrder, $base)
  $promote = Get-StarvationPromoteMin
  if ($promote -gt 0) {
    $waited = 0.0
    try { $waited = ((Now) - (Get-RankSince $t)).TotalMinutes } catch { $waited = 0.0 }
    if ($waited -gt 0) { $idx = [math]::Min($script:PriorityClassOrder.Count - 1, $idx + [int][math]::Floor($waited / $promote)) }
  }
  $script:PriorityClassOrder[$idx]
}

# The time a waiter ranks (ages) from: `rankFrom` - a land re-queued at the head (Invoke-LandRequeueHead, ADR 0029) -
# else its `created`. A ticket without `rankFrom` ranks exactly as before.
function Get-RankSince($t) {
  $rf = "$(P $t 'rankFrom' '')"
  if ($rf) { $x = ParseUtcOrNull $rf; if ($x) { return $x } }
  ParseUtc $t.created
}
# OVERRIDE of agentq.ps1's Get-EffPrio: class base + lane base + -Priority + bump + aging. With a missing
# class (offset 0) this number equals the old one exactly, so no legacy ordering moves.
function Get-EffPrio($t) {
  $lane = "$(P $t 'lane' 'gate')"
  $base = if ($LaneBase.Contains($lane)) { $LaneBase[$lane] } else { 50 }
  $aging = [int](Get-Config).agingMin
  $waited = ((Now) - (Get-RankSince $t)).TotalMinutes
  $age = if ($aging -gt 0) { 5 * [math]::Floor($waited / $aging) } else { 0 }
  (Get-PriorityClassBase)[(Get-EffClass $t)] + $base + [int](P $t 'prio' 0) + [int](P $t 'bump' 0) + $age
}

# The branch a ticket belongs to: the -Branch flag (land), else the repo/cwd HEAD branch, resolved once
# and cached. Any failure (not a repo, git absent) is `normal`-inducing, never fatal.
function Get-TicketBranch([string]$repoTop) {
  if ($script:Branch) { return "$script:Branch" }
  if ($null -ne $script:__CwdBranch) { return $script:__CwdBranch }
  $dir = if ($repoTop -and (Test-Path -LiteralPath $repoTop)) { $repoTop } else { (Get-Location).Path }
  $b = ''
  try { $b = "$(& git -C $dir rev-parse --abbrev-ref HEAD 2>$null)".Trim() } catch { $b = '' }
  if ($b -eq 'HEAD') { $b = '' }
  $script:__CwdBranch = $b
  $b
}

# WRAPPER of New-Ticket: run the ORIGINAL (captured before this definition replaces it), then persist the
# class and the preemptible marker. There is a sub-millisecond window between the original's atomic
# publish and this update during which the ticket ranks as `normal` - which is exactly the legacy default,
# and the next 1.5 s admission poll sees the class. A bad class token exits 2 (a typo is refused, not
# silently downgraded); any other failure leaves the ticket ranking as `normal` and never aborts creation.
$script:__AgentqNewTicket = ${function:New-Ticket}
function New-Ticket([string]$res, [string]$purpose, [string]$cmd, [string]$repoTop) {
  $t = & $script:__AgentqNewTicket $res $purpose $cmd $repoTop
  try {
    $cls = Resolve-PriorityClass $res (Get-TicketBranch $repoTop) "$script:PClass"
    # B4 (2026-12-24): the in-lock gate of a land holder (Invoke-GateRun sets AGENTQ_GATE_CLASS for that one
    # `agentq run`) ranks at least `high`: it runs INSIDE the cap-1 land lock, so every land of the repo waits
    # on it, while the pre-gates ahead of it in verify:<repo> hold no lock at all (measured 2026-12-24: an
    # in-lock gate queued 16 min behind four pre-gates). Never LOWERS a class the caller asked for.
    if ($env:AGENTQ_GATE_CLASS) {
      $gc = ConvertTo-PriorityClass $env:AGENTQ_GATE_CLASS
      if ([array]::IndexOf($script:PriorityClassOrder, $gc) -gt [array]::IndexOf($script:PriorityClassOrder, $cls)) { $cls = $gc }
    }
    $tset = @{ pclass = $cls; preemptible = [bool]$script:Preemptible }
    # ...and records WHICH land ticket it gates for, so the stall reaper sees the holder's gate is alive.
    if ($env:AGENTQ_GATE_FOR) { $tset.gateFor = "$env:AGENTQ_GATE_FOR" }
    Update-Ticket $t $tset
    # The IN-MEMORY ticket the same process then waits on must carry the class too: Wait-All hands the very
    # object New-Ticket returned to the preemptor, and a missing `pclass` there reads as `normal`.
    $t | Add-Member -NotePropertyName pclass -NotePropertyValue $cls -Force
    $t | Add-Member -NotePropertyName preemptible -NotePropertyValue ([bool]$script:Preemptible) -Force
  } catch {
    if ("$($_.Exception.Message)" -match 'unknown priority class') {
      [Console]::Error.WriteLine("agentq: $($_.Exception.Message)")
      exit 2
    }
  }
  $t
}

# ================================================================================================
# PREEMPTION (2026-11-30) - behind config `preemptRunning` (default FALSE)
# ------------------------------------------------------------------------------------------------
# A `critical` waiter may, ONLY when `preemptRunning` is on, take a slot from a STOPPABLE holder. It
# reuses the EXISTING preemption verdict (PREEMPT-OK | WAIT | NEVER) that `agentq eval` already computes
# - agentq.ps1's `Invoke-Eval` is the queue-authority for "can this holder be stopped?". Because phase 1/2
# may not edit agentq.ps1, the same predicate set is expressed once here as `Get-PreemptVerdict`, and the
# suite's agreement check pins it to `agentq eval` for the SAME holder (so the two can never drift).
#
# NEVER covers a deploy/release/land/pulumi/terraform/gcloud holder. A `land` holder is NEVER killed: it
# is checkpoint-SIGNALLED (a `<ticket>.preempt.json` file its process reads at a safe boundary). A
# WAIT/unreachable holder is left alone. With the flag off this section does nothing at all.
# ================================================================================================
function Get-PreemptRunning {
  $c = Get-Config
  [bool]($c.ContainsKey('preemptRunning') -and $c['preemptRunning'])
}
function Get-PreemptGraceMin {
  $c = Get-Config
  if ($c.ContainsKey('preemptGraceMin') -and $null -ne $c['preemptGraceMin'] -and [double]$c['preemptGraceMin'] -ge 0) { [double]$c['preemptGraceMin'] } else { 10.0 }
}

# The LIVENESS half of the verdict, @{ verdict; why }: gone pid / wedged (no child + ~no CPU) / stale
# heartbeat -> PREEMPT-OK, else WAIT. This is the half a `land` is SIGNALLED on (a land is signalled,
# never killed), so a healthy land stays WAIT and an unhealthy one is checkpoint-signalled.
function Get-PreemptLiveness($h) {
  $pid0 = [int](P $h 'pid' 0)
  if (-not (Test-Alive $h)) { return @{ verdict = 'PREEMPT-OK'; why = 'holder pid is GONE (crashed)' } }
  $beat = [double](P $h 'beatAgeMin' 999)
  $kids = 0; $cpu = $null
  if ($pid0 -gt 0) {
    try { $kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$pid0" -ErrorAction SilentlyContinue).Count } catch {}
    try { $cpu = (Get-Process -Id $pid0 -ErrorAction SilentlyContinue).CPU } catch {}
  }
  if ($kids -eq 0 -and ($null -eq $cpu -or $cpu -lt 0.5) -and $beat -gt 5) { return @{ verdict = 'PREEMPT-OK'; why = "no child processes and ~no CPU for $([math]::Round($beat)) min: the holder looks wedged" } }
  if ($beat -gt (2 * $StaleMin)) { return @{ verdict = 'PREEMPT-OK'; why = "heartbeat stale $([math]::Round($beat)) min (> 2x stale $StaleMin) though the pid lives" } }
  @{ verdict = 'WAIT'; why = "holder is alive and working (children=$kids, cpu=${cpu}s): let it finish" }
}

# The FULL verdict = liveness, overridden to NEVER by the deploy/release/land/pulumi/terraform/gcloud
# command class. Mirrors agentq.ps1's Invoke-Eval verdicts; the suite's agreement check pins the two
# to the same answer for the same holder.
function Get-PreemptVerdict($h, [string]$res) {
  $cmd = "$(P $h 'cmd' '') `"$(P $h 'purpose' '')`""
  if ($cmd -match '(?i)deploy|release|land|pulumi|terraform apply|gcloud run (replace|update)|vercel') { return @{ verdict = 'NEVER'; why = 'deploy/release/land holder: stopping it mid-flight can leave a half-shipped result' } }
  Get-PreemptLiveness $h
}

# What to DO with a stoppable holder: a `land:*` holder is SIGNALLED (never killed); every other resource
# is BROKEN; a non-stoppable holder is SKIPPED. Pure, so the suite pins every branch.
function Get-PreemptAction([string]$res, [bool]$stoppable) {
  if (-not $stoppable) { return 'skip' }
  if ("$res" -like 'land:*') { return 'signal-land' }
  'break'
}

# The preemptor. Called once per admission poll from Invoke-StalledHolderReap (which Wait-All already runs
# for every waiter). Returns the count of holders acted on and never writes to stdout.
function Invoke-PriorityPreempt([object[]]$Tickets) {
  if (-not (Get-PreemptRunning)) { return 0 }
  if ($script:ReadOnly) { return 0 }
  $mine = @($Tickets | ForEach-Object { $_.id })
  if (-not @($Tickets | Where-Object { (Get-EffClass $_) -eq 'critical' }).Count) { return 0 }
  $n = 0
  $res = @($Tickets | ForEach-Object { "$($_.resource)" } | Where-Object { $_ } | Sort-Object -Unique)
  foreach ($r in $res) {
    $live = @(Get-Live $r); if (-not $live) { continue }
    $cap = Get-Capacity $r
    foreach ($h in @($live | Where-Object { Test-Held $_ $live $cap })) {
      if ($h.id -in $mine) { continue }                                   # never touch my own run
      if ("$r" -like 'land:*') {
        # a land holder is SIGNALLED, never killed: it yields at its own checkpoint (preemptGraceMin bound).
        # It is signalled on the LIVENESS verdict (a healthy land is WAIT; a wedged/stale one is signal-eligible).
        $lv = Get-PreemptLiveness $h
        if ((Get-PreemptAction $r ($lv.verdict -eq 'PREEMPT-OK')) -ne 'signal-land') { continue }
        $pf = "$($h.file).preempt.json"
        if (-not (Test-Path -LiteralPath $pf)) {
          try { [IO.File]::WriteAllText($pf, (@{ by = "$Session"; at = (Iso (Now)); reason = $lv.why } | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)) } catch { continue }
          Write-Journal @{ event = 'priority-preempt-signal'; resource = $r; ticket = $h.id; holderSession = "$(P $h 'session' '')"; reason = $lv.why }
          [Console]::Error.WriteLine("agentq: priority-preempt - SIGNALLED land holder $($h.id) on ${r} to yield at its next checkpoint (never killed)")
          $n++
        }
        continue
      }
      $v = Get-PreemptVerdict $h $r
      if ((Get-PreemptAction $r ($v.verdict -eq 'PREEMPT-OK')) -ne 'break') { continue }   # WAIT / NEVER are final
      Write-Journal @{ event = 'priority-preempt'; resource = $r; ticket = $h.id; holderSession = "$(P $h 'session' '')"; reason = $v.why }
      Remove-Ticket $h "priority-preempt: $($v.why)" 'break'
      [Console]::Error.WriteLine("agentq: priority-preempt - broke STOPPABLE holder $($h.id) on ${r} to admit a critical waiter ($($v.why))")
      $n++
    }
  }
  return $n
}

# A land holder's checkpoint: if a preempt signal is present, yield gracefully and re-queue NOTHING (the
# caller re-runs). Returns $true when the holder should stop. Bounded by preemptGraceMin in the journal.
function Test-PreemptYield([object]$t) {
  if (-not (Get-PreemptRunning) -or -not $t) { return $false }
  $f = "$(P $t 'file')"; if (-not $f) { return $false }
  $pf = "$f.preempt.json"
  if (-not (Test-Path -LiteralPath $pf)) { return $false }
  return $true
}
