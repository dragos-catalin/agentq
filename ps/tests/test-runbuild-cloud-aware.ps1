# Cloud-aware run-build (devcloud DC-037 follow-up, 2026-11-26).
#
# Two defects this suite pins:
#
#   1. run-build.ps1 re-enters the queue with `agentq run -Resource <class>` and forwarded NO placement
#      flag, so a build that really delegates to the cloud still took a LOCAL `build` (cap 1) +
#      `build:machine` (cap 2) ticket, and the decision always came from the `local` default. The fix
#      forwards the caller's intent as `-Where <value>` (explicit -Where wins, else the inherited
#      AGENTQ_WHERE), and keeps the old behaviour when neither is set.
#
#   2. run-build.ps1's wedge watch marked a run WEDGED after -WedgeMin of no output. A cloud-bound run
#      does its real work on a VM and legitimately emits NO local output, so 0 output is not a wedge.
#      Measured 2026-11-26: a land pre-gate sat 10 min with 0 local output, WEDGED was written, and the
#      wrapper held its tickets for 2-4.6 h; eight such tickets jammed the machine's build lanes.
#
# Contract stated here (all four are asserted):
#   * the effective placement reaches the `agentq run` argv as `-Where`;
#   * a cloud-bound run (param `-Where cloud`, env `AGENTQ_WHERE=cloud`, or resolved-placement env
#     `AGENTQ_PLACEMENT=cloud`) does NOT get `<ticket>.wedged` written;
#   * a LOCAL run DOES, and it is CLEARED when output resumes;
#   * the default (no -Where, no env) is unchanged (still local, still wedges).
#
# It drives the REAL script and takes NO queue ticket: the `agentq run` argv is observed with a FAKE
# agentq at `$env:USERPROFILE\.copilot\bin\agentq.ps1` (recording argv, running nothing), and the wedge
# cases set RUN_BUILD_NO_AGENTQ=1 so the script goes straight to lock+run with a real child command.
# Exit 1 on any failure.
# -Only w|h runs one section only: the w cases take ~9 min (each polls a 40 s child), the h cases ~1 min,
# so iterating on the hard-wedge half costs a minute instead of ten. Empty (default) = every section.
param([string]$RunBuild = (Join-Path $PSScriptRoot '..\hooks\run-build.ps1'), [string]$Only = '')
$ErrorActionPreference = 'Stop'
$RunBuild = (Resolve-Path -LiteralPath $RunBuild).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqrb-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
if ($tmp -match '\s') { Write-Host "FAIL temp path has whitespace: $tmp" -ForegroundColor Red; exit 1 }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

# A throwaway repo (the resource leaf IS the repo name) with a unique leaf.
$leaf = 'aqrb-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$repo = Join-Path $tmp $leaf
git init -q -b main $repo 2>$null
[IO.File]::WriteAllText("$repo\a.txt", "a`n")

# ---- helpers: the child command written once, invoked by path (no quotes in the -Command string) ----
# Prewarm: the FIRST pwsh started by this suite pays the cold-start cost (several seconds on a
# loaded box). Its CPU is the child's own startup, which the wedge watch correctly reads as work, so
# a cold first case moves its verdict several seconds later than a warm one and can fall outside the
# poll window -- the measured w1 failure (build log with no WEDGED line AND no exit line = killed
# while still waiting). Pay that cost once, here, outside every measurement.
$null = & pwsh -NoProfile -Command 'exit' 2>&1
$quiet = Join-Path $tmp 'quiet.ps1'
# A warm-up line, then 40 s of silence. Two independent reasons, both measured:
#  * the warm-up ANCHORS the silence clock. run-build starts its watch only after its init process-tree
#    sweep (0.2 s warm, 5-12.8 s under load, and on a 200-process box long enough to swallow a whole
#    25 s child: that is exactly how w1 failed on 2026-11-26 with Seen=False and NO marker at all).
#    Everything the child printed before the loop began is read on the loop's first iteration and
#    resets the clock there, so the silence is measured from a moment the watch actually observed.
#  * 40 s, not 25 s, so a slow sweep still leaves far more than -WedgeMin (3 s) of watched silence.
[IO.File]::WriteAllText($quiet, "Write-Output 'warming'`nStart-Sleep -Seconds 40`n")
$resume = Join-Path $tmp 'resume.ps1'
[IO.File]::WriteAllText($resume, @'
# TWO 25 s silence phases, not one 12 s phase. The verdict needs -WedgeMin (3 s) of silence measured
# from the moment run-build's watch starts, and that watch starts only after its init process-tree
# sweep -- measured 0.2 s warm, 5-12.8 s under load (2026-11-26). With 12 s of silence the case was a
# race against that sweep: when the sweep ran long, the child's 'resumed' line was already waiting when
# the loop began, the first iteration read it as output ('outGrew'), no marker was ever written and the
# case failed with Seen=False (measured w6, 3 runs out of 3, while the same wrapper passed standalone
# with seen=9.3 s). A second silence phase after the first 'resumed' line removes the race: whichever
# way it goes, the watch sees a full silence phase with the output still to come, and a later clearance.
Start-Sleep -Seconds 25
Write-Output 'resumed'
Start-Sleep -Seconds 25
Write-Output 'resumed2'
for ($i = 0; $i -lt 10; $i++) { Write-Output ('tick ' + $i); Start-Sleep -Milliseconds 500 }
'@)

# A child that BURNS CPU while silent: a slow build, not a wedge. It must never be killed, and never be marked
# WHILE it burns (h2). ~30 s, then exits 0 on its own. It records, beside itself, when the burn ran and the CPU it
# took, so h2 judges the marker against the burn's own clock and can prove the fixture really burned.
$burn = Join-Path $tmp 'burn.ps1'
[IO.File]::WriteAllText($burn, @'
$s = [DateTime]::UtcNow
# FIRST statement: the burn has begun. A tree killed before this line existed was idle and silent (a process start on
# this box takes 10-40 s at times), which run-build is right to kill; one killed after it was killed while BURNING.
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'burn-start.json'), (@{ start = $s.ToString('o') } | ConvertTo-Json -Compress))
# The fixture must BURN to prove anything, so it takes Normal priority for ITSELF: run-build runs its child - and so
# this process - BelowNormal, and on a box at 100 % CPU (release full run #7, serial; a WSL VM alone took ~6 cores)
# the BelowNormal burner got 4.2 s CPU in a 30.5 s burn, which judges nothing. run-build and its watch keep the
# priority the product gives them; only the fixture's own share of the box changes.
try { [Diagnostics.Process]::GetCurrentProcess().PriorityClass = [Diagnostics.ProcessPriorityClass]::Normal } catch { }
$t = $s.AddSeconds(30)
$x = 0.0
# The burner's OWN CPU trace, every ~250 ms (its clock, its CPU): h2 asks it whether it really burned in the seconds
# before a marker. A process this box starves (run-build runs the child BelowNormal; the box reads ~90 % busy at
# times) is idle by run-build's rule, and a marker then is the rule working, not a missed burn.
$me = [Diagnostics.Process]::GetCurrentProcess()
$tr = Join-Path $PSScriptRoot 'burn-trace.txt'
$next = $s
while (($now = [DateTime]::UtcNow) -lt $t) {
  $x = [Math]::Sqrt($x + 1.0)
  # appended as it goes, so the trace survives a kill
  if ($now -ge $next) { $me.Refresh(); [IO.File]::AppendAllText($tr, "$($now.ToString('o')) $([Math]::Round($me.TotalProcessorTime.TotalSeconds, 3).ToString([Globalization.CultureInfo]::InvariantCulture))`n"); $next = $now.AddMilliseconds(250) }
}
$cpu = [Diagnostics.Process]::GetCurrentProcess().TotalProcessorTime.TotalSeconds
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'burn-times.json'), (@{ start = $s.ToString('o'); end = [DateTime]::UtcNow.ToString('o'); cpu = $cpu } | ConvertTo-Json -Compress))
exit 0
'@)

# WEDGES, resumes, WEDGES again, resumes and finishes -- all inside ONE hard window, so it pins that the
# hard clock is reset by the same resume that clears the marker. 8 s silent (marker at ~3 s), a line,
# 5 s silent (marker again), a line, then ticks so the run can finish instead of wedging a third time.
$resumeShort = Join-Path $tmp 'resumeshort.ps1'
[IO.File]::WriteAllText($resumeShort, @'
# The child's OWN timeline, one line per event, appended at once so a kill cannot lose it (resume-times.txt): h3 asks it
# whether a kill came while the child was still inside a designed silence (premature: a run-build verdict) or after the
# child itself overran one (starved by this box: idle and silent by run-build's own rule). It prints `started` first so
# run-build's silence clock starts at the child's real start, not at a process start that takes 10-40 s here at times,
# and it sleeps in 0.5 s steps with a heartbeat mark (no output, no CPU to speak of) so its last mark dates its death.
$tl = Join-Path $PSScriptRoot 'resume-times.txt'
function Mark([string]$e) { [IO.File]::AppendAllText($tl, "$e $([DateTime]::UtcNow.ToString('o'))`n") }
function Quiet([double]$sec) { $until = [DateTime]::UtcNow.AddSeconds($sec); while ([DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; Mark 'hb' } }
# Normal priority for ITSELF, like the h2 burner: the child must keep its own schedule to be judged, and a BelowNormal
# child (run-build's priority, inherited) overran its silences in all 3 attempts on a box at 100 % CPU (2026-12-25).
try { [Diagnostics.Process]::GetCurrentProcess().PriorityClass = [Diagnostics.ProcessPriorityClass]::Normal } catch { }
Mark 'start'
Write-Output 'started'
Quiet 8
Write-Output 'r1'
Mark 'r1'
Quiet 5
Write-Output 'r2'
Mark 'r2'
for ($i = 0; $i -lt 6; $i++) { Write-Output ('tick ' + $i); Mark 'tick'; Start-Sleep -Milliseconds 400 }
Mark 'end'
'@)

# ---- -Plan (print and exit: no ticket, no lock, no build) ------------------------------------------
function Plan([string[]]$more) {
  $o = @(& pwsh -NoProfile -File $RunBuild -Plan -Root $repo @more 2>&1 | ForEach-Object { "$_" })
  $script:code = $LASTEXITCODE
  $o -join "`n"
}

# ---- fake agentq records the argv run-build asked `agentq run` for, and runs nothing -----------------
$up = Join-Path $tmp 'up'
New-Item -ItemType Directory -Force (Join-Path $up '.copilot\bin') | Out-Null
$fakeOut = Join-Path $tmp 'aq-args.txt'
[IO.File]::WriteAllText((Join-Path $up '.copilot\bin\agentq.ps1'), @'
if ($env:FAKE_AQ_OUT) { [IO.File]::WriteAllText($env:FAKE_AQ_OUT, ($args -join ' ')) }
exit 0
'@)
$oldUp = $env:USERPROFILE; $oldHeld = $env:AGENTQ_HELD; $oldNoAq = $env:RUN_BUILD_NO_AGENTQ
$oldWhere = $env:AGENTQ_WHERE; $oldPlace = $env:AGENTQ_PLACEMENT
$env:FAKE_AQ_OUT = $fakeOut
function Queued([string[]]$more, [string]$where = '') {
  Remove-Item -LiteralPath $fakeOut -Force -ErrorAction SilentlyContinue
  $env:USERPROFILE = $up
  Remove-Item Env:AGENTQ_HELD -ErrorAction SilentlyContinue
  Remove-Item Env:RUN_BUILD_NO_AGENTQ -ErrorAction SilentlyContinue
  Remove-Item Env:AGENTQ_PLACEMENT -ErrorAction SilentlyContinue
  if ($where) { $env:AGENTQ_WHERE = $where } else { Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue }
  $o = @(& pwsh -NoProfile -File $RunBuild -Root $repo @more 2>&1 | ForEach-Object { "$_" })
  $script:code = $LASTEXITCODE
  $env:USERPROFILE = $oldUp
  Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue
  $o -join "`n"
}
function FakeArgs { if (Test-Path -LiteralPath $fakeOut) { (Get-Content -LiteralPath $fakeOut -Raw).Trim() } else { '' } }

# ---- wedge watcher: launch run-build in a child, poll the <ticket>.wedged marker over the run --------
function Test-Wedge([string]$tag, [string]$command, [hashtable]$cfg) {
  # OWN repo per case. run-build's mutex is `Global\brivio-build-<repo path, scrubbed>`: with one
  # shared repo every case serialised on the SAME system-wide mutex as the case just killed, which
  # showed up as an empty-tail `Locked=False` run that never reached the lock (flaky w1/w3/w6/w7,
  # 9-13 PASS across runs of the same code). A per-case path gives a per-case mutex.
  $repo = Join-Path $tmp ("rb-$tag")
  if (-not (Test-Path $repo)) { git init -q -b main $repo 2>$null }
  $ticket = Join-Path $tmp "$tag.ticket"
  [IO.File]::WriteAllText($ticket, '')
  $log = Join-Path $tmp "$tag.log"
  $wrapper = Join-Path $tmp "$tag.wrap.ps1"
  $lines = @()
  $lines += '$env:RUN_BUILD_NO_AGENTQ = ''1'''
  $lines += '$env:AGENTQ_SESSION = ''caw'''
  $lines += ('$env:AGENTQ_TICKET_FILES = ''' + $ticket + '''')
  if ($cfg.EnvPlacement) { $lines += ('$env:AGENTQ_PLACEMENT = ''' + $cfg.EnvPlacement + '''') } else { $lines += 'Remove-Item Env:AGENTQ_PLACEMENT -ErrorAction SilentlyContinue' }
  if ($cfg.EnvWhere) { $lines += ('$env:AGENTQ_WHERE = ''' + $cfg.EnvWhere + '''') } else { $lines += 'Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue' }
  # Per-case env overrides (e.g. RUN_BUILD_HARD_WEDGE_MIN, so the kill can be pinned in seconds
  # instead of the real-world 10 min). Written as plain assignments so the child sees them.
  if ($cfg.ExtraEnv) { foreach ($k in @($cfg.ExtraEnv.Keys)) { $lines += ('$env:' + $k + ' = ''' + $cfg.ExtraEnv[$k] + '''') } }
  $par = "-Root '" + $repo + "' -Command '" + $command + "' -WedgeMin " + $cfg.WedgeMin + ' -TimeoutMin 1'
  if ($cfg.Where) { $par += (' -Where ' + $cfg.Where) }
  $lines += ('& pwsh -NoProfile -File ''' + $RunBuild + ''' ' + $par + ' *> ''' + $log + '''')
  $lines += 'exit $LASTEXITCODE'
  [IO.File]::WriteAllText($wrapper, ($lines -join "`n"))
  $marker = "$ticket.wedged"
  Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
  # Kill-on-close of the previous case can orphan a run-build child that still holds the repo lock;
  # the repo is test-owned, so clear it to keep every case independent.
  Remove-Item -LiteralPath (Join-Path $repo '.copilot-tmp\build.lock') -Force -ErrorAction SilentlyContinue
  $p = Start-Process pwsh -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $wrapper -PassThru -WindowStyle Hidden
  $seen = $false; $clearedAfter = $false
  # WHEN the marker was on, not only whether: h2 judges the marker against the burn's own clock (see h2).
  $timeline = [Collections.Generic.List[object]]::new(); $markerWas = $false
  $deadline = (Get-Date).AddSeconds([double]$cfg.PollSec)
  while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
    $markerNow = Test-Path -LiteralPath $marker
    if ($markerNow) { $seen = $true } elseif ($seen) { $clearedAfter = $true }
    if ($markerNow -ne $markerWas) { $timeline.Add([pscustomobject]@{ at = [DateTime]::UtcNow; on = $markerNow }); $markerWas = $markerNow }
    Start-Sleep -Milliseconds 150
    $p.Refresh()
  }
  $timedOut = ((Get-Date) -ge $deadline) -and (-not $p.HasExited)
  $pollEnd = [DateTime]::UtcNow
  if (-not $p.HasExited) {
    if (-not $p.WaitForExit([int]$cfg.WaitMs)) { & taskkill /PID $p.Id /T /F 2>&1 | Out-Null }
  }
  $raw = if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Raw } else { '' }
  # TWO sinks, then, not one. run-build writes '=== exit N after Xs' to its BUILD LOG only (Add-Content
  # $logPath, line 603) and never to the console, so a console capture alone has no exit line: measured
  # 2026-11-29, h1 and h2 failed on an EMPTY ExitCode while the run itself was correct (WEDGED-HARD seen,
  # pid killed). The console line 'build lock acquired  ->  <path>' NAMES that log, so read it back
  # through the same name a human would use rather than guessing a path from a glob.
  $buildLog = ([regex]::Match($raw, 'build lock acquired\s*->\s*(.+)')).Groups[1].Value.Trim()
  if ($buildLog -and (Test-Path -LiteralPath $buildLog)) { $raw += "`n" + (Get-Content -LiteralPath $buildLog -Raw) }
  # "ran" = the wrapper reached the run section (acquired the lock), so a cloud "no WEDGED" is a real
  # suppression and not a run that exited 3 before starting.
  $locked = ($raw -match 'build lock acquired')
  $tail = if ($raw) { (($raw -split "`n" | Where-Object { $_ -match 'WEDGED|Not starting a second build|build lock acquired' } | Select-Object -Last 3) -join ' | ') } else { '(no log)' }
    # Evidence from BOTH sinks, and independently: the marker FILE is the product `agentq status` reads,
    # the console line is the DECISION run-build made, written the moment it makes it. Polling the file
    # every 150 ms made the case a measurement of the box rather than of the code -- a poll can miss a
    # marker that existed for seconds, and (see the resume fixture note) a slow init sweep can leave
    # nothing to poll at all. A decision line cannot be missed by a poll. Cloud cases get STRICTER this
    # way: a 'WEDGED: build output silent' line fails them even if the marker was never polled.
    $wedgeLine = ($raw -match 'WEDGED: build output silent')
    $clearLine = ($raw -match 'WEDGED cleared')
    [pscustomobject]@{
      Seen = ($seen -or $wedgeLine)
      ClearedAfterSeen = ($clearedAfter -or ($wedgeLine -and $clearLine))
      # WEDGED-HARD = run-build terminated its own child tree and finished 124: its KILL line only. Read from the LOG,
      # not from the marker: the marker is removed by the normal post-loop cleanup, so a poll cannot see it.
      # `WEDGED-HARD deferred` is run-build DECLINING the kill (the tree still burned CPU) and is not a kill: release
      # full run #8 read one as a kill on an h3 run that ended 0.
      HardSeen = ($raw -match '=== WEDGED-HARD: silent AND idle')
      ExitCode = ([regex]::Match($raw, '=== exit (\d+) after')).Groups[1].Value
      TimedOut = $timedOut
      Locked = $locked; Tail = $tail
    }
    # For the causal h2 verdict, kept OFF the result object so the other cases' failure detail stays readable.
    $script:LastWedgeTimeline = $timeline.ToArray(); $script:LastWedgeRaw = $raw; $script:LastWedgePollEnd = $pollEnd
}

# h2's CAUSAL verdict (2026-12-25). The burner records its own burn window and CPU. run-build gets what its own design
# needs to see a NEW process burn: one discovery spacing (5 s), two CPU windows (-WedgeMin*60/3 each) and the longest
# discovery this very run logged. After that, the marker must not be ON at any moment of the burn, and run-build must
# write no WEDGED line inside it. Outside the burn - the child's start and its exit - the tree IS idle and silent, so
# a marker there is run-build's own rule working; it is counted in the verdict text, not judged.
# The burner's own CPU trace (burn-trace.txt, "<utc> <cpu seconds>" every ~250 ms, appended while it burns).
function Read-BurnTrace([string]$dir) {
  $f = Join-Path $dir 'burn-trace.txt'
  if (-not (Test-Path -LiteralPath $f)) { return @() }
  $inv = [Globalization.CultureInfo]::InvariantCulture; $rt = [Globalization.DateTimeStyles]::RoundtripKind
  @(Get-Content -LiteralPath $f | ForEach-Object { $p = "$_" -split ' '; if ($p.Count -eq 2) { try { [pscustomobject]@{ t = [DateTime]::Parse($p[0], $inv, $rt).ToUniversalTime(); c = [double]::Parse($p[1], $inv) } } catch { } } })
}
# The burner's CPU rate in cores over the $lookSec before $m, by its own trace; $null when the trace cannot say.
function Get-BurnRate($trace, [datetime]$m, [double]$lookSec) {
  $a = $m.AddSeconds(-$lookSec)
  $pa = @($trace | Where-Object { $_.t -le $a }) | Select-Object -Last 1
  $pb = @($trace | Where-Object { $_.t -le $m }) | Select-Object -Last 1
  if (-not $pa -or -not $pb -or $pb.t -le $pa.t) { return $null }
  ($pb.c - $pa.c) / ($pb.t - $pa.t).TotalSeconds
}
function Get-BurnVerdict($bt, $timeline, [string]$raw, [datetime]$pollEnd, [double]$wedgeMin, $trace = @()) {
  $rt = [Globalization.DateTimeStyles]::RoundtripKind
  $inv = [Globalization.CultureInfo]::InvariantCulture
  if (-not $bt) { return @{ ok = $false; why = 'the burner left no burn-times.json: it never reached the end of its burn' } }
  $s = [DateTime]::Parse("$($bt.start)", $inv, $rt).ToUniversalTime()
  $e = [DateTime]::Parse("$($bt.end)", $inv, $rt).ToUniversalTime()
  $burnSec = ($e - $s).TotalSeconds
  # A fixture that does not burn proves nothing: the `jobs` flat-burn fixture burned 0.02 core for weeks. Such an
  # attempt cannot judge run-build, so it is not judged and is re-run - a precondition, like the others here; a burner
  # that never burns still FAILS after 3 attempts ("precondition never held").
  if ([double]$bt.cpu -lt 0.25 * $burnSec) { return @{ ok = $false; inconclusive = $true; why = "not a burn: $([math]::Round([double]$bt.cpu, 1)) s CPU in a $([math]::Round($burnSec, 1)) s burn (under 25 % of a core)" } }
  $win = $wedgeMin * 60.0 / 3.0
  $discs = @([regex]::Matches($raw, 'tree discovery took (\d+) ms') | ForEach-Object { [int]$_.Groups[1].Value })
  $disc = if ($discs.Count) { ($discs | Measure-Object -Maximum).Maximum / 1000.0 } else { 0.0 }
  $allow = 5.0 + 2 * $win + $disc
  $from = $s.AddSeconds($allow); $to = $e
  # Both "cannot judge" outcomes are unmet preconditions (run-build's own discovery took most of the burn under load,
  # or this test's poll ended first): not judged, re-run, and FAIL after 3 attempts like the others.
  if (($to - $from).TotalSeconds -lt 5) { return @{ ok = $false; inconclusive = $true; why = "cannot judge: run-build's allowance ($([math]::Round($allow, 1)) s) leaves under 5 s of a $([math]::Round($burnSec, 1)) s burn" } }
  if ($pollEnd -lt $to) { return @{ ok = $false; inconclusive = $true; why = "cannot judge: the marker poll ended at $($pollEnd.ToString('o')), before the burn did ($($to.ToString('o')))" } }
  $on = $false
  foreach ($ev in @($timeline)) { if ($ev.at -le $from) { $on = [bool]$ev.on } }
  # A marker (or a WEDGED line) at M is a verdict on run-build only if the burner itself BURNED in the seconds before M
  # (its own trace): marker = run-build saw < 25 % of a core for 3 s, so 3.5 s at >= 50 % of a core means it missed a
  # burn. Below that the burner was starved - idle by run-build's rule - and this attempt cannot judge (re-run).
  $judge = {
    param([datetime]$m, [string]$what)
    $rate = Get-BurnRate $trace $m 3.5
    if ($null -ne $rate -and $rate -ge 0.5) { return @{ ok = $false; why = "$what, while the burner itself burned $([math]::Round($rate, 2)) of a core over the 3.5 s before" } }
    @{ ok = $false; inconclusive = $true; why = "$what, but the burner itself got $(if ($null -ne $rate) { [math]::Round($rate, 2) } else { '?' }) of a core over the 3.5 s before: starved, idle by run-build's rule" }
  }
  if ($on) { return (& $judge $from "the marker was still ON $([math]::Round($allow, 1)) s into the burn ($($from.ToString('o')))") }
  $flipOn = @($timeline | Where-Object { $_.on -and $_.at -gt $from -and $_.at -lt $to })
  if ($flipOn.Count) { return (& $judge $flipOn[0].at "the marker came ON at $($flipOn[0].at.ToString('o')), inside the burn") }
  $lines = @([regex]::Matches($raw, '=== WEDGED: [^\r\n]*\(pid \d+\) (\S+)') | ForEach-Object { try { [DateTime]::Parse($_.Groups[1].Value, $inv, $rt).ToUniversalTime() } catch { $null } } | Where-Object { $_ })
  $inside = @($lines | Where-Object { $_ -gt $from -and $_ -lt $to })
  if ($inside.Count) { return (& $judge $inside[0] "run-build wrote a WEDGED line at $($inside[0].ToString('o')), inside the burn") }
  @{ ok = $true; why = "burn $([math]::Round($burnSec, 1)) s at $([math]::Round([double]$bt.cpu, 1)) s CPU, judged from +$([math]::Round($allow, 1)) s; $($lines.Count) WEDGED line(s) in the start/exit gaps" }
}

# h3's CAUSAL verdict (2026-12-25). First run-build's own console order (below): a hard verdict after a clear with no
# new marker is a missed reset, on any run. A run with no KILL then passes (a `WEDGED-HARD deferred` line is run-build
# declining a kill on a tree that still burned CPU, as designed). A KILL is judged by run-build's own timestamped
# marker: a correct run-build that wrote its last `=== WEDGED` line at W had seen no output since W - 3 s and kills no
# earlier than W + 9 s, re-reading the output first. So child output (its own clock: 'start' right before `started`,
# r1 / r2 / tick right after each line) inside (W - 2 s, W + 8 s) with a kill anyway = run-build missed output it must
# see: FAIL. No child output in that window although one was due = the child overran its own silence (starved by the
# box): silent by run-build's rule, not judged. A wrapper that forgets the hard-clock reset kills at W + 9 with r1
# printed at W + 5: FAIL.
function Get-ResumeVerdict($r, [string]$file, [string]$raw) {
  # run-build's OWN account first, in its console order (no clock): output clears the marker AND its hard clock, so a
  # hard verdict - a kill, or a deferred one - can only follow a NEW marker. A hard verdict after 'WEDGED cleared' with
  # no marker in between is the missed reset itself, whatever the CPU and whatever the box (the no-reset mutant's
  # signature: it prints the clear but keeps the clock; with a tree that burned >= 0.5 s it DEFERS instead of killing).
  $last = ''
  foreach ($ln in @($raw -split "`r?`n")) {
    $e = if ($ln -match 'WEDGED: build output silent') { 'marker' } elseif ($ln -match 'build output resumed \(WEDGED cleared\)') { 'clear' }
      elseif ($ln -match 'WEDGED-HARD deferred: the tree is still burning') { 'deferred' } elseif ($ln -match 'WEDGED-HARD: no output and no CPU') { 'kill' } else { '' }
    if ($e -in 'deferred', 'kill' -and $last -eq 'clear') { return @{ ok = $false; why = "run-build reached its hard deadline ($e) after output had cleared its marker, with no new marker: the hard clock was not reset" } }
    if ($e -in 'marker', 'clear') { $last = $e }
  }
  if (-not $r.HardSeen) { return @{ ok = $true; why = "no kill (exit $($r.ExitCode))$(if ($raw -match 'WEDGED-HARD deferred') { '; run-build deferred a hard verdict on a tree that still burned CPU, as designed' })" } }
  $inv = [Globalization.CultureInfo]::InvariantCulture; $rt = [Globalization.DateTimeStyles]::RoundtripKind
  $ev = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue | ForEach-Object { $p = "$_" -split ' ', 2; if ($p.Count -eq 2) { try { [pscustomobject]@{ e = $p[0]; t = [DateTime]::Parse($p[1], $inv, $rt).ToUniversalTime() } } catch { } } })
  if (-not @($ev | Where-Object { $_.e -eq 'start' }).Count) { return @{ ok = $false; inconclusive = $true; why = "killed before the child's first line (exit $($r.ExitCode)): its start outlasted the 3 s + 9 s window" } }
  $ws = @([regex]::Matches($raw, '=== WEDGED: [^\r\n]*\(pid \d+\) (\S+)') | ForEach-Object { try { [DateTime]::Parse($_.Groups[1].Value, $inv, $rt).ToUniversalTime() } catch { $null } } | Where-Object { $_ })
  if (-not $ws.Count) { return @{ ok = $false; why = 'killed with no WEDGED marker line before it: the hard kill must follow a marker' } }
  $w = $ws[-1]
  $missed = @($ev | Where-Object { $_.e -in 'start', 'r1', 'r2', 'tick' -and $_.t -gt $w.AddSeconds(-2) -and $_.t -lt $w.AddSeconds(8) })
  if ($missed.Count) { return @{ ok = $false; why = "killed although the child printed '$($missed[0].e)' at $($missed[0].t.ToString('o')), inside the last marker's window ($($w.ToString('o')) -2 s..+8 s): run-build missed output it must see" } }
  @{ ok = $false; inconclusive = $true; why = "no child output from 2 s before to 8 s after the last marker ($($w.ToString('o'))): the child overran its own silence (starved), silent by run-build's rule" }
}

try {
  # =============================== 1. -Plan shows the effective placement ==========================
  # (Section gates. The inner lines are NOT re-indented on purpose: re-indenting 60 of them would bury
  # the real change in whitespace.)
  if (-not $Only -or $Only -eq 'all' -or $Only -eq 'w') {
  $o = Plan @('-Command', 'pnpm build')
  Check '1 Plan default: where=default and NOT cloud-bound' (($script:code -eq 0) -and ($o -match 'where=default(\s|$)') -and (-not ($o -match 'cloud-bound'))) $o
  $o = Plan @('-Command', 'pnpm build', '-Where', 'cloud')
  Check '1 Plan -Where cloud: where=cloud and cloud-bound' (($o -match 'where=cloud(\s|$)') -and ($o -match 'cloud-bound: wedge watch disabled')) $o
  $o = Plan @('-Command', 'pnpm build', '-Where', 'local')
  Check '1 Plan -Where local: where=local, NOT cloud-bound' (($o -match 'where=local(\s|$)') -and (-not ($o -match 'cloud-bound'))) $o
  $env:AGENTQ_WHERE = 'auto'
  $o = Plan @('-Command', 'pnpm build')
  Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue
  Check '1 Plan: AGENTQ_WHERE=auto is echoed as where=auto' ($o -match 'where=auto(\s|$)') $o

  # =============================== 2. the effective placement reaches `agentq run -Where` ===========
  $o = Queued @('-Command', 'pnpm build')
  $aq = FakeArgs
  Check '2 default: no -Where is forwarded (agentq keeps its own default)' (($script:code -eq 0) -and (-not ($aq -match '(^|\s)-Where(\s|$)'))) "exit=$($script:code) aq='$aq' $o"
  $o = Queued @('-Command', 'pnpm build', '-Where', 'cloud')
  $aq = FakeArgs
  Check '2 -Where cloud is forwarded verbatim' ($aq -match '(^|\s)-Where cloud(\s|$)') "aq='$aq' $o"
  $o = Queued @('-Command', 'pnpm build', '-Where', 'auto')
  $aq = FakeArgs
  Check '2 -Where auto is forwarded verbatim' ($aq -match '(^|\s)-Where auto(\s|$)') "aq='$aq' $o"
  $o = Queued @('-Command', 'pnpm build') 'auto'
  $aq = FakeArgs
  Check '2 AGENTQ_WHERE=auto is forwarded when -Where is absent' ($aq -match '(^|\s)-Where auto(\s|$)') "aq='$aq' $o"
  # Explicit -Where must win over the env (the caller's flag is the more specific intent).
  $o = Queued @('-Command', 'pnpm build', '-Where', 'local') 'cloud'
  $aq = FakeArgs
  Check '2 explicit -Where local wins over AGENTQ_WHERE=cloud' ($aq -match '(^|\s)-Where local(\s|$)') "aq='$aq' $o"

  # =============================== 3. wedge: LOCAL fires, cloud-bound is suppressed =================
  # 0.05 min = 3 s. The quiet child warms up (one line, which anchors the silence clock at the loop's
  # first iteration) and is then silent for 40 s, so a local run crosses the threshold with room to
  # spare no matter how long run-build's init process-tree sweep takes. 13 s, then 25 s, both measured
  # TOO TIGHT on a loaded box: the verdict moves with how long the sweep takes, and w1 went red as an
  # empty-tail kill (no WEDGED line and no exit line in the build log), and once with Seen=False and no
  # marker at all because the sweep had swallowed the child's entire silence window (2026-11-26).
  # PollSec 60 is free: the poll breaks the moment run-build exits (the quiet child lives ~40 s), it
  # only bounds the worst case so a slow init sweep cannot push the run past the window.
  $w = @{ WedgeMin = 0.05; PollSec = 60; WaitMs = 8000 }
  $cmd = "pwsh -NoProfile -File $quiet"

  $r = Test-Wedge 'w1' $cmd $w
  Check '3 local default: WEDGED is written (unchanged behaviour)' ($r.Locked -and $r.Seen) $($r | Out-String)

  $r = Test-Wedge 'w2' $cmd ($w + @{ EnvWhere = 'cloud' })
  Check '3 AGENTQ_WHERE=cloud: ran, no WEDGED (cloud-bound)' ($r.Locked -and (-not $r.Seen)) $($r | Out-String)

  $r = Test-Wedge 'w3' $cmd ($w + @{ Where = 'cloud' })
  Check '3 -Where cloud: ran, no WEDGED (cloud-bound)' ($r.Locked -and (-not $r.Seen)) $($r | Out-String)

  $r = Test-Wedge 'w4' $cmd ($w + @{ EnvPlacement = 'cloud' })
  Check '3 AGENTQ_PLACEMENT=cloud: ran, no WEDGED (resolved cloud)' ($r.Locked -and (-not $r.Seen)) $($r | Out-String)

  $r = Test-Wedge 'w5' $cmd ($w + @{ Where = 'local' })
  Check '3 -Where local: WEDGED still written (no over-suppression)' ($r.Locked -and $r.Seen) $($r | Out-String)

  # Output resumes after the quiet period -> the marker must be cleared while the run is still going.
  # 60 s poll: the fixture is silent for 25 s (a verdict), resumes, and is silent 25 s again, so the
  # case legitimately outlives a 40 s window on a loaded box.
  $r = Test-Wedge 'w6' ("pwsh -NoProfile -File $resume") @{ WedgeMin = 0.05; PollSec = 60; WaitMs = 8000 }
  Check '3 local run: WEDGED written then CLEARED when output resumes' ($r.Locked -and $r.Seen -and $r.ClearedAfterSeen) $($r | Out-String)

  # A cloud-bound run whose output resumes is equally irrelevant (never marked), so no clear needed.
  $r = Test-Wedge 'w7' ("pwsh -NoProfile -File $resume") @{ WedgeMin = 0.05; PollSec = 60; WaitMs = 8000; EnvWhere = 'cloud' }
  Check '3 AGENTQ_WHERE=cloud + resume: ran, never WEDGED' ($r.Locked -and (-not $r.Seen)) $($r | Out-String)

  }   # end -Only w (sections 1-3)
  # =============================== 4. WEDGED-HARD: the marker alone is not a fix ====================
  # On 2026-11-28 the WEDGED marker was written and the wrapper then held the cap-1 verify:agentq
  # ticket for 86 minutes -- a marker nobody acts on releases nothing. The hard window is ABSOLUTE in
  # the code (RUN_BUILD_HARD_WEDGE_MIN, default max(-WedgeMin, 10) min) so no caller can shorten the
  # evidence window; the override pins the kill in ~9 s here instead of 10 min.
  if (-not $Only -or $Only -eq 'all' -or $Only -eq 'h') {
  $hard = @{ WedgeMin = 0.05; PollSec = 60; WaitMs = 8000; ExtraEnv = @{ RUN_BUILD_HARD_WEDGE_MIN = '0.15' } }
  # h1/h2 evidence is CAUSAL, not wall-clock (2026-12-25, AGENTS.md "Tests and the green record").
  # On this box, starting or ending a hidden cmd -> pwsh pair intermittently takes 10-40 s:
  #   - a trivial `cmd /c exit 0` build took 10.1 s, and a cmd -> pwsh start ~43 s;
  #   - a burner's pwsh exit ~10 s, and the post-kill `taskkill /T` ~35 s.
  # The same steps take 0.3-1 s at other times. Both cases were red ALONE, with run-build's discovery on the snapshot
  # path (0.28-2.9 s per discovery, `tree discovery took` in their build logs), so the box was the variable:
  #   - h1 reached the right verdict (WEDGED, WEDGED-HARD, run-build's own `=== exit 124` after 53.7 s), but past the
  #     harness's 60 s wall clock.
  #   - h2's marker came in the ~10 s between the end of its burn and its exit, after the watch had read the burn as
  #     work. That is a tree that really was idle and silent.
  # So the verdicts read what run-build DID, from its own log and from the burner's own clock, and no bound is widened:
  #   - h1: run-build's log carries the hard verdict and its own exit 124. The wall clock only guards a hang (WaitMs).
  #     A wrapper that never kills still fails: the quiet child ends 0 on its own after 40 s.
  #   - h2: never killed, exit 0, and the marker is never ON inside the burn (Get-BurnVerdict). The 3 s -WedgeMin
  #     stays. A wrapper blind to CPU keeps its marker on through the burn and still fails.
  $hardH1 = @{ WedgeMin = 0.05; PollSec = 60; WaitMs = 90000; ExtraEnv = @{ RUN_BUILD_HARD_WEDGE_MIN = '0.15' } }
  $hardH2 = @{ WedgeMin = 0.05; PollSec = 150; WaitMs = 8000; ExtraEnv = @{ RUN_BUILD_HARD_WEDGE_MIN = '0.15' } }

  # h1: silent AND idle past the hard window -> the tree is killed and the run finishes 124, so the
  # agentq ticket is released and the failure is visible instead of an invisible multi-hour block.
  # The literal, not section 3's $cmd: with -Only h that variable is never assigned (and an unset
  # variable under Set-StrictMode is a fatal read, not an empty string).
  $r = Test-Wedge 'h1' ("pwsh -NoProfile -File $quiet") $hardH1
  $h1Hard = [regex]::IsMatch($script:LastWedgeRaw, '=== WEDGED-HARD: silent AND idle')
  Check '4 hard wedge: silent+idle child is killed and the run exits 124' `
    ($r.Locked -and $r.Seen -and $h1Hard -and ($r.ExitCode -eq '124')) $($r | Out-String)

  # h2: a child that BURNS CPU while silent is a slow build, not a wedge: never killed, never marked while
  # it burns, exits 0 on its own. This is the half that pins "idle", not merely "quiet", and it is what
  # keeps the kill from firing on a legitimate long build.
  # PRECONDITIONS, judged causally (2026-12-25: release full runs #3 and #4 red here under pooled load, the box ~90 %
  # busy). run-build runs the child BelowNormal, and its rule is CPU per 1 s window (>= 25 % of a core = working), a
  # marker after 3 s with none, a kill 9 s later if the tree burned < 0.5 s. So:
  #   - the burn must have BEGUN: the burner writes burn-start.json first. Killed before it = its start outlasted the
  #     3 s + 9 s window (a process start takes 10-40 s here at times) - not judged;
  #   - it must BURN: a burn under 25 % of a core over its whole run judges nothing - not judged. The burner takes Normal
  #     priority for itself, so a saturated box still gives it a share (release full run #7: 4.2 s CPU in 30.5 s at 100 %);
  #   - it must have BURNED when run-build judged it: the burner appends its own CPU every ~250 ms (burn-trace.txt). A
  #     marker or a WEDGED line at M counts against run-build only if the burner had >= 50 % of a core over the 3.5 s
  #     before M, a kill only if it had that over the 9.5 s before its last trace point. Below that it was starved -
  #     idle by run-build's own rule - not judged.
  # An unjudged attempt is re-run (3 attempts, then FAIL saying the precondition never held). No bound moves: the 3 s
  # marker, the 9 s hard window and the 25 % / 0.5 s thresholds are run-build's own. A CPU-blind run-build still
  # fails: its marker comes while the burner burns at ~1 core.
  $h2Notes = @(); $bv = $null
  for ($h2Try = 1; $h2Try -le 3; $h2Try++) {
    Remove-Item -LiteralPath (Join-Path $tmp 'burn-times.json'), (Join-Path $tmp 'burn-start.json'), (Join-Path $tmp 'burn-trace.txt') -Force -ErrorAction SilentlyContinue
    $r = Test-Wedge 'h2' ("pwsh -NoProfile -File $burn") $hardH2
    $h2Started = Test-Path -LiteralPath (Join-Path $tmp 'burn-start.json')
    $bt = $null
    try { $bt = Get-Content -LiteralPath (Join-Path $tmp 'burn-times.json') -Raw -ErrorAction Stop | ConvertFrom-Json -DateKind String } catch { $bt = $null }
    $trace = @(Read-BurnTrace $tmp)
    $bv = if (-not $h2Started -and $r.HardSeen) { @{ ok = $false; inconclusive = $true; why = "killed before the burner's first line (exit $($r.ExitCode)): its start outlasted the 3 s + 9 s window" } }
      elseif ($h2Started -and -not $bt) {
        $kr = if ($trace.Count) { Get-BurnRate $trace $trace[-1].t 9.5 } else { $null }
        if ($null -ne $kr -and $kr -ge 0.5) { @{ ok = $false; why = "the burner was killed mid-burn (exit $($r.ExitCode)) while it burned $([math]::Round($kr, 2)) of a core over the 9.5 s before: run-build killed a burning child" } }
        else { @{ ok = $false; inconclusive = $true; why = "killed mid-burn (exit $($r.ExitCode)), but the burner itself got $(if ($null -ne $kr) { [math]::Round($kr, 2) } else { '?' }) of a core over the 9.5 s before: starved, idle by run-build's rule" } }
      }
      else { Get-BurnVerdict $bt $script:LastWedgeTimeline $script:LastWedgeRaw $script:LastWedgePollEnd ([double]$hardH2.WedgeMin) $trace }
    if (-not $bv['inconclusive']) { break }
    $h2Notes += "attempt $h2Try not judged: $($bv.why)"
    Write-Host "   h2: $($h2Notes[-1])"
  }
  if ($bv['inconclusive']) { $bv = @{ ok = $false; why = "precondition never held in 3 attempts - $($h2Notes -join '; ')" } }
  Check '4 hard wedge: a burning (silent but busy) child is never killed, and never marked while it burns' `
    ($r.Locked -and $bv.ok -and (-not $r.HardSeen) -and ($r.ExitCode -eq '0')) ("$($bv.why)`n" + $($r | Out-String))
  Write-Host "   h2: $($bv.why)$(if ($h2Notes.Count) { " (after $($h2Notes.Count) unjudged attempt(s))" })"

  # h3: the hard clock starts at the MARKER, so the same output that clears the marker resets it. Two
  # silence phases of ~5 s inside a 9 s window: a correct wrapper never reaches the kill, while one that
  # forgets to reset wedgedAt kills at ~12 s, before this child finishes (~16 s).
  # Judged causally like h2 (2026-12-25, release full run #4 red under pooled load): a kill counts against run-build
  # only if it came while the child was still inside a DESIGNED silence (its own clock, +2 s slack): the 8 s before r1,
  # the 5 s before r2, the 0.4 s between ticks. A kill after the child overran a silence (starved past it), or before
  # its first line, is not judged and is re-run (3 attempts). A wrapper that forgets the reset kills ~4 s into the
  # 5 s silence before r2 - inside the design - and still fails.
  $h3Notes = @(); $h3v = $null
  for ($h3Try = 1; $h3Try -le 3; $h3Try++) {
    Remove-Item -LiteralPath (Join-Path $tmp 'resume-times.txt') -Force -ErrorAction SilentlyContinue
    $r = Test-Wedge 'h3' ("pwsh -NoProfile -File $resumeShort") $hard
    $h3v = Get-ResumeVerdict $r (Join-Path $tmp 'resume-times.txt') $script:LastWedgeRaw
    if (-not $h3v['inconclusive']) { break }
    $h3Notes += "attempt $h3Try not judged: $($h3v.why)"
    Write-Host "   h3: $($h3Notes[-1])"
  }
  if ($h3v['inconclusive']) { $h3v = @{ ok = $false; why = "precondition never held in 3 attempts - $($h3Notes -join '; ')" } }
  Check '4 hard wedge: a resume resets the hard clock (no kill, exit 0)' `
    ($r.Locked -and $r.Seen -and $r.ClearedAfterSeen -and $h3v.ok -and (-not $r.HardSeen) -and ($r.ExitCode -eq '0')) ("$($h3v.why)`n" + $($r | Out-String))
  if ($h3Notes.Count) { Write-Host "   h3: $($h3v.why) (after $($h3Notes.Count) unjudged attempt(s))" }
  }   # end -Only h (section 4)
} finally {
  $env:USERPROFILE = $oldUp
  [Environment]::SetEnvironmentVariable('AGENTQ_HELD', $oldHeld)
  [Environment]::SetEnvironmentVariable('RUN_BUILD_NO_AGENTQ', $oldNoAq)
  [Environment]::SetEnvironmentVariable('AGENTQ_WHERE', $oldWhere)
  [Environment]::SetEnvironmentVariable('AGENTQ_PLACEMENT', $oldPlace)
  Remove-Item Env:FAKE_AQ_OUT -ErrorAction SilentlyContinue
  # CAW_KEEP_TMP=1 keeps the scratch tree so the per-case build logs can be read after a red run
  # (a red case with Locked=True and an empty tail is otherwise un-diagnosable: the tree is gone).
  if ($env:CAW_KEEP_TMP) { Write-Host "kept: $tmp" } else { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
}
if ($fail) { Write-Host "FAILED $fail" -ForegroundColor Red; exit 1 }
Write-Host 'PASS runbuild-cloud-aware'
