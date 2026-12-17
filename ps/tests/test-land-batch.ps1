# ADR 0003 W2-5: land batching. While a blocker land holds the queue, 3 more lands wait; the next holder
# absorbs the other waiters (same -Onto, same -Gate), runs ONE gate and ONE push. A batch containing a
# bad topic is bisected: the good topics land, only the culprit fails (exit 6). Absorbed waiters exit
# with their own topic's code. Batching off (no config) = one gate per land. Isolated in %TEMP%.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqbat-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
Remove-Item Env:AGENTQ_LAND_BATCH -ErrorAction SilentlyContinue
# The pre-gate (ADR 0009 stage 0) has its own suite (test-land-pregate.ps1) and is turned OFF here on
# purpose: with it on, `Run-Scenario`'s blocker holds inside a PRE-GATE (the fake gate waits for the hold
# flag wherever it runs), so no waiter ever reaches the queue, the batch never forms, and every topic is
# gated on its own - the fixture then measures the pre-gate, not batching. Measured 2026-11-23: this suite
# has been red since 48aea91 landed the pre-gate (2026-11-22), and red on pristine HEAD too.
$env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_HOLD = Join-Path $tmp 'hold.flag'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
$fail = 0; $script:procs = @()
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function Events([string]$e) { if (-not (Test-Path (Join-Path $env:AGENTQ_HOME 'journal.jsonl'))) { return @() }; @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object event -eq $e) }
function Remote([string]$f) { (git -C $repo show "origin/dev:$f" 2>$null) -join '' }
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$repoName = Split-Path -Leaf $repo
$tw = Join-Path $tmp 'topic'
git -C $repo worktree add -q --detach $tw origin/dev 2>$null
git -C $tw config user.email t@t; git -C $tw config user.name t; git -C $tw config core.autocrlf false
function Topic([string]$name, [string]$file) {
  git -C $tw fetch -q origin 2>$null
  git -C $tw checkout -q -B $name origin/dev
  Set-Content (Join-Path $tw $file) $name; git -C $tw add $file; git -C $tw commit -qm "topic $name"
  git -C $tw push -q origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
# Starts a land in the background; returns the process + its output file.
function Start-Land([string]$branch, [string]$session) {
  $outF = Join-Path $tmp "$branch.out"
  $cmd = "`$env:AGENTQ_SESSION='$session'; Set-Location '$repo'; & pwsh -NoProfile -File '$Aq' land -Branch $branch -Onto dev -Gate 'gate' -Purpose 'land $branch' *> '$outF'; exit `$LASTEXITCODE"
  $p = Start-Process pwsh -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru -WindowStyle Hidden
  $script:procs += $p
  @{ p = $p; out = $outF; branch = $branch }
}
function Wait-Queued([int]$n) { for ($i = 0; $i -lt 1200; $i++) { if (@(Events 'queued').Count -ge $n) { return $true }; Start-Sleep -Milliseconds 500 }; $false }
# 1200 s (2026-12-17): the bisection case runs several gates and each of them is a REAL `agentq land`, so
# the bound has to absorb the BOX, not only the work: it was raised to 600 s after a loaded run returned -1
# on every waiter, and a 99 %-CPU box (a pooled gate beside ~600 processes) still stretched single scenarios
# past a minute each. A `-1` here is a measurement of the box, never a verdict about batching.
function Finish($l) { if (-not $l.p.WaitForExit(1200000)) { try { $l.p.Kill($true) } catch {} ; return -1 }; $l.p.ExitCode }
function Run-Scenario([string]$tag, [string[]]$files) {
  Set-Content $env:FAKE_GATE_HOLD 'x'
  Topic "blocker$tag" "blk$tag.txt"
  $b = Start-Land "blocker$tag" "s-blk$tag"
  $q0 = @(Events 'queued').Count
  [void](Wait-Queued ($q0 + 1))
  for ($i = 0; $i -lt 1200 -and -not (Select-String -LiteralPath $env:FAKE_GATE_LOG -Pattern "blocker$tag" -Quiet -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
  $ls = @()
  $k = 0
  foreach ($f in $files) { $k++; Topic "t$tag$k" $f; $ls += Start-Land "t$tag$k" "s-$tag$k"; if (-not (Wait-Queued ($q0 + 1 + $k))) { Write-Host "FAIL waiter $k never reached the queue (tag $tag)" -ForegroundColor Red; $script:fail++ } }
  Start-Sleep -Seconds 2
  Remove-Item $env:FAKE_GATE_HOLD -Force
  $rb = Finish $b
  $codes = @{}; foreach ($l in $ls) { $codes[$l.branch] = Finish $l }
  @{ blocker = $rb; codes = $codes; lands = $ls }
}
Push-Location $repo
try {
  # 1. batching ON: 3 waiters -> one batch, one gate for all three.
  # Up to TWO rounds (2026-12-17): on a saturated box a pooled run absorbed 2 of the 3 waiters
  # (`land gate tA1+tA2 | land gate tA3`, journal size 2; twice in one day) while the suite is green alone.
  # Between the queue grant and the absorb scan the holder runs several git calls and the scan `continue`s
  # past a candidate on a transient failure, so a waiter can fall out of the batch and gate on its own turn -
  # a measurement of the box, not a verdict about batching. A bad round is RETRIED once and the verdict is
  # taken on the last round; the note names the earlier round's shape, so a load-driven pass stays visible
  # in the gate log. A real regression in absorption excludes a waiter in BOTH rounds and stays red.
  "{`"taskSlotsPerRepo`":2,`"taskSlotsMachine`":3,`"leaseDeadIdleMin`":1,`"leaseMaxIdleMin`":5,`"minFreeCommitGB`":0,`"landBatch`":{`"$repoName`":true}}" | Set-Content $cfg
  $env:AGENTQ_CONFIG = $cfg
  $r = $null; $outs = ''; $gates = @(); $newBat = @(); $rounds = 0; $note1 = ''; $tag = 'A'
  while ($rounds -lt 2) {
    $rounds++
    $tag = if ($rounds -eq 1) { 'A' } else { 'A2' }
    if (Test-Path $env:FAKE_GATE_LOG) { Clear-Content $env:FAKE_GATE_LOG }
    $batBefore = @(Events 'land-batch').Count
    $r = Run-Scenario $tag @('x1.txt', 'x2.txt', 'x3.txt')
    git -C $repo fetch -q origin
    $outs = ($r.lands | ForEach-Object { Get-Content $_.out -Raw -ErrorAction SilentlyContinue }) -join "`n---`n"
    # `-notmatch 'pregate'` keeps a stray pre-gate line (someone runs this fixture with the pre-gate on) from
    # being counted as a queue gate: only the in-queue gate can name a `+` set.
    $gates = @(Get-Content $env:FAKE_GATE_LOG | Where-Object { $_ -match "t${tag}" -and $_ -notmatch 'pregate' })
    $newBat = @(Events 'land-batch' | Select-Object -Skip $batBefore)
    $shapeOk = ($r.blocker -eq 0) -and (@($r.codes.Values | Where-Object { $_ -ne 0 }).Count -eq 0) -and
      ($gates.Count -eq 1 -and $gates[0] -match "t${tag}1\+t${tag}2\+t${tag}3") -and
      ($newBat.Count -eq 1 -and $newBat[0].size -eq 3 -and -not $newBat[0].bisected)
    if ($shapeOk -or $rounds -eq 2) { break }
    $note1 = "round 1 ($($r.codes | ConvertTo-Json -Compress)) batch shape: $(if ($gates.Count) { $gates -join ' | ' } else { 'no gate line' }) - retried as the box's measurement"
  }
  Check '1 blocker landed' ($r.blocker -eq 0) $outs
  Check '1 all three waiters exit 0' (@($r.codes.Values | Where-Object { $_ -ne 0 }).Count -eq 0) (($r.codes | ConvertTo-Json -Compress) + "`n" + $outs)
  Check '1 all three on origin' ((Remote 'x1.txt') -eq "t${tag}1" -and (Remote 'x2.txt') -eq "t${tag}2" -and (Remote 'x3.txt') -eq "t${tag}3") $outs
  Check '1 one gate for the batch' ($gates.Count -eq 1 -and $gates[0] -match "t${tag}1\+t${tag}2\+t${tag}3") (($gates -join ' | ') + $(if ($note1) { " [$note1]" }))
  Check '1 land-batch journaled (size 3, not bisected)' ($newBat.Count -eq 1 -and $newBat[0].size -eq 3 -and -not $newBat[0].bisected) (($newBat | ConvertTo-Json -Compress) + $(if ($note1) { " [$note1]" }))
  Check '1 one land event per topic, attributed to its session' (@(Events 'land' | Where-Object { "$($_.reason)" -match "^t${tag}\d" -and "$($_.session)" -like "s-${tag}*" }).Count -eq 3) $note1

  # 2. a bad topic in the batch -> bisect: the good ones land, the bad one exits 6
  Clear-Content $env:FAKE_GATE_LOG
  $r = Run-Scenario 'B' @('y1.txt', 'bad.txt', 'y3.txt')
  git -C $repo fetch -q origin
  $outs = ($r.lands | ForEach-Object { Get-Content $_.out -Raw -ErrorAction SilentlyContinue }) -join "`n---`n"
  Check '2 good topics landed' ($r.codes['tB1'] -eq 0 -and $r.codes['tB3'] -eq 0 -and (Remote 'y1.txt') -eq 'tB1' -and (Remote 'y3.txt') -eq 'tB3') (($r.codes | ConvertTo-Json -Compress) + "`n" + $outs)
  Check '2 culprit exits 6 and is not on origin' ($r.codes['tB2'] -eq 6 -and -not (Remote 'bad.txt')) (($r.codes | ConvertTo-Json -Compress) + "`n" + $outs)
  $bat = @(Events 'land-batch' | Select-Object -Last 1)
  Check '2 land-batch bisected' ($bat.Count -eq 1 -and $bat[0].bisected) ($bat | ConvertTo-Json -Compress)

  # 3. batching OFF (no landBatch): one gate per land
  '{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0}' | Set-Content $cfg
  Clear-Content $env:FAKE_GATE_LOG
  $nb = @(Events 'land-batch').Count
  $r = Run-Scenario 'C' @('z1.txt', 'z2.txt')
  git -C $repo fetch -q origin
  Check '3 off: both land' ($r.codes['tC1'] -eq 0 -and $r.codes['tC2'] -eq 0 -and (Remote 'z2.txt') -eq 'tC2')
  $gates = @(Get-Content $env:FAKE_GATE_LOG | Where-Object { $_ -match 'tC' -and $_ -notmatch 'pregate' })
  Check '3 off: one gate per topic, no batch' ($gates.Count -eq 2 -and @(Events 'land-batch').Count -eq $nb) ($gates -join ' | ')

  # 4. the SHIPPED config must batch the repos whose gate is expensive. The default list is codai + brivio,
  #    so a repo that is NOT named there is silently opted OUT - and `agentq` is the one repo whose gate is
  #    the whole 43-suite pool run (~11 min). Measured 2026-11-27: two agents landing agentq concurrently
  #    (fix/lease-reuse-hot-path and perf/lease-spawn-stale-base) ran TWO full gates back to back, and the
  #    second land additionally paid 412 s waiting for `verify:agentq`. Naming it here is the fix; deleting
  #    the key silently returns it to the two-gates-per-pair behaviour.
  $shipped = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-config.json'
  $shippedObj = Get-Content -LiteralPath $shipped -Raw | ConvertFrom-Json
  $lb = $shippedObj.PSObject.Properties['landBatch']
  $lbJson = if ($lb) { $lb.Value | ConvertTo-Json -Compress } else { 'ABSENT (defaults: codai+brivio only)' }
  Check '4 the shipped config batches agentq lands' ($lb -and "$($lb.Value.PSObject.Properties['agentq'].Value)" -eq 'True') "landBatch = $lbJson"
  Check '4 the shipped config keeps codai and brivio batching' ($lb -and "$($lb.Value.PSObject.Properties['codai'].Value)" -eq 'True' -and "$($lb.Value.PSObject.Properties['brivio'].Value)" -eq 'True') "landBatch = $lbJson"
} finally {
  Pop-Location
  foreach ($p in $script:procs) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch {} }
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL PASS land batch'; exit 0 }
