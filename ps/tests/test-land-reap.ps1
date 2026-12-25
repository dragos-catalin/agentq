# Land queue resilience (2026-11-23): two wedges that both stalled the cap-1 land lock.
#   A) land-autoreap - a HOLDER whose gate is GREEN but which never landed, with a STALE heartbeat while its
#      pid is still ALIVE, used to hold land:<repo> forever (measured 85.9 min on one topic, released only by
#      a MANUAL `agentq break -Id`). A land WAITER must reap it from the waiting side and take the lock.
#   B) land-requeue - a waiter that hit its landWaitMin window used to LEAVE the queue (exit 3), so with a
#      deep queue the attempts "evaporated" (10 x "timed out after 60 min" in 90 min). It must go back to the
#      HEAD of the queue (seq 0, original prio/bump kept), bounded by landRequeueMax, and only then give up.
#   C) negative - a STALE holder whose gate is NOT green must never be touched (that may be a long gate).
# The holders here are SYNTHETIC tickets written straight into the queue (pid = this test process, so they
# look alive); no child land is needed for the holder. Isolated in %TEMP%; ~3.5 min.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlr-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
$env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function JEvents([string]$ev) {
  $f = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
  if (-not (Test-Path $f)) { return @() }
  @(Get-Content -LiteralPath $f | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $ev })
}
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'a.txt') 'a'; git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$cfg = Join-Path $tmp 'cfg.json'
$env:AGENTQ_CONFIG = $cfg
function Set-Cfg([int]$requeueMax, [double]$futileMin = 25, [int]$stallStreak = 2, [double]$stallMin = 30) {
  '{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"minFreeCommitGB":0,"landBatchMax":1,"landWaitMin":1,"landRequeueMax":' + $requeueMax + ',"landFutileMin":' + $futileMin + ',"landStallStreak":' + $stallStreak + ',"landStallMin":' + $stallMin + '}' | Set-Content $cfg
}
# Synthetic journal events: the futile branch counts them under the holder's ticket, so a case can stand
# in for "this holder's gate/push kept failing" without running a real failing gate.
# B4c (2026-12-24): a real land now stamps its failure rows with its own ticket id (`ticket`), and the futile
# branch counts ONLY those - another holder's failure on the same resource is not this holder looping. The
# fixture therefore carries the planted holder's id, exactly as the holder's own process would.
function JWrite([string]$event, [string]$ticket = '') {
  $o = [ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); event = $event; resource = 'land:repo'; repo = 'repo'; branch = 'dev'; exit = 7; reason = "fixture $event" }
  if ($ticket) { $o.ticket = $ticket }
  Add-Content -LiteralPath (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Value ($o | ConvertTo-Json -Compress)
}
function Clear-Journal { Remove-Item -LiteralPath (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Force -ErrorAction SilentlyContinue }
$tw = Join-Path $tmp 'topic'
git -C $repo worktree add -q --detach $tw origin/dev 2>$null
git -C $tw config user.email t@t; git -C $tw config user.name t; git -C $tw config core.autocrlf false
function Topic([string]$name, [string]$file) {
  git -C $tw checkout -q -B $name origin/dev
  Set-Content (Join-Path $tw $file) $name; git -C $tw add $file; git -C $tw commit -qm "topic $name"
  git -C $tw push -q origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
$qdir = Join-Path $env:AGENTQ_HOME 'queues\land_repo'
function Clean-Queue { if (Test-Path $qdir) { Get-ChildItem $qdir -File -Filter '*.json*' -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } } }
# A holder ticket that looks ALIVE (pid = this test process) but is not managed by any agentq run.
function PlantHolder([string]$id, [string]$session, [switch]$Stale, [switch]$Green, [double]$CreatedMinAgo = 0, [System.Diagnostics.Process]$Holder = $null) {
  New-Item -ItemType Directory -Force $qdir | Out-Null
  [IO.File]::WriteAllText((Join-Path $qdir 'capacity'), '1')
  [IO.File]::WriteAllText((Join-Path $qdir 'seq'), '5')   # -> the waiter's own ticket gets seq 6, ranked AFTER the holder
  # The holder's process: this test process (alive, managed by no agentq run), or the one a case passes in.
  $me = if ($Holder) { $Holder } else { Get-Process -Id $PID }
  $t = [ordered]@{
    id = $id; seq = 1; resource = 'land:repo'; pid = $me.Id; procStart = $me.StartTime.ToUniversalTime().ToString('o')
    session = $session; purpose = "holder $id"; cmd = 'land'; repo = 'repo'; host = [Environment]::MachineName
    created = (Get-Date).ToUniversalTime().AddMinutes(-$CreatedMinAgo).ToString('o'); v = 3; lane = 'gate'; prio = 0; bump = 0
    held = $true; ready = $true; claims = @(); leaseCreated = ''
  }
  $file = Join-Path $qdir ("{0:D8}-{1}.json" -f 1, $id)
  [IO.File]::WriteAllText($file, ($t | ConvertTo-Json -Compress))
  $hb = "$file.hb"; [IO.File]::WriteAllText($hb, '')
  if ($Stale) { [IO.File]::SetLastWriteTimeUtc($hb, [DateTime]::UtcNow.AddMinutes(-20)) }
  if ($Green) {
    $gdir = Join-Path $env:AGENTQ_HOME 'green'; New-Item -ItemType Directory -Force $gdir | Out-Null
    $g = @{}
    $g[('beef' * 10) + '|' + ('0' * 12)] = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('o'); sec = 7; where = 'land'; by = $session; gate = 'gate' }
    [IO.File]::WriteAllText((Join-Path $gdir 'repo.json'), ($g | ConvertTo-Json -Depth 4))
  }
  $file
}
function RunLand([string]$session, [string]$branch) {
  $env:AGENTQ_SESSION = $session
  Push-Location $repo
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $o = @(& pwsh -NoProfile -File $Aq land -Branch $branch -Onto dev -Gate 'gate' -Purpose "land $branch" 2>&1 | ForEach-Object { "$_" }) -join "`n"
  $code = $LASTEXITCODE; $sw.Stop()
  Pop-Location
  @{ code = $code; out = $o; sec = $sw.Elapsed.TotalSeconds }
}
# `@(...) -match 'x'` returns the MATCHING ELEMENTS (an array), and Check's [bool] parameter refuses an
# array: the assertion has to be a real boolean.
function DevHas([string]$pattern) { [bool]@(git --git-dir=$bare log --format=%s dev | Where-Object { "$_" -match $pattern }).Count }
try {
  Topic 'w1' 'w1.txt'; Topic 'w2' 'w2.txt'; Topic 'w3' 'w3.txt'
  Topic 'w4' 'w4.txt'

  # ---- C) negative: STALE but NOT green -> must never be touched (run first: nothing pre-litters the queue)
  Clean-Queue; Set-Cfg 0
  $null = PlantHolder -id 'stale2' -session 'holder-stale2' -Stale
  $r = RunLand 's-w-c' 'w3'
  Check 'C: stale non-green holder is NOT reaped (waiter gives up, exit 3)' ($r.code -eq 3) "code=$($r.code) $($r.out)"
  Check 'C: no land-autoreap journaled for it' (@(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'stale2' }).Count -eq 0)
  Check 'C: the stale non-green holder is still in the queue' (Test-Path (Join-Path $qdir '00000001-stale2.json'))

  # ---- A) the wedge: STALE + ALIVE + gate GREEN + no land event -> the waiter reaps it and lands
  Clean-Queue; Set-Cfg 2
  $wf = PlantHolder -id 'wedge01' -session 'holder-wedge' -Stale -Green
  $r = RunLand 's-w-a' 'w1'
  $jr = @(JEvents 'land-autoreap')
  Check 'A: land proceeds after the reap (exit 0)' ($r.code -eq 0) "code=$($r.code) $($r.out)"
  Check 'A: journaled land-autoreap with the ticket id' ($jr.Count -eq 1 -and $jr[0].ticket -eq 'wedge01') ($jr | ConvertTo-Json -Compress)
  Check 'A: land-autoreap names the held + stale minutes' ($jr.Count -eq 1 -and [double]$jr[0].staleMin -ge 10 -and [double]$jr[0].heldSec -ge 0) ($jr | ConvertTo-Json -Compress)
  Check 'A: land-autoreap records the holder session' ($jr.Count -eq 1 -and $jr[0].holderSession -eq 'holder-wedge') ($jr | ConvertTo-Json -Compress)
  Check 'A: the wedged holder ticket is gone' (-not (Test-Path $wf))
  Check 'A: the topic actually landed on dev' (DevHas 'topic w1')

  # ---- B) requeue: a FRESH live holder the waiter cannot reap -> requeue once (cap 1) then give up
  Clean-Queue; Set-Cfg 1
  $hf = PlantHolder -id 'fresh01' -session 'holder-fresh'
  $r = RunLand 's-w-b' 'w2'
  $jq = @(JEvents 'land-requeue')
  Check 'B: waiter gives up only after the requeue cap (exit 3)' ($r.code -eq 3) "code=$($r.code) $($r.out)"
  Check 'B: journaled land-requeue exactly once (cap 1)' ($jq.Count -eq 1) ($jq | ConvertTo-Json -Compress)
  Check 'B: land-requeue carries attempts + waitedSec' ($jq.Count -eq 1 -and [int]$jq[0].attempts -eq 1 -and [int]$jq[0].waitedSec -ge 55) ($jq | ConvertTo-Json -Compress)
  Check 'B: requeue put the ticket at the HEAD (seq 0)' ($jq.Count -eq 1 -and [long]$jq[0].seq -eq 0) ($jq | ConvertTo-Json -Compress)
  Check 'B: the requeue message says the attempt is not lost' ($r.out -match 'put back at the HEAD') $r.out
  Check 'B: a FRESH holder is never reaped' (@(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'fresh01' }).Count -eq 0)
  Check 'B: the fresh holder is still in the queue' (Test-Path $hf)
  Check 'B: nothing of w2 was pushed' (-not (DevHas 'topic w2'))

  # ---- D) the futile bound counts a REJECTED PUSH as well as a failed gate (2026-11-29). Before this,
  #         a holder whose gate stayed green while .husky/pre-push kept rejecting had NO bound at all: the
  #         stale branch needs a stale heartbeat, and the futile branch looked only at land-gate-failed.
  #         `landFutileMin` 0.05 makes a 1-minute-old holder past the budget; the heartbeat stays FRESH, so
  #         only the futile branch can fire.
  Clean-Queue; Clear-Journal; Set-Cfg 0 0.05
  $df = PlantHolder -id 'pushloop' -session 'holder-push' -CreatedMinAgo 1
  JWrite 'land-push-failed' 'pushloop'; JWrite 'land-push-failed' 'pushloop'
  $r = RunLand 's-w-d' 'w3'
  $jd = @(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'pushloop' })
  Check 'D: a holder looping a REJECTED PUSH is reaped and the land proceeds (exit 0)' ($r.code -eq 0) "code=$($r.code) $($r.out)"
  Check 'D: land-autoreap names the push-looping ticket' ($jd.Count -eq 1) ($jd | ConvertTo-Json -Compress)
  Check 'D: the reason says gate/push run(s)' ($jd.Count -eq 1 -and "$($jd[0].reason)" -match 'failed gate/push run\(s\)') ($jd | ConvertTo-Json -Compress)
  Check 'D: the push-looping holder ticket is gone' (-not (Test-Path $df))
  Check 'D: its topic still landed on dev' (DevHas 'topic w3')

  # ---- E) negative: ONE rejection is not futility - a remote can refuse a push transiently, and a
  #         holder that is merely slow must keep the lock (the >=2 threshold).
  Clean-Queue; Clear-Journal; Set-Cfg 0 0.05
  $ef = PlantHolder -id 'onetrip' -session 'holder-one' -CreatedMinAgo 1
  JWrite 'land-push-failed' 'onetrip'
  $r = RunLand 's-w-e' 'w4'
  Check 'E: a single push rejection does not reap the holder (waiter exits 3)' ($r.code -eq 3) "code=$($r.code) $($r.out)"
  Check 'E: no land-autoreap for it' (@(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'onetrip' }).Count -eq 0)
  Check 'E: the holder is still in the queue' (Test-Path $ef)
  Check 'E: nothing of w4 was pushed' (-not (DevHas 'topic w4'))

  # ---- F) the STALLED class (2026-11-29 crash-recovery): an ALIVE holder that journals NOTHING and whose
  #         process tree burns no CPU is parked, not slow - a script whose console died with its VS Code
  #         window blocks on the next write while still holding the cap-1 lock. Both older branches miss it:
  #         the stale branch needs a stale heartbeat (refreshed by ANY agentq reader, so it never goes stale
  #         while the fleet is busy) and the futile branch needs land-gate-failed events (a land wedged
  #         BEFORE its gate produces none). The holder here is alive, 1 min old with landStallMin 0.05, has NO
  #         journal event under its OWN session, and is idle.
  #         The holder's process TREE must be idle by construction: this case judges the ENGINE reaping a parked
  #         holder. The holder used to be this test process, whose tree also holds the waiter that takes the
  #         reading (RunLand's `agentq land` child). The probe runs at most once a minute and the waiter gives up
  #         after landWaitMin (1 min), so the verdict rests on ONE 12 s sample - and on a loaded box the waiter's
  #         own start-up work fell inside it, the tree read busy, and the holder was rightly kept (red in release
  #         full runs #2 and #5, pooled; green alone). A production holder's tree never contains its waiter. The
  #         holder is now an idle native process (`ping`, as test-jobobject uses), outside the waiter's tree.
  Clean-Queue; Clear-Journal; Set-Cfg 0 25 1 0.05
  $idleHolder = Start-Process ping -ArgumentList '-n', '600', '127.0.0.1' -WindowStyle Hidden -PassThru
  try {
    $ff = PlantHolder -id 'stalled' -session 'holder-stalled' -CreatedMinAgo 1 -Holder $idleHolder
    $cpuF0 = $idleHolder.TotalProcessorTime.TotalSeconds
    $r = RunLand 's-w-f' 'w1'
    $idleHolder.Refresh()
    $holderF = "holder pid $($idleHolder.Id) exited=$($idleHolder.HasExited), $([math]::Round($idleHolder.TotalProcessorTime.TotalSeconds - $cpuF0, 2)) s CPU during the land"
    # The precondition, checked rather than assumed: a holder that died is reaped by the dead-pid path, not this one.
    Check 'F: precondition - the idle holder outlived the land' (-not $idleHolder.HasExited) $holderF
    $jf2 = @(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'stalled' })
    Check 'F: a STALLED holder is reaped and the land proceeds (exit 0)' ($r.code -eq 0) "code=$($r.code) ($holderF) $($r.out)"
    Check 'F: land-autoreap names the stalled ticket' ($jf2.Count -eq 1) ($jf2 | ConvertTo-Json -Compress)
    # The reason must carry BOTH halves of the proof: the verdict ('stalled holder') and the evidence that
    # nothing progressed ('no step event'), plus the CPU reading that distinguishes parked from working.
    # These strings are the ones Get-StalledHolderReason actually emits - an assertion on wording the
    # implementation does not produce is a stale test, and it turned this suite red at 467 s (caught only
    # when the INSTALL ran it: the pre-push gate list does not include `land reap`).
    Check 'F: the reason says stalled, with the evidence' ($jf2.Count -eq 1 -and "$($jf2[0].reason)" -match 'stalled holder' -and "$($jf2[0].reason)" -match 'no step event' -and "$($jf2[0].reason)" -match 'idle for') ($jf2 | ConvertTo-Json -Compress)
    Check 'F: the stalled holder ticket is gone' (-not (Test-Path $ff))
  } finally { Stop-Process -Id $idleHolder.Id -Force -ErrorAction SilentlyContinue }

  # ---- G) negative: a holder that is still INSIDE the stall budget is never touched. Without this the
  #         branch would reap every freshly-taken lock, which is the destructive failure mode.
  #         The budget MUST be a realistic one here (30 min). It was 0.05 min in the first version, which
  #         is 3 SECONDS: a holder planted 'fresh' is already past it by the time the 12 s CPU probe
  #         returns, so the branch fired correctly and this negative case was asserting the OPPOSITE of
  #         what it claimed. A negative case whose fixture cannot express the precondition proves nothing.
  Clean-Queue; Clear-Journal; Set-Cfg 0 25 1 30
  $gf = PlantHolder -id 'toofresh' -session 'holder-toofresh'
  $r = RunLand 's-w-g' 'w2'
  Check 'G: a holder inside the stall budget is NOT reaped (waiter exits 3)' ($r.code -eq 3) "code=$($r.code) $($r.out)"
  Check 'G: no land-autoreap for it' (@(JEvents 'land-autoreap' | Where-Object { $_.ticket -eq 'toofresh' }).Count -eq 0)
  Check 'G: the fresh holder is still in the queue' (Test-Path $gf)
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
