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
  reserve            { "<stem>": N } parked members to KEEP for that group (owner: 2 for codai, 1 for
                     brivio). The janitor never deletes below the reserve; a missing reserve is created
                     in park mode (it boots, claims nothing, suspends itself after its idle window).
  maxNodesPerWs      6 (the group cap: primary + reserves + bursts; codai already has 5 members)
  cooldownMin        6 (min gap between two scale-up PASSES per group)
  idleDeleteHours    72 (a parked member beyond the reserve, suspended longer than this, is deleted)
  diskFloorGB        24 (below this every node raises disk-low; 8 GB is the runner's hard floor)
  standard           false (bursts are SPOT; a reserve may prefer -Standard = on-demand)

COSTS (stated, from the provision build): a codai-shaped node is ~$1.5-2.6/h while RUNNING and ~$47/mo
parked (300 GB disk + suspended RAM). Every action is journaled and counted in the state file.

STATE  ~/.codai/coord/autoscale/<stem>.json  — per-group document (hub /ops/agentq reads it).
       ~/.codai/coord/autoscale/loadmap.json — per-node {depth, busy, state, freeGB}, read by placement.
       Both are written on EVERY pass, even when nothing is done. Schema (pinned):
         group { stem, updatedAt, queueDepth, running, busy, want, nodes[ {name,state,busy,freeGB,
                 idleSec,heartbeatAgeSec,depth,role} ], plan, lastAction, counters, reserve, maxNodes }
JOURNAL  autoscale {stem, depth, running, busy, want, actions, applied, why}; node-created {stem, node,
         role}; node-deleted {stem, node, reason}; node-resumed {stem, node}; disk-low {node, freeGB}.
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

# --- config ---------------------------------------------------------------------------------------
$cfg = @{}
try { if (Test-Path -LiteralPath $ConfigPath) { $o = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $cfg[$p.Name] = $p.Value } } } catch { Warn "devcloud-autoscale: config unreadable ($($_.Exception.Message)); defaults only" }
$registry = @{}
if ($cfg['cloudRegistry']) { foreach ($p in $cfg['cloudRegistry'].PSObject.Properties) { $registry[$p.Name] = @{ project = "$($p.Value.project)"; zone = "$($p.Value.zone)" } } }
if (-not $registry.ContainsKey('codai')) { $registry['codai'] = @{ project = 'codai-training'; zone = 'europe-west4-a' } }
$auto = $cfg['cloudAutoscale']
function Get-AutoPolicy([string]$ws) {
  $p = @{ enabled = $true; reserve = @{}; maxNodesPerWs = 6; cooldownMin = 6; idleDeleteHours = 72; diskFloorGB = 24; standard = $false; machineType = ''; bootDiskType = ''; bootImage = ''; preferSpawn = $false; burstZones = @(); zoneMachineTypes = @{} }
  if ($auto) {
    foreach ($k in 'enabled', 'maxNodesPerWs', 'cooldownMin', 'idleDeleteHours', 'diskFloorGB', 'standard', 'machineType', 'bootDiskType', 'bootImage', 'preferSpawn', 'zoneMachineTypes') {
      $v = $auto.PSObject.Properties[$k]; if ($v -and $null -ne $v.Value) { $p[$k] = $v.Value }
    }
    $r = $auto.PSObject.Properties['reserve']
    if ($r -and $r.Value) { foreach ($q in $r.Value.PSObject.Properties) { $p.reserve[$q.Name] = [int]$q.Value } }
    $bz = $auto.PSObject.Properties['burstZones']
    if ($bz -and $bz.Value) { $p.burstZones = @($bz.Value | ForEach-Object { "$_" } | Where-Object { $_ }) }
    # preferSpawn (2026-12-17): under the account-wide GCP clamp, parked 64-vCPU members can never be
    # resumed (family quota C4D=8), so a scale-up must go straight to a SPAWN with the machine-type
    # override + a burst zone - otherwise every tick burns its one action on a resume that cannot work.
  }
  if ($CooldownMin -ge 0) { $p.cooldownMin = $CooldownMin }
  if ($MaxNodes -gt 0) { $p.maxNodesPerWs = $MaxNodes }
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

function Add-ConfigMember([string]$stem, [string]$node, [string]$zone = '') {
  $proj0 = $registry[$stem].project
  $z0 = $(if ($zone) { $zone } else { $registry[$stem].zone })
  $ok = Update-Config {
    param($o)
    if (-not $o.cloudRegistry.PSObject.Properties[$node]) {
      $o.cloudRegistry | Add-Member -NotePropertyName $node -NotePropertyValue ([pscustomobject]@{ project = $proj0; zone = $z0 }) -Force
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
function Get-QueueDepth([string]$ws) {
  $r = Gcloud @('storage', 'ls', "$Bucket/ws/$ws/queue/", '--quiet') 40
  if (-not $r -or $r.exit -ne 0) { return $null }
  [int]@($r.out -split "`n" | Where-Object { $_.Trim() }).Count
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
# Free vCPUs of a machine family in a zone's region: limit - usage, or $null when unreadable (the
# caller treats $null as "not measured" and tries the zone, exactly as before this check existed).
function Get-RegionFreeCpus([string]$project, [string]$zone, $zk) {
  if (-not $zone -or -not $zk) { return $null }
  $region = Get-ZoneRegion $zone
  if (-not $region) { return $null }
  $r = Gcloud @('compute', 'regions', 'describe', $region, '--project', $project, '--format', 'json') 60
  if (-not $r -or $r.exit -ne 0) { return $null }
  try {
    $o = $r.out | ConvertFrom-Json
    foreach ($q in @($o.quotas)) { if ("$($q.metric)" -eq "$($zk.metric)") { return ([int]$q.limit - [int]$q.usage) } }
  } catch {}
  $null
}
# ONE pass over the whole fleet (2026-12-17): a per-member gcloud probe cost ~5 calls x 21 groups and
# the first real -All tick took >17 min for THREE groups under the credential-lock contention this
# machine sees - a janitor that cannot finish before its next 5-min fire is not a janitor. Two calls
# replace ~80: one recursive listing of ws/ (queue depth per workspace = count of its queue entries)
# and one instances list per project (every VM state at once). Heartbeats stay per-member, and only
# for the groups actually being processed. A failed read is $null = not measured, never 0.
function Get-FleetSnapshot {
  $proj = if ($registry.Count) { @($registry.Values | ForEach-Object { $_.project } | Sort-Object -Unique) } else { @('codai-training') }
  $snap = @{ depth = @{}; state = @{}; projects = $proj; ok = $true }
  $r = Gcloud @('storage', 'ls', '--recursive', "gs://$($Bucket -replace '^gs://', '')/ws/", '--quiet') 120
  if ($r -and $r.exit -eq 0) {
    foreach ($ln in @($r.out -split "`n")) {
      $m = [regex]::Match($ln.Trim(), "/ws/([^/]+)/queue/[^/]+$")
      if ($m.Success) { $w = $m.Groups[1].Value; $snap.depth[$w] = [int]($snap.depth[$w]) + 1 }
    }
  } else { $snap.ok = $false }
  foreach ($p in $proj) {
    $ri = Gcloud @('compute', 'instances', 'list', '--project', $p, '--format', 'json') 120
    if ($ri -and $ri.exit -eq 0) {
      try { foreach ($inst in @($ri.out | ConvertFrom-Json)) { if ($inst.name -match '^ws-(.+)$') { $snap.state[$Matches[1]] = "$($inst.status)" } } } catch {}
    } else { $snap.ok = $false }
  }
  $snap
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
    $freeGB = $null; $idleSec = $null; $hbAge = $null; $hbState = $null
    if ($hbRaw -and $hbRaw.Trim()) { try { $hb = $hbRaw | ConvertFrom-Json; if ($hb.at) { $hbAge = [int][math]::Round(($now - ([DateTime]$hb.at).ToUniversalTime()).TotalSeconds) }; $hbState = "$($hb.state)"; if ($null -ne $hb.freeGB) { $freeGB = [double]$hb.freeGB }; if ($null -ne $hb.idleSec) { $idleSec = [int]$hb.idleSec } } catch {} }
    $busyMark = Get-Obj "ws/$m/busy"
    $busy = ($hbState -eq 'busy') -or ($busyMark -and $busyMark.Trim().Length -gt 0)
    $vst = if ($snap -and $snap.state.ContainsKey($m)) { $snap.state[$m] } else { Get-VmState $proj $zone "ws-$m" }
    $rows += [pscustomobject]@{ name = $m; project = $proj; zone = $zone; state = "$vst"; depth = $depth; busy = [bool]$busy; freeGB = $freeGB; idleSec = $idleSec; heartbeatAgeSec = $hbAge; role = $(if ($m -eq $stem) { 'primary' } else { 'member' }) }
    if ($loadmap -and $null -ne $depth) { $loadmap[$m] = @{ depth = [int]$depth; busy = [bool]$busy; state = "$vst"; freeGB = $freeGB } }
  }
  # A member whose queue listing failed is NOT counted as zero AND does not veto the decision: the sum
  # over the measured members is a LOWER BOUND of the true depth, which is the safe direction for
  # scaling up. Measured 2026-12-17: one failed listing zeroed the whole group while 13 jobs sat queued
  # across 5 nodes and two parked members never woke.
  $groupDepth = 0
  foreach ($r in $rows) { if ($null -ne $r.depth) { $groupDepth += [int]$r.depth } }
  $busyN = @($rows | Where-Object busy).Count
  $running = @($rows | Where-Object state -eq 'RUNNING').Count
  $parked = @($rows | Where-Object { $_.state -in 'SUSPENDED', 'TERMINATED' })
  $want = Get-WantNodes -depth $groupDepth -busy $busyN -cap ([int]$pol.maxNodesPerWs)
  $actions = @()
  $liveN = @($rows | Where-Object { $_.state -notin 'SUSPENDED', 'TERMINATED' }).Count
  $reserveN = 0; if ($pol.reserve.ContainsKey($stem)) { $reserveN = [int]$pol.reserve[$stem] }
  if ($want -gt $running) {
    $cand = @($parked | Sort-Object { $_.name -eq $stem } | Sort-Object name | Select-Object -First 1)
    if ($cand.Count -and -not [bool]$pol.preferSpawn) { $actions += [pscustomobject]@{ kind = $(if ($cand[0].state -eq 'SUSPENDED') { 'resume-member' } else { 'start-member' }); node = $cand[0].name; why = "want $want > running $running (depth $groupDepth, busy $busyN)" } }
    elseif ($liveN -lt [int]$pol.maxNodesPerWs) { $actions += [pscustomobject]@{ kind = 'spawn-member'; node = (Get-NextNodeName $stem @($rows | ForEach-Object name)); why = ('want ' + $want + ' > running ' + $running + '; live ' + $liveN + ' cap ' + [int]$pol.maxNodesPerWs + '; ' + $(if ($cand.Count) { 'preferSpawn on (' + @($parked).Count + ' parked not resumable under the clamp)' } else { 'no parked member' })) } }
  }
  # reserve kept available: a group below its reserve gets a parked member created once
  if ($reserveN -gt $parked.Count -and $liveN -lt [int]$pol.maxNodesPerWs -and -not ($actions | Where-Object kind -like '*member*')) {
    $actions += [pscustomobject]@{ kind = 'spawn-member'; node = (Get-NextNodeName $stem @($rows | ForEach-Object name)); why = "reserve $reserveN not met (parked $(@($parked).Count))" }
  }
  # ---- scale-down / hygiene (janitor passes only)
  if (-not $demandOnly) {
    foreach ($r in $rows) {
      if ($r.name -eq $stem) { continue }   # the primary is never deleted or reset here
      if ($r.state -eq 'RUNNING' -and $r.heartbeatAgeSec -ne $null -and $r.heartbeatAgeSec -gt ($StallResetMin * 60) -and ($r.idleSec -eq $null -or $r.idleSec -gt ($StallResetMin * 60))) {
        $actions += [pscustomobject]@{ kind = 'reset-member'; node = $r.name; why = "heartbeat stale $($r.heartbeatAgeSec)s (wedged across a suspend)" }
      }
      if ($r.state -in 'SUSPENDED', 'TERMINATED' -and $r.heartbeatAgeSec -ne $null) {
        $parkedH = [int]($r.heartbeatAgeSec / 3600)
        $parkedCount = @($parked).Count
        $keep = $parkedCount - 1 -ge $reserveN
        if ($parkedH -ge [int]$pol.idleDeleteHours -and $keep -and @($rows | Where-Object state -eq 'RUNNING').Count -le 1) {
          $actions += [pscustomobject]@{ kind = 'delete-member'; node = $r.name; why = "parked ${parkedH}h >= $([int]$pol.idleDeleteHours)h and reserve $reserveN kept" }
        }
      }
      if ($r.freeGB -ne $null -and $r.freeGB -lt [double]$pol.diskFloorGB) {
        $lastAlarm = if ($st -and $st.diskAlarmAt) { [DateTime]$st.diskAlarmAt } else { [datetime]::MinValue }
        if (($now - $lastAlarm.ToUniversalTime()).TotalHours -ge 6) {
          Write-Journal @{ event = 'disk-low'; stem = $stem; node = $r.name; freeGB = $r.freeGB; floorGB = [double]$pol.diskFloorGB }
          Send-Signal 'cloud' "disk-low node=$($r.name) free=$($r.freeGB) GB (floor $([double]$pol.diskFloorGB))"
        }
      }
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
          # ZONE FALLBACK (2026-12-17): under the account-wide quota clamp the stem's home zone cannot
          # take a node (INSTANCES 8/8, family C4D=8), while other regions have room (INSTANCES 0/8,
          # C2D_CPUS=32). burstZones lists the fallbacks in order; each attempt is a real create, a
          # failed one costs ~30 s and the next zone gets the next try. The empty entry keeps the stem's
          # own zone, so a machine with no burstZones behaves exactly as before.
          $zoneTry = @(@($pol.burstZones) + @('') | ForEach-Object { "$_" })
          $spawnedZone = $null
          $quotaSkipped = 0
          foreach ($z in $zoneTry) {
            # Toolchains are UNIONed into the clone's copied list. python-uv is non-optional for a build
            # node: gate:chain runs gate:codai1-pool-suite, whose runner prefers `uv` and otherwise falls
            # back to a bare python3 that lacks fakeredis/aiohttp (measured 2026-12-17: 26 import errors
            # and a red land gate on a node whose copied list held only android-jdk21).
            $pargs = @('-NoProfile', '-File', "`"$prov`"", '-Source', $stem, '-Name', $a.node, '-ExtraLabels', "devcloud-burst=$stem", '-ExtraToolchains', 'python-uv', '-Apply')
            if ($z) { $pargs += @('-TargetZone', $z) }
            if ([bool]$pol.standard) { $pargs += '-Standard' }
            # Per-zone machine type (2026-12-17): c2d-standard-32 exists only in SOME zones (west1/west3),
            # while n2-standard-32 exists everywhere the N2 quota is free. A fixed single type made every
            # spawn outside those zones die with "machine type does not exist"; the override map lets one
            # burstZones list hold both kinds of region.
            $mt = "$($pol.machineType)"
            if ($z -and $pol.zoneMachineTypes -and $pol.zoneMachineTypes.PSObject.Properties[$z]) { $mt = "$($pol.zoneMachineTypes.PSObject.Properties[$z].Value)" }
            # REGION QUOTA PRE-CHECK (2026-12-17): burst zones are shared between stems (measured: a
            # sibling stem's ws-agentq-lx-b2 took west6's whole 32-vCPU N2 grant), so a create/resume here
            # dies with "Quota 'N2_CPUS' exceeded" a ~30 s round trip later. Ask first and move on; a
            # failed read is $null = not measured, so the zone is still tried (fail-open).
            $zk = Get-MachineQuotaKey $mt
            $zoneName = $(if ($z) { $z } else { $registry[$stem].zone })
            if ($zk) {
              $freeCpu = Get-RegionFreeCpus $registry[$stem].project $zoneName $zk
              if ($null -ne $freeCpu -and $freeCpu -lt [int]$zk.vcpus) {
                Warn "autoscale: spawn $($a.node): $zoneName has $freeCpu free $($zk.metric -replace '_CPUS$', '') vCPUs, need $($zk.vcpus) - trying the next zone"
                $quotaSkipped++
                continue
              }
            }
            if ($mt) { $pargs += @('-MachineType', $mt) }
            if ("$($pol.bootDiskType)") { $pargs += @('-BootDiskType', "$($pol.bootDiskType)") }
            if ("$($pol.bootImage)") { $pargs += @('-BootImage', "$($pol.bootImage)", '-BootImageProject', 'ubuntu-os-cloud') }
            $pr = Start-Process -FilePath 'pwsh' -ArgumentList $pargs -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput (Join-Path $StateDir "$stem.spawn.log") -RedirectStandardError (Join-Path $StateDir "$stem.spawn.err")
            if ($pr.ExitCode -eq 0) { $spawnedZone = $(if ($z) { $z } else { $registry[$stem].zone }); break }
            Warn "autoscale: spawn $($a.node) in zone '$(if ($z) { $z } else { $registry[$stem].zone })' failed (exit $($pr.ExitCode)); trying the next zone"
          }
          if ($spawnedZone -and (Add-ConfigMember $stem $a.node $spawnedZone)) {
            $script:registry[$a.node] = @{ project = $registry[$stem].project; zone = $spawnedZone }
            $applied += $a; $upDone++
            Write-Journal @{ event = 'node-created'; stem = $stem; node = $a.node; role = 'burst'; zone = $spawnedZone; why = $a.why }
          } else {
            $script:Fail = 1
            $why = "autoscale: spawn $($a.node) failed in every zone"
            if ($quotaSkipped) { $why += " ($quotaSkipped zone(s) skipped: family quota full - another stem holds it)" }
            Warn "$why; see $StateDir\$stem.spawn.err"
          }
          continue
        }
      }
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
  foreach ($a in $applied) { if ($a.kind -eq 'spawn-member') { $counters.spawned++ }; if ($a.kind -in 'resume-member', 'start-member') { $counters.resumed++ }; if ($a.kind -eq 'delete-member') { $counters.deleted++ } }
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
    if ($queued -eq 0 -and $members.Count -le 1) {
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
if ($Json) { [Console]::Out.WriteLine(($docs | ConvertTo-Json -Depth 8)) }
exit $script:Fail
