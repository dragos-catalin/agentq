# Behavioural tests for the background-job tools: wait-job (DONE/FAILED/STALLED/TIMEOUT, literal markers,
# pid mode, never exceeding the bound), job-start -> registry -> jobs list/show -> done, jobs kill,
# run-build defaults + isolation, agentq status WEDGED flag, agentq-sync jobs[] payload.
# Isolated AGENTQ_HOME + temp dirs; never touches the real coord dir.
param([string]$Bin, [string]$Hooks)
$ErrorActionPreference = 'Stop'
if (-not $Bin) { $Bin = Join-Path (Split-Path $PSScriptRoot) 'bin' }
if (-not $Hooks) { $Hooks = Join-Path (Split-Path $PSScriptRoot) 'hooks' }
$wait = Join-Path $Bin 'wait-job.ps1'; $start = Join-Path $Bin 'job-start.ps1'; $jobs = Join-Path $Bin 'jobs.ps1'
$aq = Join-Path $Bin 'agentq.ps1'; $sync = Join-Path $Bin 'agentq-sync.ps1'; $rb = Join-Path $Hooks 'run-build.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-jobs-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'jobstest'
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail"; $script:fail++ } }
function Run-Wait([string[]]$a) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = @(& pwsh -NoProfile -File $wait @a 2>&1 | ForEach-Object { "$_" })
  @{ code = $LASTEXITCODE; out = ($out -join "`n"); sec = $sw.Elapsed.TotalSeconds }
}
# Writer: appends lines to a log in a hidden process (holds no lock between writes).
function Start-Writer([string]$log, [string]$body) {
  $f = Join-Path $tmp ("w-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ps1')
  Set-Content -LiteralPath $f -Value ("`$log = '$log'`nfunction W([string]`$s) { [IO.File]::AppendAllText(`$log, `$s + `"``n`") }`n" + $body)
  Start-Process pwsh -ArgumentList @('-NoProfile', '-File', "`"$f`"") -WindowStyle Hidden -PassThru
}

# --- wait-job: DONE with a literal marker containing regex metacharacters ---------------------------
$l1 = Join-Path $tmp 'done.log'
$w = Start-Writer $l1 'W "starting"; Start-Sleep -Milliseconds 800; W "^RB_EXIT=0 (literal)"; Start-Sleep 5'
$r = Run-Wait @('-Log', $l1, '-Done', '^RB_EXIT=|.*never', '-EveryS', '0.2', '-MaxSec', '20')
Check 'wait-job DONE on literal marker with ^ (not a regex anchor)' ($r.code -eq 0 -and $r.out -match "DONE: marker '\^RB_EXIT='") "code=$($r.code) $($r.out)"
$w | Stop-Process -Force -ErrorAction SilentlyContinue

# '.*never' must NOT match arbitrary text (literal, not regex)
$l1b = Join-Path $tmp 'literal.log'
Set-Content -LiteralPath $l1b -Value 'some output that never ends'
$r = Run-Wait @('-Log', $l1b, '-Done', '.*never', '-EveryS', '0.1', '-MaxSec', '1.5', '-StallSec', '30')
Check 'wait-job does not treat markers as regex (".*never" no match)' ($r.code -eq 3) "code=$($r.code)"

# --- FAILED: fail marker, and EXIT=<nonzero> beside the done marker ----------------------------------
$l2 = Join-Path $tmp 'fail.log'
$w = Start-Writer $l2 'W "compiling"; Start-Sleep -Milliseconds 600; W "Traceback (most recent call last):"; Start-Sleep 5'
$r = Run-Wait @('-Log', $l2, '-Done', 'DONE', '-Fail', 'Traceback|BUILD FAILED', '-EveryS', '0.2', '-MaxSec', '20')
Check 'wait-job FAILED on fail marker (exit 1)' ($r.code -eq 1 -and $r.out -match 'Traceback') "code=$($r.code)"
$w | Stop-Process -Force -ErrorAction SilentlyContinue
$l2b = Join-Path $tmp 'exit3.log'
Set-Content -LiteralPath $l2b -Value @('work', 'EXIT=3', 'DONE')
$r = Run-Wait @('-Log', $l2b, '-Done', 'DONE', '-EveryS', '0.1', '-MaxSec', '5')
Check 'wait-job FAILED when EXIT=<nonzero> accompanies the done marker' ($r.code -eq 1) "code=$($r.code)"

# --- STALLED: log silent, live pid -> diagnostics incl. Terminate batch job + process tree --------
$l3 = Join-Path $tmp 'stall.log'
Set-Content -LiteralPath $l3 -Value @('step 1', 'Terminate batch job (Y/N)? ')
$sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 60' -WindowStyle Hidden -PassThru
$r = Run-Wait @('-Log', $l3, '-Done', 'DONE', '-Pid', "$($sleeper.Id)", '-EveryS', '0.2', '-StallSec', '1.5', '-MaxSec', '20')
Check 'wait-job STALLED (exit 2) when log is silent and pid alive' ($r.code -eq 2) "code=$($r.code)"
Check 'STALLED prints the log tail' ($r.out -match 'last 30 log lines' -and $r.out -match 'step 1')
Check 'STALLED detects Terminate batch job (Y/N)' ($r.out -match 'got Ctrl\+C')
Check 'STALLED prints the process tree with cpu/ws' ($r.out -match "process tree of pid $($sleeper.Id)" -and $r.out -match 'cpu=[\d.]+s ws=\d+MB') $r.out
$sleeper | Stop-Process -Force -ErrorAction SilentlyContinue

# --- liveness: a flat log alone is NOT a stall if the process tree is still burning CPU --------------
# Measured false STALLED in ~23 % of sessions: a job whose child buffers its stdout (its own file), a
# detached watcher, or a node/pwsh child that prints nothing for minutes keeps the LOG flat while it
# works. wait-job now probes the tree's .CPU (Get-Process only) and treats a burning tree as alive.
# (a) flat log + a child that BURNS CPU -> NOT STALLED; it prints the "quiet but working" notice and
#     only bounds out at -MaxSec (exit 3).
$lb1 = Join-Path $tmp 'flat-burn.log'
Set-Content -LiteralPath $lb1 -Value 'starting; silent while the child works'
# `$null =`: the burner must burn CPU, not print. `while($true){1+1}` wrote `2` to its console on every turn, so
# it ran at the console's pace - measured 2026-12-25 with ~270 consoles on the box: ~0.02 core (0.5 s CPU in
# 23 s), below the 0.25-core bar, and wait-job rightly called that tree idle (the `jobs` red of the 23:28Z full
# run, red alone too). Silent, the same loop takes 0.66-0.96 core: a tree that really burns, as the check says.
$burnStart = Join-Path $tmp 'flat-burn.started'
# The burner marks its own start as its FIRST statement, and the check begins only once that marker exists: a
# precondition, waited for and checked, never a bound. The case used to sleep 400 ms and judge a tree whose pwsh had
# not reached its loop yet - idle and silent, so wait-job rightly said STALLED (release full run #6, serial: the tree
# held only the burner's conhost, 0.1 s CPU; a pwsh start takes 10-40 s at times on this box).
$burn = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', "[IO.File]::WriteAllText('$burnStart', '1'); while(`$true){`$null = 1+1}" -WindowStyle Hidden -PassThru
$bsw = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path -LiteralPath $burnStart) -and -not $burn.HasExited -and $bsw.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 100 }
Check 'precondition: the burner reached its loop before the check' (Test-Path -LiteralPath $burnStart) "burner pid $($burn.Id) exited=$($burn.HasExited) after $([math]::Round($bsw.Elapsed.TotalSeconds, 1)) s"
$r = Run-Wait @('-Log', $lb1, '-Done', 'DONE', '-Pid', "$($burn.Id)", '-EveryS', '0.2', '-StallSec', '1.5', '-MaxSec', '6')
Check 'flat log + CPU-burning tree is NOT STALLED (no exit 2)' ($r.code -ne 2) "code=$($r.code) $($r.out)"
Check 'a silent-but-working tree prints the one-line "quiet but working" notice' ($r.out -match 'quiet but working') $r.out
Check 'the burning tree bounds out at -MaxSec (exit 3), never STALLED' ($r.code -eq 3) "code=$($r.code) $($r.out)"
$burn | Stop-Process -Force -ErrorAction SilentlyContinue
# (b) flat log + an IDLE child (Start-Sleep 60, ~0 CPU) -> STALLED exactly as before
$lb2 = Join-Path $tmp 'flat-idle.log'
Set-Content -LiteralPath $lb2 -Value 'step 1'
$idle = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 60' -WindowStyle Hidden -PassThru
Start-Sleep -Milliseconds 600
$r = Run-Wait @('-Log', $lb2, '-Done', 'DONE', '-Pid', "$($idle.Id)", '-EveryS', '0.2', '-StallSec', '1.5', '-MaxSec', '20')
Check 'flat log + IDLE tree STILL STALLS (exit 2) - old behaviour preserved' ($r.code -eq 2) "code=$($r.code) $($r.out)"
Check 'the stall still prints its diagnostics' ($r.out -match 'STALLED:' -and $r.out -match 'last 30 log lines') $r.out
Check 'an idle tree does NOT print the "quiet but working" notice' ($r.out -notmatch 'quiet but working') $r.out
$idle | Stop-Process -Force -ErrorAction SilentlyContinue

# --- cloud placement suppresses STALLED: a silent LOCAL log is expected while the VM works ----------
# Measured 2026-11-28: a land pre-push step dispatched to a workspace by `agentq run -Resource build
# -Where cloud` emits NO local output; the local log stayed flat and wait-job printed a FALSE STALLED.
# A cloud-placed run's silence must be a TIMEOUT (3), never STALLED (2), with an explicit message.
# WAITJOB_CLOUD_STATE supplies the cloud heartbeat state with no network.
$l6 = Join-Path $tmp 'cloud-stall.log'
Set-Content -LiteralPath $l6 -Value 'queued on the cloud workspace'
$env:WAITJOB_CLOUD_STATE = 'busy'
$r = Run-Wait @('-Log', $l6, '-Done', 'DONE', '-Placement', 'cloud:ws-codai', '-EveryS', '0.2', '-MaxSec', '3', '-StallSec', '1')
Check 'cloud placement: NOT STALLED (exit 3, not 2)' ($r.code -eq 3 -and $r.out -notmatch 'STALLED:') "code=$($r.code) $($r.out)"
Check 'cloud placement: says cloud, not local, with the heartbeat state' ($r.out -match 'cloud . NOT local' -and $r.out -match 'cloud:ws-codai' -and $r.out -match "heartbeat state 'busy'") $r.out
# The SAME silent log with NO placement is still a stall: the branch is keyed on placement only, so a
# local run cannot hide behind it (no over-suppression).
$r = Run-Wait @('-Log', $l6, '-Done', 'DONE', '-EveryS', '0.2', '-MaxSec', '20', '-StallSec', '1')
Check 'no placement: the same silent log is still STALLED (exit 2)' ($r.code -eq 2 -and $r.out -match 'STALLED:') "code=$($r.code) $($r.out)"
# The real path: a job record's OWN `placement` drives it, no -Placement flag needed. A live pid keeps
# wait-job out of the DEAD branch while the (cloud) log stays silent.
$cloudSleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -WindowStyle Hidden -PassThru
$null = New-Item -ItemType Directory -Force -Path (Join-Path $env:AGENTQ_HOME 'jobs')
@{ id = 'cloudplaced'; label = 'cloud job'; command = 'x'; cwd = $tmp; repo = ''; host = 'h'; placement = 'cloud:ws-codai'; pid = $cloudSleeper.Id; pidStart = $null; log = $l6; expectedMin = 1; startedAt = [DateTime]::UtcNow.ToString('o'); state = 'running'; ownerPid = 0; exitCode = $null; endedAt = $null } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME 'jobs\cloudplaced.json')
$r = Run-Wait @('-JobId', 'cloudplaced', '-EveryS', '0.2', '-MaxSec', '3', '-StallSec', '1')
Check 'job-record placement cloud:<ws> suppresses STALLED (exit 3)' ($r.code -eq 3 -and $r.out -match 'cloud . NOT local' -and $r.out -match 'cloud:ws-codai') "code=$($r.code) $($r.out)"
$cloudSleeper | Stop-Process -Force -ErrorAction SilentlyContinue
Remove-Item Env:WAITJOB_CLOUD_STATE -ErrorAction SilentlyContinue

# --- TIMEOUT: log still growing at the bound -> exit 3, tail + advice; bound respected --------------
$l4 = Join-Path $tmp 'grow.log'
$w = Start-Writer $l4 '1..200 | ForEach-Object { W "line $_"; Start-Sleep -Milliseconds 200 }'
$r = Run-Wait @('-Log', $l4, '-Done', 'DONE', '-EveryS', '0.2', '-StallSec', '30', '-MaxSec', '2.5')
Check 'wait-job TIMEOUT (exit 3) while log grows' ($r.code -eq 3 -and $r.out -match 'still running, keep working or investigate') "code=$($r.code)"
Check 'TIMEOUT points at the instant progress check' ($r.out -match 'jobs\.ps1 list checks progress instantly') $r.out
# The wall time of a Run-Wait call is pwsh STARTUP + the bound. Startup on a shared machine with 20+
# peer agents ranges 0.5 s to 30 s (measured 2026-11-19: a full-suite run under contention reported
# 40.4 s here with the product bound respected), so an absolute second count is a load test, not a
# bound test. Calibrate on the same invocation shape with a 0.3 s bound, same tick, and compare.
$lb = Join-Path $tmp 'boundbase.log'
Set-Content -LiteralPath $lb -Value 'nothing yet'
$b1 = (Run-Wait @('-Log', $lb, '-Done', 'DONE', '-EveryS', '0.2', '-StallSec', '30', '-MaxSec', '0.3')).sec
$b2 = (Run-Wait @('-Log', $lb, '-Done', 'DONE', '-EveryS', '0.2', '-StallSec', '30', '-MaxSec', '0.3')).sec
$base = [math]::Min($b1, $b2)   # startup + ~0.3 s bound
Check 'wait-job never blocks past its bound (+ measured pwsh startup)' ($r.sec -lt ($base + 2.5 + 3)) "$([math]::Round($r.sec,1))s total; startup baseline $([math]::Round($base,1))s; bound 2.5s"
Check 'wait-job prints one line per change, not per tick' (@($r.out -split "`n" | Where-Object { $_ -match 'log \d+ bytes' }).Count -le 20)
$w | Stop-Process -Force -ErrorAction SilentlyContinue
# -MaxMin above the hard cap is clamped to 10 (shown in the banner)
$r = Run-Wait @('-Log', $l1b, '-Done', 'zzz', '-MaxMin', '60', '-MaxSec', '0.5')
Check 'MaxSec override still capped; banner shows bound' ($r.code -eq 3 -and $r.out -match 'max 0\.01 min') "$($r.out)"
$bannerOut = @(& pwsh -NoProfile -Command "& '$wait' -Log '$l2b' -Done 'DONE' -MaxMin 60 -EveryS 0.1" 2>&1 | ForEach-Object { "$_" }) -join "`n"
Check '-MaxMin 60 is clamped to 30' ($bannerOut -match 'max 30 min') $bannerOut

# --- the waiting discipline (2026-12-17): waiting is the LAST resort ------------------------------
# The rule lives in the docs + tool descriptions; these two pins keep the RUNTIME surface honest: a
# long bound says out loud what it costs, and a TIMEOUT points at the instant check instead of
# inviting another wait.
$l8 = Join-Path $tmp 'note.log'
Set-Content -LiteralPath $l8 -Value 'DONE'
$r = Run-Wait @('-Log', $l8, '-Done', 'DONE', '-MaxMin', '6', '-EveryS', '0.2')
Check 'a long bound prints the last-resort note' ($r.code -eq 0 -and $r.out -match 'waiting is the last resort') $r.out
$r2 = Run-Wait @('-Log', $l8, '-Done', 'DONE', '-MaxMin', '1', '-EveryS', '0.2')
Check 'a short bound stays quiet (no note)' ($r2.code -eq 0 -and $r2.out -notmatch 'waiting is the last resort') $r2.out

# --- auto-bind + fan-out + the wake metric (2026-12-17) ----------------------------------------------
# auto-bind: with no -JobId the tool must pick the CURRENT job (the newest running one whose cwd is the
# caller's), never guess among several. Fan-out: one wait for a set returns at the FIRST terminal state
# (the slow sibling must not hold it). Metric: every verdict appends a wake.jsonl line whose
# wokeAfterMs is the latency from the job's own end - the number sat-report aggregates.
$abCwd = Join-Path $tmp 'abwork'; New-Item -ItemType Directory -Force $abCwd | Out-Null
$abOther = Join-Path $tmp 'otherwork'; New-Item -ItemType Directory -Force $abOther | Out-Null
$j1 = (& pwsh -NoProfile -File $start -Label 'ab slow' -Command '"ab"; Start-Sleep 25' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$j2 = (& pwsh -NoProfile -File $start -Label 'ab quick' -Command '"ab"; Start-Sleep 2; "done"' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
# A decoy in ANOTHER cwd: the bind must never take it, whichever of j1/j2 is still running
# (under load the 2 s job can be over before the wait's first scan; the cwd rule is what is pinned).
$jDecoy = (& pwsh -NoProfile -File $start -Label 'ab decoy' -Command '"ab"; Start-Sleep 25' -Cwd $abOther -ExpectedMin 1 -Json) | ConvertFrom-Json
Start-Sleep -Milliseconds 700
Push-Location $abCwd
try { $r = Run-Wait @('-EveryS', '0.3', '-MaxSec', '30') } finally { Pop-Location }
$bound = if ($r.out -match '\[auto\] bound to job (\S+)') { $Matches[1] } else { '' }
Check 'auto-bind: no -JobId binds a job of THIS cwd, never the decoy in another' ($r.code -eq 0 -and $bound -in @($j1.id, $j2.id) -and $bound -ne $jDecoy.id) "bound='$bound' code=$($r.code) $($r.out)"
# fan-out: two fresh jobs, one quick and one slow - the wait must come back with the quick one
$j3 = (& pwsh -NoProfile -File $start -Label 'fan quick' -Command '"f"; Start-Sleep 2; "done"' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$j4 = (& pwsh -NoProfile -File $start -Label 'fan slow' -Command '"f"; Start-Sleep 30' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$t0 = [Diagnostics.Stopwatch]::StartNew()
$r = Run-Wait @('-JobIds', ("$($j3.id),$($j4.id)"), '-EveryS', '0.3', '-MaxSec', '40')
$fanSec = [math]::Round($t0.Elapsed.TotalSeconds, 1)
# The semantic proof is load-independent: the verdict lists the SLOW sibling as still running, so the
# wait came back at the FIRST one (a wall-clock threshold would measure pwsh startup under load).
Check 'fan-out: -JobIds returns when the FIRST finishes (slow sibling still running)' ($r.code -eq 0 -and $r.out -match 'running \(fan slow\)' -and $fanSec -lt 45) "code=$($r.code) ${fanSec}s $($r.out)"
Check 'fan-out: lists every member state' ($r.out -match [regex]::Escape($j3.id) -and $r.out -match [regex]::Escape($j4.id)) $r.out
$j5 = (& pwsh -NoProfile -File $start -Label 'fan all a' -Command '"f"; Start-Sleep 2; "done"' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$j6 = (& pwsh -NoProfile -File $start -Label 'fan all b' -Command '"f"; Start-Sleep 6; "done"' -Cwd $abCwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$t0 = [Diagnostics.Stopwatch]::StartNew()
# 120 s is a hang guard, not a timing claim: until 2026-12-25 the fan-out ignored -MaxSec (this case ran under the
# 10 min -MaxMin), and each member is two pwsh starts plus its command, 10-40 s per start on a loaded box.
$r = Run-Wait @('-JobIds', ("$($j5.id),$($j6.id)"), '-All', '-EveryS', '0.3', '-MaxSec', '120')
$allSec = [math]::Round($t0.Elapsed.TotalSeconds, 1)
Check 'fan-out -All waits for EVERY member (the 6 s one included)' ($r.code -eq 0 -and $allSec -ge 6 -and $r.out -match 'all 2 job') "code=$($r.code) ${allSec}s $($r.out)"
$wakeFile = Join-Path $env:AGENTQ_HOME 'jobs\wake.jsonl'
Check 'wake metric: one wake.jsonl line per verdict' (Test-Path $wakeFile) $wakeFile
$wrows = @(if (Test-Path $wakeFile) { Get-Content $wakeFile | ForEach-Object { $_ | ConvertFrom-Json } })
$ids = @($j1.id, $j2.id, $j3.id, $j4.id, $j5.id, $j6.id, $jDecoy.id)
$mine = @($wrows | Where-Object { $id = "$($_.id)"; @($ids | Where-Object { $id -match [regex]::Escape($_) }).Count -gt 0 })
Check 'wake metric: the fan-out jobs left records' (@($mine | Where-Object { "$($_.id)" -match [regex]::Escape($j3.id) }).Count -ge 1) (($wrows | ConvertTo-Json -Compress))
$late = @($mine | Where-Object { $null -ne $_.wokeAfterMs -and [int]$_.wokeAfterMs -gt 10000 })
Check 'wake metric: no verdict landed more than 10 s after the job end' ($late.Count -eq 0) (($mine | ConvertTo-Json -Compress))
& pwsh -NoProfile -File $jobs kill $j1.id, $j4.id, $jDecoy.id | Out-Null

# --- fan-out: the bound and the members' runners (2026-12-25) -----------------------------------------
# Release full run #1 (9ab1f54b): 'fan-out -All waits for EVERY member' waited 600.6 s under -MaxSec 40. The fan-out
# path took its bound from -MaxMin only, and it read nothing but each member's registry state, so a member whose
# runner had died stayed 'running' until the bound. Planted registry rows keep these cases free of process-start
# races. Each wait runs under a hard cap: a wait that ignores its bound is killed there and fails the check instead
# of hanging the suite.
function Run-WaitCapped([string[]]$a, [int]$capSec) {
  $o = Join-Path $tmp ('wc-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.out')
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process pwsh -ArgumentList (@('-NoProfile', '-File', "`"$wait`"") + $a) -RedirectStandardOutput $o -RedirectStandardError "$o.err" -WindowStyle Hidden -PassThru
  $done = $p.WaitForExit($capSec * 1000)
  if (-not $done) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  $text = (@(Get-Content -LiteralPath $o -ErrorAction SilentlyContinue) + @(Get-Content -LiteralPath "$o.err" -ErrorAction SilentlyContinue)) -join "`n"
  @{ done = $done; code = $(if ($done) { $p.ExitCode } else { $null }); out = $text; sec = [int]$sw.Elapsed.TotalSeconds }
}
$fanDir = Join-Path $env:AGENTQ_HOME 'jobs'; New-Item -ItemType Directory -Force $fanDir | Out-Null
$fanPlanted = [Collections.Generic.List[string]]::new()
function Plant-FanJob([string]$id, [hashtable]$set) {
  $log = Join-Path $tmp "$id.log"; Set-Content -LiteralPath $log -Value 'started'
  $row = @{ id = $id; label = $id; command = 'x'; cwd = $tmp; pid = 0; pidStart = $null; log = $log; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); state = 'running'; ownerPid = $PID; host = 'h' }
  foreach ($k in $set.Keys) { $row[$k] = $set[$k] }
  $row | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $fanDir "$id.json")
  $script:fanPlanted.Add($id)
}
# A member that never ends: its "runner" is this live test process.
Plant-FanJob 'fan-live' @{ pid = $PID; pidStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks }
$r = Run-WaitCapped @('-JobIds', 'fan-live', '-EveryS', '0.2', '-MaxSec', '2') 120
$fanBound = if ($r.out -match 'max ([\d.]+) min') { [double]$Matches[1] } else { -1 }
Check 'fan-out: -MaxSec bounds the wait like the single-job path (TIMEOUT exit 3 at 2 s, not -MaxMin''s 10 min)' ($r.done -and $r.code -eq 3 -and $fanBound -ge 0 -and $fanBound -le 0.05) "done=$($r.done) code=$($r.code) bound=${fanBound}min wall=$($r.sec)s :: $($r.out)"
# -All with one member finished clean and one whose runner is gone without an EXIT line: the gone one is DEAD.
Plant-FanJob 'fan-ok' @{ state = 'done'; exitCode = 0; endedAt = [DateTime]::UtcNow.ToString('o'); pid = 999999; pidStart = 1 }
Plant-FanJob 'fan-dead' @{ pid = 999999; pidStart = 1 }
$r = Run-WaitCapped @('-JobIds', 'fan-ok,fan-dead', '-All', '-EveryS', '0.2', '-MaxSec', '60') 120
Check 'fan-out -All: a member whose runner is gone without an EXIT line ends the wait as FAILED (dead), not at the bound' ($r.done -and $r.code -eq 1 -and $r.out -match 'fan-dead dead') "done=$($r.done) code=$($r.code) wall=$($r.sec)s :: $($r.out)"
# The same evidence as the single-job path: a runner gone after its log says EXIT=0 finished clean.
Plant-FanJob 'fan-exit0' @{ pid = 999999; pidStart = 1 }
Add-Content -LiteralPath (Join-Path $tmp 'fan-exit0.log') -Value 'EXIT=0'
$r = Run-WaitCapped @('-JobIds', 'fan-exit0', '-EveryS', '0.2', '-MaxSec', '60') 120
Check 'fan-out: a runner gone after its log says EXIT=0 counts as done' ($r.done -and $r.code -eq 0 -and $r.out -match 'fan-exit0 done') "done=$($r.done) code=$($r.code) wall=$($r.sec)s :: $($r.out)"
foreach ($id in $fanPlanted) { Remove-Item -LiteralPath (Join-Path $fanDir "$id.json") -Force -ErrorAction SilentlyContinue }

# --- EARLY WAKE: the verdict lands on the job's own end, not on the next tick -------------------------
# Measured on the real MCP path 2026-12-16: a job that ended at 21:57:21.77Z got its verdict 14.2 s
# later (23:57:36 local) because the registry was only re-read on the next 15 s tick -- the bound was
# burned after the work was over. Property pinned here: with -EveryS far larger than the fixture, a
# DONE must land with the marker (~10 s in), NOT at the first tick after it (the old Start-Sleep loop
# answered at the 60 s -MaxSec). The bound is calibrated against the same invocation shape ($base =
# pwsh startup + bound), so a loaded machine reads as a load test, exactly like the check above.
$l7 = Join-Path $tmp 'wake.log'
Set-Content -LiteralPath $l7 -Value 'working'
$w = Start-Writer $l7 "Start-Sleep -Seconds 10`nW 'DONE'`nStart-Sleep 30"
$r = Run-Wait @('-Log', $l7, '-Done', 'DONE', '-Pid', "$($w.Id)", '-EveryS', '120', '-StallSec', '300', '-MaxSec', '60')
Check 'early wake: DONE lands with the marker, not at the next -EveryS 120 tick' ($r.code -eq 0 -and $r.sec -lt ($base + 18)) "code=$($r.code) $([math]::Round($r.sec,1))s (10s marker + wake; the old loop answered at ~60s; baseline $([math]::Round($base,1))s)"
Check 'early wake: the verdict is the marker, not a timeout' ($r.out -match "DONE: marker 'DONE' seen") $r.out
$w | Stop-Process -Force -ErrorAction SilentlyContinue

# --- pid mode: done when the process exits; nonzero exit -> FAILED ----------------------------------
# A non-child process's exit code is readable only through a handle opened while it is still alive, so
# wait-job MUST start before the fixture ends. 700 ms was too short: under load wait-job's own startup
# ate the whole window, the code came back unreadable, and the documented fallback (an unknown code is
# DONE) turned the nonzero check red on a green tree - that is how the land gate of 2026-11-25 20:22
# failed (log: 'waiting on pid 102192' and 'DONE: pid 102192 exited' in the same second). The fixture
# now lives 5 s, and the zero case asserts the code was actually READ ('(exit 0)'), not fallen back to.
$p = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Milliseconds 5000; exit 0' -WindowStyle Hidden -PassThru
$r = Run-Wait @('-Pid', "$($p.Id)", '-EveryS', '0.2', '-MaxSec', '30')
Check 'wait-job -Pid DONE when the process exits 0' ($r.code -eq 0 -and $r.out -match '\(exit 0\)') "code=$($r.code) $($r.out)"
$p = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Milliseconds 5000; exit 4' -WindowStyle Hidden -PassThru
$r = Run-Wait @('-Pid', "$($p.Id)", '-EveryS', '0.2', '-MaxSec', '30')
Check 'wait-job -Pid FAILED when the process exits nonzero' ($r.code -eq 1 -and $r.out -match 'exit code 4') "code=$($r.code) $($r.out)"
# The fallback above, pinned on purpose: with no readable code wait-job reports DONE, never FAILED (a
# guess would be worse). An unreachable pid keeps the check free of process-table races.
$r = Run-Wait @('-Pid', '2147483647', '-EveryS', '0.2', '-MaxSec', '10')
Check 'wait-job -Pid with an unreadable exit code is DONE, not FAILED (documented fallback)' ($r.code -eq 0 -and $r.out -notmatch '\(exit') "code=$($r.code) $($r.out)"

# --- job-start -> registry -> jobs list -> done ------------------------------------------------------
$cwd = Join-Path $tmp 'work'; New-Item -ItemType Directory -Force $cwd | Out-Null
$sw0 = [Diagnostics.Stopwatch]::StartNew()
$o = (& pwsh -NoProfile -File $start -Label 'unit ok' -Command '"hello from job"; $in = [Console]::In.ReadLine(); "stdin-null=$($null -eq $in)"; Start-Sleep 8; Write-Error "to stderr" -ErrorAction Continue; exit 0' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$launchSec = $sw0.Elapsed.TotalSeconds
Check 'job-start returns at once even when its output is captured (no inherited handles)' ($launchSec -lt 7) "$([math]::Round($launchSec,1))s"
$jf = Join-Path $env:AGENTQ_HOME "jobs\$($o.id).json"
Check 'job-start writes the registry json' (Test-Path $jf)
$reg = Get-Content $jf -Raw | ConvertFrom-Json
Check 'registry has pid, pidStart, log, host, ownerPid, state running' ($reg.pid -gt 0 -and $reg.pidStart -and $reg.log.StartsWith("$cwd\.copilot-tmp\jobs\", [StringComparison]::OrdinalIgnoreCase) -and $reg.host -and $reg.ownerPid -gt 0 -and $reg.state -eq 'running') (($reg | ConvertTo-Json -Compress) + " cwd=$cwd")
$lst = (& pwsh -NoProfile -File $jobs list -Json) | ConvertFrom-Json
Check 'jobs list shows the running job' (@($lst | Where-Object { $_.id -eq $o.id -and $_.state -in 'running', 'starting' }).Count -eq 1) (($lst | ConvertTo-Json -Compress))
$r = Run-Wait @('-JobId', $o.id, '-EveryS', '0.3', '-MaxSec', '60')
Check 'wait-job -JobId DONE' ($r.code -eq 0) "code=$($r.code) $($r.out)"
Start-Sleep -Milliseconds 800
$reg = Get-Content $jf -Raw | ConvertFrom-Json
Check 'runner records state done, exitCode 0, endedAt' ($reg.state -eq 'done' -and $reg.exitCode -eq 0 -and $reg.endedAt) (($reg | ConvertTo-Json -Compress))
$logText = Get-Content $reg.log -Raw
Check 'log has stdout + stderr + EXIT=0 + DONE' ($logText -match 'hello from job' -and $logText -match 'to stderr' -and $logText -match '(?m)^EXIT=0' -and $logText -match '(?m)^DONE')
Check 'job command gets an empty stdin (a prompt reads EOF, never blocks)' ($logText -match 'stdin-null=True')
$lst = (& pwsh -NoProfile -File $jobs list -Json) | ConvertFrom-Json
Check 'jobs list shows done' (@($lst | Where-Object { $_.id -eq $o.id -and $_.state -eq 'done' }).Count -eq 1)
$show = (& pwsh -NoProfile -File $jobs show $o.id) -join "`n"
Check 'jobs show prints json + tail' ($show -match '"label": "unit ok"' -and $show -match 'EXIT=0')

# --- priority: the job's command runs below normal by default, so it yields to interactive work ------
$pcmd = '"prio=" + (Get-Process -Id $PID).PriorityClass'
$o = (& pwsh -NoProfile -File $start -Label 'prio default' -Command $pcmd -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$null = Run-Wait @('-JobId', $o.id, '-EveryS', '0.3', '-MaxSec', '60'); Start-Sleep -Milliseconds 500
$pl = Get-Content ((Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($o.id).json") -Raw | ConvertFrom-Json).log) -Raw
Check 'job command inherits BelowNormal priority by default' ($pl -match 'prio=BelowNormal') $pl
$o = (& pwsh -NoProfile -File $start -Label 'prio normal' -Command $pcmd -Cwd $cwd -ExpectedMin 1 -Priority Normal -Json) | ConvertFrom-Json
$null = Run-Wait @('-JobId', $o.id, '-EveryS', '0.3', '-MaxSec', '60'); Start-Sleep -Milliseconds 500
$pl = Get-Content ((Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($o.id).json") -Raw | ConvertFrom-Json).log) -Raw
Check 'job-start -Priority Normal runs the command at Normal' ($pl -match 'prio=Normal') $pl

# failing job -> failed + wait-job exit 1
$o2 = (& pwsh -NoProfile -File $start -Label 'unit fail' -Command '"boom"; exit 7' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$r = Run-Wait @('-JobId', $o2.id, '-EveryS', '0.3', '-MaxSec', '60')
Start-Sleep -Milliseconds 800
$reg2 = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($o2.id).json") -Raw | ConvertFrom-Json
Check 'failing job: wait-job FAILED and registry failed/7' ($r.code -eq 1 -and $reg2.state -eq 'failed' -and $reg2.exitCode -eq 7) "code=$($r.code) state=$($reg2.state) exit=$($reg2.exitCode)"

# -File mode with args
# a job that PRINTS 'EXIT=0' mid-run must not end a -JobId wait (completion comes from the registry)
$o5 = (& pwsh -NoProfile -File $start -Label 'unit echo' -Command '"EXIT=0"; "DONE"; Start-Sleep 4; "really finished"' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
$r = Run-Wait @('-JobId', $o5.id, '-EveryS', '0.3', '-MaxSec', '60')
Check 'wait-job -JobId ignores EXIT=/DONE printed by the job itself' ($r.code -eq 0 -and (Get-Content $o5.log -Raw) -match 'really finished' -and $r.out -match 'finished \(exit 0\)') "code=$($r.code) $($r.out)"
$scr = Join-Path $cwd 'echo.ps1'; Set-Content -LiteralPath $scr -Value 'param($a, $b) "args=$a,$b"'
$o3 = (& pwsh -NoProfile -File $start -Label 'unit file' -File $scr -Cwd $cwd -ExpectedMin 1 -Json x1 'y 2') | ConvertFrom-Json
$r = Run-Wait @('-JobId', $o3.id, '-EveryS', '0.3', '-MaxSec', '60')
Check 'job-start -File with args' ($r.code -eq 0 -and (Get-Content $o3.log -Raw) -match 'args=x1,y 2') "code=$($r.code)"

# --- jobs kill + SUSPECT/DEAD computed states --------------------------------------------------------
$o4 = (& pwsh -NoProfile -File $start -Label 'unit long' -Command '"long"; Start-Sleep 120' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
Start-Sleep 2
$reg4 = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($o4.id).json") -Raw | ConvertFrom-Json
$kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($reg4.pid)" | ForEach-Object ProcessId)
& pwsh -NoProfile -File $jobs kill $o4.id | Out-Null
Start-Sleep -Milliseconds 800
$reg4 = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($o4.id).json") -Raw | ConvertFrom-Json
$alive = @(@($reg4.pid) + $kids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
Check 'jobs kill kills the whole tree and marks killed' ($reg4.state -eq 'killed' -and $alive.Count -eq 0) "state=$($reg4.state) alive=$($alive -join ',')"

# --- jobs kill argument forms: -JobId, positional, several ids, comma list, bad flag, bad id ---------
function Run-Jobs([string[]]$a) {
  $out = @(& pwsh -NoProfile -File $jobs @a 2>&1 | ForEach-Object { "$_" })
  @{ code = $LASTEXITCODE; out = ($out -join "`n") }
}
function Start-Long([string]$label) {
  (& pwsh -NoProfile -File $start -Label $label -Command '"long"; Start-Sleep 120' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
}
function Job-Killed([string]$id) {
  $r = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$id.json") -Raw | ConvertFrom-Json
  $a = @(@($r.pid) | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
  @{ state = $r.state; alive = $a.Count }
}
# (a) -JobId (the form every other tool uses) must work
$k1 = Start-Long 'argform -JobId'; Start-Sleep -Milliseconds 600
$r = Run-Jobs @('kill', '-JobId', $k1.id)
Start-Sleep -Milliseconds 800
$k = Job-Killed $k1.id
Check 'jobs kill -JobId works (named form) and kills the tree' ($r.code -eq 0 -and $k.state -eq 'killed' -and $k.alive -eq 0 -and $r.out -match "killed $([regex]::Escape($k1.id))") "code=$($r.code) state=$($k.state) out=$($r.out)"
# (b) the positional form must keep working
$k2 = Start-Long 'argform positional'; Start-Sleep -Milliseconds 600
$r = Run-Jobs @('kill', $k2.id)
Start-Sleep -Milliseconds 800
$k = Job-Killed $k2.id
Check 'jobs kill <id> positional form still works' ($r.code -eq 0 -and $k.state -eq 'killed' -and $k.alive -eq 0) "code=$($r.code) state=$($k.state)"
# several positional ids in one call
$k3 = Start-Long 'argform multi a'; $k4 = Start-Long 'argform multi b'; Start-Sleep -Milliseconds 600
$r = Run-Jobs @('kill', $k3.id, $k4.id)
Start-Sleep -Milliseconds 1200
$k3r = Job-Killed $k3.id; $k4r = Job-Killed $k4.id
Check 'jobs kill takes several positional ids' ($r.code -eq 0 -and $k3r.state -eq 'killed' -and $k4r.state -eq 'killed' -and $k3r.alive -eq 0 -and $k4r.alive -eq 0) "code=$($r.code) $($k3r.state)/$($k4r.state)"
# one comma/space separated value
$k5 = Start-Long 'argform comma a'; $k6 = Start-Long 'argform comma b'; Start-Sleep -Milliseconds 600
$r = Run-Jobs @('kill', "$($k5.id),$($k6.id)")
Start-Sleep -Milliseconds 1200
$k5r = Job-Killed $k5.id; $k6r = Job-Killed $k6.id
Check 'jobs kill accepts a comma-separated id list' ($r.code -eq 0 -and $k5r.state -eq 'killed' -and $k6r.state -eq 'killed') "code=$($r.code) $($k5r.state)/$($k6r.state)"
# (c) a genuinely unknown flag still fails loudly and names the accepted ones
$r = Run-Jobs @('list', '-Bogus')
Check 'jobs rejects an unknown flag and names the accepted flags' ($r.code -ne 0 -and $r.out -match "unknown argument '-Bogus'" -and $r.out -match '-JobId') "code=$($r.code) out=$($r.out)"
# (d) an unknown id lists the running jobs instead of a bare refusal, and kills nothing
$k7 = Start-Long 'argform live for bad-id'; Start-Sleep -Milliseconds 600
$r = Run-Jobs @('kill', 'no-such-job-xyz')
$helpful = ($r.out -match [regex]::Escape("no job 'no-such-job-xyz'")) -and (($r.out -match [regex]::Escape($k7.id)) -or ($r.out -match 'jobs\.ps1 list'))
Check 'jobs kill on an unknown id lists the running job ids (or how to get them)' ($r.code -eq 2 -and $helpful) "code=$($r.code) out=$($r.out)"
& pwsh -NoProfile -File $jobs kill $k7.id | Out-Null   # the bad-id call must have left it alive
Start-Sleep -Milliseconds 800
$k7r = Job-Killed $k7.id
Check 'a bad-id kill does not touch a running job' ($k7r.state -eq 'killed') "state=$($k7r.state)"

# DEAD: registry says running, pid gone, no EXIT marker
$deadId = 'dead-0001'; $deadLog = Join-Path $cwd 'dead.log'; Set-Content -LiteralPath $deadLog -Value 'partial'
@{ id = $deadId; label = 'ghost'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $deadLog; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-3).ToString('o'); state = 'running'; ownerPid = 999999; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\$deadId.json")
# SUSPECT: live pid (this test), runtime > 2x expected
$susId = 'sus-0001'; $susLog = Join-Path $cwd 'sus.log'; Set-Content -LiteralPath $susLog -Value 'x'
@{ id = $susId; label = 'slow'; command = 'x'; cwd = $cwd; pid = $PID; pidStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks; log = $susLog; expectedMin = 0.01; startedAt = [DateTime]::UtcNow.AddMinutes(-2).ToString('o'); state = 'running'; ownerPid = $PID; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\$susId.json")
$lst = (& pwsh -NoProfile -File $jobs list -Json) | ConvertFrom-Json
Check 'jobs list computes DEAD (pid gone, no EXIT marker)' (@($lst | Where-Object { $_.id -eq $deadId -and $_.state -eq 'dead' }).Count -eq 1)
Check 'jobs list computes SUSPECT (runtime > 2x expected)' (@($lst | Where-Object { $_.id -eq $susId -and $_.state -eq 'suspect' }).Count -eq 1)

# --- a MALFORMED registry timestamp must NOT kill a read verb (2026-12-01) ---------------------------
# The 2026-11-29 crash class reached the JOB REGISTRY too: a stash stamp (`20261123-045110`), a truncated
# time - ONE bad `startedAt`/`endedAt` made ConvertTo-JobUtc throw "String '...' was not recognized as a
# valid DateTime" straight out of the read verb, so `jobs list`/`show`, the `reap`/`orphans` reconcile and
# the agentq-sync mirror all died on a single bad row (reproduced 2026-12-01 against this checkout). The
# value must be listed (its age simply unknown), never fatal. MUTATION control: revert ConvertTo-JobUtc's
# try/catch (agentq-jobs-lib.ps1) and the three checks below go red with the exact incident string.
$badTs = '20261123-045110'
@{ id = 'bad-ts-0001'; label = 'bad-timestamp job'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $deadLog; expectedMin = 1; startedAt = $badTs; endedAt = $badTs; state = 'done'; exitCode = 0; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME 'jobs\bad-ts-0001.json')
$r = Run-Jobs @('list')
Check 'jobs list survives a malformed registry timestamp (no DateTime throw)' ($r.code -eq 0 -and $r.out -notmatch 'valid DateTime') "code=$($r.code) out=$($r.out)"
Check 'jobs list still shows the malformed-timestamp job (listed, its age unknown)' ($r.out -match 'bad-ts-0001') "out=$($r.out)"
$r = Run-Jobs @('show', 'bad-ts-0001')
Check 'jobs show survives a malformed registry timestamp' ($r.code -eq 0 -and $r.out -notmatch 'valid DateTime') "code=$($r.code) out=$($r.out)"
$r = Run-Jobs @('reap', '-WhatIf')
Check 'jobs reap survives a malformed registry timestamp' ($r.code -eq 0 -and $r.out -notmatch 'valid DateTime') "code=$($r.code) out=$($r.out)"
$lstBad = (& pwsh -NoProfile -File $jobs list -Json) | ConvertFrom-Json
Check 'jobs list -Json survives a malformed registry timestamp (the hub/agentq-sync reader)' (@($lstBad | Where-Object { $_.id -eq 'bad-ts-0001' }).Count -eq 1) "ids=$(($lstBad | ForEach-Object { $_.id }) -join ',')"

$orph = (& pwsh -NoProfile -File $jobs orphans -Json) | ConvertFrom-Json
Check 'jobs orphans lists DEAD registry jobs (report only)' (@($orph | Where-Object { $_.kind -eq 'job-dead' -and $_.name -eq $deadId }).Count -eq 1)
$r = Run-Wait @('-JobId', $deadId, '-EveryS', '0.2', '-MaxSec', '10')
Check 'wait-job on a DEAD job returns FAILED' ($r.code -eq 1) "code=$($r.code)"
# prune: finished > 7 days removed, recent kept
$oldId = 'old-0001'
@{ id = $oldId; label = 'old'; command = 'x'; cwd = $cwd; pid = 1; log = $deadLog; startedAt = [DateTime]::UtcNow.AddDays(-9).ToString('o'); endedAt = [DateTime]::UtcNow.AddDays(-9).ToString('o'); state = 'done'; exitCode = 0 } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\$oldId.json")
& pwsh -NoProfile -File $jobs prune | Out-Null
Check 'jobs prune removes finished > 7 days, keeps recent' (-not (Test-Path (Join-Path $env:AGENTQ_HOME "jobs\$oldId.json")) -and (Test-Path $jf))

# --- jobs reap: reconcile the registry with reality (dead/recycled pid -> dead; live untouched) --------
$reapLog = Join-Path $cwd 'reap.log'; Set-Content -LiteralPath $reapLog -Value 'x'
@{ id = 'reap-dead'; label = 'zombie'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $reapLog; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-5).ToString('o'); state = 'running'; ownerPid = 999999; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-dead.json")
$live = (& pwsh -NoProfile -File $start -Label 'reap live' -Command 'Start-Sleep 30' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
Start-Sleep -Milliseconds 500
$rj = (& pwsh -NoProfile -File $jobs reap -Json) | ConvertFrom-Json
Check 'jobs reap reports the dead-pid running job' (@($rj | Where-Object { $_.id -eq 'reap-dead' }).Count -eq 1)
Check 'jobs reap never lists the live job' (@($rj | Where-Object { $_.id -eq $live.id }).Count -eq 0)
$rd = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-dead.json") -Raw | ConvertFrom-Json
Check 'jobs reap marks dead + endedAt + reapedBy' ($rd.state -eq 'dead' -and $rd.endedAt -and $rd.reapedBy)
$rl = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($live.id).json") -Raw | ConvertFrom-Json
Check 'jobs reap leaves the live job running' ($rl.state -eq 'running')
# -WhatIf prints the change but writes nothing
@{ id = 'reap-wi'; label = 'zombie2'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $reapLog; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-5).ToString('o'); state = 'running'; ownerPid = 999999; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-wi.json")
$wiOut = (& pwsh -NoProfile -File $jobs reap -WhatIf) -join "`n"
$rwi = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-wi.json") -Raw | ConvertFrom-Json
Check 'jobs reap -WhatIf writes nothing' ($rwi.state -eq 'running' -and $wiOut -match 'would reap')
# a recycled pid (alive, but a different start time) is dead too
@{ id = 'reap-recycle'; label = 'recycled'; command = 'x'; cwd = $cwd; pid = $PID; pidStart = 1; log = $reapLog; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-5).ToString('o'); state = 'running'; ownerPid = $PID; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-recycle.json")
& pwsh -NoProfile -File $jobs reap | Out-Null
$rrc = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\reap-recycle.json") -Raw | ConvertFrom-Json
Check 'jobs reap treats a recycled pid as dead' ($rrc.state -eq 'dead')

# --- ADR 0026: a dead job names its CAUSE; the state stays `dead` (the hub takes exactly six states) -------------
# Measured 2026-12-26: every tool-call shell of the Copilot app runs in its OWN kill-on-close job object held by the
# session's copilot.exe, a job-start runner stays in it, and the 05:58Z app restart killed two KI-36 jobs that then
# read as a bare `dead` - indistinguishable from a crash. job-start records the host; readers and reapers name it.
# (`jobs orphans -Kill` is deliberately not driven here: it scans the WHOLE machine and could kill real processes.)
$dcLog = Join-Path $cwd 'dc.log'; Set-Content -LiteralPath $dcLog -Value 'partial output'
(Get-Item -LiteralPath $dcLog).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-2)
function Plant-DcJob([string]$id, [hashtable]$extra) {
  $row = @{ id = $id; label = "cause $id"; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $dcLog; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-3).ToString('o'); state = 'running'; ownerPid = 999999; host = 'h' }
  foreach ($k in $extra.Keys) { $row[$k] = $extra[$k] }
  $row | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME "jobs\$id.json")
}
function Get-DcView([string]$id) { @((& pwsh -NoProfile -File $jobs list -All -Json) | ConvertFrom-Json | Where-Object { $_.id -eq $id }) | Select-Object -First 1 }
# (a) the recorded host is alive -> the runner died on its own: `unknown`, and the evidence says the host lives
$fakeHost = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -WindowStyle Hidden -PassThru
Start-Sleep -Milliseconds 300
Plant-DcJob 'dc-host' @{ hostPid = $fakeHost.Id; hostStart = $fakeHost.StartTime.ToUniversalTime().Ticks; hostName = 'pwsh'; jobScope = 'kill-on-close'; bootAt = [DateTime]::UtcNow.AddDays(-2).ToString('o') }
$v = Get-DcView 'dc-host'
Check 'ADR 0026: a dead job whose recorded host still lives is cause unknown (state stays dead)' ($v.state -eq 'dead' -and $v.deadCause -eq 'unknown' -and "$($v.deadEvidence)" -match 'still alive') "state=$($v.state) cause=$($v.deadCause) ev=$($v.deadEvidence)"
# (b) the host is gone -> `host-exit`, naming the host and the kill-on-close job object
$fakeHost | Stop-Process -Force; $fakeHost.WaitForExit(10000) | Out-Null
$v = Get-DcView 'dc-host'
Check 'ADR 0026: the recorded host gone -> cause host-exit, evidence names the host and its kill-on-close job' ($v.state -eq 'dead' -and $v.deadCause -eq 'host-exit' -and "$($v.deadEvidence)" -match "agent host pwsh $($fakeHost.Id) exited" -and "$($v.deadEvidence)" -match 'kill-on-close') "cause=$($v.deadCause) ev=$($v.deadEvidence)"
$tbl = (Run-Jobs @('list', '-All')).out
Check 'ADR 0026: jobs list shows DEAD[host-exit]' ($tbl -match 'DEAD\[host-exit\]') $tbl
$show = (Run-Jobs @('show', 'dc-host')).out
Check 'ADR 0026: jobs show names the cause and says re-run it' ($show -match 'cause: host-exit' -and $show -match 're-run it') $show
$rw = Run-Wait @('-JobId', 'dc-host', '-EveryS', '0.2', '-MaxSec', '10')
Check 'ADR 0026: wait-job on a host-killed job fails DEAD and names the cause' ($rw.code -eq 1 -and $rw.out -match 'DEAD' -and $rw.out -match 'cause: host-exit' -and $rw.out -match 're-run it') "code=$($rw.code) out=$($rw.out)"
# (c) the reaper persists the cause and journals ONE job-dead line with an ISO-8601 UTC ts
& pwsh -NoProfile -File $jobs reap | Out-Null
$rec = Get-Content (Join-Path $env:AGENTQ_HOME 'jobs\dc-host.json') -Raw | ConvertFrom-Json
Check 'ADR 0026: jobs reap stores dead + deadCause + deadEvidence' ($rec.state -eq 'dead' -and $rec.deadCause -eq 'host-exit' -and "$($rec.deadEvidence)" -match 'exited' -and $rec.reapedBy) ($rec | ConvertTo-Json -Compress)
$jfDc = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
function Get-DcJournal { @(if (Test-Path -LiteralPath $jfDc) { Get-Content -LiteralPath $jfDc | Where-Object { $_ -match '"event":"job-dead"' } | ForEach-Object { $_ | ConvertFrom-Json -DateKind String } | Where-Object { $_.job -eq 'dc-host' } }) }
$jd = @(Get-DcJournal)
$isoOk = $jd.Count -eq 1 -and "$($jd[0].ts)" -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
Check 'ADR 0026: one job-dead journal line, cause host-exit, ts ISO-8601 UTC' ($isoOk -and $jd[0].cause -eq 'host-exit' -and $jd[0].lastOutputAt) "lines=$($jd.Count) $(($jd | ConvertTo-Json -Compress))"
& pwsh -NoProfile -File $jobs reap | Out-Null
Check 'ADR 0026: a second reap journals nothing more (a job is journalled once)' (@(Get-DcJournal).Count -eq 1) "lines=$(@(Get-DcJournal).Count)"
# (d) a reaped job whose log has the EXIT line FINISHED: stored done/failed with that code, never dead
$exLog = Join-Path $cwd 'dc-exit.log'; Set-Content -LiteralPath $exLog -Value "work`nEXIT=3`nDONE"
Plant-DcJob 'dc-exited' @{ log = $exLog }
& pwsh -NoProfile -File $jobs reap | Out-Null
$rex = Get-Content (Join-Path $env:AGENTQ_HOME 'jobs\dc-exited.json') -Raw | ConvertFrom-Json
Check 'ADR 0026: a reaped job with an EXIT line is stored failed(3), not dead' ($rex.state -eq 'failed' -and $rex.exitCode -eq 3 -and -not $rex.deadCause) ($rex | ConvertTo-Json -Compress)
# (e) the rules, judged in-process with the evidence stubbed (deterministic on any box)
. (Join-Path $Bin 'agentq-jobs-lib.ps1')
$dcStarted = [DateTime]::UtcNow.AddMinutes(-30)
$env:AGENTQ_JOB_BOOT_AT = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
$c = Get-JobDeathCause @{ startedAt = $dcStarted.ToString('o'); hostPid = $PID; hostStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks; hostName = 'pwsh' } $dcStarted.AddMinutes(1)
Remove-Item Env:AGENTQ_JOB_BOOT_AT
Check 'ADR 0026: a boot after the job started -> host-reboot' ($c.cause -eq 'host-reboot' -and $c.evidence -match 'booted') "$($c.cause): $($c.evidence)"
function Get-JobLiveHosts([string[]]$Names) { @([pscustomobject]@{ id = 4242; name = 'copilot'; start = [DateTime]::UtcNow.AddMinutes(-10) }) }
$c = Get-JobDeathCause @{ startedAt = $dcStarted.ToString('o') } $dcStarted.AddMinutes(2)
Check 'ADR 0026: an older record (no host) whose every live host started after its last output -> host-exit-inferred' ($c.cause -eq 'host-exit-inferred' -and $c.evidence -match 'copilot 4242') "$($c.cause): $($c.evidence)"
function Get-JobLiveHosts([string[]]$Names) { @([pscustomobject]@{ id = 4243; name = 'copilot'; start = [DateTime]::UtcNow.AddHours(-2) }) }
$c = Get-JobDeathCause @{ startedAt = $dcStarted.ToString('o') } $dcStarted.AddMinutes(2)
Check 'ADR 0026: a live host older than the last output -> unknown (no inference)' ($c.cause -eq 'unknown') "$($c.cause): $($c.evidence)"
function Get-JobLiveHosts([string[]]$Names) { @() }
$c = Get-JobDeathCause @{ startedAt = $dcStarted.ToString('o') } $dcStarted.AddMinutes(2)
Check 'ADR 0026: no live host at all -> unknown' ($c.cause -eq 'unknown') "$($c.cause)"
# (f) job-start records the host: the nearest AGENT-HOST ancestor (here this suite's pwsh, named through the env list)
$env:AGENTQ_JOB_HOST_NAMES = 'pwsh'
$hs = (& pwsh -NoProfile -File $start -Label 'dc host capture' -Command '"x"' -Cwd $cwd -ExpectedMin 1 -Json) | ConvertFrom-Json
Remove-Item Env:AGENTQ_JOB_HOST_NAMES
$hr = Get-Content (Join-Path $env:AGENTQ_HOME "jobs\$($hs.id).json") -Raw | ConvertFrom-Json
Check 'ADR 0026: job-start records hostPid (the nearest host ancestor, not itself), hostStart, jobScope, bootAt' ($hr.hostPid -eq $PID -and $hr.hostStart -and $hr.hostName -eq 'pwsh' -and $hr.jobScope -in 'kill-on-close', 'job', 'none', 'unknown' -and $hr.bootAt) ($hr | Select-Object hostPid, hostStart, hostName, jobScope, bootAt | ConvertTo-Json -Compress)
# (g) one host-name list in two files: the jobs library's default is agentq.ps1's AgentHostNames
$aqNames = [regex]::Match((Get-Content -LiteralPath $aq -Raw), '(?m)^\$script:AgentHostNames = (@\(.*\))').Groups[1].Value
$jlNames = [regex]::Match((Get-Content -LiteralPath (Join-Path $Bin 'agentq-jobs-lib.ps1') -Raw), '(?m)^\$script:JobHostNamesDefault = (@\(.*\))').Groups[1].Value
Check 'ADR 0026: the jobs host-name list equals agentq.ps1 AgentHostNames' ($aqNames -and $aqNames -eq $jlNames) "agentq=$aqNames jobs=$jlNames"
& pwsh -NoProfile -File $jobs kill $live.id | Out-Null

# --- agentq-sync payload carries jobs[] in the contract shape ---------------------------------------
# Regression 2026-11-25: a stored state outside the gateway vocabulary ('stopped', hand-written into
# jobs/*.json by an older tool) used to be pushed verbatim; the gateway rejected the WHOLE push and the
# hub mirror sat dead for 24 h. These three rows prove Get-JobView normalises into the vocabulary.
$nol = Join-Path $tmp 'legacy-no-log.txt'
@{ id = 'legacy-stopped'; label = 'legacy stopped state'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $nol; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-20).ToString('o'); endedAt = [DateTime]::UtcNow.AddMinutes(-19).ToString('o'); exitCode = -1; state = 'stopped'; ownerPid = 999999; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME 'jobs\legacy-stopped.json')
@{ id = 'legacy-stopped-exit'; label = 'legacy stopped with a recorded exit code'; command = 'x'; cwd = $cwd; pid = 999999; pidStart = 1; log = $nol; expectedMin = 1; startedAt = [DateTime]::UtcNow.AddMinutes(-20).ToString('o'); endedAt = [DateTime]::UtcNow.AddMinutes(-19).ToString('o'); exitCode = 3; state = 'stopped'; ownerPid = 999999; host = 'h' } | ConvertTo-Json | Set-Content (Join-Path $env:AGENTQ_HOME 'jobs\legacy-stopped-exit.json')
$env:AGENTQ_SYNC_STATE = Join-Path $tmp 'sync-state.json'
$env:AGENTQ_SYNC_DUMP = Join-Path $tmp 'sync-body.json'
# daemon health: the default daemon (git-autosync) is pointed at a fake so the dry-run never runs the
# real tool (which would scan the configured repos and touch real state); the payload stays deterministic.
$fakeDaemon = Join-Path $tmp 'fake-git-autosync.ps1'
$fakeRec = '{"name":"git-autosync","at":"2026-01-01T00:00:00Z","verdict":"warn","okCount":2,"warnCount":1,"failCount":0,"lines":["WARN x"],"failStreak":0,"history":[]}'
[IO.File]::WriteAllText($fakeDaemon, "'" + $fakeRec.Replace("'", "''") + "'`n")
$env:AGENTQ_GIT_AUTOSYNC = $fakeDaemon
$d = (& pwsh -NoProfile -File $sync -Once -DryRun) -join ' '
$body = Get-Content $env:AGENTQ_SYNC_DUMP -Raw | ConvertFrom-Json
$sj = @($body.jobs | Where-Object { $_.id -eq $o.id })
# placement names where the job ran (cloud:<ws> / local / an empty string that must NOT be read as
# local). It is part of the frozen sync contract since 2026-11-25, so the exact-field check owns it.
$keys = 'id,label,command,cwd,repo,host,placement,pid,state,exitCode,expectedMin,startedAt,endedAt,lastOutputAt,log' -split ','
Check 'agentq-sync -DryRun counts jobs' ($d -match 'jobs=\d+') $d
Check 'sync jobs[] entry has exactly the contract fields' ($sj.Count -eq 1 -and -not (Compare-Object $keys @($sj[0].PSObject.Properties.Name))) (($sj | ConvertTo-Json -Compress))
Check 'sync jobs[] carries computed state (dead/suspect)' (@($body.jobs | Where-Object { $_.id -eq $deadId -and $_.state -eq 'dead' }).Count -eq 1)
Check 'sync jobs[] normalises an out-of-vocabulary state to killed' (@($body.jobs | Where-Object { $_.id -eq 'legacy-stopped' -and $_.state -eq 'killed' }).Count -eq 1) (($body.jobs | Where-Object { $_.id -eq 'legacy-stopped' } | ConvertTo-Json -Compress))
Check 'sync jobs[] uses a real recorded exit code for an out-of-vocabulary state' (@($body.jobs | Where-Object { $_.id -eq 'legacy-stopped-exit' -and $_.state -eq 'failed' }).Count -eq 1)
Check 'every pushed job state is inside the gateway vocabulary' (@($body.jobs | Where-Object { "$($_.state)" -notin 'running', 'done', 'failed', 'killed', 'suspect', 'dead' }).Count -eq 0) (@($body.jobs | Where-Object { "$($_.state)" -notin 'running', 'done', 'failed', 'killed', 'suspect', 'dead' } | ConvertTo-Json -Compress))
Check 'agentq-sync -DryRun counts daemons' ($d -match 'daemons=1') $d
Check 'sync payload carries daemons[] in the frozen shape' (@($body.daemons).Count -eq 1 -and $body.daemons[0].name -eq 'git-autosync' -and $body.daemons[0].verdict -eq 'warn' -and @($body.daemons[0].history).Count -eq 1) (($body.daemons | ConvertTo-Json -Compress))
Check 'daemon record written under coord/daemons' (Test-Path (Join-Path $env:AGENTQ_HOME 'daemons\git-autosync.json'))
Remove-Item Env:AGENTQ_SYNC_DUMP, Env:AGENTQ_SYNC_STATE, Env:AGENTQ_GIT_AUTOSYNC

# --- run-build: defaults + isolated child -------------------------------------------------------------
$pa = [System.Management.Automation.Language.Parser]::ParseFile($rb, [ref]$null, [ref]$null).ParamBlock.Parameters
$def = { param($n) "$(($pa | Where-Object { $_.Name.VariablePath.UserPath -eq $n }).DefaultValue)" }
Check 'run-build -TimeoutMin default is 240' ((& $def 'TimeoutMin') -eq '240') (& $def 'TimeoutMin')
Check 'run-build has -WedgeMin default 10' ((& $def 'WedgeMin') -eq '10') (& $def 'WedgeMin')
$rbText = Get-Content $rb -Raw
Check 'run-build child is hidden with stdin from an empty file (no shared console)' ($rbText -match '-WindowStyle Hidden' -and $rbText -match '-RedirectStandardInput \$stdinEmpty' -and $rbText -notmatch 'ComSpec[^\r\n]*-NoNewWindow')
# real run: the child must not block on a prompt (stdin is empty) and must not share our console
$repo = Join-Path $tmp 'rbrepo'; New-Item -ItemType Directory -Force $repo | Out-Null
git -C $repo init -q -b main; git -C $repo config user.email t@t; git -C $repo config user.name t
$env:RUN_BUILD_NO_AGENTQ = '1'
$rbOut = @(& pwsh -NoProfile -File $rb -Command 'echo built & set /p x=never-answered & echo after-prompt' -Root $repo 2>&1 | ForEach-Object { "$_" }) -join "`n"
$rbCode = $LASTEXITCODE
Remove-Item Env:RUN_BUILD_NO_AGENTQ
Check 'run-build child with a prompt finishes (stdin = empty file)' ($rbCode -eq 0 -and $rbOut -match 'built' -and $rbOut -match 'after-prompt') "code=$rbCode $rbOut"

# --- WEDGED: run-build writes <ticket>.wedged, agentq status shows WEDGED ----------------------------
# CAUSAL (2026-12-24): the silent child was `ping -n 30` - a 29 s window. Under a loaded pool (-Parallel 8, 99 %
# CPU) the chain's start-up, run-build's first process sweep (5-12 s under load, subtracted from the silence by
# design) and the 3 s verdict used most of it, each `agentq status` poll cost seconds, and the run ended before
# a poll saw the marker (the full run's last status read 'QUEUES: idle'). The child now stays silent far longer
# than the poll deadline, the poll stops as soon as the verdict is seen (or the holder is gone), and the test
# kills the tree itself. The assertion is unchanged; only the race against a fixed timer is gone.
$rbs = Join-Path $tmp 'rb-wedge.ps1'
Set-Content -LiteralPath $rbs -Value "& '$rb' -Command 'echo start & ping -n 601 127.0.0.1 >nul' -Root '$repo' -WedgeMin 0.05"
$h = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $aq, 'run', '-Resource', 'build', '-Purpose', 'wedge-test', '-MinFreeGB', '0', '-Repo', $repo, '--', 'pwsh', '-NoProfile', '-File', $rbs) -WorkingDirectory $repo -WindowStyle Hidden -PassThru
$seen = $false; $st = ''
$wedgeDeadline = (Get-Date).AddSeconds(300)
while (-not $seen -and (Get-Date) -lt $wedgeDeadline -and -not $h.HasExited) {
  Start-Sleep -Milliseconds 500
  $st = (& pwsh -NoProfile -File $aq status -Repo $repo) -join "`n"
  $seen = $st -match 'WEDGED\(\d+m\)'
}
Check 'agentq status shows WEDGED for a holder whose build log went silent' $seen "holderExited=$($h.HasExited) :: $st"
$wf = @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'queues') -Recurse -Filter '*.wedged' -File -ErrorAction SilentlyContinue)
Check 'wedged sidecar names the build log' ($wf.Count -ge 1 -and ((Get-Content $wf[0].FullName -Raw) -match 'build-logs'))
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match [regex]::Escape($rbs) -or $_.CommandLine -match 'ping -n 601 127\.0\.0\.1' } | ForEach-Object { & taskkill.exe /T /F /PID $_.ProcessId 2>&1 | Out-Null }
$h | Stop-Process -Force -ErrorAction SilentlyContinue
$h.WaitForExit(10000) | Out-Null
Start-Sleep 1
& pwsh -NoProfile -File $aq sweep | Out-Null  # reaps the dead holder (status only reads since ADR 0009 stage 0)
$left = @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'queues') -Recurse -Filter '*.wedged' -File -ErrorAction SilentlyContinue)
Check 'reaping the holder removes the wedged sidecar' ($left.Count -eq 0) ($left.FullName -join ',')

Remove-Item Env:AGENTQ_HOME, Env:AGENTQ_NO_SIGNAL, Env:AGENTQ_SESSION
cmd /c rmdir /s /q "`"$tmp`"" 2>$null
if ($fail) { Write-Host "test-jobs: $fail failure(s)"; exit 1 } else { Write-Host 'test-jobs: all passed'; exit 0 }
