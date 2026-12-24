<#
devcloud-autoscale — keep the cloud lanes elastic so agents stop waiting in a queue (2026-12-17).

WHY: `agentq run -Where cloud` and every land gate submit to ONE workspace VM whose runner claims
exactly ONE job at a time. Measured over 7 days (journal): land:codai wait p95 506 s (max 2894 s, 60
waits > 5 min), gate:machine p95 319 s; land was ~60% of all fleet queue time. Nothing scaled: a second
job queued behind the first while one 64 vCPU box idled at 3%. Meanwhile siblings scaled OUT BY HAND:
ws-codai-4/5 were created and registered, which is the proof that more nodes = more throughput — this
script is what does it automatically, and what takes the capacity back.

MODEL (aligned with the live fleet, 2026-12-17): every node is its OWN workspace id with its own VM
(`ws-<id>`), its own queue, heartbeat and busy marker — a clone created by `dev-vm-provision.ps1`
REWRITES the identity (`devcloud-ws`) to the new name, so all existing client machinery (resume, heal,
status, prewarm) works per node unchanged. NODES OF ONE REPO ARE GROUPED BY THE NAME STEM:
  group(codai) = { codai, codai-2, codai-3, codai-4, codai-5, codai-b1, ... }  (names in cloudRegistry
  whose stem — the name minus a trailing `-<digits>` or `-b<digits>` — equals the stem).
The group IS the capacity of that lane: placement (agentq.ps1 `Resolve-WorkspaceForLane`) picks the
LEAST-LOADED candidate from the loadmap this script publishes, and this script keeps
`running nodes >= depth + running jobs` up to the cap, by RESUMING a parked member or SPAWNING one.

TRIGGERS
  -Demand  a cloud submit saw its workspace enqueue: scale UP only (cheap, and designed to be launched
           DETACHED by agentq-cloud.ps1 so capacity appears while the caller is already waiting).
  -All     the periodic janitor (scheduled task `codai-cloud-autoscale`, every 5 min): for every group
           that has depth, running jobs or parked members: scale up the same way, then scale DOWN
           (wedge-reset a stalled node, delete parked members beyond the reserve and past
           idleDeleteHours), refresh the loadmap, raise the disk alarm when freeGB is below the floor.
  Default  -Ws <name> without -All/-Demand = one janitor pass for that group.

POLICY (config `cloudAutoscale`, all optional; defaults = the 2026-12-17 owner decision)
  enabled            true
  reserve            { "<stem>": N } members to KEEP besides the primary, counted in ANY VM state (a
                     reserve that is running a job is still a reserve). The janitor never deletes below
                     it; a missing one is created in park mode (it boots, claims nothing, suspends itself
                     after its idle window). Owner 2026-12-24: codai 2 (codai-b2, codai-b3), brivio 0.
  maxNodesPerWs      6 (the group cap: primary + reserves + bursts; codai already has 5 members)
  maxNodesPerStem    { "<stem>": N } per-group override of maxNodesPerWs (1 = never burst: Windows lanes,
                     and lanes whose client clone is shallow so a fresh node cannot take a full bundle)
  cooldownMin        6 (min gap between two scale-up PASSES per group)
  idleDeleteHours    72 (a parked member beyond the reserve, suspended longer than this, is deleted)
  diskFloorGB        24 (below this every node raises disk-low; 8 GB is the runner's hard floor)
  standard           false (bursts are SPOT; a reserve may prefer -Standard = on-demand)
  burstTargets       [ { project, zone, machineType?, serviceAccount? } ] cells a spawn may use, in order,
                     possibly in ANOTHER project than the stem (2026-12-24: the devcloud project
                     dragos-devcloud, so lanes never take codai-training quota from training/CI runs).
                     A cell is skipped when it already hosts a devcloud node (one 32-vCPU node per family
                     per region under the clamp) or its region lacks the CPU family, INSTANCES or
                     DISKS_TOTAL_GB for boot disk + suspended RAM. Absent: legacy burstZones (stem project).
                     { "provider": "azure", subscription?, region?, spot?, stems? } = an EPHEMERAL Azure
                     node (az-provision.ps1 picks the enrolled subscription x region with a free slot, live
                     quota re-checked, never raised; 8 vCPU per cell). It is never parked, resumed or reset:
                     its state is its heartbeat (PROVISIONING while it boots), it deletes its own group when
                     idle, and the janitor deletes + deregisters one that deleted itself or went silent.
                     `stems` (any target) = the groups it may serve, e.g. Azure for the small lanes only.
  azureBootMin       25 (an Azure node that has not beaten this long after its creation never booted: STALE)
  azureEstateTickMin 15 (the -All janitor runs `azure-estate.ps1 tick -Apply` at most this often: enroll new or
                     lent subscriptions, stop placing on Disabled ones, sweep orphan node groups; 0 = off)
  cloneSource        'codai' (the workspace read for the shape when no group member VM exists)
  maxSpawnsPerDay    4 (per group, a hard ceiling; 23 nodes were created in 30 h on 2026-12-21..22)
  staleQueueMin      120 (queue entries older than this are not demand: their client has given up)
  bootDiskGb         0 = the source's size (250 fits a pd-balanced disk in SSD_TOTAL_GB=250)

COSTS (stated, from the provision build): a codai-shaped node is ~$1.5-2.6/h while RUNNING and ~$47/mo
parked (300 GB disk + suspended RAM). Every action is journaled and counted in the state file.

STATE  ~/.codai/coord/autoscale/<stem>.json  — per-group document (hub /ops/agentq reads it).
       ~/.codai/coord/autoscale/loadmap.json — per-node {depth, busy, state, freeGB}, read by placement.
       Both are written on EVERY pass, even when nothing is done. Schema (pinned):
         group { stem, updatedAt, queueDepth, running, busy, want, nodes[ {name,state,busy,freeGB,
                 idleSec,heartbeatAgeSec,depth,role} ], plan, lastAction, counters, reserve, maxNodes }
JOURNAL  autoscale {stem, depth, running, busy, want, actions, applied, why}; node-created {stem, node,
         role, provider}; node-deleted {stem, node, reason, provider?}; node-resumed {stem, node}; disk-low {node, freeGB}.
EXIT     0 clean, 2 usage, 3 some action failed (each named). -Json prints the group documents.
#>
param(
  [string]$Ws,
  [switch]$All,
  [switch]$Demand,
  [switch]$Apply,
  [switch]$Json,
  [switch]$Quiet,
  [int]$CooldownMin = -1,
  [int]$MaxNodes = -1,
  [int]$IdleDeleteHours = -1,
  [int]$StallResetMin = 15,
  [string]$CtlProject = 'dragos-devcloud',
  # The LIVE config, wherever this script runs from: $PSScriptRoot first (the installed copy lives beside
  # it in ~/.copilot/bin), then the installed location (running from the repo checkout in ps/devcloud,
  # whose sibling config is the STALE twin - measured 2026-12-17: an empty registry made the whole group
  # resolution collapse to the builtin 'codai' and every count read as 1).
  [string]$ConfigPath = $(if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { foreach ($c in @((Join-Path $PSScriptRoot 'agentq-config.json'), (Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json'))) { if (Test-Path -LiteralPath $c) { $c; break } } })
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$script:Fail = 0
# Resolved lazily by Gcloud(); declared here because Set-StrictMode 3 THROWS on reading an unset
# script-scope variable rather than returning $null.
$script:GcloudExe = ''
function Say([string]$s) { if (-not $Quiet) { [Console]::Out.WriteLine($s) } }
function Warn([string]$s) { [Console]::Error.WriteLine($s) }

$Root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
$Journal = Join-Path $Root 'journal.jsonl'
$StateDir = Join-Path $Root 'autoscale'
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Force $StateDir | Out-Null }
$Session = foreach ($v in $env:AGENTQ_SESSION, $env:COPILOT_SESSION_ID, $env:COPILOT_AGENT_SESSION_ID, $env:CLAUDE_SESSION_ID, $env:CODEX_SESSION_ID) { if ($v) { $v; break } }
if (-not $Session) { $Session = "term-$(try { (Get-Process -Id $PID).Parent.Id } catch { 0 })" }

# --- journal (same shape/contract as agentq-cloud.ps1: ISO ts, one compressed line, mutex-guarded) ---
$script:JournalMutex = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
function Write-Journal([hashtable]$e) {
  $e.ts = [DateTime]::UtcNow.ToString('o'); $e.session = $Session
  $line = $e | ConvertTo-Json -Compress -Depth 6
  try { try { [void]$script:JournalMutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] {}; [IO.File]::AppendAllText($Journal, $line + "`n", [Text.UTF8Encoding]::new($false)) }
  finally { try { $script:JournalMutex.ReleaseMutex() } catch {} }
}
# The fleet's notification channel, verbatim from agentq.ps1's Send-Signal (2026-12-17): a one-line POST
# to the local event API with a 1 s timeout. Silent by design - an alarm must never fail the tick.
function Send-Signal([string]$kind, [string]$msg) {
  if ($env:AGENTQ_NO_SIGNAL) { return }
  try {
    $body = @{ event = $kind; source = 'agentq'; message = $msg } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri 'http://127.0.0.1:3737/api/copilot/event' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 1 | Out-Null
  } catch {}
}

# --- pure helpers (driven directly by ps/tests/test-devcloud-autoscale.ps1) -------------------------
# The STEM of a workspace name: minus a trailing -<digits> or -b<digits>. 'codai-4' -> 'codai',
# 'codai-b1' -> 'codai', 'watch-faces' -> 'watch-faces' (a dash followed by a WORD is part of the name,
# never a suffix). Pure, so the suite pins the arithmetic without touching gcloud.
function Get-WsStem([string]$name) {
  if ($name -match '^(?<stem>.+?)-(?:b)?\d+$') { return $Matches['stem'] }
  $name
}
# The members of a group: every registered workspace whose stem equals $stem, sorted (primary first:
# the exact stem name, then the rest alphabetically). Pure: takes the registry NAMES only.
function Get-GroupMembers([string[]]$registryNames, [string]$stem) {
  $members = @($registryNames | Where-Object { (Get-WsStem $_) -eq $stem } | Sort-Object)
  if ($members -contains $stem) { $members = @($stem) + @($members | Where-Object { $_ -ne $stem }) }
  $members
}
# How many nodes the group SHOULD have: queued jobs + jobs already running, clamped to [0, cap].
# Pure, so the suite can drive the boundary values (0 depth + 0 busy -> 0; depth 3 busy 1 cap 4 -> 4).
function Get-WantNodes([int]$depth, [int]$busy, [int]$cap) {
  $w = $depth + $busy
  if ($w -lt 0) { $w = 0 }
  if ($w -gt $cap) { $w = $cap }
  $w
}
# The next free member name for a group: '<stem>-b<N>' with N above every taken b-number, never
# colliding with a sibling scheme's '<stem>-<N>'. Pure.
function Get-NextNodeName([string]$stem, [string[]]$members) {
  $n = 1
  foreach ($m in $members) { if ($m -match "^$([regex]::Escape($stem))-b(\d+)$") { $k = [int]$Matches[1]; if ($k -ge $n) { $n = $k + 1 } } }
  "$stem-b$n"
}

# Quota key for a machine type: 'n2-standard-32' -> @{ metric = 'N2_CPUS'; vcpus = 32 }; $null when the
# shape is unexpected (the caller then skips the pre-check and tries the zone as before). Pure.
# WHY (measured 2026-12-17): burst zones are SHARED between stems (ws-agentq-lx-b2 took west6's whole
# 32-vCPU N2 grant while ws-codai-b3 was parked there), and a region's family quota is what a resume or
# create actually fails on ("Quota 'N2_CPUS' exceeded. Limit: 32.0 in region europe-west6").
function Get-MachineQuotaKey([string]$machineType) {
  if (-not $machineType) { return $null }
  $parts = @($machineType -split '-' | Where-Object { $_ })
  if ($parts.Count -lt 3) { return $null }
  $vcpus = 0
  try { $vcpus = [int]$parts[-1] } catch { return $null }
  if ($vcpus -le 0) { return $null }
  @{ metric = ("$($parts[0].ToUpper())" + '_CPUS'); vcpus = $vcpus }
}
# 'europe-west6-a' -> 'europe-west6'. Pure.
function Get-ZoneRegion([string]$zone) {
  if (-not $zone) { return '' }
  $zone -replace '-[a-z]$', ''
}
# A queue entry name carries its submit time (`<yyyyMMdd-HHmmss>-<hex>.json`, agentq-cloud.ps1). An entry
# older than the window has no waiting client left (the client aborts after agentqCloudStallAbortSec), so
# it is NOT demand. Counting it fed the 2026-12-21 runaway: one dead job on a parked member
# (ws/agentq-b2/queue, submitted 2026-12-15) kept `want` above `running` for days and 23 burst nodes were
# created for a job only agentq-b2 itself could ever claim. An unparsable name counts (unknown = demand). Pure.
function Test-QueueEntryFresh([string]$objName, [datetime]$nowUtc, [int]$maxAgeMin) {
  $m = [regex]::Match("$objName", '(\d{8}-\d{6})-[0-9a-fA-F]+\.json$')
  if (-not $m.Success) { return $true }
  $t = [datetime]::MinValue
  $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
  if (-not [datetime]::TryParseExact($m.Groups[1].Value, 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$t)) { return $true }
  (($nowUtc - $t).TotalMinutes -le $maxAgeMin)
}
# Queue depth per workspace from ONE `gcloud storage ls --recursive gs://<bucket>/ws/` listing. That listing
# prints a header line per directory (`gs://.../ws/<ws>/queue/:`), which matched the entry pattern and, having
# no timestamp, counted as one more FRESH job: every non-empty queue read one deeper than it was (measured
# 2026-12-24, one synthetic entry read as depth 2 and want 2). Headers are skipped; only fresh entries count. Pure.
function Get-QueueDepthsFromListing([string[]]$lines, [datetime]$nowUtc, [int]$maxAgeMin) {
  $d = @{}
  foreach ($ln in @($lines)) {
    $x = "$ln".Trim()
    if (-not $x -or $x.EndsWith(':')) { continue }
    $m = [regex]::Match($x, '/ws/([^/]+)/queue/[^/]+$')
    if ($m.Success -and (Test-QueueEntryFresh $x $nowUtc $maxAgeMin)) { $w = $m.Groups[1].Value; $d[$w] = [int]($d[$w]) + 1 }
  }
  $d
}
# A node is busy only when its VM can run anything (2026-12-24). Measured 2026-12-21: ws-agentq had been
# TERMINATED since 2026-12-15 with its last heartbeat frozen at `state: busy`, and that stale flag alone
# held `busy = 1` (so want >= 1) for the whole group. A heartbeat older than the window is not evidence
# of a running job either; a busy MARKER still counts unless the VM is known to be down. Pure.
function Test-NodeBusy([string]$hbState, [bool]$busyMark, [string]$vmState, $hbAgeSec, [int]$maxHbAgeSec) {
  if ($vmState -and $vmState -notin 'RUNNING', 'STAGING', 'PROVISIONING') { return $false }
  if ($busyMark) { return $true }
  ($hbState -eq 'busy') -and ($null -ne $hbAgeSec) -and ([int]$hbAgeSec -le $maxHbAgeSec)
}
# Spawns allowed for a group in the last 24 h (2026-12-24): a hard ceiling under every other rule, so a
# misread input costs at most N nodes a day instead of the 23 created 2026-12-21..22. 0 = no ceiling. Pure.
function Test-SpawnBudget([string[]]$spawnTimes, [datetime]$nowUtc, [int]$maxPerDay) {
  if ($maxPerDay -le 0) { return $true }
  $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
  $recent = 0
  foreach ($s in @($spawnTimes | Where-Object { $_ })) {
    $t = [datetime]::MinValue
    if ([datetime]::TryParse("$s", [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$t) -and (($nowUtc - $t).TotalHours -lt 24)) { $recent++ }
  }
  ($recent -lt $maxPerDay)
}
# Members that EXIST besides the primary, in ANY VM state. A reserve is "members kept available": one that is
# RUNNING a job (or idling toward its self-suspend) is still one of them. Counting only SUSPENDED/TERMINATED
# members read every awake reserve as missing - measured 2026-12-24 in a dry run of this script: with
# codai-b2/b3 RUNNING minutes before their suspend it planned `spawn-member codai-b4`, and every later tick
# would have planned another. A registered member whose VM is gone has no state and does not count. An
# EPHEMERAL Azure member never counts (2026-12-24): it deletes itself when idle, and counting it would let the
# janitor delete a parked GCE reserve in its place. Pure.
function Get-ReserveHave($rows, [string]$stem) {
  @($rows | Where-Object { $_ -and "$($_.name)" -ne $stem -and "$($_.state)" -and (Get-EntryProvider $_) -ne 'azure' }).Count
}
# The provider of a registry entry, a row or a burst target: 'azure' for an EPHEMERAL Azure node
# (az-provision.ps1 / azure-estate.ps1), else 'gce'. Pure.
function Get-EntryProvider($entry) {
  if ($null -eq $entry) { return 'gce' }
  $v = if ($entry -is [System.Collections.IDictionary]) { $entry['provider'] } elseif ($entry.PSObject.Properties['provider']) { $entry.provider } else { $null }
  if ("$v" -match '^(?i)azure$') { 'azure' } else { 'gce' }
}
# The state of an EPHEMERAL Azure member (2026-12-24), from what it publishes: the autoscaler never calls a
# lifecycle op on it (never parked, resumed or reset; it deletes itself when idle). RUNNING = it beats;
# PROVISIONING = no heartbeat of its own yet and created less than bootMin ago (it counts as running, like a
# GCE VM that is booting); DELETED = it announced its own deletion; STALE = silent past staleSec, or never beat
# within bootMin (dead or wedged: the janitor deletes its group). A heartbeat older than createdAt was written
# by a previous node of the same name and is ignored. Pure.
function Get-AzureMemberState([string]$hbState, $hbAt, [string]$createdAt, [datetime]$nowUtc, [int]$staleSec, [int]$bootMin) {
  $created = $null
  $tp = [datetime]::MinValue
  if ($createdAt -and [datetime]::TryParse($createdAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$tp)) { $created = $tp.ToUniversalTime() }
  $at = $null
  if ($null -ne $hbAt -and "$hbAt") { try { $at = ([datetime]$hbAt).ToUniversalTime() } catch { $at = $null } }
  if ($at -and $created -and $at -lt $created) { $at = $null }
  if ($at -and $hbState -eq 'deleting') { return 'DELETED' }
  if ($at -and ($nowUtc - $at).TotalSeconds -le $staleSec) { return 'RUNNING' }
  if (-not $at -and $created -and ($nowUtc - $created).TotalMinutes -lt $bootMin) { return 'PROVISIONING' }
  'STALE'
}
# The parked members the janitor deletes: past idleDeleteHours, oldest heartbeat first, never the primary,
# never more than the members above the reserve, and only while the group is quiet (at most one RUNNING).
# The old per-row `parked - 1 >= reserve` test was never decremented, so on a quiet day EVERY old parked
# member passed it in the same tick (both codai reserves deleted at once, then respawned elsewhere). Pure.
function Get-JanitorDeletes($rows, [string]$stem, [int]$reserveN, [int]$idleDeleteHours) {
  $spare = (Get-ReserveHave $rows $stem) - $reserveN
  if ($spare -le 0) { return @() }
  if (@($rows | Where-Object { $_ -and "$($_.state)" -eq 'RUNNING' }).Count -gt 1) { return @() }
  $old = @($rows | Where-Object { $_ -and "$($_.name)" -ne $stem -and "$($_.state)" -in 'SUSPENDED', 'TERMINATED' -and $null -ne $_.heartbeatAgeSec -and [int]([int]$_.heartbeatAgeSec / 3600) -ge $idleDeleteHours } | Sort-Object { [int]$_.heartbeatAgeSec } -Descending)
  @($old | Select-Object -First $spare)
}
# RAM of a machine type in GB. A SUSPENDED VM's memory is stored against the region's DISKS_TOTAL_GB:
# measured 2026-12-23, every idle self-suspend of ws-agentq-b11 failed "Quota 'DISKS_TOTAL_GB' exceeded.
# Limit: 2048.0 in region europe-west8" because 4 parked clones (300 GB disk + 128 GB state each) filled
# it - so 4 nodes ran idle at on-demand rates instead of suspending. Standard = 4 GB/vCPU, highmem = 8,
# highcpu = 1 (N2/N2D/C2D/E2) or 2 (the N4/C3/C4 generation). $null when the shape is unknown. Pure.
function Get-MachineRamGb([string]$machineType) {
  $m = [regex]::Match("$machineType", '^([a-z0-9]+)-(standard|highcpu|highmem)-(\d+)$')
  if (-not $m.Success) { return $null }
  $v = [int]$m.Groups[3].Value
  switch ($m.Groups[2].Value) {
    'standard' { return 4 * $v }
    'highmem' { return 8 * $v }
    'highcpu' { if ($m.Groups[1].Value -in 'n2', 'n2d', 'c2d', 'e2') { return $v } else { return 2 * $v } }
  }
  $null
}
# The ordered cells a spawn may try (2026-12-24). `burstTargets` = explicit {project, zone, machineType?,
# serviceAccount?} cells, so a burst can live in ANOTHER project than its stem - the devcloud project
# (dragos-devcloud) instead of codai-training, whose regional quota belongs to training and CI runs.
# Without it: the legacy `burstZones` in the stem's own project, then the stem's own zone. Pure.
# A target { "provider": "azure", subscription?, region?, spot?, stems? } is an EPHEMERAL Azure cell
# (az-provision.ps1 picks the subscription x region with a free slot). `stems` (any target, optional) = the
# groups it serves: an Azure cell has 8 vCPU (10 cores per region and subscription, never raised), too small
# for some lanes (2026-12-24: codai stays on GCE).
function Get-SpawnCells($burstTargets, [string[]]$burstZones, [string]$stemProject, [string]$stemZone, [string]$defaultMachineType, $zoneMachineTypes, [string]$stem = '') {
  $cells = @()
  $bt = @($burstTargets | Where-Object { $_ })
  if ($bt.Count) {
    foreach ($t in $bt) {
      if ($stem -and $t.PSObject.Properties['stems'] -and @($t.stems).Count -and -not (@($t.stems | ForEach-Object { "$_" }) -contains $stem)) { continue }
      if ((Get-EntryProvider $t) -eq 'azure') {
        $cells += [pscustomobject]@{ provider = 'azure'; project = $(if ($t.PSObject.Properties['subscription']) { "$($t.subscription)" } else { '' }); zone = $(if ($t.PSObject.Properties['region']) { "$($t.region)" } else { '' }); machineType = ''; serviceAccount = ''; spot = [bool]$(if ($t.PSObject.Properties['spot']) { $t.spot } else { $false }) }
        continue
      }
      $p = "$($t.project)"; $z = "$($t.zone)"
      if (-not $p -or -not $z) { continue }
      $mt = if ($t.PSObject.Properties['machineType'] -and "$($t.machineType)") { "$($t.machineType)" } else { $defaultMachineType }
      $sa = if ($t.PSObject.Properties['serviceAccount']) { "$($t.serviceAccount)" } else { '' }
      $cells += [pscustomobject]@{ provider = 'gce'; project = $p; zone = $z; machineType = $mt; serviceAccount = $sa; spot = $false }
    }
    return $cells
  }
  foreach ($z in @(@($burstZones) + @(''))) {
    $zz = if ("$z") { "$z" } else { $stemZone }
    $mt = $defaultMachineType
    if ("$z" -and $zoneMachineTypes -and $zoneMachineTypes.PSObject.Properties["$z"]) { $mt = "$($zoneMachineTypes.PSObject.Properties["$z"].Value)" }
    $cells += [pscustomobject]@{ provider = 'gce'; project = $stemProject; zone = $zz; machineType = $mt; serviceAccount = ''; spot = $false }
  }
  $cells
}
# A region's quota list -> metric -> free (limit - usage) as [double], never [int]: LOCAL_SSD_TOTAL_GB reports
# a limit of ~9.2e18 in every region, and one [int] overflow threw inside the loop and turned the WHOLE map
# into $null (= not measured, every check silently skipped) - caught 2026-12-24 before it shipped. Pure.
function ConvertTo-QuotaFree($quotas) {
  $q = @{}
  foreach ($x in @($quotas | Where-Object { $_ })) { $q["$($x.metric)"] = [double]$x.limit - [double]$x.usage }
  $q
}
# Why a cell (project + region) cannot take a new node, or $null when it can (2026-12-24). $quota = metric
# -> free (limit - usage) for the region, $null = not measured (the create is then the test, as before).
# A cell that already HOSTS a devcloud node is refused: under the clamp a region grants ONE 32-vCPU node
# per family, so two nodes there can never both run and the parked one's resume fails. Occupancy comes
# from the fleet listing; $null (listing failed) refuses too - a failed read must never add a node. Pure.
function Get-CellRefusal($quota, $occupied, $vcpus, [string]$cpuMetric, $diskNeedGb) {
  if ($null -eq $occupied) { return 'cell occupancy unknown (instance listing failed)' }
  if ([int]$occupied -gt 0) { return "already hosts $occupied devcloud node(s)" }
  if ($null -eq $quota) { return $null }
  if ($cpuMetric -and $quota.ContainsKey($cpuMetric) -and $null -ne $vcpus -and [double]$quota[$cpuMetric] -lt [double]$vcpus) { return "$cpuMetric free $($quota[$cpuMetric]) < $vcpus" }
  if ($quota.ContainsKey('INSTANCES') -and [double]$quota['INSTANCES'] -lt 1) { return 'INSTANCES full' }
  if ($null -ne $diskNeedGb -and $quota.ContainsKey('DISKS_TOTAL_GB') -and [double]$quota['DISKS_TOTAL_GB'] -lt [double]$diskNeedGb) { return "DISKS_TOTAL_GB free $($quota['DISKS_TOTAL_GB']) < $diskNeedGb (boot disk + suspended RAM)" }
  $null
}

# --- config ---------------------------------------------------------------------------------------
$cfg = @{}
try { if (Test-Path -LiteralPath $ConfigPath) { $o = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $cfg[$p.Name] = $p.Value } } } catch { Warn "devcloud-autoscale: config unreadable ($($_.Exception.Message)); defaults only" }
$registry = @{}
if ($cfg['cloudRegistry']) { foreach ($p in $cfg['cloudRegistry'].PSObject.Properties) { $registry[$p.Name] = @{ project = "$($p.Value.project)"; zone = "$($p.Value.zone)"; provider = (Get-EntryProvider $p.Value); createdAt = $(if ($p.Value.PSObject.Properties['createdAt']) { "$($p.Value.createdAt)" } else { '' }) } } }
if (-not $registry.ContainsKey('codai')) { $registry['codai'] = @{ project = 'codai-training'; zone = 'europe-west4-a'; provider = 'gce'; createdAt = '' } }
$auto = $cfg['cloudAutoscale']
function Get-AutoPolicy([string]$ws) {
  $p = @{ enabled = $true; reserve = @{}; maxNodesPerWs = 6; cooldownMin = 6; idleDeleteHours = 72; diskFloorGB = 24; standard = $false; machineType = ''; bootDiskType = ''; bootImage = ''; bootDiskGb = 0; preferSpawn = $false; burstZones = @(); zoneMachineTypes = @{}; burstTargets = @(); maxSpawnsPerDay = 4; staleQueueMin = 120; cloneSource = 'codai' }
  if ($auto) {
    foreach ($k in 'enabled', 'maxNodesPerWs', 'cooldownMin', 'idleDeleteHours', 'diskFloorGB', 'standard', 'machineType', 'bootDiskType', 'bootImage', 'bootDiskGb', 'preferSpawn', 'zoneMachineTypes', 'maxSpawnsPerDay', 'staleQueueMin', 'cloneSource') {
      $v = $auto.PSObject.Properties[$k]; if ($v -and $null -ne $v.Value) { $p[$k] = $v.Value }
    }
    $r = $auto.PSObject.Properties['reserve']
    if ($r -and $r.Value) { foreach ($q in $r.Value.PSObject.Properties) { $p.reserve[$q.Name] = [int]$q.Value } }
    $bz = $auto.PSObject.Properties['burstZones']
    if ($bz -and $bz.Value) { $p.burstZones = @($bz.Value | ForEach-Object { "$_" } | Where-Object { $_ }) }
    $btg = $auto.PSObject.Properties['burstTargets']
    if ($btg -and $btg.Value) { $p.burstTargets = @($btg.Value | Where-Object { $_ }) }
    # preferSpawn (2026-12-17): under the account-wide GCP clamp, parked 64-vCPU members can never be
    # resumed (family quota C4D=8), so a scale-up must go straight to a SPAWN with the machine-type
    # override + a burst zone - otherwise every tick burns its one action on a resume that cannot work.
  }
  if ($CooldownMin -ge 0) { $p.cooldownMin = $CooldownMin }
  if ($MaxNodes -gt 0) { $p.maxNodesPerWs = $MaxNodes }
  # Per-stem cap (2026-12-24), e.g. { "agentq-win": 1, "brivio": 1 }: a burst is cloned onto the policy's
  # Linux bootImage, so a Windows lane must never burst (ws-agentq-win-b1/b2 were Linux VMs labelled
  # os=windows), and a lane whose client clone is shallow (brivio) needs a seeded /work checkout that a
  # fresh burst does not have. Cap 1 = the primary only: it is still resumed, never cloned.
  if ($auto -and $auto.PSObject.Properties['maxNodesPerStem'] -and $auto.maxNodesPerStem -and $auto.maxNodesPerStem.PSObject.Properties[$ws]) { $p.maxNodesPerWs = [int]$auto.maxNodesPerStem.PSObject.Properties[$ws].Value }
  if ($IdleDeleteHours -gt 0) { $p.idleDeleteHours = $IdleDeleteHours }
  $p
}
# Append a member to every repo list that names $stem (so placement sees the new node), and register its
# project/zone. Written atomically onto the LIVE config; install.ps1 merges (never replaces) this file.
# Serialised read-modify-write for the LIVE config (MEASURED 2026-12-17: several autoscaler processes
# plus manual edits clobbered each other - a lost update dropped codai-2..6 from cloudWorkspaces and
# reverted a policy key. Every writer takes a lock file and re-reads immediately before writing; a
# verify-after-write retries when another writer won the race.
function Update-Config([scriptblock]$mutate, [string]$what) {
  for ($attempt = 1; $attempt -le 4; $attempt++) {
    $fs = $null
    $t = "$ConfigPath.tmp-$PID"
    try {
      $lockPath = "$ConfigPath.lock"
      $sw = [Diagnostics.Stopwatch]::StartNew()
      while ($null -eq $fs) {
        try { $fs = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ($sw.Elapsed.TotalSeconds -gt 10) { throw "config lock held too long by another writer" }; Start-Sleep -Milliseconds 250 }
      }
      $o = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
      & $mutate $o | Out-Null
      [IO.File]::WriteAllText($t, ($o | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
      [IO.File]::Move($t, $ConfigPath, $true)
      if ($fs) { $fs.Dispose(); $fs = $null }
      return $true
    } catch {
      if ($fs) { $fs.Dispose(); $fs = $null }
      Warn "autoscale: config update ($what) attempt $attempt failed: $($_.Exception.Message)"
      Start-Sleep -Milliseconds 400
    }
  }
  return $false
}

function Add-ConfigMember([string]$stem, [string]$node, [string]$zone = '', [string]$project = '', $extra = $null) {
  $proj0 = $(if ($project) { $project } else { $registry[$stem].project })
  $z0 = $(if ($zone) { $zone } else { $registry[$stem].zone })
  $ok = Update-Config {
    param($o)
    if (-not $o.cloudRegistry.PSObject.Properties[$node]) {
      $v = [ordered]@{ project = $proj0; zone = $z0 }
      if ($extra) { foreach ($k in @($extra.Keys)) { $v[$k] = $extra[$k] } }
      $o.cloudRegistry | Add-Member -NotePropertyName $node -NotePropertyValue ([pscustomobject]$v) -Force
    }
    foreach ($kp in @($o.cloudWorkspaces.PSObject.Properties)) {
      $vals = @($kp.Value | ForEach-Object { "$_" })
      $hasStem = $vals | Where-Object { (Get-WsStem $_) -eq $stem }
      if ($hasStem -and ($vals -notcontains $node)) { $kp.Value = @($vals + $node) }
    }
  } "register $node"
  if (-not $ok) { Warn "autoscale: could not register $node in $ConfigPath" }
  $ok
}
function Remove-ConfigMember([string]$node) {
  $ok = Update-Config {
    param($o)
    @($o.cloudRegistry.PSObject.Properties | Where-Object Name -eq $node) | ForEach-Object { $o.cloudRegistry.PSObject.Properties.Remove($_.Name) }
    foreach ($kp in @($o.cloudWorkspaces.PSObject.Properties)) {
      $vals = @($kp.Value | ForEach-Object { "$_" } | Where-Object { $_ -ne $node })
      # ALWAYS a LIST, even with one member left. Collapsing the last element to a scalar silently
      # disabled every consumer that WALKS the value: measured 2026-12-17, a scale-down left
      # `cloudWorkspaces.codai = "codai"`, and cloud-land-gate.ps1's auto-pick - which iterates that
      # list to find a live burst node and skips the primary by name - fell back to the parked primary,
      # the exact queue-timeout class the pick was written to avoid (40 of 48 gate failures that day).
      # Every reader tolerates a one-element array (JSON `["codai"]`); a scalar breaks the walkers.
      $kp.Value = @($vals)
    }
  } "deregister $node"
  if (-not $ok) { Warn "autoscale: could not deregister $node" }
  $ok
}

# --- gcloud reads (tolerant: a failed read is $null = not measured, NEVER 0) ------------------------
function Gcloud([string[]]$a, [int]$TimeoutSec = 60) {
  # One bounded gcloud call. Under load gcloud serialises on its credential store and can hang many
  # minutes (measured 2026-11-26); a tick must never become the wedge it exists to fix.
  # The executable is RESOLVED, not assumed: on Windows `gcloud` is gcloud.cmd and CreateProcess does
  # not apply PATHEXT to an extension-less name (measured 2026-12-17: "cannot find the file specified").
  if (-not $script:GcloudExe) {
    $c = Get-Command gcloud.cmd -ErrorAction SilentlyContinue; if (-not $c) { $c = Get-Command gcloud -ErrorAction SilentlyContinue }
    $script:GcloudExe = if ($c) { $c.Source } else { 'gcloud' }
  }
  $psi = [Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $script:GcloudExe; $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  foreach ($x in $a) { $psi.ArgumentList.Add($x) }
  $p = [Diagnostics.Process]::new(); $p.StartInfo = $psi
  try { [void]$p.Start() } catch { return $null }
  $outT = $p.StandardOutput.ReadToEndAsync(); $errT = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill($true) } catch {}; return $null }
  $p.WaitForExit()
  [pscustomobject]@{ exit = $p.ExitCode; out = $outT.GetAwaiter().GetResult(); err = $errT.GetAwaiter().GetResult() }
}
$Bucket = "gs://$CtlProject-devcloud-jobs"
# Queue depth counts FRESH entries only (Test-QueueEntryFresh): a dead entry is not demand.
$StaleQueueMin = 120
if ($auto -and $auto.PSObject.Properties['staleQueueMin'] -and $null -ne $auto.staleQueueMin) { $StaleQueueMin = [int]$auto.staleQueueMin }
# An Azure node that has not beaten within this many minutes of its creation never booted (STALE).
$AzureBootMin = 25
if ($auto -and $auto.PSObject.Properties['azureBootMin'] -and $null -ne $auto.azureBootMin) { $AzureBootMin = [int]$auto.azureBootMin }
function Get-QueueDepth([string]$ws) {
  $r = Gcloud @('storage', 'ls', "$Bucket/ws/$ws/queue/", '--quiet') 40
  if (-not $r -or $r.exit -ne 0) { return $null }
  $now = [DateTime]::UtcNow
  [int]@($r.out -split "`n" | Where-Object { $_.Trim() -and (Test-QueueEntryFresh $_.Trim() $now $StaleQueueMin) }).Count
}
function Get-Obj([string]$name) {
  $r = Gcloud @('storage', 'cat', "$Bucket/$name", '--quiet') 40
  if (-not $r -or $r.exit -ne 0) { return $null }
  $r.out
}
function Get-VmState([string]$project, [string]$zone, [string]$vm) {
  $r = Gcloud @('compute', 'instances', 'describe', $vm, '--project', $project, '--zone', $zone, '--format', 'value(status)') 60
  if (-not $r -or $r.exit -ne 0) { return $null }
  $r.out.Trim()
}
function Invoke-VmAction([string]$project, [string]$zone, [string]$vm, [string]$verb) {
  $r = Gcloud @('compute', 'instances', $verb, $vm, '--project', $project, '--zone', $zone, '--quiet') 300
  if (-not $r) { return @{ ok = $false; why = 'gcloud timed out' } }
  if ($r.exit -ne 0) { return @{ ok = $false; why = ($r.err -split "`n" | Select-Object -First 1) } }
  @{ ok = $true; why = '' }
}
# Free quota of a region as metric -> (limit - usage), or $null when unreadable (the caller treats $null
# as "not measured" and lets the create be the test, exactly as before this check existed).
function Get-RegionQuota([string]$project, [string]$zone) {
  if (-not $project -or -not $zone) { return $null }
  $region = Get-ZoneRegion $zone
  if (-not $region) { return $null }
  $r = Gcloud @('compute', 'regions', 'describe', $region, '--project', $project, '--format', 'json') 60
  if (-not $r -or $r.exit -ne 0) { return $null }
  try {
    $o = $r.out | ConvertFrom-Json
    return (ConvertTo-QuotaFree @($o.quotas))
  } catch {}
  $null
}
# ONE pass over the whole fleet (2026-12-17): a per-member gcloud probe cost ~5 calls x 21 groups and
# the first real -All tick took >17 min for THREE groups under the credential-lock contention this
# machine sees - a janitor that cannot finish before its next 5-min fire is not a janitor. Two calls
# replace ~80: one recursive listing of ws/ (queue depth per workspace = count of its FRESH queue
# entries) and one instances list per project (every VM state at once). Heartbeats stay per-member, and
# only for the groups actually being processed. A failed read is $null = not measured, never 0.
# A VM state is taken ONLY from the project+zone the registry names for it (2026-12-24): after a lane
# moves project, the old same-named VM (e.g. a parked ws-brivio left in codai-training as a fallback)
# must not shadow the live one. `cells` = devcloud nodes per project|region in every listed project
# (registry + burstTargets), the occupancy Get-CellRefusal reads; `names` = every ws-* name seen.
function Get-FleetSnapshot {
  # GCE entries only (2026-12-24): an Azure member's "project" is a subscription id, and one failed `instances
  # list` on it marked the WHOLE snapshot incomplete. Azure members are read from their heartbeat instead.
  $proj = if ($registry.Count) { @($registry.Values | Where-Object { $_['provider'] -ne 'azure' } | ForEach-Object { $_.project } | Sort-Object -Unique) } else { @('codai-training') }
  if ($auto -and $auto.PSObject.Properties['burstTargets'] -and $auto.burstTargets) { $proj = @(@($proj) + @($auto.burstTargets | Where-Object { $_ -and (Get-EntryProvider $_) -ne 'azure' } | ForEach-Object { "$($_.project)" } | Where-Object { $_ }) | Sort-Object -Unique) }
  $snap = @{ depth = @{}; state = @{}; projects = $proj; ok = $true; cells = @{}; cellsOk = @{}; names = @() }
  $r = Gcloud @('storage', 'ls', '--recursive', "gs://$($Bucket -replace '^gs://', '')/ws/", '--quiet') 120
  if ($r -and $r.exit -eq 0) {
    $snap.depth = Get-QueueDepthsFromListing @($r.out -split "`n") ([DateTime]::UtcNow) $StaleQueueMin
  } else { $snap.ok = $false }
  foreach ($p in $proj) {
    $ri = Gcloud @('compute', 'instances', 'list', '--project', $p, '--format', 'json') 120
    if ($ri -and $ri.exit -eq 0) {
      $snap.cellsOk[$p] = $true
      try {
        foreach ($inst in @($ri.out | ConvertFrom-Json)) {
          $iz = "$(($inst.zone -split '/')[-1])"
          if ($inst.labels -and $inst.labels.PSObject.Properties['app'] -and "$($inst.labels.app)" -eq 'devcloud') {
            $ck = "$p|$(Get-ZoneRegion $iz)"; $snap.cells[$ck] = [int]($snap.cells[$ck]) + 1
          }
          if ($inst.name -match '^ws-(.+)$') {
            $n = $Matches[1]; $snap.names += $n
            if ($registry.ContainsKey($n) -and $registry[$n].project -eq $p -and $registry[$n].zone -eq $iz) { $snap.state[$n] = "$($inst.status)" }
          }
        }
      } catch {}
    } else { $snap.ok = $false; $snap.cellsOk[$p] = $false }
  }
  $snap
}

# The toolchains an Azure burst node needs: the clone source's own `devcloud-toolchains` (what a GCE burst
# copies) plus python-uv (non-optional for a build node, see the GCE spawn).
function Get-SourceToolchains([string]$src) {
  $tc = ''
  if ($src -and $registry.ContainsKey($src)) {
    $r = Gcloud @('compute', 'instances', 'describe', "ws-$src", '--project', $registry[$src].project, '--zone', $registry[$src].zone, '--format', 'json(metadata.items)') 60
    if ($r -and $r.exit -eq 0) { try { $it = @((($r.out | ConvertFrom-Json).metadata.items) | Where-Object { $_.key -eq 'devcloud-toolchains' }) | Select-Object -First 1; if ($it) { $tc = "$($it.value)" } } catch {} }
  }
  @(@("$tc" -split ',') + 'python-uv' | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique) -join ','
}
# Delete an ephemeral Azure member's group (dc-<name>) as the app (azure-estate.ps1 delete-node): idempotent -
# a group already gone is success - and it never waits for the deletion to finish.
function Remove-AzureMember([string]$node) {
  $est = Join-Path $PSScriptRoot 'azure-estate.ps1'
  if (-not (Test-Path -LiteralPath $est)) { return @{ ok = $false; why = "$est missing" } }
  $out = @(& pwsh -NoProfile -File $est delete-node -Name $node -Subscription "$($registry[$node].project)" -ConfigPath $ConfigPath -Apply 2>&1)
  if ($LASTEXITCODE -eq 0) { return @{ ok = $true; why = '' } }
  @{ ok = $false; why = ("$(@($out)[-1])") }
}

# --- state ----------------------------------------------------------------------------------------
function Read-State([string]$stem) {
  $f = Join-Path $StateDir "$stem.json"
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { $null }
}
function Write-State([string]$name, $doc) {
  $f = Join-Path $StateDir "$name.json"
  $t = "$f.tmp"
  [IO.File]::WriteAllText($t, ($doc | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($t, $f, $true)
}
function Read-LoadMap {
  # Under a SUBDIRECTORY on purpose (2026-12-17): the hub's Cloud-lanes panel reads every top-level
  # *.json in this directory as one lane row, and the map is not a lane. Placement reads it through
  # the same private path.
  $f = Join-Path $StateDir '_map\loadmap.json'
  if (-not (Test-Path -LiteralPath $f)) { return @{} }
  try { $o = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json; $h = @{}; foreach ($p in $o.ws.PSObject.Properties) { $h[$p.Name] = @{ depth = [int]$p.Value.depth; busy = [bool]$p.Value.busy; state = "$($p.Value.state)"; freeGB = $p.Value.freeGB } }; return $h } catch { @{} }
}
function Write-LoadMap([hashtable]$map, [string]$at) {
  $ws = [ordered]@{}
  foreach ($k in ($map.Keys | Sort-Object)) { $ws[$k] = $map[$k] }
  $dir = Join-Path $StateDir '_map'
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
  $f = Join-Path $dir 'loadmap.json'
  $t = "$f.tmp"
  [IO.File]::WriteAllText($t, (([ordered]@{ updatedAt = $at; ws = $ws }) | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($t, $f, $true)
}

# --- one group pass -------------------------------------------------------------------------------
function Invoke-GroupTick([string]$stem, [bool]$apply, [bool]$demandOnly, [hashtable]$loadmap, $snap) {
  $pol = Get-AutoPolicy $stem
  $members = @(Get-GroupMembers @($registry.Keys) $stem)
  if ($env:AGENTQ_AUTOSCALE_DEBUG) { Warn ("dbg stem=$stem regKeys=" + (@($registry.Keys).Count) + " members=" + $(if ($null -eq $members) { 'NULL' } else { @($members).GetType().Name + '[' + (@($members) -join '|') + ']' })) }
  if (-not $members.Count) { return $null }
  $now = [DateTime]::UtcNow
  $st = Read-State $stem
  $rows = @()
  foreach ($m in $members) {
    $proj = $registry[$m].project; $zone = $registry[$m].zone
    # Depth and VM state come from the ONE fleet snapshot; only heartbeats and busy markers are
    # per-member, and only for the groups a tick actually processes. A snapshot that failed degrades to
    # the old per-member reads (slow but honest), never to zeros.
    $depth = if ($snap -and $snap.ok) { if ($snap.depth.ContainsKey($m)) { [int]$snap.depth[$m] } else { 0 } } else { Get-QueueDepth $m }
    $hbRaw = Get-Obj "ws/$m/heartbeat"
    $freeGB = $null; $idleSec = $null; $hbAge = $null; $hbState = $null; $hbAt = $null
    if ($hbRaw -and $hbRaw.Trim()) { try { $hb = $hbRaw | ConvertFrom-Json; if ($hb.at) { $hbAt = $hb.at; $hbAge = [int][math]::Round(($now - ([DateTime]$hb.at).ToUniversalTime()).TotalSeconds) }; $hbState = "$($hb.state)"; if ($null -ne $hb.freeGB) { $freeGB = [double]$hb.freeGB }; if ($null -ne $hb.idleSec) { $idleSec = [int]$hb.idleSec } } catch {} }
    $busyMark = Get-Obj "ws/$m/busy"
    $prov = "$($registry[$m]['provider'])"
    # An Azure member has no GCE VM: its state is what it publishes (Get-AzureMemberState).
    $vst = if ($prov -eq 'azure') { Get-AzureMemberState "$hbState" $hbAt "$($registry[$m]['createdAt'])" $now ($StallResetMin * 60) $AzureBootMin } elseif ($snap -and $snap.state.ContainsKey($m)) { $snap.state[$m] } else { Get-VmState $proj $zone "ws-$m" }
    $busy = Test-NodeBusy "$hbState" ([bool]($busyMark -and $busyMark.Trim().Length -gt 0)) "$vst" $hbAge ($StallResetMin * 60)
    $rows += [pscustomobject]@{ name = $m; project = $proj; zone = $zone; state = "$vst"; depth = $depth; busy = [bool]$busy; freeGB = $freeGB; idleSec = $idleSec; heartbeatAgeSec = $hbAge; role = $(if ($m -eq $stem) { 'primary' } else { 'member' }); provider = $prov }
    # A dead Azure member reads TERMINATED to placement (its wake penalty) until the janitor deregisters it.
    if ($loadmap -and $null -ne $depth) { $loadmap[$m] = @{ depth = [int]$depth; busy = [bool]$busy; state = $(if ($prov -eq 'azure' -and "$vst" -in 'DELETED', 'STALE') { 'TERMINATED' } else { "$vst" }); freeGB = $freeGB } }
  }
  # A member whose queue listing failed is NOT counted as zero AND does not veto the decision: the sum
  # over the measured members is a LOWER BOUND of the true depth, which is the safe direction for
  # scaling up. Measured 2026-12-17: one failed listing zeroed the whole group while 13 jobs sat queued
  # across 5 nodes and two parked members never woke.
  $groupDepth = 0
  foreach ($r in $rows) { if ($null -ne $r.depth) { $groupDepth += [int]$r.depth } }
  $busyN = @($rows | Where-Object busy).Count
  # A node that is booting is capacity already on its way (an Azure member is PROVISIONING until it beats).
  $running = @($rows | Where-Object { $_.state -in 'RUNNING', 'PROVISIONING' }).Count
  $parked = @($rows | Where-Object { $_.state -in 'SUSPENDED', 'TERMINATED' })
  $want = Get-WantNodes -depth $groupDepth -busy $busyN -cap ([int]$pol.maxNodesPerWs)
  $actions = @()
  $liveN = @($rows | Where-Object { $_.state -notin 'SUSPENDED', 'TERMINATED', 'DELETED', 'STALE' }).Count
  $reserveN = 0; if ($pol.reserve.ContainsKey($stem)) { $reserveN = [int]$pol.reserve[$stem] }
  # Names already taken anywhere the fleet listing looked (registered OR not): a new member never reuses
  # the name of an unregistered VM (2026-12-24: an orphan ws-codai-b1 survived in another zone).
  $taken = @(@($rows | ForEach-Object name) + @($(if ($snap -and $snap.ContainsKey('names')) { $snap.names })))
  if ($want -gt $running) {
    $cand = @($parked | Sort-Object { $_.name -eq $stem } | Sort-Object name | Select-Object -First 1)
    if ($cand.Count -and -not [bool]$pol.preferSpawn) { $actions += [pscustomobject]@{ kind = $(if ($cand[0].state -eq 'SUSPENDED') { 'resume-member' } else { 'start-member' }); node = $cand[0].name; why = "want $want > running $running (depth $groupDepth, busy $busyN)" } }
    elseif ($liveN -lt [int]$pol.maxNodesPerWs) { $actions += [pscustomobject]@{ kind = 'spawn-member'; node = (Get-NextNodeName $stem $taken); why = ('want ' + $want + ' > running ' + $running + '; live ' + $liveN + ' cap ' + [int]$pol.maxNodesPerWs + '; ' + $(if ($cand.Count) { 'preferSpawn on (' + @($parked).Count + ' parked not resumable under the clamp)' } else { 'no parked member' })) } }
  }
  # reserve kept available: a group with fewer members than its reserve (any state) gets one created
  $reserveHave = Get-ReserveHave $rows $stem
  if ($reserveN -gt $reserveHave -and $liveN -lt [int]$pol.maxNodesPerWs -and -not ($actions | Where-Object kind -like '*member*')) {
    $actions += [pscustomobject]@{ kind = 'spawn-member'; node = (Get-NextNodeName $stem $taken); why = "reserve $reserveN not met (members $reserveHave)"; reserve = $true }
  }
  # ---- scale-down / hygiene (janitor passes only)
  if (-not $demandOnly) {
    foreach ($r in $rows) {
      # An Azure member is ephemeral (never a durable primary): one that deleted itself or went silent has its
      # group deleted - idempotent, as the app - and is deregistered, so placement stops offering it.
      if ("$($r.provider)" -eq 'azure') {
        if ("$($r.state)" -in 'DELETED', 'STALE') { $actions += [pscustomobject]@{ kind = 'delete-azure-member'; node = $r.name; why = $(if ("$($r.state)" -eq 'DELETED') { 'it deleted itself (heartbeat: deleting)' } else { "silent (heartbeat age $($r.heartbeatAgeSec) s): dead or wedged" }) } }
        continue
      }
      if ($r.name -eq $stem) { continue }   # the primary is never deleted or reset here
      if ($r.state -eq 'RUNNING' -and $r.heartbeatAgeSec -ne $null -and $r.heartbeatAgeSec -gt ($StallResetMin * 60) -and ($r.idleSec -eq $null -or $r.idleSec -gt ($StallResetMin * 60))) {
        $actions += [pscustomobject]@{ kind = 'reset-member'; node = $r.name; why = "heartbeat stale $($r.heartbeatAgeSec)s (wedged across a suspend)" }
      }
      if ($r.freeGB -ne $null -and $r.freeGB -lt [double]$pol.diskFloorGB) {
        $lastAlarm = if ($st -and $st.diskAlarmAt) { [DateTime]$st.diskAlarmAt } else { [datetime]::MinValue }
        if (($now - $lastAlarm.ToUniversalTime()).TotalHours -ge 6) {
          Write-Journal @{ event = 'disk-low'; stem = $stem; node = $r.name; freeGB = $r.freeGB; floorGB = [double]$pol.diskFloorGB }
          Send-Signal 'cloud' "disk-low node=$($r.name) free=$($r.freeGB) GB (floor $([double]$pol.diskFloorGB))"
        }
      }
    }
    foreach ($d in @(Get-JanitorDeletes $rows $stem $reserveN ([int]$pol.idleDeleteHours))) {
      $actions += [pscustomobject]@{ kind = 'delete-member'; node = $d.name; why = "parked $([int]([int]$d.heartbeatAgeSec / 3600))h >= $([int]$pol.idleDeleteHours)h, reserve $reserveN kept" }
    }
  }
  # ---- apply (at most TWO scale-ups per pass, cooldown-guarded between passes)
  $applied = @()
  $coolOk = $true
  if ($st -and $st.lastScaleUpAt) { try { $coolOk = (($now - ([DateTime]$st.lastScaleUpAt).ToUniversalTime()).TotalMinutes -ge [int]$pol.cooldownMin) } catch { $coolOk = $true } }
  if ($Apply -or $apply) {
    $upMax = 2
    $upDone = 0
    foreach ($a in $actions) {
      if ($a.kind -in 'resume-member', 'start-member', 'spawn-member') {
        if ($upDone -ge $upMax -or -not $coolOk) { continue }
        $r = $null
        if ($a.kind -eq 'resume-member') { $r = Invoke-VmAction $registry[$a.node].project $registry[$a.node].zone "ws-$($a.node)" 'resume' }
        if ($a.kind -eq 'start-member') { $r = Invoke-VmAction $registry[$a.node].project $registry[$a.node].zone "ws-$($a.node)" 'start' }
        if ($r) {
          if ($r.ok) { $applied += $a; $upDone++; Write-Journal @{ event = 'node-resumed'; stem = $stem; node = $a.node } }
          else { $script:Fail = 1; Warn "autoscale: $($a.kind) $($a.node) failed: $($r.why)" }
          continue
        }
        if ($a.kind -eq 'spawn-member') {
          $prov = Join-Path $PSScriptRoot 'dev-vm-provision.ps1'
          if (-not (Test-Path -LiteralPath $prov)) { Warn "autoscale: $prov missing, cannot spawn $($a.node)"; $script:Fail = 1; continue }
          # SPAWN BUDGET (2026-12-24): at most maxSpawnsPerDay creates per group in 24 h, whatever the inputs say.
          $spawnTimes = @(if ($st -and $st.PSObject.Properties['spawnTimes']) { @($st.spawnTimes) })
          if (-not (Test-SpawnBudget $spawnTimes $now ([int]$pol.maxSpawnsPerDay))) {
            Warn "autoscale: spawn $($a.node) refused: $([int]$pol.maxSpawnsPerDay) spawns in the last 24 h already (cloudAutoscale.maxSpawnsPerDay)"
            Write-Journal @{ event = 'spawn-budget'; stem = $stem; node = $a.node; max = [int]$pol.maxSpawnsPerDay; why = $a.why }
            continue
          }
          # CLONE SOURCE (2026-12-24): the provisioner READS an existing workspace for the shape (metadata,
          # scopes, labels). It used to be called with the stem's name only, so it looked for ws-<stem> in its
          # built-in default codai-training/europe-west4-a - every spawn failed once the primaries moved
          # ("could not describe ws-codai in codai-training/europe-west4-a", measured 2026-12-23). The source is
          # now the first group member whose VM exists where the registry says (primary first), else
          # cloudAutoscale.cloneSource, and its project + zone are passed explicitly.
          $src = $null
          foreach ($mm in @($members) + @("$($pol.cloneSource)")) {
            if (-not $mm -or -not $registry.ContainsKey($mm)) { continue }
            if ($snap -and $snap.state.ContainsKey($mm) -and "$($snap.state[$mm])") { $src = $mm; break }
          }
          if (-not $src) { Warn "autoscale: spawn $($a.node): no clone source exists (group $stem, cloneSource '$($pol.cloneSource)')"; $script:Fail = 1; continue }
          # CELLS (2026-12-24): burstTargets (project + zone, possibly another project than the stem), else the
          # legacy burstZones in the stem's project plus its own zone. Each attempt is a real create; a refused
          # cell costs one quota read, not a ~30 s failed create.
          $cells = @(Get-SpawnCells $pol.burstTargets @($pol.burstZones) $registry[$stem].project $registry[$stem].zone "$($pol.machineType)" $pol.zoneMachineTypes $stem)
          $azTc = $null
          $spawned = $null
          $refusals = @()
          foreach ($cell in $cells) {
            if ("$($cell.provider)" -eq 'azure') {
              # A reserve is a DURABLE member (parked, resumed): an Azure node deletes itself when idle and never
              # counts toward it (Get-ReserveHave), so a reserve spawn there would repeat every tick.
              if ($a.PSObject.Properties['reserve'] -and [bool]$a.reserve) { $refusals += 'azure: a reserve must be a durable GCE member (an Azure node deletes itself when idle)'; continue }
              # An EPHEMERAL Azure node (az-provision.ps1): the estate picks the subscription x region with a free
              # slot (live quota re-checked, never raised), the node deletes itself when idle, and it is registered
              # below WITH its provider so nothing ever treats it as a GCE VM.
              $azp = Join-Path $PSScriptRoot 'az-provision.ps1'
              if (-not (Test-Path -LiteralPath $azp)) { $refusals += "azure: $azp missing"; continue }
              if ($null -eq $azTc) { $azTc = Get-SourceToolchains $src }
              $aargs = @('-NoProfile', '-File', "`"$azp`"", '-Name', $a.node, '-Stem', $stem, '-Toolchains', "`"$azTc`"", '-ConfigPath', "`"$ConfigPath`"", '-Json', '-Apply')
              if ("$($cell.project)") { $aargs += @('-Subscription', "$($cell.project)") }
              if ("$($cell.zone)") { $aargs += @('-Region', "$($cell.zone)") }
              if ([bool]$cell.spot) { $aargs += '-Spot' }
              $azOut = Join-Path $StateDir "$stem.spawn.log"
              $pr = Start-Process -FilePath 'pwsh' -ArgumentList $aargs -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $azOut -RedirectStandardError (Join-Path $StateDir "$stem.spawn.err")
              $pj = $null; try { $pj = Get-Content -LiteralPath $azOut -Raw | ConvertFrom-Json } catch { $pj = $null }
              if ($pr.ExitCode -eq 0 -and $pj -and "$($pj.subscription)") { $spawned = [pscustomobject]@{ provider = 'azure'; project = "$($pj.subscription)"; zone = "$($pj.region)"; extra = [ordered]@{ provider = 'azure'; resourceGroup = "$($pj.resourceGroup)"; tenant = "$($pj.tenant)"; size = "$($pj.size)"; createdAt = $now.ToString('o') } }; break }
              $refusals += "azure: $(if ($pr.ExitCode -eq 4) { 'no enrolled cell has a free node slot' } else { "create failed (exit $($pr.ExitCode))" })"
              continue
            }
            $mt = "$($cell.machineType)"
            $zk = Get-MachineQuotaKey $mt
            $ramGb = Get-MachineRamGb $mt
            $diskGb = $(if ([int]$pol.bootDiskGb -gt 0) { [int]$pol.bootDiskGb } else { 300 })
            # Suspend stores RAM against DISKS_TOTAL_GB, and a pd-standard boot disk counts there too.
            $diskNeed = $(if ($null -ne $ramGb) { $ramGb + $(if ("$($pol.bootDiskType)" -in '', 'pd-standard') { $diskGb } else { 0 }) } else { $null })
            $region = Get-ZoneRegion $cell.zone
            $occ = $(if ($snap -and $snap.cellsOk.ContainsKey($cell.project) -and $snap.cellsOk[$cell.project]) { [int]$snap.cells["$($cell.project)|$region"] } else { $null })
            $quota = Get-RegionQuota $cell.project $cell.zone
            $why = Get-CellRefusal $quota $occ $(if ($zk) { $zk.vcpus } else { $null }) $(if ($zk) { "$($zk.metric)" } else { '' }) $diskNeed
            if ($why) { $refusals += "$($cell.project)/$($cell.zone): $why"; continue }
            # Toolchains are UNIONed into the clone's copied list. python-uv is non-optional for a build
            # node: gate:chain runs gate:codai1-pool-suite, whose runner prefers `uv` and otherwise falls
            # back to a bare python3 that lacks fakeredis/aiohttp (measured 2026-12-17: 26 import errors
            # and a red land gate on a node whose copied list held only android-jdk21).
            $pargs = @('-NoProfile', '-File', "`"$prov`"", '-Source', $src, '-Project', $registry[$src].project, '-Zone', $registry[$src].zone, '-Name', $a.node, '-TargetProject', $cell.project, '-TargetZone', $cell.zone, '-ExtraLabels', "devcloud-burst=$stem", '-ExtraToolchains', 'python-uv', '-Apply')
            if ("$($cell.serviceAccount)") { $pargs += @('-ServiceAccount', "$($cell.serviceAccount)") }
            if ([bool]$pol.standard) { $pargs += '-Standard' }
            if ($mt) { $pargs += @('-MachineType', $mt) }
            if ("$($pol.bootDiskType)") { $pargs += @('-BootDiskType', "$($pol.bootDiskType)") }
            if ([int]$pol.bootDiskGb -gt 0) { $pargs += @('-BootDiskSizeGb', "$([int]$pol.bootDiskGb)") }
            if ("$($pol.bootImage)") { $pargs += @('-BootImage', "$($pol.bootImage)", '-BootImageProject', 'ubuntu-os-cloud') }
            $pr = Start-Process -FilePath 'pwsh' -ArgumentList $pargs -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput (Join-Path $StateDir "$stem.spawn.log") -RedirectStandardError (Join-Path $StateDir "$stem.spawn.err")
            if ($pr.ExitCode -eq 0) { $spawned = $cell; break }
            $refusals += "$($cell.project)/$($cell.zone): create failed (exit $($pr.ExitCode))"
            Warn "autoscale: spawn $($a.node) in $($cell.project)/$($cell.zone) failed (exit $($pr.ExitCode)); trying the next cell"
          }
          $extra = $(if ($spawned -and $spawned.PSObject.Properties['extra']) { $spawned.extra } else { $null })
          if ($spawned -and (Add-ConfigMember $stem $a.node $spawned.zone $spawned.project $extra)) {
            $script:registry[$a.node] = @{ project = $spawned.project; zone = $spawned.zone; provider = (Get-EntryProvider $spawned); createdAt = $(if ($extra) { "$($extra.createdAt)" } else { '' }) }
            $applied += $a; $upDone++
            Write-Journal @{ event = 'node-created'; stem = $stem; node = $a.node; role = 'burst'; provider = (Get-EntryProvider $spawned); project = $spawned.project; zone = $spawned.zone; source = $src; why = $a.why }
          } else {
            $script:Fail = 1
            Warn ("autoscale: spawn $($a.node) failed in every cell: " + ($refusals -join '; ') + "; see $StateDir\$stem.spawn.err")
          }
          continue
        }
      }
      if ($a.kind -eq 'delete-azure-member') { $r = Remove-AzureMember $a.node; if ($r.ok) { $applied += $a; $null = Remove-ConfigMember $a.node; Write-Journal @{ event = 'node-deleted'; stem = $stem; node = $a.node; provider = 'azure'; reason = $a.why } } else { $script:Fail = 1; Warn "autoscale: delete azure $($a.node) failed: $($r.why)" }; continue }
      if ($a.kind -eq 'reset-member') { $r = Invoke-VmAction $registry[$a.node].project $registry[$a.node].zone "ws-$($a.node)" 'reset'; if ($r.ok) { $applied += $a; Write-Journal @{ event = 'node-reset'; stem = $stem; node = $a.node } } else { $script:Fail = 1; Warn "autoscale: reset $($a.node) failed: $($r.why)" }; continue }
      if ($a.kind -eq 'delete-member') { $r = Invoke-VmAction $registry[$a.node].project $registry[$a.node].zone "ws-$($a.node)" 'delete'; if ($r.ok) { $applied += $a; $null = Remove-ConfigMember $a.node; Write-Journal @{ event = 'node-deleted'; stem = $stem; node = $a.node; reason = $a.why } } else { $script:Fail = 1; Warn "autoscale: delete $($a.node) failed: $($r.why)" }; continue }
    }
    if ($applied | Where-Object { $_.kind -in 'resume-member', 'start-member', 'spawn-member' }) {
      Write-Journal @{ event = 'autoscale'; stem = $stem; depth = $groupDepth; running = $running; busy = $busyN; want = $want; actions = @($actions | ForEach-Object { "$($_.kind):$($_.node)" }); applied = @($applied | ForEach-Object { "$($_.kind):$($_.node)" }); why = ($applied[0].why) }
    }
  }
  # ---- state document (always written: it is the hub panel's data source)
  $counters = @{ spawned = 0; resumed = 0; deleted = 0 }
  if ($st -and $st.counters) { foreach ($k in 'spawned', 'resumed', 'deleted') { if ($null -ne $st.counters.$k) { $counters[$k] = [int]$st.counters.$k } } }
  foreach ($a in $applied) { if ($a.kind -eq 'spawn-member') { $counters.spawned++ }; if ($a.kind -in 'resume-member', 'start-member') { $counters.resumed++ }; if ($a.kind -in 'delete-member', 'delete-azure-member') { $counters.deleted++ } }
  $scaleUp = @($applied | Where-Object { $_.kind -in 'resume-member', 'start-member', 'spawn-member' })
  $doc = [ordered]@{
    stem = $stem; updatedAt = $now.ToString('o'); queueDepth = $groupDepth; running = $running; busy = $busyN; want = $want
    reserve = $reserveN; maxNodes = [int]$pol.maxNodesPerWs
    nodes = @($rows | ForEach-Object { [ordered]@{ name = $_.name; state = $_.state; busy = $_.busy; freeGB = $_.freeGB; idleSec = $_.idleSec; heartbeatAgeSec = $_.heartbeatAgeSec; depth = $_.depth; role = $_.role } })
    plan = @($actions | ForEach-Object { [ordered]@{ kind = $_.kind; node = $_.node; why = $_.why } })
    lastAction = $(if ($applied.Count) { "$($applied[0].kind):$($applied[0].node)" } else { $null })
    counters = $counters
    diskAlarmAt = $(if (@($rows | Where-Object { $_.freeGB -ne $null -and $_.freeGB -lt [double]$pol.diskFloorGB }).Count) { $now.ToString('o') } elseif ($st -and $st.diskAlarmAt) { $st.diskAlarmAt } else { $null })
    lastScaleUpAt = $(if ($scaleUp.Count) { $now.ToString('o') } elseif ($st -and $st.lastScaleUpAt) { $st.lastScaleUpAt } else { $null })
    # The spawn budget's memory (Test-SpawnBudget): the last 20 create times of this group.
    spawnTimes = @(@($(if ($st -and $st.PSObject.Properties['spawnTimes']) { @($st.spawnTimes) })) + @($applied | Where-Object { $_.kind -eq 'spawn-member' } | ForEach-Object { $now.ToString('o') }) | Where-Object { $_ } | Select-Object -Last 20)
  }
  Write-State $stem $doc
  $doc
}

# --- main -----------------------------------------------------------------------------------------
if (-not ($Ws -or $All -or $Demand)) { Warn 'devcloud-autoscale: pass -Ws <name>, -All or -Demand -Ws <name>'; exit 2 }
if (-not $registry.ContainsKey($Ws) -and $Ws -and -not $All) { Warn "devcloud-autoscale: unknown ws '$Ws'"; exit 2 }
$loadmap = Read-LoadMap
$stems = @()
if ($All) { $stems = @($registry.Keys | ForEach-Object { Get-WsStem $_ } | Sort-Object -Unique) }
elseif ($Ws) { $stems = @(Get-WsStem $Ws) }
if ($Demand -and -not $Ws) { Warn 'devcloud-autoscale: -Demand needs -Ws <name>'; exit 2 }
$docs = @()
# The fleet snapshot costs two gcloud calls (all queue depths + all VM states); every group reuses it,
# including a targeted -Ws tick. A snapshot that failed degrades to the old per-member reads.
$snap = Get-FleetSnapshot
if (-not $snap.ok) { Warn 'autoscale: fleet snapshot incomplete (falling back to per-member reads)' }
foreach ($stem in $stems) {
  $pol = Get-AutoPolicy $stem
  if (-not $pol.enabled) { continue }
  # In -All mode, skip a group with nothing to do BEFORE paying per-member reads. The snapshot already
  # carries every queue depth, so the probe is free; a group with SIBLINGS is still processed when idle
  # (its parked members are what scale-down, the wedge reset and the disk alarm exist for), a lone
  # primary is not. -Demand/-Ws always process, and a failed snapshot processes everything (honest).
  if ($All -and -not $Demand -and $snap.ok) {
    $members = @(Get-GroupMembers @($registry.Keys) $stem)
    $queued = 0
    foreach ($m in $members) { if ($snap.depth.ContainsKey($m)) { $queued += [int]$snap.depth[$m] } }
    if ($queued -eq 0 -and $members.Count -le 1 -and -not @($members | Where-Object { "$($registry[$_]['provider'])" -eq 'azure' }).Count) {
      Say "autoscale: $stem idle (no queued jobs)"
      continue
    }
  }
  Say "autoscale: $stem ..."
  try { $d = Invoke-GroupTick $stem $Apply $Demand $loadmap $snap; if ($d) { $docs += $d } } catch {
    $script:Fail = 1; Warn "autoscale: $stem tick failed: $($_.Exception.Message)"
    if ($env:AGENTQ_AUTOSCALE_DEBUG) { Warn ($_.ScriptStackTrace); Warn ($_.InvocationInfo.PositionMessage) }
  }
}
if ($Apply -or $Demand) { Write-LoadMap $loadmap ([DateTime]::UtcNow.ToString('o')) }
# The Azure estate's unattended pass (2026-12-24), from the janitor (-All -Apply) only: at most every
# cloudAutoscale.azureEstateTickMin (default 15; 0 = off) it runs `azure-estate.ps1 tick -Apply` - discover
# enrolls a subscription created for or lent to the app (its resources are created with no human step) and stops
# placing on one that turned Disabled/read-only, then sweep deletes node groups nobody accounts for. Bounded
# (10 min) and after every group's decisions, so it never delays a scale-up; a frozen autoscaler skips it too.
if ($All -and $Apply -and -not $Demand) {
  $estTool = Join-Path $PSScriptRoot 'azure-estate.ps1'
  $estOn = -not ($auto -and $auto.PSObject.Properties['enabled'] -and -not [bool]$auto.enabled)
  $estMin = 15
  if ($auto -and $auto.PSObject.Properties['azureEstateTickMin'] -and $null -ne $auto.azureEstateTickMin) { $estMin = [int]$auto.azureEstateTickMin }
  if ($estOn -and $estMin -gt 0 -and (Test-Path -LiteralPath $estTool) -and (Test-Path -LiteralPath (Join-Path $Root 'azure\estate.json'))) {
    $mapDir = Join-Path $StateDir '_map'
    $stamp = Join-Path $mapDir 'azure-estate.stamp'
    if (-not (Test-Path -LiteralPath $stamp) -or ([DateTime]::UtcNow - (Get-Item -LiteralPath $stamp).LastWriteTimeUtc).TotalMinutes -ge $estMin) {
      if (-not (Test-Path -LiteralPath $mapDir)) { New-Item -ItemType Directory -Force $mapDir | Out-Null }
      [IO.File]::WriteAllText($stamp, [DateTime]::UtcNow.ToString('o'))
      $ep = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', "`"$estTool`"", 'tick', '-Apply', '-ConfigPath', "`"$ConfigPath`"") -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $mapDir 'azure-estate.log') -RedirectStandardError (Join-Path $mapDir 'azure-estate.err')
      if (-not $ep.WaitForExit(600000)) { try { $ep.Kill($true) } catch {}; Warn 'autoscale: azure estate tick killed after 10 min' }
      elseif ($ep.ExitCode -ne 0) { Warn "autoscale: azure estate tick exit $($ep.ExitCode) (see $mapDir\azure-estate.err)" }
    }
  }
}
if ($Json) { [Console]::Out.WriteLine(($docs | ConvertTo-Json -Depth 8)) }
exit $script:Fail
