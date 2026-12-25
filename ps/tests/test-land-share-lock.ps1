# B4 (2026-12-24): a land must never hold the cap-1 `land:<repo>` lock while it waits for something it cannot
# get. Measured: ffad2294 took land:codai at 07:22:34Z, then waited INSIDE the lock for the `land` worktree
# because New-Lease charged that slot to its session's fair share - status showed it STALE(16.9m) (no ticket
# heartbeat at capacity 1) and every land of the repo waited the whole 30 min until it exited 3. The fixes:
#   1  the land role is exempt from the per-session share (a land is machinery; the pre-ticket probe stays the
#      one admission point);
#   2  the lock is not GRANTED while another live land process still holds the `land` slot (it waits in the
#      queue, holding nothing), and a DEAD land owner's slot is reclaimed at once (backed up), not after 3 min;
#   3  after the grant the slot wait is bounded (default 2 min, then the lock is given back naming the holder),
#      and the ticket heartbeats from the grant at every capacity;
#   4  the in-lock gate ranks `high` in verify:<repo> and is linked to the land ticket (one hop only);
#   5  the memory sample behind the machine task cap lives memInfoTtlSec (15 s), not the life of the process.
# Isolated in %TEMP%: bare origin, a clone, helper processes that stand in for another live land process.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [string]$FakeGate = (Join-Path $PSScriptRoot 'fake-gate.ps1')
)
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlsl-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'
$env:AGENTQ_RUN_BUILD = $FakeGate
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_ENV_LOG = Join-Path $tmp 'gate-env.log'
foreach ($v in 'FAKE_GATE_HOLD', 'AGENTQ_LAND_NO_PREGATE', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS', 'AGENTQ_GATE_FOR', 'AGENTQ_GATE_CLASS', 'AGENTQ_HELD', 'COPILOT_AGENT_SESSION_ID', 'COPILOT_SESSION_ID', 'AGENTQ_CHAT_ID', 'AGENTQ_OWNER_PID') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
$procs = [System.Collections.Generic.List[object]]::new()
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function JLines { $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'; if (Test-Path $jf) { @(Get-Content $jf).Count } else { 0 } }
function JSince([int]$from, [string]$event) { $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'; if (-not (Test-Path $jf)) { return @() }; @(Get-Content $jf | Select-Object -Skip $from | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and (-not $event -or $_.event -eq $event) }) }
function DevHas([string]$f) { git -C $repo fetch -q origin 2>$null; [bool]("$(git -C $repo ls-tree --name-only origin/dev $f 2>$null)".Trim()) }
function DevTip { git -C $repo fetch -q origin 2>$null; "$(git -C $repo rev-parse origin/dev)".Trim() }
function SetCfg([string]$extra = '') { "{`"taskSlotsPerRepo`":4,`"taskSlotsMachine`":6,`"scratchSlotsMax`":3,`"minFreeCommitGB`":0,`"landPregateScratchWaitMin`":0$extra}" | Set-Content $cfg }
function Topic([string]$name, [string]$file) {
  git -C $src fetch -q origin 2>$null
  git -C $src checkout -q -B $name origin/dev
  [IO.File]::WriteAllText((Join-Path $src $file), "$name`n"); git -C $src add $file; git -C $src commit -qm "topic $name"
  git -C $src push -q -f origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
# Another live process: alive, and (when $hbFile is given) beating that heartbeat file every 2 s - exactly what
# a land process does for its `land` lease.
function Start-Helper([string]$hbFile = '') {
  $body = if ($hbFile) { "while (`$true) { try { [IO.File]::SetLastWriteTimeUtc('$hbFile', [DateTime]::UtcNow) } catch {}; Start-Sleep -Seconds 2 }" } else { 'Start-Sleep -Seconds 1800' }
  $p = Start-Process pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $body) -PassThru -WindowStyle Hidden
  $script:procs.Add($p)
  Start-Sleep -Milliseconds 500
  $p
}
function Stop-Helper($p) { if ($p) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; try { $p.WaitForExit(5000) | Out-Null } catch {} } }
# The repo's `land` slot leased by ANOTHER session, then re-owned by helper $p (a live land process stand-in).
function Plant-LandLease($p, [switch]$WithWork) {
  $prev = $env:AGENTQ_SESSION; $env:AGENTQ_SESSION = 'holder-land'
  try { $null = AQ lease -Slot land -Purpose 'planted land holder' -Json } finally { $env:AGENTQ_SESSION = $prev }
  $lf = Join-Path $env:AGENTQ_HOME 'leases\repo\land.json'
  if (-not (Test-Path $lf)) { throw "the fixture could not lease the land slot: $lf" }
  $l = Get-Content $lf -Raw | ConvertFrom-Json
  $l.pid = $p.Id; $l.procStart = $p.StartTime.ToUniversalTime().ToString('o')
  [IO.File]::WriteAllText($lf, ($l | ConvertTo-Json -Compress))
  [IO.File]::WriteAllText("$lf.hb", '')
  if ($WithWork) { git -C (Join-Path $env:CODAI_WT_ROOT 'repo\land') commit -q --allow-empty -m 'unpushed work in the land slot' 2>$null }
  $lf
}
function Clear-Land { $lf = Join-Path $env:AGENTQ_HOME 'leases\repo\land.json'; Remove-Item -LiteralPath $lf, "$lf.hb" -Force -ErrorAction SilentlyContinue }
# A land started as its OWN process (killable by pid - no orphaned grandchild), stdout+stderr to a file.
function Start-Land([string]$session, [string[]]$landArgs) {
  $log = Join-Path $tmp ("land-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  $prev = $env:AGENTQ_SESSION; $env:AGENTQ_SESSION = $session
  # Start-Process joins -ArgumentList with spaces and does NOT quote: an argument with a space must carry its own quotes.
  $q = @($landArgs | ForEach-Object { if ("$_" -match '\s') { '"' + $_ + '"' } else { "$_" } })
  try { $p = Start-Process pwsh -ArgumentList (@('-NoProfile', '-NonInteractive', '-File', "`"$Aq`"", 'land') + $q) -WorkingDirectory $repo -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -WindowStyle Hidden } finally { $env:AGENTQ_SESSION = $prev }
  $script:procs.Add($p)
  [pscustomobject]@{ p = $p; log = $log }
}
function Land-Out($l) { ((@(Get-Content $l.log -ErrorAction SilentlyContinue) + @(Get-Content "$($l.log).err" -ErrorAction SilentlyContinue)) -join "`n") }
function LandTicketFile { @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'queues\land_repo') -Filter '*.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1) }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
[IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "a`n"); git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$cfg = Join-Path $tmp 'cfg.json'; $env:AGENTQ_CONFIG = $cfg
$src = Join-Path $tmp 'src'
git clone -q $bare $src 2>$null; git -C $src config core.autocrlf false
Push-Location $repo
try {
  # ---- 1. a land of a session that is OVER its share lands: the land slot is not charged to the share ------
  SetCfg ',"fairShare":{"slotsPerSession":1},"landSlotWaitMin":1'
  $env:AGENTQ_SESSION = 'other-sess'; $null = AQ lease -Purpose 'a competing session holds a slot'
  $env:AGENTQ_SESSION = 'share-S'; $null = AQ lease -Purpose 'S holds its one share slot'
  Topic 's1' 's1.txt'
  $j0 = JLines
  $o = AQ land -Branch s1 -Onto dev -Gate none -Purpose 'over-share land'
  Check '1 a session at its share still lands (exit 0) - the land slot is exempt from the share' ($code -eq 0 -and (DevHas 's1.txt')) "exit=$code :: $o"
  Check '1 ... with no share wait and no share refusal for the land slot' ($o -notmatch 'at its slot share' -and -not @(JSince $j0 'slot-fair-share' | Where-Object { "$($_.resource)" -eq 'slot:repo:land' }).Count -and -not @(JSince $j0 'lease-timeout').Count) $o
  $env:AGENTQ_SESSION = 'other-sess'; $null = AQ unlease -Repo (Join-Path $env:CODAI_WT_ROOT 'repo\task-1') -Reason 'case 1 done'
  $env:AGENTQ_SESSION = 'share-S'; $null = AQ unlease -Repo (Join-Path $env:CODAI_WT_ROOT 'repo\task-2') -Reason 'case 1 done'

  # ---- 2a. the lock is NOT granted while another live land process holds the land slot ------------------------
  SetCfg ',"landWaitMin":1,"landRequeueMax":0,"landSlotWaitMin":1'
  $lfPath = Join-Path $env:AGENTQ_HOME 'leases\repo\land.json'
  $h = Start-Helper "$lfPath.hb"
  $null = Plant-LandLease $h -WithWork
  Topic 's2' 's2.txt'
  $t0 = DevTip
  $j0 = JLines
  $o = AQ land -Branch s2 -Onto dev -Gate none -Purpose 'land while the land slot is held by a live land'
  $acq = @(JSince $j0 'acquired' | Where-Object { "$($_.resource)" -eq 'land:repo' })
  $sw = @(JSince $j0 'land-slot-wait')
  Check '2a the lock is never granted while a live land process holds the slot (no acquired land:repo)' ($acq.Count -eq 0) "acquired=$($acq.Count) exit=$code :: $o"
  Check '2a ... the waiter journals land-slot-wait naming the slot holder pid' ($sw.Count -ge 1 -and [int]$sw[0].holderPid -eq $h.Id) (($sw | ConvertTo-Json -Compress) + " helper=$($h.Id)")
  Check '2a ... it gives up on its OWN queue bound (exit 3), nothing pushed' ($code -eq 3 -and (DevTip) -eq $t0) "exit=$code :: $o"

  # ---- 2b. the land process dies: its slot (with work in it) is reclaimed AT ONCE, backed up, and the land lands
  Stop-Helper $h
  $j0 = JLines
  $o = AQ land -Branch s2 -Onto dev -Gate none -Purpose 'land after the land holder died'
  $exp = @(JSince $j0 'lease-expire' | Where-Object { "$($_.resource)" -eq 'slot:repo:land' })
  Check '2b a dead land owner''s slot is reclaimed at once and the land lands (exit 0)' ($code -eq 0 -and (DevHas 's2.txt')) "exit=$code :: $o"
  Check '2b ... the reclaim backed the slot up first (lease-expire with a backup ref)' ($exp.Count -ge 1 -and "$($exp[0].ref)" -like 'refs/backup/*') ($exp | ConvertTo-Json -Compress)
  Check '2b ... without waiting for the slot (no lease-timeout)' (-not @(JSince $j0 'lease-timeout').Count) ''
  Clear-Land

  # ---- 3. after the grant (admission off = the race the gate cannot see): the slot wait is BOUNDED (default)
  #         and the ticket heartbeats through it, then the lock is given back naming the holder --------------------
  SetCfg ',"landSlotAdmission":false'
  $h3 = Start-Helper "$lfPath.hb"
  $null = Plant-LandLease $h3
  Topic 's3' 's3.txt'
  $j0 = JLines
  $L3 = Start-Land 'share-S' @('-Branch', 's3', '-Onto', 'dev', '-Gate', 'none', '-Purpose', 'land that must wait for the slot')
  $acq3 = $null
  foreach ($n in 1..120) { Start-Sleep -Milliseconds 500; $acq3 = @(JSince $j0 'acquired' | Where-Object { "$($_.resource)" -eq 'land:repo' }) | Select-Object -First 1; if ($acq3) { break } }
  Check '3 fixture: the land took the lock (admission off)' ([bool]$acq3)
  $tf = LandTicketFile
  $hb1 = if ($tf.Count) { [IO.File]::GetLastWriteTimeUtc("$($tf[0].FullName).hb") } else { [datetime]::MinValue }
  Start-Sleep -Seconds 50
  $hb2 = if ($tf.Count -and (Test-Path "$($tf[0].FullName).hb")) { [IO.File]::GetLastWriteTimeUtc("$($tf[0].FullName).hb") } else { [datetime]::MinValue }
  Check '3 the ticket heartbeats while the land waits for the slot inside the lock (capacity 1)' ($tf.Count -and $hb2 -gt $hb1) "hb1=$($hb1.ToString('o')) hb2=$($hb2.ToString('o'))"
  $done3 = $L3.p.WaitForExit(200000)
  if (-not $done3) { Stop-Process -Id $L3.p.Id -Force -ErrorAction SilentlyContinue }
  $o3 = Land-Out $L3
  $lt = @(JSince $j0 'lease-timeout' | Where-Object { "$($_.resource)" -eq 'slot:repo:land' })
  Check '3 the slot wait is bounded: the lock is given back within the default bound (exit 3)' ($done3 -and $L3.p.ExitCode -eq 3) "done=$done3 exit=$(if ($done3) { $L3.p.ExitCode }) :: $o3"
  Check '3 ... the bound the land used is <= 2 min (journal lease-timeout waitedMin)' ($lt.Count -ge 1 -and [double]$lt[0].waitedMin -le 2) ($lt | ConvertTo-Json -Compress)
  Check '3 ... the message names the slot holder, and the lock is free again' ($o3 -match 'holder-land' -and -not @(LandTicketFile).Count) $o3
  Stop-Helper $h3; Clear-Land

  # ---- 4. the in-lock gate: verify:<repo> ticket ranks `high` and is linked to the land ticket; ONE hop only ---
  SetCfg ''
  $env:AGENTQ_LAND_NO_PREGATE = '1'
  $env:FAKE_GATE_HOLD = Join-Path $tmp 'hold'; New-Item -ItemType File -Force $env:FAKE_GATE_HOLD | Out-Null
  Topic 'blocker-g' 'g.txt'
  $L4 = Start-Land 'share-S' @('-Branch', 'blocker-g', '-Onto', 'dev', '-Gate', 'gate', '-Purpose', 'land with a held gate')
  $vt = $null; $lt4 = $null
  foreach ($n in 1..180) {
    Start-Sleep -Milliseconds 500
    if ((Test-Path $env:FAKE_GATE_LOG) -and @(Get-Content $env:FAKE_GATE_LOG | Where-Object { $_ -match '^land gate blocker-g' }).Count) {
      $vt = @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'queues\verify_repo') -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json }) | Select-Object -First 1
      $lt4 = @(LandTicketFile | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json }) | Select-Object -First 1
      break
    }
  }
  Check '4 fixture: the in-lock gate is running, holding verify:repo' ([bool]$vt -and [bool]$lt4)
  Check '4 the in-lock gate''s verify ticket ranks high (it runs INSIDE the cap-1 land lock)' ($vt -and "$($vt.pclass)" -eq 'high') ($vt | ConvertTo-Json -Compress)
  Check '4 ... and names the land ticket it gates for (gateFor)' ($vt -and $lt4 -and "$($vt.PSObject.Properties['gateFor'].Value)" -eq "$($lt4.id)") "verify=$($vt | ConvertTo-Json -Compress) land=$($lt4.id)"
  Remove-Item -LiteralPath $env:FAKE_GATE_HOLD -Force -ErrorAction SilentlyContinue
  $done4 = $L4.p.WaitForExit(180000)
  if (-not $done4) { Stop-Process -Id $L4.p.Id -Force -ErrorAction SilentlyContinue }
  Check '4 ... the land then lands (exit 0)' ($done4 -and $L4.p.ExitCode -eq 0 -and (DevHas 'g.txt')) (Land-Out $L4)
  $envl = @(Get-Content $env:FAKE_GATE_ENV_LOG -ErrorAction SilentlyContinue | Where-Object { $_ -match '^land gate blocker-g' })
  Check '4 ... the gate COMMAND did not inherit the link or the class (one hop)' ($envl.Count -ge 1 -and $envl[0] -eq 'land gate blocker-g||') ($envl -join ' / ')
  Remove-Item Env:\AGENTQ_LAND_NO_PREGATE, Env:\FAKE_GATE_HOLD -ErrorAction SilentlyContinue

  # ---- 5. the memory sample behind the machine task cap expires (memInfoTtlSec), it is not frozen for the life
  #         of the process: a land that waited 30 min enforced a cap of 15 while `status` measured 48 ----------
  $tok = $null; $err = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($Aq, [ref]$tok, [ref]$err)
  $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-MemInfo' }, $true)
  Check '5 fixture: Get-MemInfo found in agentq.ps1' ([bool]$fn)
  if ($fn) {
    $res5 = & {
      $script:MemInfoCache = $null; $script:MemInfoAt = $null; $script:MemInfoTtl = $null
      $script:fakeNow = [datetime]::new(2026, 12, 24, 8, 0, 0, [DateTimeKind]::Utc); $script:cim = 0
      function Now { $script:fakeNow }
      function Get-Config { @{ memInfoTtlSec = 15 } }
      function Get-CimInstance { $script:cim++; [pscustomobject]@{ FreePhysicalMemory = $script:cim; FreeVirtualMemory = $script:cim } }
      . ([scriptblock]::Create($fn.Extent.Text))
      $a = (Get-MemInfo).FreeVirtualMemory
      $script:fakeNow = $script:fakeNow.AddSeconds(5); $b = (Get-MemInfo).FreeVirtualMemory
      $script:fakeNow = $script:fakeNow.AddSeconds(20); $c = (Get-MemInfo).FreeVirtualMemory
      [pscustomobject]@{ a = $a; b = $b; c = $c }
    }
    Check '5 within the TTL the sample is reused' ($res5.a -eq 1 -and $res5.b -eq 1) ($res5 | ConvertTo-Json -Compress)
    Check '5 after the TTL it is measured again (a waiting process sees the machine as it is now)' ($res5.c -eq 2) ($res5 | ConvertTo-Json -Compress)
  }
} finally {
  Pop-Location
  foreach ($p in $procs) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RUN_BUILD', 'FAKE_GATE_LOG', 'FAKE_GATE_ENV_LOG', 'FAKE_GATE_HOLD', 'AGENTQ_LAND_NO_PREGATE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 500
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
