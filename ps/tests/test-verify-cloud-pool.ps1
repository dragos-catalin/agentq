# ADR 0021 (coordinator ba444d3f, 2026-12-25, option (a)): with `landGateCloud.<repo>`, verify:<repo> holds a CLOUD
# pool whose capacity follows the live fleet (the wrapper's own `-ListLive -Json` count + extra) and a LOCAL pool at the
# sticky capacity. Measured before: every codai land gate - cloud or local - shared verify:codai capacity 1, so cloud
# gates ran one at a time while 4 devcloud members idled, and a 40-min local pytest held the only slot.
# Part A pins the classifier (and that the 2026-12-17 matcher, which never matched anything, is gone). Part B runs real
# `agentq run`s in a fixture and judges the JOURNAL (acquired/done order: `done` is journaled before a ticket is
# removed, so a replay never shows an overlap that did not happen); every wait before a verdict is a tolerance.
# On an engine without ADR 0021 the cloud gates run one at a time (B1/B2 red), the local gate waits behind them (B3 red)
# and status has no pool line (B6 red).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$src = Get-Content -LiteralPath $Aq -Raw
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqcp-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
foreach ($g in 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_ADMISSION') { Set-Item "Env:$g" '1' }
foreach ($v in 'AGENTQ_GATE_FOR', 'AGENTQ_GATE_CLASS', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS', 'AGENTQ_HELD') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:AGENTQ_SESSION = 'CPS'
New-Item -ItemType Directory -Force $tmp, $env:CODAI_WT_ROOT | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

# ---------------------------------------------------------------- part A: the classifier
function P($o, $k, $d = $null) { if ($o -is [Collections.IDictionary]) { if ($o.Contains($k)) { return $o[$k] }; return $d }; if ($o -and $o.PSObject.Properties[$k]) { return $o.$k }; $d }
$names = 'Get-CloudGateConfigs', 'Test-CloudGateFor', 'Test-CloudGateWrapper'
$blocks = @(foreach ($n in $names) { [regex]::Match($src, "(?s)function $n(\(|\s*\{).*?\r?\n\}").Value })
Check 'A1 the classifier helpers are in agentq.ps1' (@($blocks | Where-Object { $_ }).Count -eq $names.Count) "found $(@($blocks | Where-Object { $_ }).Count) of $($names.Count)"
Check 'A2 the 2026-12-17 matcher (enumerated the landGate hashtable''s own properties) is gone' ($src -notmatch "\['landGate'\]\.PSObject\.Properties")
if (@($blocks | Where-Object { $_ }).Count -eq $names.Count) {
  foreach ($b in $blocks) { Invoke-Expression $b }
  $script:FakeCfg = @{ landGateCloud = @{ codai = @{ wrapper = 'scripts/ops/cloud-land-gate.ps1' } } }
  function Get-Config { $script:FakeCfg }
  $script:CloudGateCfgs = $null
  # the real shape, from verify:codai ticket 6c476e86 (2026-12-25 01:31Z)
  $real = @{ purpose = 'land pregate copilot-probe-purpose'; cmd = 'pwsh -NoProfile -File C:\Users\vladu\.copilot\hooks\run-build.ps1 -Root E:\gh\.wt\codai\task-19 -Purpose land pregate copilot-probe-purpose -Command pwsh -NoProfile -File scripts/ops/cloud-land-gate.ps1' }
  Check 'A3 a land pre-gate running the configured wrapper is a cloud gate (the real ticket shape)' (Test-CloudGateWrapper $real)
  Check 'A4 ...with a backslash path too' (Test-CloudGateWrapper @{ purpose = 'land gate x'; cmd = 'pwsh -File scripts\ops\cloud-land-gate.ps1' })
  Check 'A5 a local land gate is not' (-not (Test-CloudGateWrapper @{ purpose = 'land gate x'; cmd = 'pwsh -NoProfile -Command pnpm test' }))
  Check 'A6 the wrapper outside a land gate is not (only a land produces land gates)' (-not (Test-CloudGateWrapper @{ purpose = 'probe the fleet'; cmd = 'pwsh -File scripts/ops/cloud-land-gate.ps1 -ListLive' }))
  $script:FakeCfg = @{ landGate = @{ codai = 'pwsh -NoProfile -File scripts/ops/cloud-land-gate.ps1' } }; $script:CloudGateCfgs = $null
  Check 'A7 without landGateCloud nothing is a cloud gate (fail closed: one pool, no exemption)' (-not (Test-CloudGateWrapper $real))
  Remove-Item Function:\Get-Config -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- part B: real runs, journal order
# The shared clone the engine resolves for repo `fx` (Get-RepoMainFor: <parent of the wt root>\fx), with a fake wrapper
# whose -ListLive count the test controls (live.txt: a number, or `fail`).
$fx = Join-Path $tmp 'fx'
git init -q -b main $fx
$wdir = Join-Path $fx 'scripts\ops'
New-Item -ItemType Directory -Force $wdir | Out-Null
$liveTxt = Join-Path $wdir 'live.txt'
[IO.File]::WriteAllText($liveTxt, '2')
@'
param([switch]$ListLive, [switch]$Json, [string]$Release = '')
if ($ListLive) {
  $v = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'live.txt') -Raw).Trim()
  if ($v -eq 'fail') { [Console]::Error.WriteLine('fixture: -ListLive failed'); exit 1 }
  '{"stem":"fx","source":"fixture","liveCount":' + $v + ',"members":[{"ws":"fx"}]}'
  exit 0
}
while (-not (Test-Path -LiteralPath $Release)) { Start-Sleep -Milliseconds 200 }
'@ | Set-Content -LiteralPath (Join-Path $wdir 'cloud-land-gate.ps1') -Encoding UTF8
git -C $fx add -A; git -C $fx -c user.email=t@t -c user.name=t commit -q -m init
$cfg = Join-Path $tmp 'cfg.json'
$c = [ordered]@{
  taskSlotsPerRepo = 3; taskSlotsMachine = 5; sharedCloneMode = 'off'; machineCap = 4; gateMachineCap = 16; quickBurst = 0; agingMin = 0
  minFreeCommitGB = 0; minFreeRamGB = 0; idleCpuSec = 999999; idleYieldMin = 999999; fairShare = @{ enabled = $false }
  landGateCloud = @{ fx = @{ wrapper = 'scripts/ops/cloud-land-gate.ps1'; extra = 1; cacheSec = 1; maxAgeMin = 15; timeoutSec = 60 } }
}
[IO.File]::WriteAllText($cfg, ($c | ConvertTo-Json -Compress -Depth 5))
$env:AGENTQ_CONFIG = $cfg
$qd = Join-Path $env:AGENTQ_HOME 'queues\verify_fx'
New-Item -ItemType Directory -Force $qd | Out-Null
[IO.File]::WriteAllText((Join-Path $qd 'capacity'), '1')
$jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
function Journal { if (-not (Test-Path -LiteralPath $jf)) { return @() }; @(Get-Content -LiteralPath $jf | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
function Tickets { @(Get-ChildItem -LiteralPath $qd -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { try { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
function Acquired([string]$p) { @(Journal | Where-Object { $_.event -eq 'acquired' -and "$($_.purpose)" -eq $p }).Count -ge 1 }
function Wait-Until([scriptblock]$cond, [int]$sec = 240) { $sw = [Diagnostics.Stopwatch]::StartNew(); while (-not (& $cond)) { if ($sw.Elapsed.TotalSeconds -ge $sec) { return $false }; Start-Sleep -Milliseconds 250 }; $true }
# A waiter has had its chance when its ticket's heartbeat moved twice: Wait-All touches it once per admission round.
function Wait-Polled([string]$p) {
  $script:wt = $null
  if (-not (Wait-Until { $script:wt = @(Tickets | Where-Object { $_.purpose -eq $p -and -not $_.held }) | Select-Object -First 1; [bool]$script:wt })) { return $false }
  $hb = Join-Path $qd ('{0:D8}-{1}.json.hb' -f [long]$script:wt.seq, $script:wt.id)
  $script:hbSeen = [Collections.Generic.HashSet[datetime]]::new()
  Wait-Until { try { [void]$script:hbSeen.Add([IO.File]::GetLastWriteTimeUtc($hb)) } catch { }; $script:hbSeen.Count -ge 3 }
}
# Most holders at once among $purposes, replaying the journal (file order).
function Get-MaxConcurrent([string[]]$purposes) {
  $n = 0; $max = 0
  foreach ($e in @(Journal | Where-Object { $_.event -in 'acquired', 'done', 'fail' -and "$($_.purpose)" -in $purposes })) { if ($e.event -eq 'acquired') { $n++ } else { $n-- }; if ($n -gt $max) { $max = $n } }
  $max
}
function Start-Gate([string]$purpose, [string]$rel, [switch]$Local) {
  $cmd = if ($Local) { @('pwsh', '-NoProfile', '-Command', "while (-not (Test-Path -LiteralPath '$rel')) { Start-Sleep -Milliseconds 200 }") } else { @('pwsh', '-NoProfile', '-File', 'scripts/ops/cloud-land-gate.ps1', '-Release', $rel) }
  # Start-Process quotes nothing: the multi-word purpose is quoted here; `run` re-joins the command after `--`.
  $a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'verify:fx', '-Purpose', "`"$purpose`"", '-Lane', 'gate', '-TimeoutMin', '8', '--') + $cmd
  Start-Process pwsh -ArgumentList $a -WorkingDirectory $fx -PassThru -WindowStyle Hidden
}
function Release([string]$n) { [IO.File]::WriteAllText((Join-Path $tmp "release-$n"), 'go') }
function Finish($procs) { $ok = $true; foreach ($p in @($procs)) { if (-not $p.WaitForExit(240000)) { try { $p.Kill($true) } catch { }; $ok = $false } }; $ok }

$procs = @{}
try {
  # ---- B1-B4: live 2 -> the cloud pool holds 3; the local pool holds 1 beside it
  foreach ($n in 'c1', 'c2', 'c3', 'c4') { $procs[$n] = Start-Gate "land gate $n" (Join-Path $tmp "release-$n") }
  $ok3 = Wait-Until { @('c1', 'c2', 'c3', 'c4' | Where-Object { Acquired "land gate $_" }).Count -ge 3 }
  Check 'B1 three cloud gates hold at once (live 2 + extra 1), though the sticky capacity is 1' $ok3 ("acquired: " + (@('c1', 'c2', 'c3', 'c4' | Where-Object { Acquired "land gate $_" }) -join ','))
  $c4 = @('c1', 'c2', 'c3', 'c4' | Where-Object { -not (Acquired "land gate $_") }) | Select-Object -First 1
  $okP4 = if ($c4) { Wait-Polled "land gate $c4" } else { $false }
  $procs['l1'] = Start-Gate 'land gate l1' (Join-Path $tmp 'release-l1') -Local
  $okL1 = Wait-Until { Acquired 'land gate l1' }
  Check 'B3 a LOCAL gate starts while the cloud pool is full (its own pool)' ($okL1 -and @(Journal | Where-Object { $_.event -in 'done', 'fail' -and "$($_.purpose)" -like 'land gate c*' }).Count -eq 0) "l1 acquired=$okL1"
  $procs['l2'] = Start-Gate 'land gate l2' (Join-Path $tmp 'release-l2') -Local
  $okP2 = Wait-Polled 'land gate l2'
  # B6 while the pools are busy: status reads the cache (never runs -ListLive)
  $st = (& pwsh -NoProfile -File $Aq status 2>&1 | ForEach-Object { "$_" }) -join "`n"
  Check 'B6 status prints the pools' ($st -match '== CLOUD GATES verify:fx: cloud pool cap 3 \(live 2 \+ 1, -ListLive \d+ s ago\); local pool cap 1') (($st -split "`n" | Where-Object { $_ -match 'CLOUD GATES|== LOAD' }) -join ' | ')
  $sj = (& pwsh -NoProfile -File $Aq status -Json 2>$null) -join "`n" | ConvertFrom-Json
  Check 'B6 ...and status -Json carries them' (@($sj.cloudGates).Count -eq 1 -and [int]$sj.cloudGates[0].cloudCap -eq 3 -and [int]$sj.cloudGates[0].localCap -eq 1 -and $sj.cloudGates[0].fresh) ($sj.cloudGates | ConvertTo-Json -Compress)
  Release 'l1'
  $okL2 = Wait-Until { Acquired 'land gate l2' }
  $first = @('c1', 'c2', 'c3', 'c4' | Where-Object { Acquired "land gate $_" }) | Select-Object -First 1
  Release $first
  $okC4 = Wait-Until { @('c1', 'c2', 'c3', 'c4' | Where-Object { Acquired "land gate $_" }).Count -eq 4 }
  foreach ($n in 'c1', 'c2', 'c3', 'c4', 'l2') { Release $n }
  $done1 = Finish @($procs['c1'], $procs['c2'], $procs['c3'], $procs['c4'], $procs['l1'], $procs['l2'])
  Check 'B1 fixture: the fourth cloud gate and the second local one each had two admission rounds while their pool was full' ($okP4 -and $okP2) "c4 polled=$okP4 l2 polled=$okP2"
  $mc = Get-MaxConcurrent @('land gate c1', 'land gate c2', 'land gate c3', 'land gate c4')
  Check 'B2 the cloud pool never held more than 3 (journal replay), and the fourth started once one ended' ($mc -eq 3 -and $okC4) "max=$mc fourth=$okC4"
  $ml = Get-MaxConcurrent @('land gate l1', 'land gate l2')
  Check 'B4 the local pool held one at a time: the second local gate waited for the first' ($ml -eq 1 -and $okL2) "max=$ml l2=$okL2"
  Check 'B4 every run ended 0' ($done1 -and (@($procs.Values | Where-Object { $_.ExitCode -ne 0 }).Count -eq 0)) ("exits: " + (@($procs.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value.ExitCode)" }) -join ','))
  $cl = @(Journal | Where-Object { $_.event -eq 'cloud-live' })
  Check 'B4 the live count is journaled when it is first read' ($cl.Count -ge 1 -and $cl[0].ok -and [int]$cl[0].liveCount -eq 2) ($cl | ConvertTo-Json -Compress)

  # ---- B5: a failed -ListLive gives the cloud pool the sticky capacity (fail closed)
  [IO.File]::WriteAllText($liveTxt, 'fail')
  Start-Sleep -Seconds 2   # past cacheSec (1): the next cloud waiter re-reads the count
  $procs2 = @{}
  $procs2['c5'] = Start-Gate 'land gate c5' (Join-Path $tmp 'release-c5')
  $okC5 = Wait-Until { Acquired 'land gate c5' }
  $procs2['c6'] = Start-Gate 'land gate c6' (Join-Path $tmp 'release-c6')
  $okP6 = Wait-Polled 'land gate c6'
  Release 'c5'
  $okC6 = Wait-Until { Acquired 'land gate c6' }
  Release 'c6'
  $done2 = Finish @($procs2.Values)
  $m5 = Get-MaxConcurrent @('land gate c5', 'land gate c6')
  $bad = @(Journal | Where-Object { $_.event -eq 'cloud-live' -and -not $_.ok })
  Check 'B5 with -ListLive failing the cloud pool holds the sticky 1 (journal replay)' ($okC5 -and $okP6 -and $okC6 -and $m5 -eq 1) "c5=$okC5 c6polled=$okP6 c6=$okC6 max=$m5"
  Check 'B5 ...and the failure is journaled once' ($bad.Count -eq 1 -and "$($bad[0].reason)" -match 'falls back') ($bad | ConvertTo-Json -Compress)
  Check 'B5 every run ended 0' ($done2 -and (@($procs2.Values | Where-Object { $_.ExitCode -ne 0 }).Count -eq 0))
} finally {
  foreach ($p in @($procs.Values) + @(if ($procs2) { $procs2.Values })) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch { } }
  Remove-Item Env:AGENTQ_SESSION, Env:AGENTQ_CONFIG -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fail) { Write-Host "FAILED $fail" -ForegroundColor Red; exit 1 }
Write-Host 'PASS verify cloud pool'
