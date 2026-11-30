# Adaptive build:machine cap (S18-08): steps up when CPU is low, down when memory is low, stays inside
# [min,max], one step per refresh, and journals every change. Isolated AGENTQ_HOME + AGENTQ_CONFIG.
$ErrorActionPreference = 'Stop'
$aq = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("agentq-adapt-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_SESSION = 'adapttest'
$cfgFile = Join-Path $tmp 'agentq-config.json'; $env:AGENTQ_CONFIG = $cfgFile
$repo = Join-Path $tmp 'repo'
New-Item -ItemType Directory -Force $repo | Out-Null
git -C $repo init -q -b main; git -C $repo config user.email t@t; git -C $repo config user.name t
Set-Content (Join-Path $repo 'a.txt') 'a'; git -C $repo add a.txt; git -C $repo commit -qm init
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail"; $script:fail++ } }
$J = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
$af = Join-Path $env:AGENTQ_HOME 'queues\build_machine\adaptive.json'
$capf = Join-Path $env:AGENTQ_HOME 'queues\build_machine\capacity'
function Cfg($adaptive) { @{ machineCap = 2; quickBurst = 0; agingMin = 0; idleYieldMin = 0; minFreeCommitGB = 0; machineCapAdaptive = $adaptive } | ConvertTo-Json -Depth 4 | Set-Content $cfgFile }
function Tick { & pwsh -NoProfile -File $aq run -Resource build -Purpose 'adapt' -MinFreeGB 0 -TimeoutMin 1 -Repo $repo -- pwsh -NoProfile -Command 'exit 0' 2>$null | Out-Null; $LASTEXITCODE }
function Cap { if (Test-Path $af) { [int](Get-Content $af -Raw | ConvertFrom-Json).cap } else { -1 } }

# 1. no machineCapAdaptive -> the fixed cap, no adaptive.json.
@{ machineCap = 2; quickBurst = 0; agingMin = 0; idleYieldMin = 0; minFreeCommitGB = 0 } | ConvertTo-Json | Set-Content $cfgFile
$rc = Tick
Check 'fixed cap without adaptive config' ($rc -eq 0 -and -not (Test-Path $af) -and [int](Get-Content $capf -Raw) -eq 2) "rc=$rc"

# 2. cpuLow 101 = always "idle" -> the cap climbs, ONE STEP PER REFRESH, clamped at max.
#    Property-based ON PURPOSE (2026-11-30): a single `agentq run` can perform more than one refresh, so
#    "cap after N runs equals X" pins the timing rather than the contract. Measured deterministically on 3
#    fresh isolated homes: ONE run emitted `cap 2->3` AND `3->4`. The contracts that must hold whatever the
#    refresh count is: every change is exactly one step, the cap never exceeds max, and the reason names the
#    CPU. The `everySec` cache behaviour is pinned separately in case 4.
Cfg @{ min = 2; max = 4; cpuLow = 101; cpuHigh = 200; minFreeRamGB = 0; minFreeCommitGB = 0; everySec = 0 }
$seq = @()
for ($i = 1; $i -le 6; $i++) { $null = Tick; $seq += (Cap) }
$steps = @(Get-Content $J | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'cap' })
Check 'the cap climbs and stops at max' ((($seq | Measure-Object -Maximum).Maximum -eq 4) -and (Cap) -eq 4) "seq=$($seq -join ',')"
Check 'every adaptive change is exactly ONE step' (@($steps | Where-Object { [math]::Abs([int]$_.to - [int]$_.from) -ne 1 }).Count -eq 0) "events=$(($steps | ForEach-Object { "$($_.from)->$($_.to)" }) -join ',')"
Check 'the upward steps carry the cpu reason' (@($steps | Where-Object { [int]$_.to -gt [int]$_.from -and "$($_.reason)" -match 'cpu' }).Count -ge 1) "reasons=$(($steps | ForEach-Object { $_.reason }) -join ';')"
Check 'capacity file shows effective cap' ([int](Get-Content $capf -Raw) -eq (Cap)) "capf=$([int](Get-Content $capf -Raw)) cap=$(Cap)"

# 3. memory gate below free RAM -> steps down ONE at a time, clamped at min, reason names the memory.
Cfg @{ min = 2; max = 4; cpuLow = 101; cpuHigh = 200; minFreeRamGB = 100000; minFreeCommitGB = 0; everySec = 0 }
$dseq = @()
for ($i = 1; $i -le 5; $i++) { $null = Tick; $dseq += (Cap) }
$dev = @(Get-Content $J | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'cap' -and "$($_.reason)" -match 'memory' })
Check 'low memory steps down to min and never below' ((Cap) -eq 2 -and (($dseq | Measure-Object -Minimum).Minimum) -ge 2) "dseq=$($dseq -join ',')"
Check 'the downward steps are one at a time and carry the memory reason' ($dev.Count -ge 1 -and @($dev | Where-Object { [int]$_.to -ge [int]$_.from }).Count -eq 0) "events=$(($dev | ForEach-Object { "$($_.from)->$($_.to)" }) -join ',')"

# 4. everySec caches the decision: no new sample inside the window.
Cfg @{ min = 2; max = 4; cpuLow = 101; cpuHigh = 200; minFreeRamGB = 0; minFreeCommitGB = 0; everySec = 600 }
$at = (Get-Content $af -Raw | ConvertFrom-Json).at
$null = Tick
Check 'refresh window reuses the decision' ((Get-Content $af -Raw | ConvertFrom-Json).at -eq $at) ''

# 4b. adaptive.json sits in the build:machine queue dir but is not a ticket: status/bump must not read
# it as one (2026-10-18: every `agentq status` died "property 'resource' cannot be found" once the
# build:machine queue drained and adaptive.json was the first *.json there).
$o = @(& pwsh -NoProfile -File $aq status -All 2>&1 | ForEach-Object { "$_" }); $src = $LASTEXITCODE
Check 'status with only adaptive.json in build_machine' ($src -eq 0 -and -not ($o -match 'cannot be found')) ($o | Select-Object -Last 4 | Out-String)

# 5. agent registry: every run records the caller under agents/<session>.json, counting calls.
$rf = Join-Path $env:AGENTQ_HOME 'agents\adapttest.json'
$r = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { $null }
Check 'registry written for the session' ($null -ne $r -and $r.session -eq 'adapttest' -and $r.lastPurpose -eq 'adapt' -and $r.lastVerb -eq 'run') "$r"
# A DELTA, not an absolute: the number of Ticks above is an implementation detail of this suite, and it moved
# the moment the ramp checks stopped being "tick exactly 4 times".
$callsBefore = [int]$r.calls; $null = Tick
Check 'registry counts calls (exactly one per run)' ([int](Get-Content $rf -Raw | ConvertFrom-Json).calls -eq ($callsBefore + 1)) "before=$callsBefore after=$([int](Get-Content $rf -Raw | ConvertFrom-Json).calls)"
Check 'registry records the repo' ($r -and $r.repo -eq 'repo') "repo=$($r.repo)"
$env:AGENTQ_CLIENT = 'test-client'; $null = Tick; Remove-Item Env:AGENTQ_CLIENT
Check 'registry takes AGENTQ_CLIENT' ((Get-Content $rf -Raw | ConvertFrom-Json).client -eq 'test-client') ''
$env:AGENTQ_NO_REGISTRY = '1'; $c0 = [int](Get-Content $rf -Raw | ConvertFrom-Json).calls; $null = Tick; Remove-Item Env:AGENTQ_NO_REGISTRY
Check 'AGENTQ_NO_REGISTRY opts out' ([int](Get-Content $rf -Raw | ConvertFrom-Json).calls -eq $c0) ''

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_CONFIG, Env:AGENTQ_SESSION -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
