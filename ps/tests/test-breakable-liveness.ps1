# The fail-closed LIVENESS gate for the advisory break lines (2026-12-15).
#
# Why this exists as its own suite, next to test-stalled-reap-hook.ps1: that suite proves the WIRING of the
# generic stalled-holder REAPER. THIS suite covers the OTHER half of the same defect class - the ADVISORY
# printed to a human. On 2026-12-15 a `land` holder was reported STALE(13.6m) while its pid was demonstrably
# ALIVE (pid 118268, pwsh, 51.9 s CPU, its pre-gate running in the CLOUD). A sibling chat read the printed
# `agentq break -Resource ... -Reason 'stale ...'` (agentq.ps1, == BREAKABLE NOW) and ran it, so a CORRECT
# land applied NOTHING. `stale` only means the HEARTBEAT file is old; it says nothing about the process.
#
# The suite pins:
#   * Test-HolderPidAlive reads the pid from the ticket JSON ON DISK (falling back to the in-memory row),
#     then Get-Process, and returns $true only for a pid that is provably alive AND - when procStart is
#     recorded - the SAME process (a recycled pid is not our holder),
#   * it fails closed on anything unreadable (empty object, pid<=0),
#   * the == BREAKABLE NOW advisory filters through it, so an ALIVE stale holder is never offered a break.
# It is fast (no git, no land, no queue) and it has MUTATIONS: the function text is rewritten and the suite
# must go red for each one, so a passing run means the assertions bite.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [ValidateSet('none', 'm1', 'm2', 'm3')][string]$Mutate = 'none'
)
$ErrorActionPreference = 'Stop'
$bin = Split-Path -Parent (Resolve-Path $Aq).Path
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { Write-Host "PASS $name" }
  else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ }
}

# ---- 1. the function text is present, and it is WIRED into the advisory --------------------------
$v2 = [IO.File]::ReadAllText((Join-Path $bin 'agentq-v2.ps1'))
$core = [IO.File]::ReadAllText((Join-Path $bin 'agentq.ps1'))
# The advisory must filter the stale rows through the alive check - BOTH the text == BREAKABLE NOW line and
# the status -Json breakableTickets list. Mutation m2 strips it back to the bare stale filter, so it must be
# applied to $core BEFORE the wiring checks below read it.
$filter = 'Where-Object { -not (Test-HolderPidAlive $_) }'
$oldLine = '$breakable = @($rows | Where-Object { "$($_.state)" -match ''^STALE'' })'
if ($Mutate -eq 'm2') {
  $core = $core.Replace('-not (Test-HolderPidAlive $_)', '$_')
  Check 'mutation check: m2 stripped the alive filter' (-not $core.Contains($filter))
}
$m = [regex]::Match($v2, "(?ms)^function Test-HolderPidAlive.*?^}")
Check 'wiring: agentq-v2.ps1 defines Test-HolderPidAlive' $m.Success
if (-not $m.Success) { Write-Host 'cannot continue without the function'; exit 1 }
$fnText = $m.Value
# m1 inverts the REACHABLE dead-pid branch: a nonexistent pid makes `Get-Process -ErrorAction Stop` THROW, so
# the decision is the catch (the `if (-not $p)` guard below it only sees a non-throwing null). m3 drops the
# procStart (same-process) check, so a recycled pid would be mistaken for our holder.
if ($Mutate -eq 'm1') {
  $fnText = $fnText.Replace('catch { return $false }', 'catch { return $true }')
  Check 'mutation check: m1 inverted the dead-pid branch' ($fnText.Contains('catch { return $true }'))
} elseif ($Mutate -eq 'm3') {
  $fnText = $fnText.Replace('if ($st -and [math]::Abs(($st - (ParseUtc $start)).TotalSeconds) -ge 3) { return $false }', '')
}
Check 'wiring: the BREAKABLE advisory filters on the alive check' ($core.Contains($filter))
Check 'wiring: the status -Json breakableTickets list filters too' ($core.Contains('breakableTickets = @($staleRows | ' + $filter))
Check 'wiring: the stale filter it guards still exists' ($core.Contains('$staleRows = @($rows |'))
Check 'wiring: an ALIVE stale holder is reported (never as breakable)' ($core.Contains('== HOLDER ALIVE'))
# The DEFECT itself: the old line offered a break for EVERY stale row, no liveness test. If it is back, this
# fails - that is the regression this whole suite exists for.
Check 'regression guard: the un-gated $breakable = @($rows ... ^STALE) line is gone' (-not $core.Contains($oldLine))

# ---- 2. load the real function text against stubs -----------------------------------------------
# Mirrors the real helpers EXACTLY enough for the function: P (property-or-default, agentq-v2.ps1:231) and
# ParseUtc (agentq.ps1). Get-Process is NOT stubbed - the point is real pid liveness.
function P($o, [string]$n, $d = '') { if ($null -ne $o -and $o.PSObject.Properties[$n]) { $o.$n } else { $d } }
function ParseUtc($s) {
  if ($s -is [datetime]) { return $s.ToUniversalTime() }
  try { [DateTimeOffset]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { [datetime]::UtcNow }
}
Invoke-Expression $fnText
Check 'the function loaded from text' ([bool](Get-Command Test-HolderPidAlive -ErrorAction SilentlyContinue))

# ---- 3. the behaviour ---------------------------------------------------------------------------
# A pid that cannot exist: Windows pids are small multiples of 4; this is far above any allocatable id.
$noSuchPid = 2147483632

# LIVE: our own process is alive by definition.
Check 'a LIVE pid ($PID) reads as alive' ((Test-HolderPidAlive ([pscustomobject]@{ pid = $PID })) -eq $true)

# DEAD: a pid that does not exist must NOT read as alive (m1 inverts this).
Check 'a pid that does NOT exist is NOT alive' ((Test-HolderPidAlive ([pscustomobject]@{ pid = $noSuchPid })) -eq $false)

# DEAD: a process that started and exited is not alive either.
try {
  $proc = Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-Command', 'exit' -PassThru -WindowStyle Hidden
  $proc.WaitForExit()
  $gonePid = $proc.Id
  $still = Get-Process -Id $gonePid -ErrorAction SilentlyContinue
  if (-not $still) {
    Check 'an EXITED process is NOT alive' ((Test-HolderPidAlive ([pscustomobject]@{ pid = $gonePid })) -eq $false)
  } else {
    Write-Host "SKIP an EXITED process is NOT alive (pid $gonePid reused)"
  }
} catch { Write-Host "SKIP an EXITED process is NOT alive ($($_.Exception.Message))" }

# FAIL CLOSED: nothing to read.
Check 'a null ticket is NOT alive (fail closed)' ((Test-HolderPidAlive $null) -eq $false)
Check 'an empty object is NOT alive (fail closed)' ((Test-HolderPidAlive ([pscustomobject]@{})) -eq $false)
Check 'pid 0 is NOT alive (fail closed)' ((Test-HolderPidAlive ([pscustomobject]@{ pid = 0 })) -eq $false)

# SAME-PROCESS: a pid whose recorded procStart disagrees is a RECYCLED pid, not our holder (m3 kills this).
Check 'a pid with a WRONG procStart is NOT alive' ((Test-HolderPidAlive ([pscustomobject]@{ pid = $PID; procStart = (Get-Date).ToUniversalTime().AddYears(-1).ToString('o') })) -eq $false)
$realStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
Check 'a pid with a MATCHING procStart is alive' ((Test-HolderPidAlive ([pscustomobject]@{ pid = $PID; procStart = $realStart })) -eq $true)

# ON-DISK: the pid is read from the ticket JSON, exactly as Read-Tickets wrote it - this is the property the
# incident turned on (the pid in queues\land_brivio\<seq>-<id>.json, not the heartbeat).
$tmpLive = Join-Path $env:TEMP ("thpa-" + [guid]::NewGuid().ToString('N') + ".json")
$tmpDead = Join-Path $env:TEMP ("thpa-" + [guid]::NewGuid().ToString('N') + ".json")
try {
  [IO.File]::WriteAllText($tmpLive, ('{"id":"x","pid":' + $PID + ',"resource":"land:r"}'))
  [IO.File]::WriteAllText($tmpDead, ('{"id":"y","pid":' + $noSuchPid + ',"resource":"land:r"}'))
  Check 'reads a LIVE pid from the ticket JSON on disk' ((Test-HolderPidAlive ([pscustomobject]@{ file = $tmpLive })) -eq $true)
  Check 'reads a DEAD pid from the ticket JSON on disk' ((Test-HolderPidAlive ([pscustomobject]@{ file = $tmpDead })) -eq $false)
  Check 'an unreadable ticket file falls back to the in-memory pid' ((Test-HolderPidAlive ([pscustomobject]@{ file = 'C:\nope\nope.json'; pid = $PID })) -eq $true)
} finally {
  Remove-Item -LiteralPath $tmpLive, $tmpDead -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($Mutate -ne 'none') {
  Write-Host ("MUTATION {0}: {1}" -f $Mutate, $(if ($fail -gt 0) { "KILLED ($fail failure(s))" } else { 'SURVIVED - the assertions do not bite' }))
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
