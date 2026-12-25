# Behavioural tests for the agentq v3 scheduler (devcloud F1): lanes/priority, atomic multi-ticket
# grant (no repo hold while waiting for build:machine), soft slots, idle-yield accounting, overrides
# with reasons, metrics, journal reasons. Isolated AGENTQ_HOME + AGENTQ_CONFIG + temp git repo.
$ErrorActionPreference = 'Stop'
$aq = Join-Path $PSScriptRoot 'agentq.ps1'
if (-not (Test-Path $aq)) { $aq = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq.ps1' }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("agentq-v3-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:AGENTQ_NO_SIGNAL = '1'
# These cases assert the scheduler's order, whatever the machine load is; admission by load has its own suite.
$env:AGENTQ_NO_ADMISSION = '1'
$env:AGENTQ_SESSION = 'v3test'
$cfgFile = Join-Path $tmp 'agentq-config.json'
New-Item -ItemType Directory -Force $tmp | Out-Null
@{ machineCap = 1; quickBurst = 1; agingMin = 0; idleYieldMin = 0; idleCpuSec = 10; bumpMax = 50; burstMax = 2; burstMaxMin = 60; overridesPerHour = 3; minFreeCommitGB = 0; journalRotateMB = 64 } | ConvertTo-Json | Set-Content $cfgFile
$env:AGENTQ_CONFIG = $cfgFile
$repo = Join-Path $tmp 'repo'; $repo2 = Join-Path $tmp 'other'
foreach ($r in $repo, $repo2) {
  New-Item -ItemType Directory -Force $r | Out-Null
  git -C $r init -q -b main; git -C $r config user.email t@t; git -C $r config user.name t
  Set-Content (Join-Path $r 'a.txt') 'a'; git -C $r add a.txt; git -C $r commit -qm init
}
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail"; $script:fail++ } }
$J = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
function Journal { @(Get-Content $J -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
$mq = Join-Path $env:AGENTQ_HOME 'queues\build_machine'
function Start-Run([string]$dir, [string]$purpose, [string]$lane, [string]$body, [int]$prio = 0) {
  # -TimeoutMin is the QUEUE wait (Wait-All), a tolerance: a waiter queued behind case 1's holder waits until its sibling
  # has started and queued too, and a pwsh start on this box takes 10-40 s at times.
  $a = @('-NoProfile', '-File', $aq, 'run', '-Resource', 'build', '-Purpose', $purpose, '-Lane', $lane, '-Priority', "$prio", '-MinFreeGB', '0', '-TimeoutMin', '8', '--', 'pwsh', '-NoProfile', '-Command', $body)
  Start-Process pwsh -ArgumentList $a -WorkingDirectory $dir -PassThru -WindowStyle Hidden
}
# The default poll budget is 90 s, not 30 s (2026-12-02): every condition here waits for a CHILD `agentq run`
# to reach a state, and on a loaded machine (the gate runs 58 suites at -Parallel 4 beside ~130-215 other
# pwsh processes) a single pwsh startup alone can exceed 30 s. The bound is a tolerance, not an assertion of
# speed - a caller that DOES assert speed still passes an explicit -sec.
function Wait-For([scriptblock]$cond, [int]$sec = 90) { $t = 0; while ($t -lt ($sec * 4) -and -not (& $cond)) { Start-Sleep -Milliseconds 250; $t++ }; & $cond }
# A waiter counts once its ticket exists in the machine queue AND is NOT held (genuinely WAITING). A plain "the ticket
# exists" wait is a race: the ticket can appear after the holder has already released, and the scheduler then admits
# the wrong waiter (measured 2026-11-29).
$order = Join-Path $tmp 'order.log'
# CAUSAL waits for case 1 (2026-12-25): until the condition holds OR the run's process has exited - after that nothing
# can change - so the wait ends on an EVENT, not on a clock. `$HangSec` only bounds a HUNG process; a waiter that never
# gets the machine is ended by its own queue timeout (-TimeoutMin 8). Release full run #2 (fdae5f4d) had the holder not
# held after a 180 s tolerance, at the very start of the run, while a lone run on the same box was granted in 3.7 s:
# a clock cannot tell slow from stuck, so the detail now says what each process did and what the queue held.
function Get-MachineTickets { @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
function Wait-ForOrExit([scriptblock]$cond, $proc, [int]$HangSec = 600) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while (-not (& $cond)) {
    if ($proc.HasExited -or $sw.Elapsed.TotalSeconds -ge $HangSec) { return [bool](& $cond) }
    Start-Sleep -Milliseconds 250
  }
  $true
}
function Get-ProcNote($p, [string]$name) { "$name " + $(if ($p.HasExited) { "exited code=$($p.ExitCode)" } else { 'running' }) }

# 1. priority beats FIFO: with machineCap 1 held, a later quick/high waiter starts before an earlier batch waiter.
# The holder releases ONLY when this test says so (sentinel file), after BOTH waiters are confirmed
# queued: a fixed sleep is a race - under load pwsh startup reached 17-19 s, so the holder released
# before the heavy waiter existed and the machine went to the batch waiter, giving 'batch,heavy'
# (measured 2026-11-29: suite red inside the land gate with fail=1 while it passed standalone).
$release = Join-Path $tmp 'release'
$h = Start-Run $repo 'holder' 'gate' "while (-not (Test-Path '$release')) { Start-Sleep -Milliseconds 250 }"
$hsw = [Diagnostics.Stopwatch]::StartNew()
$okHold = Wait-ForOrExit { @(Get-MachineTickets | Where-Object { $_.purpose -eq 'holder' -and $_.held }).Count -ge 1 } $h
$holdSec = [int]$hsw.Elapsed.TotalSeconds
$b = Start-Run $repo2 'batchy' 'batch' "Add-Content '$order' batch"
$okB = Wait-ForOrExit { @(Get-MachineTickets | Where-Object { $_.purpose -eq 'batchy' -and -not $_.held }).Count -ge 1 } $b
$g = Start-Run $repo2 'urgent' 'heavy' "Add-Content '$order' heavy" 40
$okG = Wait-ForOrExit { @(Get-MachineTickets | Where-Object { $_.purpose -eq 'urgent' -and -not $_.held }).Count -ge 1 } $g
# The order verdict below means something only if BOTH waiters were waiting when the holder let go. The three waits
# used to be `| Out-Null`, so a waiter that had not queued yet - a pwsh start on this box takes 10-40 s at times - let
# the release go ahead, the batch waiter took the machine alone and the heavy one then ran BESIDE it (DC-011 soft slot):
# 'batch,heavy', undiagnosable (2026-12-25 full run, serial phase, both processes exit 0). The precondition is now its
# own check, and it waits on events (Wait-ForOrExit), never on a verdict clock.
$pre = "holder=$okHold (held after ${holdSec}s) batchy=$okB urgent=$okG; $((Get-ProcNote $h 'holder'), (Get-ProcNote $b 'batchy'), (Get-ProcNote $g 'urgent') -join ', '); machine queue: $((Get-MachineTickets | ForEach-Object { "$($_.purpose):held=$($_.held)" }) -join ' ')"
Check 'priority fixture: the holder holds and both waiters are queued before the release' ($okHold -and $okB -and $okG) $pre
New-Item -ItemType File -Path $release -Force | Out-Null
$h, $b, $g | ForEach-Object { $_.WaitForExit(90000) | Out-Null }
$o = @(Get-Content $order -ErrorAction SilentlyContinue)
# The assertion is about ORDER, never about speed: inside the land gate the machine is shared 4 ways, so a waiter
# can start long after 90 s (measured 2026-12-16: this check was RED in a real gate with the detail 'heavy', i.e.
# only the heavy line had been written when the processes were reaped). Wait for both lines with a bounded window,
# stop as soon as both processes have exited (nothing more can appear), and put their states in the detail so a
# genuine start failure stays distinguishable from a slow one.
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($o.Count -lt 2 -and $sw.Elapsed.TotalSeconds -lt 150) {
  if ($b.HasExited -and $g.HasExited) { break }
  Start-Sleep -Milliseconds 500
  $o = @(Get-Content $order -ErrorAction SilentlyContinue)
}
$st = "batchy exited=$($b.HasExited)$(if ($b.HasExited) { " code=$($b.ExitCode)" }) urgent exited=$($g.HasExited)$(if ($g.HasExited) { " code=$($g.ExitCode)" }) waited=$([int]$sw.Elapsed.TotalSeconds)s"
Check 'higher priority waiter goes first' ($o.Count -eq 2 -and $o[0] -eq 'heavy') (($o -join ',') + ' :: ' + $st)

# 2. no repo hold while waiting for the machine: a run in repo A waiting for build:machine must not hold build:repo.
Remove-Item $order -ErrorAction SilentlyContinue
# The holder releases ONLY when this case says so (sentinel, the idiom of case 1). With a fixed 45 s sleep the
# suite paid the remaining ~43 s in WaitForExit, and under load the sleep can expire before the waiter is even
# queued - the case then measures a FREE machine, which is the opposite of what it asserts.
$release2 = Join-Path $tmp 'release2'
$h = Start-Run $repo2 'machine-holder' 'gate' "while (-not (Test-Path '$release2')) { Start-Sleep -Milliseconds 250 }"
Wait-For { @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { $_.purpose -eq 'machine-holder' -and $_.held }).Count -ge 1 } | Out-Null
$w = Start-Run $repo 'repo-waiter' 'gate' 'exit 0'
Wait-For { Get-ChildItem (Join-Path $env:AGENTQ_HOME 'queues\build_repo') -Filter '*.json' -ErrorAction SilentlyContinue } | Out-Null; Start-Sleep 2
$rq = Join-Path $env:AGENTQ_HOME 'queues\build_repo'
$wt = @(Get-ChildItem $rq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json })
Check 'waiter holds nothing while machine busy' (($wt.Count -ge 1) -and -not ($wt | Where-Object held)) (($wt | ForEach-Object { "$($_.purpose) held=$($_.held)" }) -join ',')
# status shows wait with ~ (not ready) on the repo ticket
$st = (& pwsh -NoProfile -File $aq status -Repo $repo) -join "`n"
Check 'status shows lane column' ($st -match 'lane') ''
New-Item -ItemType File -Path $release2 -Force | Out-Null
$h.WaitForExit(20000) | Out-Null; $w.WaitForExit(20000) | Out-Null

# 3. quick burst: with machineCap 1 held by a gate, a quick lane run starts immediately.
# Judged on the scheduler's own `waitSec` (ticket created -> granted) from the journal, not wall
# clock: wall clock includes pwsh startup, which reached 17-19 s on a loaded machine (2026-10-18,
# install.ps1 refused to install on this test alone). Holder sleeps 60 s AND the quick run is only
# started once the holder's own `acquired` event is in the journal: with run-all -Parallel 4 the
# holder can be started so late that its sleep expired before the check, so the quick run was admitted
# because the slot was FREE and `holderAlive` came out False - a vacuous pass/fail (measured 2026-11-23,
# suite red with exit=1 pass=20 fail=1). A run that had to wait shows waitSec >= ~20; admitted beside it ~0-2.
function WaitSecOf([string]$purpose) { $e = @(Journal | Where-Object { $_.event -eq 'acquired' -and $_.purpose -eq $purpose }) | Select-Object -Last 1; if ($e) { [double]$e.waitSec } else { -1 } }
# Sentinel again: `$holderAlive` below is then guaranteed by construction (only this case releases the holder),
# instead of depending on 60 s of wall clock surviving the machine's load.
$release3 = Join-Path $tmp 'release3'
$h = Start-Run $repo2 'gate-holder' 'gate' "while (-not (Test-Path '$release3')) { Start-Sleep -Milliseconds 250 }"
Wait-For { @(Journal | Where-Object { $_.event -eq 'acquired' -and $_.purpose -eq 'gate-holder' }).Count } 60 | Out-Null
& pwsh -NoProfile -File $aq run -Resource build -Purpose 'lint' -Lane quick -MinFreeGB 0 -TimeoutMin 1 -Repo $repo -- pwsh -NoProfile -Command 'exit 0' 2>$null
$rc = $LASTEXITCODE; $ws = WaitSecOf 'lint'; $holderAlive = -not $h.HasExited
Check 'quick lane uses burst slot (no wait)' ($rc -eq 0 -and $ws -ge 0 -and $ws -lt 10 -and $holderAlive) "exit $rc waitSec=$ws holderAlive=$holderAlive"
New-Item -ItemType File -Path $release3 -Force | Out-Null
$h.WaitForExit(20000) | Out-Null

# 4. non-batch beside batch: batch holder does not block a gate run.
$release4 = Join-Path $tmp 'release4'
$h = Start-Run $repo2 'batch-holder' 'batch' "while (-not (Test-Path '$release4')) { Start-Sleep -Milliseconds 250 }"
# wait for THIS holder to be the one holding the machine, not merely for "some ticket exists" plus a 1 s sleep
Wait-For { @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { $_.purpose -eq 'batch-holder' -and $_.held }).Count -ge 1 } 60 | Out-Null
& pwsh -NoProfile -File $aq run -Resource build -Purpose 'gate-beside-batch' -Lane gate -MinFreeGB 0 -TimeoutMin 1 -Repo $repo -- pwsh -NoProfile -Command 'exit 0' 2>$null
$rc = $LASTEXITCODE; $ws = WaitSecOf 'gate-beside-batch'; $holderAlive = -not $h.HasExited
Check 'gate runs beside batch holder' ($rc -eq 0 -and $ws -ge 0 -and $ws -lt 10 -and $holderAlive) "exit $rc waitSec=$ws holderAlive=$holderAlive"
New-Item -ItemType File -Path $release4 -Force | Out-Null
$h.WaitForExit(20000) | Out-Null

# 5. yielded holder does not count: a fake live machine holder marked yielded leaves the slot free.
New-Item -ItemType Directory -Force $mq | Out-Null
$f = Join-Path $mq '99999999-yield001.json'
@{ v = 3; id = 'yield001'; seq = 99999999; resource = 'build:machine'; pid = $PID; procStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'); session = 'idle'; purpose = 'idle holder'; created = [DateTime]::UtcNow.ToString('o'); lane = 'gate'; prio = 0; bump = 0; held = $true; ready = $true; yielded = $true } | ConvertTo-Json | Set-Content $f
Set-Content "$f.hb" ''
& pwsh -NoProfile -File $aq run -Resource build -Purpose 'after-idle' -Lane gate -MinFreeGB 0 -TimeoutMin 1 -Repo $repo -- pwsh -NoProfile -Command 'exit 0' 2>$null
Check 'idle-yielded holder frees the machine slot' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
Remove-Item $f, "$f.hb" -Force

# 6. overrides need a reason; bump changes priority; budget is enforced.
& pwsh -NoProfile -File $aq burst -Reason 'x' 2>$null
Check 'burst without real reason refused' ($LASTEXITCODE -ne 0) "exit $LASTEXITCODE"
& pwsh -NoProfile -File $aq burst -Resource build:machine -By 1 -Minutes 5 -MinFreeGB 0 -Reason 'unit test burst window' | Out-Null
Check 'burst accepted with reason' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
$cap = [int](Get-Content (Join-Path $mq 'capacity') -Raw)
$st = (& pwsh -NoProfile -File $aq status -All) -join "`n"
Check 'burst raises effective capacity and shows in status' ($st -match 'BURST build:machine \+1') $st
$release6 = Join-Path $tmp 'release6'
$h = Start-Run $repo2 'hold-for-bump' 'gate' "while (-not (Test-Path '$release6')) { Start-Sleep -Milliseconds 250 }"
# the bursts below need the holder GRANTED, and the journal says when that happened - no guess, no sleep
Wait-For { @(Journal | Where-Object { $_.event -eq 'acquired' -and $_.purpose -eq 'hold-for-bump' }).Count } 60 | Out-Null
$env:AGENTQ_SESSION = 'bumper'
$w = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $aq, 'run', '-Resource', 'install', '-Purpose', 'wait-install', '--', 'pwsh', '-NoProfile', '-Command', 'exit 0') -WorkingDirectory $repo -PassThru -WindowStyle Hidden
$env:AGENTQ_SESSION = 'v3test'
& pwsh -NoProfile -File $aq burst -Resource build:machine -MinFreeGB 0 -Reason 'second burst in budget' | Out-Null
& pwsh -NoProfile -File $aq burst -Resource build:machine -MinFreeGB 0 -Reason 'third burst in budget' 2>$null | Out-Null
& pwsh -NoProfile -File $aq burst -Resource build:machine -MinFreeGB 0 -Reason 'fourth burst over budget' 2>$null | Out-Null
Check 'override budget enforced (exit 3)' ($LASTEXITCODE -eq 3) "exit $LASTEXITCODE"
New-Item -ItemType File -Path $release6 -Force | Out-Null
$h.WaitForExit(20000) | Out-Null; $w.WaitForExit(20000) | Out-Null
$ev = Journal
Check 'burst journaled with reason' (@($ev | Where-Object { $_.event -eq 'burst' -and $_.reason -eq 'unit test burst window' }).Count -eq 1)

# 7. metrics: v3 runs carry waitSec/holdSec/lane/kind; metrics renders rows.
$done = @($ev | Where-Object { $_.event -in 'done', 'fail' -and $_.PSObject.Properties['holdSec'] })
Check 'done events carry holdSec+waitSec+lane+kind' ($done.Count -ge 3 -and -not ($done | Where-Object { -not $_.PSObject.Properties['waitSec'] -or -not $_.lane -or -not $_.kind })) "$($done.Count)"
Check 'acquired event journaled with waitSec' (@($ev | Where-Object { $_.event -eq 'acquired' -and $null -ne $_.waitSec }).Count -ge 3)
$m = (& pwsh -NoProfile -File $aq metrics -Hours 1 -Json) | ConvertFrom-Json
Check 'metrics json has rows' (@($m.rows).Count -ge 1) ''

# 8. commit failure is journaled with a reason (was silent for ~30 % of commit tickets).
Push-Location $repo
& pwsh -NoProfile -File $aq commit -Purpose 'unit' -Message 'test: nothing' -Paths 'does-not-exist.txt' -NoPush 2>$null | Out-Null
Pop-Location
$ev = Journal
Check 'commit failure journaled (commit-failed + reason)' (@($ev | Where-Object { $_.event -eq 'commit-failed' -and $_.reason }).Count -ge 1)

# 9. rotate archives and keeps a fresh journal with a rotate event.
& pwsh -NoProfile -File $aq rotate | Out-Null
$arch = @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'journal-archive') -Filter '*.jsonl' -ErrorAction SilentlyContinue)
$ev = Journal
Check 'rotate archived + fresh journal' ($arch.Count -eq 1 -and @($ev).Count -le 2 -and ($ev | Where-Object event -eq 'rotate')) "$($arch.Count) $(@($ev).Count)"

# 10. propose breaks a holder whose heartbeat is stale for > 2x StaleMin (pid alive) and journals it.
New-Item -ItemType Directory -Force $mq | Out-Null
$f = Join-Path $mq '99999998-stale001.json'
@{ v = 3; id = 'stale001'; seq = 99999998; resource = 'build:machine'; pid = $PID; procStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'); session = 'hung'; purpose = 'hung holder'; created = [DateTime]::UtcNow.AddMinutes(-30).ToString('o'); lane = 'gate'; prio = 0; bump = 0; held = $true; ready = $true } | ConvertTo-Json | Set-Content $f
Set-Content "$f.hb" ''; [IO.File]::SetLastWriteTimeUtc("$f.hb", [DateTime]::UtcNow.AddMinutes(-5))
$env:AGENTQ_SESSION = 'proposer'
$out = (& pwsh -NoProfile -File $aq propose -StaleMin 1 -MinFreeGB 0 -Repo $repo -Reason 'unit propose check') -join ' '
$env:AGENTQ_SESSION = 'v3test'
Check 'propose breaks STALE holder' (-not (Test-Path $f) -and $out -match 'broke STALE') $out
Check 'propose-applied journaled' (@(Journal | Where-Object event -eq 'propose-applied').Count -ge 1)

# 11. idle-yield watchdog: a holder sleeping (no CPU) for > idleYieldMin flips yielded=true, and a
#     gate waiter then runs beside it. (~70 s: the watchdog samples every 60 s.)
@{ machineCap = 1; quickBurst = 0; agingMin = 0; idleYieldMin = 1; idleCpuSec = 10; overridesPerHour = 3; minFreeCommitGB = 0 } | ConvertTo-Json | Set-Content $cfgFile
$h = Start-Run $repo2 'sleepy' 'gate' 'Start-Sleep -Seconds 100'
$yielded = Wait-For { @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { $_.purpose -eq 'sleepy' -and $_.PSObject.Properties['yielded'] -and $_.yielded }).Count -ge 1 } 95
Check 'idle watchdog marks sleeping holder yielded' ([bool]$yielded) ''
& pwsh -NoProfile -File $aq run -Resource build -Purpose 'beside-idle' -Lane gate -MinFreeGB 0 -TimeoutMin 1 -Repo $repo -- pwsh -NoProfile -Command 'exit 0' 2>$null
# waitSec, not wall clock (see test 3): the holder sleeps ~100 s, so a run that had to wait for it
# shows waitSec far above 10.
$rc = $LASTEXITCODE; $ws = WaitSecOf 'beside-idle'; $holderAlive = -not $h.HasExited
Check 'gate runs beside an idle-yielded holder' ($rc -eq 0 -and $ws -ge 0 -and $ws -lt 10 -and $holderAlive) "exit $rc waitSec=$ws holderAlive=$holderAlive"
Check 'idle-yield journaled' (@(Journal | Where-Object event -eq 'idle-yield').Count -ge 1)
Stop-Process -Id $h.Id -Force -ErrorAction SilentlyContinue

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_CONFIG, Env:AGENTQ_SESSION -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
