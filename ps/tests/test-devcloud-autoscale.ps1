# Suite: ps/devcloud/devcloud-autoscale.ps1 (2026-12-17) — the PURE decision helpers, extracted from
# the tool by AST (the tool itself cannot be dot-sourced: it has top-level param/exec code). Fail-closed
# on a missing or renamed function, so the suite can never pass vacuously. A second block asserts the
# tool's WIRING (journal event names + the detached demand form) so a rename of those strings is caught.
#
# Run:  pwsh -NoProfile -File ps/tests/test-devcloud-autoscale.ps1
# Non-vacuity proven 2026-12-17 by mutation: Get-WsStem's regex suffix group `(?:b)?\d+` -> `\d+`
# fails the 'codai-b1' case (see the MUTATION NOTE at the end).
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Output ("PASS  " + $name) }
  else { $script:fail++; Write-Output ("FAIL  " + $name + $(if ($detail) { '  -- ' + $detail } else { '' })) }
}
# Both layouts: the repo keeps ps\tests + ps\devcloud + ps\bin; the installed tree flattens the files
# into bin\ beside the suite (install.ps1 maps tests\X -> bin\X).
$psDir = Split-Path -Parent $PSScriptRoot
$tool = Join-Path $PSScriptRoot 'devcloud-autoscale.ps1'
if (-not (Test-Path -LiteralPath $tool)) { $tool = Join-Path $psDir 'devcloud\devcloud-autoscale.ps1' }
Check 'tool exists' (Test-Path -LiteralPath $tool) $tool
if (-not (Test-Path -LiteralPath $tool)) { exit 1 }

$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($tool, [ref]$null, [ref]$errs)
Check 'tool parses' (@($errs).Count -eq 0) (@($errs | ForEach-Object { $_.Message }) -join '; ')

$want = 'Get-WsStem', 'Get-GroupMembers', 'Get-WantNodes', 'Get-NextNodeName', 'Get-MachineQuotaKey', 'Get-ZoneRegion', 'Test-QueueEntryFresh', 'Test-NodeBusy', 'Test-SpawnBudget', 'Get-MachineRamGb', 'Get-SpawnCells', 'Get-CellRefusal', 'ConvertTo-QuotaFree', 'Get-ReserveHave', 'Get-JanitorDeletes', 'Get-EntryProvider', 'Get-AzureMemberState', 'Get-QueueDepthsFromListing'
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $n.Name }, $true))
Check 'all pure functions present' ($fns.Count -eq $want.Count) ("found: " + (@($fns | ForEach-Object Name) -join ', '))
if ($fns.Count -ne $want.Count) { Write-Output ("pass=$pass fail=$fail"); exit 1 }

# eval ONLY the extracted function texts (no bleed from the rest of the file)
$sb = [scriptblock]::Create(("Set-StrictMode -Version 3`n" + (($fns | ForEach-Object { $_.Extent.Text }) -join "`n")))
. $sb

# --- Get-WsStem -----------------------------------------------------------------------------------
Check "stem('codai') = codai" ((Get-WsStem 'codai') -eq 'codai')
Check "stem('codai-4') = codai" ((Get-WsStem 'codai-4') -eq 'codai')
Check "stem('codai-b1') = codai" ((Get-WsStem 'codai-b1') -eq 'codai')
Check "stem('codai-b12') = codai" ((Get-WsStem 'codai-b12') -eq 'codai')
Check "stem('watch-faces') = watch-faces (a word suffix is part of the name)" ((Get-WsStem 'watch-faces') -eq 'watch-faces')
Check "stem('watch-faces-2') = watch-faces" ((Get-WsStem 'watch-faces-2') -eq 'watch-faces')
Check "stem('vitals-win-2') = vitals-win" ((Get-WsStem 'vitals-win-2') -eq 'vitals-win')
Check "stem('agentq-lx') = agentq-lx" ((Get-WsStem 'agentq-lx') -eq 'agentq-lx')

# --- Get-GroupMembers ------------------------------------------------------------------------------
$names = @('codai', 'codai-2', 'codai-3', 'codai-4', 'codai-5', 'watch-faces', 'brivio', 'agentq-lx')
$g = @(Get-GroupMembers $names 'codai')
Check 'group(codai) = 5 members, primary first' ($g.Count -eq 5 -and $g[0] -eq 'codai') ($g -join ',')
Check 'group(codai) sorted after the primary' ((@($g | Select-Object -Skip 1) -join ',') -eq 'codai-2,codai-3,codai-4,codai-5')
$g2 = @(Get-GroupMembers $names 'watch-faces')
Check 'group(watch-faces) = just itself' ($g2.Count -eq 1 -and $g2[0] -eq 'watch-faces') ($g2 -join ',')
$g3 = @(Get-GroupMembers $names 'nosuch')
Check 'unknown stem = empty' ($g3.Count -eq 0)

# --- Get-WantNodes ---------------------------------------------------------------------------------
Check 'want(0,0,6)=0' ((Get-WantNodes -depth 0 -busy 0 -cap 6) -eq 0)
Check 'want(13,2,6)=6 clamped' ((Get-WantNodes -depth 13 -busy 2 -cap 6) -eq 6)
Check 'want(2,1,6)=3' ((Get-WantNodes -depth 2 -busy 1 -cap 6) -eq 3)
Check 'want(3,1,4)=4 clamped' ((Get-WantNodes -depth 3 -busy 1 -cap 4) -eq 4)
Check 'want(-1,-1,6)=0 floor' ((Get-WantNodes -depth -1 -busy -1 -cap 6) -eq 0)
Check 'want(1,0,6)=1' ((Get-WantNodes -depth 1 -busy 0 -cap 6) -eq 1)

# --- Get-NextNodeName ------------------------------------------------------------------------------
Check "next(codai, {codai,codai-2}) = codai-b1" ((Get-NextNodeName 'codai' @('codai', 'codai-2')) -eq 'codai-b1')
Check "next(codai, {codai,codai-b1}) = codai-b2" ((Get-NextNodeName 'codai' @('codai', 'codai-b1')) -eq 'codai-b2')
Check "next(codai, {codai-b1,codai-b3}) = codai-b4" ((Get-NextNodeName 'codai' @('codai-b1', 'codai-b3')) -eq 'codai-b4')

# --- Get-MachineQuotaKey / Get-ZoneRegion (region quota pre-check, 2026-12-17) ----------------------
$k = Get-MachineQuotaKey 'n2-standard-32'
Check "quota key n2-standard-32 = N2_CPUS/32" ($k -and $k.metric -eq 'N2_CPUS' -and $k.vcpus -eq 32)
$k2 = Get-MachineQuotaKey 'c2d-standard-32'
Check "quota key c2d-standard-32 = C2D_CPUS/32" ($k2 -and $k2.metric -eq 'C2D_CPUS' -and $k2.vcpus -eq 32)
$k3 = Get-MachineQuotaKey 'c4d-highcpu-64'
Check "quota key c4d-highcpu-64 = C4D_CPUS/64" ($k3 -and $k3.metric -eq 'C4D_CPUS' -and $k3.vcpus -eq 64)
Check 'quota key of empty string = null' ($null -eq (Get-MachineQuotaKey ''))
Check 'quota key of a custom name = null' ($null -eq (Get-MachineQuotaKey 'custom-8'))
Check "region('europe-west6-a') = europe-west6" ((Get-ZoneRegion 'europe-west6-a') -eq 'europe-west6')
Check "region('us-east4-c') = us-east4" ((Get-ZoneRegion 'us-east4-c') -eq 'us-east4')
Check 'region of empty = empty' ((Get-ZoneRegion '') -eq '')

# --- runaway guards (2026-12-24): stale queue entries and stale busy flags are not demand ------------
# The 2026-12-21 runaway: one dead job on a parked member's queue (2026-12-15) + a TERMINATED primary whose
# frozen heartbeat said `busy` kept want > running, and 23 burst nodes were created in 30 h.
$now = [datetime]::new(2026, 12, 24, 0, 0, 0, [DateTimeKind]::Utc)
Check 'queue entry 10 min old is fresh' (Test-QueueEntryFresh 'gs://b/ws/codai/queue/20261223-235000-9afd93.json' $now 120)
Check 'queue entry 9 days old is NOT fresh (the agentq-b2 dead job)' (-not (Test-QueueEntryFresh 'gs://b/ws/agentq-b2/queue/20261215-175205-f8ad69.json' $now 120))
Check 'queue entry exactly at the window is fresh' (Test-QueueEntryFresh '20261223-220000-abcdef.json' $now 120)
Check 'unparsable queue name counts as demand' (Test-QueueEntryFresh 'gs://b/ws/x/queue/weird.json' $now 120)
Check 'busy: TERMINATED VM with a frozen busy heartbeat is NOT busy' (-not (Test-NodeBusy 'busy' $false 'TERMINATED' 708000 900))
Check 'busy: SUSPENDED VM with a busy marker is NOT busy' (-not (Test-NodeBusy 'idle' $true 'SUSPENDED' 30 900))
Check 'busy: RUNNING VM with a fresh busy heartbeat is busy' (Test-NodeBusy 'busy' $false 'RUNNING' 20 900)
Check 'busy: RUNNING VM with a stale busy heartbeat is NOT busy' (-not (Test-NodeBusy 'busy' $false 'RUNNING' 3600 900))
Check 'busy: busy marker on a RUNNING VM is busy' (Test-NodeBusy 'idle' $true 'RUNNING' 20 900)
Check 'busy: unknown VM state keeps the marker (not measured)' (Test-NodeBusy '' $true '' $null 900)

# --- reserve + janitor (2026-12-24: a dry run planned `spawn-member codai-b4` while codai-b2/b3 were awake) ---
function Row([string]$n, [string]$s, $hbAge = 60) { [pscustomobject]@{ name = $n; state = $s; heartbeatAgeSec = $hbAge } }
$h = 3600
Check 'reserve: two RUNNING reserves are two reserves (no spawn of a third)' ((Get-ReserveHave @((Row 'codai' 'RUNNING'), (Row 'codai-b2' 'RUNNING'), (Row 'codai-b3' 'RUNNING')) 'codai') -eq 2)
Check 'reserve: running + parked members both count' ((Get-ReserveHave @((Row 'codai' 'RUNNING'), (Row 'codai-b2' 'RUNNING'), (Row 'codai-b3' 'SUSPENDED')) 'codai') -eq 2)
Check 'reserve: the primary never counts' ((Get-ReserveHave @((Row 'codai' 'SUSPENDED')) 'codai') -eq 0)
Check 'reserve: a registered member whose VM is gone does not count' ((Get-ReserveHave @((Row 'codai' 'RUNNING'), (Row 'codai-b2' ''), (Row 'codai-b3' 'SUSPENDED')) 'codai') -eq 1)
$quiet = @((Row 'codai' 'SUSPENDED' (200 * $h)), (Row 'codai-b2' 'SUSPENDED' (100 * $h)), (Row 'codai-b3' 'SUSPENDED' (90 * $h)))
Check 'janitor: a quiet day never deletes the reserve (2 old parked members, reserve 2)' (@(Get-JanitorDeletes $quiet 'codai' 2 24).Count -eq 0)
$five = $quiet + @((Row 'codai-b4' 'SUSPENDED' (30 * $h)), (Row 'codai-b5' 'TERMINATED' (50 * $h)))
$del = @(Get-JanitorDeletes $five 'codai' 2 24)
Check 'janitor: deletes exactly the members above the reserve, oldest first' ($del.Count -eq 2 -and $del[0].name -eq 'codai-b2' -and $del[1].name -eq 'codai-b3') (@($del | ForEach-Object name) -join ',')
Check 'janitor: the primary is never deleted' (@($del | Where-Object { $_.name -eq 'codai' }).Count -eq 0)
Check 'janitor: one spare member -> one delete, not one per old row' (@(Get-JanitorDeletes ($quiet + @((Row 'codai-b4' 'SUSPENDED' (30 * $h)))) 'codai' 2 24).Count -eq 1)
Check 'janitor: nothing while two nodes run' (@(Get-JanitorDeletes @((Row 'codai' 'RUNNING'), (Row 'codai-b2' 'RUNNING'), (Row 'codai-b3' 'SUSPENDED' (90 * $h)), (Row 'codai-b4' 'SUSPENDED' (90 * $h))) 'codai' 1 24).Count -eq 0)
Check 'janitor: a member parked less than idleDeleteHours stays' (@(Get-JanitorDeletes @((Row 'codai' 'SUSPENDED' (200 * $h)), (Row 'codai-b2' 'SUSPENDED' (10 * $h)), (Row 'codai-b3' 'SUSPENDED' (10 * $h))) 'codai' 0 24).Count -eq 0)
$t3 = @($now.AddHours(-1).ToString('o'), $now.AddHours(-2).ToString('o'), $now.AddHours(-3).ToString('o'))
Check 'budget: 3 spawns in 24 h under a cap of 4 = allowed' (Test-SpawnBudget $t3 $now 4)
Check 'budget: 4 spawns in 24 h under a cap of 4 = refused' (-not (Test-SpawnBudget (@($t3) + $now.AddMinutes(-5).ToString('o')) $now 4))
Check 'budget: spawns older than 24 h do not count' (Test-SpawnBudget @($now.AddHours(-30).ToString('o'), $now.AddHours(-48).ToString('o'), $now.AddHours(-25).ToString('o'), $now.AddHours(-26).ToString('o')) $now 4)
Check 'budget: cap 0 = no ceiling' (Test-SpawnBudget @($t3) $now 0)
Check 'budget: empty history = allowed' (Test-SpawnBudget @() $now 4)

# --- placement (2026-12-24): suspended RAM + boot disk vs DISKS_TOTAL_GB, one node per cell ---------
Check 'ram(n2-standard-32) = 128' ((Get-MachineRamGb 'n2-standard-32') -eq 128)
Check 'ram(c2d-standard-32) = 128' ((Get-MachineRamGb 'c2d-standard-32') -eq 128)
Check 'ram(n2-highcpu-32) = 32' ((Get-MachineRamGb 'n2-highcpu-32') -eq 32)
Check 'ram(n4-highcpu-48) = 96' ((Get-MachineRamGb 'n4-highcpu-48') -eq 96)
Check 'ram(n2-highmem-8) = 64' ((Get-MachineRamGb 'n2-highmem-8') -eq 64)
Check 'ram(custom-8) = null' ($null -eq (Get-MachineRamGb 'custom-8'))
# The REAL region payload shape: LOCAL_SSD_TOTAL_GB has a ~9.2e18 limit; an [int] map overflowed and the whole
# quota read became $null (not measured), so every check was skipped (caught 2026-12-24 before it shipped).
$qf = $null; $qfErr = ''
try { $qf = ConvertTo-QuotaFree @([pscustomobject]@{ metric = 'LOCAL_SSD_TOTAL_GB'; limit = 9.223372036854776E+18; usage = 0 }, [pscustomobject]@{ metric = 'N2_CPUS'; limit = 32; usage = 32 }, [pscustomobject]@{ metric = 'DISKS_TOTAL_GB'; limit = 2048; usage = 2012 }) } catch { $qfErr = $_.Exception.Message }
Check 'quota map survives the 9.2e18 LOCAL_SSD limit' ($null -ne $qf -and -not $qfErr) $qfErr
Check 'quota map: N2 32/32 used = 0 free' ($null -ne $qf -and [double]$qf['N2_CPUS'] -eq 0)
Check 'quota map feeds the refusal: full N2 is refused' ([bool](Get-CellRefusal $qf 0 32 'N2_CPUS' 428))
$free = @{ N2_CPUS = 32; INSTANCES = 8; DISKS_TOTAL_GB = 2048 }
Check 'cell: free region, no node = accepted' ($null -eq (Get-CellRefusal $free 0 32 'N2_CPUS' 428))
Check 'cell: hosting a devcloud node = refused' ([bool](Get-CellRefusal $free 1 32 'N2_CPUS' 428))
Check 'cell: occupancy unknown = refused (a failed read never adds a node)' ([bool](Get-CellRefusal $free $null 32 'N2_CPUS' 428))
Check 'cell: N2 full = refused' ([bool](Get-CellRefusal @{ N2_CPUS = 0; INSTANCES = 8; DISKS_TOTAL_GB = 2048 } 0 32 'N2_CPUS' 428))
Check 'cell: INSTANCES full = refused' ([bool](Get-CellRefusal @{ N2_CPUS = 32; INSTANCES = 0; DISKS_TOTAL_GB = 2048 } 0 32 'N2_CPUS' 428))
Check 'cell: 36 GB disk left (europe-west8 on 2026-12-23) = refused' ([bool](Get-CellRefusal @{ N2_CPUS = 32; INSTANCES = 3; DISKS_TOTAL_GB = 36 } 0 32 'N2_CPUS' 428))
Check 'cell: quota unreadable = accepted (the create is the test)' ($null -eq (Get-CellRefusal $null 0 32 'N2_CPUS' 428))
$tg = @([pscustomobject]@{ project = 'dragos-devcloud'; zone = 'europe-west1-b'; serviceAccount = 'devcloud-ws@dragos-devcloud.iam.gserviceaccount.com' }, [pscustomobject]@{ project = 'dragos-devcloud'; zone = 'europe-west3-a'; machineType = 'c2d-standard-32' }, [pscustomobject]@{ project = ''; zone = 'x' })
$cl = @(Get-SpawnCells $tg @('europe-west6-a') 'codai-training' 'europe-north1-b' 'n2-standard-32' $null)
Check 'cells: burstTargets win over burstZones (2 valid of 3)' ($cl.Count -eq 2) ("got " + $cl.Count)
Check 'cells: target project kept' ($cl[0].project -eq 'dragos-devcloud' -and $cl[0].zone -eq 'europe-west1-b')
Check 'cells: default machine type when the target names none' ($cl[0].machineType -eq 'n2-standard-32')
Check 'cells: per-target machine type override' ($cl[1].machineType -eq 'c2d-standard-32')
Check 'cells: service account carried' ($cl[0].serviceAccount -like 'devcloud-ws@dragos-devcloud*')
$zm = [pscustomobject]@{ 'europe-west1-b' = 'c2d-standard-32' }
$cl2 = @(Get-SpawnCells @() @('europe-west1-b', 'europe-west6-a') 'codai-training' 'europe-north1-b' 'n2-standard-32' $zm)
Check 'cells: legacy burstZones + own zone, stem project' ($cl2.Count -eq 3 -and $cl2[2].zone -eq 'europe-north1-b' -and @($cl2 | Where-Object { $_.project -ne 'codai-training' }).Count -eq 0)
Check 'cells: legacy zoneMachineTypes override' ($cl2[0].machineType -eq 'c2d-standard-32' -and $cl2[1].machineType -eq 'n2-standard-32')

# --- queue depth from the recursive listing (2026-12-24): the directory header is not a queued job ---------
$fr = $now.AddMinutes(-5).ToString('yyyyMMdd-HHmmss'); $st = $now.AddHours(-5).ToString('yyyyMMdd-HHmmss')
$listing = @('gs://b/ws/aztest/:', '', 'gs://b/ws/aztest/queue/:', "gs://b/ws/aztest/queue/$fr-e2e0aa.json", 'gs://b/ws/aztest/heartbeat', 'gs://b/ws/codai/queue/:', "gs://b/ws/codai/queue/$st-aaaa11.json", "gs://b/ws/codai-b2/queue/$fr-bbbb22.json", "gs://b/ws/codai-b2/queue/$fr-cccc33.json")
$qd = Get-QueueDepthsFromListing $listing $now 120
Check 'depth: one entry is depth 1 (the queue/: header line is not a job)' ($qd['aztest'] -eq 1) "aztest=$($qd['aztest'])"
Check 'depth: two entries are depth 2' ($qd['codai-b2'] -eq 2) "codai-b2=$($qd['codai-b2'])"
Check 'depth: a queue holding only a stale entry is not demand' (-not $qd.ContainsKey('codai')) "codai=$($qd['codai'])"
Check 'depth: a heartbeat object is never a job' (@($qd.Keys).Count -eq 2) (@($qd.Keys) -join ',')

# --- ephemeral Azure members (2026-12-24): read from their heartbeat, never counted as a reserve ------
Check 'provider: an azure registry entry' ((Get-EntryProvider ([pscustomobject]@{ provider = 'azure'; project = 's' })) -eq 'azure')
Check 'provider: a hashtable entry' ((Get-EntryProvider @{ provider = 'Azure' }) -eq 'azure')
Check 'provider: no provider field = gce' ((Get-EntryProvider ([pscustomobject]@{ project = 'p' })) -eq 'gce')
Check 'provider: null = gce' ((Get-EntryProvider $null) -eq 'gce')
$c5 = $now.AddMinutes(-5).ToString('o'); $c40 = $now.AddMinutes(-40).ToString('o')
Check 'azure state: a fresh heartbeat is RUNNING' ((Get-AzureMemberState 'idle' $now.AddSeconds(-20) $c40 $now 900 25) -eq 'RUNNING')
Check 'azure state: an announced deletion is DELETED' ((Get-AzureMemberState 'deleting' $now.AddSeconds(-20) $c40 $now 900 25) -eq 'DELETED')
Check 'azure state: no heartbeat yet, created 5 min ago, is PROVISIONING' ((Get-AzureMemberState '' $null $c5 $now 900 25) -eq 'PROVISIONING')
Check 'azure state: never beat in 40 min is STALE' ((Get-AzureMemberState '' $null $c40 $now 900 25) -eq 'STALE')
Check 'azure state: silent past the stale window is STALE' ((Get-AzureMemberState 'idle' $now.AddSeconds(-1000) $c40 $now 900 25) -eq 'STALE')
Check 'azure state: a previous node''s deleting heartbeat is ignored while the new one boots' ((Get-AzureMemberState 'deleting' $now.AddMinutes(-30) $c5 $now 900 25) -eq 'PROVISIONING')
Check 'azure state: no createdAt and no heartbeat is STALE (never kept forever)' ((Get-AzureMemberState '' $null '' $now 900 25) -eq 'STALE')
function AzRow([string]$n, [string]$s) { [pscustomobject]@{ name = $n; state = $s; heartbeatAgeSec = 20; provider = 'azure' } }
Check 'reserve: an Azure member never counts as a reserve' ((Get-ReserveHave @((Row 'codai' 'RUNNING'), (Row 'codai-b2' 'SUSPENDED'), (AzRow 'codai-b4' 'RUNNING')) 'codai') -eq 1)
$withAz = @((Row 'codai' 'SUSPENDED' (200 * $h)), (Row 'codai-b2' 'SUSPENDED' (100 * $h)), (Row 'codai-b3' 'SUSPENDED' (90 * $h)), (AzRow 'codai-b4' 'PROVISIONING'))
Check 'janitor: an Azure burst never makes a parked GCE reserve spare' (@(Get-JanitorDeletes $withAz 'codai' 2 24).Count -eq 0)
$atg = @([pscustomobject]@{ provider = 'azure'; stems = @('agentq-lx', 'frontiers') }, [pscustomobject]@{ project = 'dragos-devcloud'; zone = 'europe-west10-a' }, [pscustomobject]@{ provider = 'azure'; subscription = 'sub-1'; region = 'westeurope'; spot = $true })
$ca = @(Get-SpawnCells $atg @() 'p' 'z' 'n2-standard-32' $null 'agentq-lx')
Check 'cells: an Azure target is an azure cell, in order' ($ca.Count -eq 3 -and $ca[0].provider -eq 'azure' -and $ca[1].provider -eq 'gce' -and $ca[2].provider -eq 'azure') (@($ca | ForEach-Object provider) -join ',')
Check 'cells: an Azure target carries its subscription, region and spot' ($ca[2].project -eq 'sub-1' -and $ca[2].zone -eq 'westeurope' -and $ca[2].spot)
$cc = @(Get-SpawnCells $atg @() 'p' 'z' 'n2-standard-32' $null 'codai')
Check 'cells: a stems list keeps codai off the 8-vCPU Azure cells' ($cc.Count -eq 2 -and @($cc | Where-Object { $_.provider -eq 'azure' -and -not $_.project }).Count -eq 0) (@($cc | ForEach-Object { "$($_.provider):$($_.project)" }) -join ',')
Check 'cells: no stem given = every target (old callers)' (@(Get-SpawnCells $atg @() 'p' 'z' 'n2-standard-32' $null).Count -eq 3)

# --- wiring guards (string contracts other components read) ----------------------------------------
$txt = Get-Content -LiteralPath $tool -Raw
foreach ($ev in 'node-created', 'node-deleted', 'node-resumed', 'node-reset', 'disk-low', 'autoscale') {
  Check ("journal event '" + $ev + "' present") ($txt.Contains("event = '$ev'"))
}
Check "loadmap written" ($txt.Contains("Write-LoadMap"))
Check "loadmap read by this tool (read-modify-write, not blind overwrite)" ($txt.Contains('Read-LoadMap'))
Check "demand mode scale-up only" ($txt.Contains('$demandOnly'))
Check "config registration edit present" ($txt.Contains('Add-ConfigMember'))
Check "spawn passes the burst label" ($txt.Contains("'-ExtraLabels', `"devcloud-burst="))
Check 'spawn unions the python-uv toolchain' ($txt.Contains("'-ExtraToolchains', 'python-uv'"))
Check 'spawn refuses a cell by the full quota check (CPU family + INSTANCES + disk + occupancy)' ($txt.Contains('$why = Get-CellRefusal $quota $occ'))
Check 'spawn names every refused cell in the all-cells-failed warn' ($txt.Contains('failed in every cell: '))
Check 'spawn passes the clone source project + zone (2026-12-23: source looked up in the wrong zone)' ($txt.Contains("'-Source', `$src, '-Project', `$registry[`$src].project, '-Zone', `$registry[`$src].zone"))
Check 'spawn passes the target project + zone' ($txt.Contains("'-TargetProject', `$cell.project, '-TargetZone', `$cell.zone"))
Check 'a spawned node is registered in the project it was created in' ($txt.Contains('Add-ConfigMember $stem $a.node $spawned.zone $spawned.project'))
Check 'spawn budget enforced before any create' ($txt.Contains('Test-SpawnBudget $spawnTimes $now'))
Check 'fleet snapshot takes a VM state only from its registered project + zone' ($txt.Contains('$registry[$n].project -eq $p -and $registry[$n].zone -eq $iz'))
Check 'busy derives from Test-NodeBusy (VM state + heartbeat age)' ($txt.Contains('$busy = Test-NodeBusy'))
Check 'the reserve rule counts members in any state, not parked ones' ($txt.Contains('$reserveHave = Get-ReserveHave $rows $stem') -and $txt.Contains('if ($reserveN -gt $reserveHave') -and -not $txt.Contains('$reserveN -gt $parked.Count'))
Check 'fleet snapshot never lists an Azure subscription as a GCP project' ($txt.Contains('Where-Object { $_[''provider''] -ne ''azure'' }') -and $txt.Contains('(Get-EntryProvider $_) -ne ''azure'' } | ForEach-Object { "$($_.project)" }'))
Check 'an Azure member reads its state from Get-AzureMemberState, not gcloud' ($txt.Contains('$vst = if ($prov -eq ''azure'') { Get-AzureMemberState'))
Check 'the janitor deletes dead Azure members (group + registry)' ($txt.Contains('kind = ''delete-azure-member''') -and $txt.Contains('$r = Remove-AzureMember $a.node; if ($r.ok) { $applied += $a; $null = Remove-ConfigMember $a.node'))
Check 'an Azure spawn goes through az-provision and registers its provider' ($txt.Contains('''az-provision.ps1''') -and $txt.Contains('Add-ConfigMember $stem $a.node $spawned.zone $spawned.project $extra'))
Check '-All never skips a group holding an Azure member (its janitor must run)' ($txt.Contains('-and -not @($members | Where-Object { "$($registry[$_][''provider''])" -eq ''azure'' }).Count'))
Check 'a reserve spawn never lands on an Azure cell (it would repeat every tick: Azure never counts as a reserve)' ($txt.Contains('why = "reserve $reserveN not met (members $reserveHave)"; reserve = $true }') -and $txt.Contains('if ($a.PSObject.Properties[''reserve''] -and [bool]$a.reserve) { $refusals += ''azure: a reserve must be a durable GCE member'))
Check 'the group counters count an Azure deletion too (the hub panel reads them)' ($txt.Contains('if ($a.kind -in ''delete-member'', ''delete-azure-member'') { $counters.deleted++ }'))
Check 'the Azure estate tick runs from the janitor pass only, bounded, and honours the freeze' ($txt.Contains('if ($All -and $Apply -and -not $Demand) {') -and $txt.Contains('''tick'', ''-Apply''') -and $txt.Contains('$ep.WaitForExit(600000)') -and $txt.Contains('$estOn = -not ($auto -and $auto.PSObject.Properties[''enabled''] -and -not [bool]$auto.enabled)'))
Check 'the janitor deletes through Get-JanitorDeletes (no shared, never-decremented parked test)' ($txt.Contains('Get-JanitorDeletes $rows $stem $reserveN') -and -not $txt.Contains('$keep = $parkedCount - 1 -ge $reserveN'))
# the consumer side: agentq-cloud.ps1 launches this tool DETACHED on every submit; agentq.ps1 reads
# the loadmap for placement. Both are the wiring this suite can check without running the fleet.
$cloud = Join-Path $PSScriptRoot 'agentq-cloud.ps1'
if (-not (Test-Path -LiteralPath $cloud)) { $cloud = Join-Path $psDir 'bin\agentq-cloud.ps1' }
if (Test-Path -LiteralPath $cloud) {
  $ctxt = Get-Content -LiteralPath $cloud -Raw
  Check 'agentq-cloud fires the demand tick detached' ($ctxt.Contains("-Demand', '-Apply', '-Quiet'"))
  Check 'agentq-cloud status exposes freeGB' ($ctxt.Contains('freeGB = $freeGB'))
} else { Check 'agentq-cloud.ps1 found (repo layout)' $false $cloud }
$aq = Join-Path $PSScriptRoot 'agentq.ps1'
if (-not (Test-Path -LiteralPath $aq)) { $aq = Join-Path $psDir 'bin\agentq.ps1' }
if (Test-Path -LiteralPath $aq) {
  $atxt = Get-Content -LiteralPath $aq -Raw
  Check 'agentq.ps1 placement reads the loadmap' ($atxt.Contains("autoscale\_map\loadmap.json"))
  Check 'agentq.ps1 has the cloud verb' ($atxt.Contains("-eq 'cloud'"))
  Check 'agentq.ps1 exempts cloud gates from the load hold' ($atxt.Contains('Test-CloudGateWrapper'))
} else { Check 'agentq.ps1 found (repo layout)' $false $aq }

# --- Get-AutoPolicy: per-stem cap + burstTargets (2026-12-24) ----------------------------------------
$apFns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-AutoPolicy' }, $true))
Check 'Get-AutoPolicy extracted' ($apFns.Count -eq 1)
if ($apFns.Count -eq 1) {
  $CooldownMin = -1; $MaxNodes = -1; $IdleDeleteHours = -1
  $auto = [pscustomobject]@{ maxNodesPerWs = 6; maxNodesPerStem = [pscustomobject]@{ 'agentq-win' = 1; brivio = 1 }; burstTargets = @([pscustomobject]@{ project = 'dragos-devcloud'; zone = 'europe-west10-a' }); maxSpawnsPerDay = 3 }
  . ([scriptblock]::Create("Set-StrictMode -Version 3`n" + $apFns[0].Extent.Text))
  Check 'per-stem cap: agentq-win = 1 (a Windows lane never gets a Linux burst)' ((Get-AutoPolicy 'agentq-win').maxNodesPerWs -eq 1)
  Check 'per-stem cap: brivio = 1' ((Get-AutoPolicy 'brivio').maxNodesPerWs -eq 1)
  Check 'per-stem cap: codai keeps the global 6' ((Get-AutoPolicy 'codai').maxNodesPerWs -eq 6)
  Check 'burstTargets read into the policy' (@((Get-AutoPolicy 'codai').burstTargets).Count -eq 1)
  Check 'maxSpawnsPerDay read into the policy' ((Get-AutoPolicy 'codai').maxSpawnsPerDay -eq 3)
  $auto = $null
  Check 'no cloudAutoscale: default spawn budget 4' ((Get-AutoPolicy 'codai').maxSpawnsPerDay -eq 4)
}

# --- Remove-ConfigMember: a one-element cloudWorkspaces value stays a LIST (2026-12-17) ------------
# Owner-ticked ratchet: a scale-down left `cloudWorkspaces.codai = "codai"` (a scalar) and every
# consumer that WALKS the value - the cloud-land-gate auto-pick - fell back to the parked primary
# (40 of 48 gate failures that day). The fixture pins the TYPE, which is what the walkers break on;
# the pre-fix text (47d6faa^) fails the first of these checks.
$rmFns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-ConfigMember' }, $true))
Check 'Remove-ConfigMember extracted' ($rmFns.Count -eq 1)
# Static arm (0c28748): the old `$vals[0]` collapse stays out of the source, whatever the fixture covers.
if ($rmFns.Count -eq 1) { Check 'no scalar collapse in the source (no $vals[0])' (-not ($rmFns[0].Extent.Text -match '\$vals\s*\[\s*0\s*\]')) }
if ($rmFns.Count -eq 1) {
  function Update-Config([scriptblock]$mutate, [string]$what = '') { & $mutate $script:cfgFixture | Out-Null; $true }
  $script:cfgFixture = [pscustomobject]@{
    cloudWorkspaces = [pscustomobject]@{ codai = @('codai', 'codai-b4'); brivio = @('brivio') }
    cloudRegistry   = [pscustomobject]@{
      codai      = [pscustomobject]@{ project = 'codai-training'; zone = 'europe-west2-a' }
      'codai-b4' = [pscustomobject]@{ project = 'codai-training'; zone = 'europe-west6-a' }
    }
  }
  . ([scriptblock]::Create("Set-StrictMode -Version 3`n" + $rmFns[0].Extent.Text))
  $rmOk = Remove-ConfigMember 'codai-b4'
  Check 'Remove-ConfigMember reports ok' ($rmOk -eq $true)
  $left = $script:cfgFixture.cloudWorkspaces.codai
  Check 'cloudWorkspaces.codai is still an ARRAY after the last extra member left' ($left -is [array]) ("got " + $left.GetType().Name + " = " + $left)
  Check '... holding exactly the primary' (@($left).Count -eq 1 -and @($left)[0] -eq 'codai') (@($left) -join ',')
  Check 'the removed node is gone from cloudRegistry' (-not $script:cfgFixture.cloudRegistry.PSObject.Properties['codai-b4'])
  Check 'a stem that was already single-member stays an ARRAY' ($script:cfgFixture.cloudWorkspaces.brivio -is [array] -and @($script:cfgFixture.cloudWorkspaces.brivio).Count -eq 1)
  Remove-Item function:\Update-Config -ErrorAction SilentlyContinue
}

Write-Output ("pass=$pass fail=$fail")
# MUTATION NOTE (proven 2026-12-17, not run here): changing `(?:b)?\d+` to `\d+` in Get-WsStem fails
# the "stem('codai-b1') = codai" case; changing Get-WantNodes' floor branch to `return $w` breaks the
# negative-input case. Both mutants die on a single case each, and both files are restored byte-exact.
if ($fail) { exit 1 }
exit 0
