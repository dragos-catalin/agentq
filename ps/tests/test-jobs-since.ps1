<#
  "jobs finished since your last check" - the one-line notice `agentq since` / `agentq status` print for a
  background job that ended while the agent was not looking (2026-12-17, lib: Get-JobsFinishedSince in
  agentq-jobs-lib.ps1).

  Each check is a way the feature could look fine while being useless or harmful:
    * the FIRST call for a session is SILENT and only starts the clock - a notice that fires for week-old
      jobs teaches agents to ignore it (the prewarm-hint lesson);
    * after that it lists exactly the jobs that ended after the cursor, newest first, terminal STORED
      states only, nothing older than 24 h, truncated to the newest -max;
    * the cursor advances to the NEWEST endedAt PRINTED, never to "now" (a cursor written past a job that
      ended between the scan and the write would swallow that job forever), and a silent call changes
      nothing at all;
    * `-Json` never carries the notice and never even writes a cursor;
    * the cursor file shares `jobs/` with the registry glob `*.json` (Win32 matches a dot-leading name
      against it), so Get-AllJobs must NOT see it - otherwise a `{seenAt}` object shows up as a job row
      in `jobs list` and in the hub mirror.

  Hermetic: AGENTQ_HOME points at a temp coord, the real coord dir is never touched, and the two spawned
  `agentq status` runs pin AGENTQ_SESSION so the cursor is shared across processes. The suite cleans up
  its own temp root (it runs inside every land gate; 1 115 empty sibling dirs in 48 h, 2026-11-26).
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$script:Pass = 0
$script:Fail = 0
$script:JobCount = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:Pass++; Write-Host "  PASS  $name" -ForegroundColor Green }
  else { $script:Fail++; Write-Host "  FAIL  $name$(if ($detail) { " -- $detail" })" -ForegroundColor Red }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-jobs-since-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$coord = Join-Path $tmp 'coord'
$jobsDir = Join-Path $coord 'jobs'
$null = New-Item -ItemType Directory -Force -Path $jobsDir
$env:AGENTQ_HOME = $coord
$env:AGENTQ_NO_SIGNAL = '1'
Remove-Item Env:AGENTQ_CONFIG -ErrorAction SilentlyContinue

$lib = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-jobs-lib.ps1'
if (-not (Test-Path -LiteralPath $lib)) { Write-Host "jobs lib not found at $lib" -ForegroundColor Red; exit 2 }
. $lib

$agentq = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq.ps1'
if (-not (Test-Path -LiteralPath $agentq)) { Write-Host "agentq.ps1 not found at $agentq" -ForegroundColor Red; exit 2 }

function Write-JobRow([string]$id, [string]$state, $ended, [string]$label = '', $exitCode = $null, $started = $null) {
  $row = [ordered]@{
    id = $id; label = $label; command = 'x'; cwd = $tmp; repo = ''; host = 'h'; placement = 'local'
    pid = 0; pidStart = $null; log = ''; expectedMin = 1
    startedAt = $(if ($started) { ([datetime]$started).ToUniversalTime().ToString('o') } else { $null })
    state = $state
    exitCode = $exitCode
    endedAt = $(if ($ended) { ([datetime]$ended).ToUniversalTime().ToString('o') } else { $null })
  }
  $row | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $jobsDir "$id.json") -Encoding utf8
  $script:JobCount++
}
function CursorPath([string]$session) { Join-Path $jobsDir (".seen-" + ($session -replace '[^A-Za-z0-9_-]', '_') + ".json") }
function Read-Cursor([string]$session) {
  $f = CursorPath $session
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  # -DateKind String: without it ConvertFrom-Json turns the ISO stamp into a [DateTime] whose printed
  # form is culture-shaped and loses the sub-second part, so the byte comparison below goes false.
  (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable -DateKind String)['seenAt']
}
# The child runs need a STABLE session id: they pin it in the environment (Get-SessionId prefers
# AGENTQ_SESSION), so two spawned processes share one cursor - which is exactly the agent's situation
# (one window = one session across many `agentq status` invocations).
function Invoke-Aq([string]$session, [string[]]$extra) {
  $env:AGENTQ_SESSION = $session
  $out = & pwsh -NoProfile -File $agentq @extra 2>&1 | Out-String
  [pscustomobject]@{ Out = $out; Exit = $LASTEXITCODE }
}

Write-Host "jobs since (coord=$coord)"

# --- 1. the first call for a session is SILENT and only starts the clock -----------------------------
$r0 = @(Get-JobsFinishedSince 'js-A')
Check 'first call for a session is silent' ($r0.Count -eq 0) "count=$($r0.Count)"
$c0 = Read-Cursor 'js-A'
# [datetime]<iso-Z> converts to LOCAL time (a 2 h lie on this machine); DateTimeOffset keeps the instant.
$c0dt = if ($c0) { [DateTimeOffset]::Parse($c0, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } else { $null }
Check 'first call creates the cursor (start now)' ($null -ne $c0dt -and [math]::Abs((([datetime]::UtcNow) - $c0dt).TotalSeconds) -lt 60) "seenAt=$c0"

# --- 2. jobs that ended before the first call are history, not news ----------------------------------
$t1 = [datetime]::UtcNow.AddMinutes(-5); Write-JobRow 'js-j1' 'done' $t1 'older job' 0 ([datetime]::UtcNow.AddMinutes(-15))
$t2 = [datetime]::UtcNow.AddMinutes(-3); Write-JobRow 'js-j2' 'failed' $t2 'failed job' 1 ([datetime]::UtcNow.AddMinutes(-6))
$r = @(Get-JobsFinishedSince 'js-A')
Check 'jobs that ended before the first call are history, not news' ($r.Count -eq 0) "count=$($r.Count)"

# --- 3. after the cursor, only the newer ones, newest first, full row ---------------------------------
Set-JobsSeenCursor 'js-A' ([datetime]::UtcNow.AddMinutes(-4))
$r = @(Get-JobsFinishedSince 'js-A')
Check 'only jobs newer than the cursor are listed (exactly one)' ($r.Count -eq 1 -and $r[0].id -eq 'js-j2') "count=$($r.Count) id=$($r[0].id)"
Check 'row carries id/state/exitCode/label/runtimeMin' ($r[0].state -eq 'failed' -and $r[0].exitCode -eq 1 -and $r[0].label -eq 'failed job' -and [math]::Abs([double]$r[0].runtimeMin - 3.0) -lt 0.1) "row=$($r[0] | ConvertTo-Json -Compress)"

# --- 4. the notice: header + hint, cursor advanced to the newest endedAt PRINTED, repeat silent ------
$out = @(Write-JobsSinceNotice 'js-A')
Check 'the notice prints the header with the job_wait hint' ($out.Count -eq 2 -and "$($out[0])" -like 'jobs: 1 finished since your last check (job_wait js-j2 for the verdict)*') "out=$($out -join ' / ')"
$c1 = Read-Cursor 'js-A'
Check 'the notice advances the cursor to the newest endedAt printed' ($c1 -eq $r[0].endedAt) "cursor=$c1 ended=$($r[0].endedAt)"
$out2 = @(Write-JobsSinceNotice 'js-A')
$c2 = Read-Cursor 'js-A'
Check 'a repeat call is silent and does not move the cursor' ($out2.Count -eq 0 -and $c2 -eq $c1) "out=$($out2.Count) cursor=$c2"

# --- 5. non-terminal rows and >24 h rows are skipped; the 24 h floor is tested against an OLD cursor --
Write-JobRow 'js-j3' 'killed' ([datetime]::UtcNow.AddMinutes(-2)) 'killed job' $null
Write-JobRow 'js-j4' 'running' $null 'still running' $null ([datetime]::UtcNow.AddMinutes(-1))
Write-JobRow 'js-j6' 'done' ([datetime]::UtcNow.AddMinutes(-1)) 'fresh done' 0 ([datetime]::UtcNow.AddMinutes(-9))
$r = @(Get-JobsFinishedSince 'js-A')
Check 'a non-terminal row (running, no endedAt) is ignored' (-not ($r | Where-Object { $_.id -eq 'js-j4' }) -and $r.Count -eq 2) "ids=$($r.id -join ',')"
Check 'newest first order' ($r[0].id -eq 'js-j6' -and $r[1].id -eq 'js-j3') "ids=$($r.id -join ',')"
# The floor needs its OWN session: a cursor OLDER than 24 h, with one job between the cursor and the
# floor (must be ignored) and one inside 24 h (must be reported) - a job older than the cursor would
# only prove the cursor test.
$null = @(Get-JobsFinishedSince 'js-24h')
Set-JobsSeenCursor 'js-24h' ([datetime]::UtcNow.AddHours(-30))
Write-JobRow 'js-jold' 'done' ([datetime]::UtcNow.AddHours(-25)) 'stale news' 0 ([datetime]::UtcNow.AddHours(-26))
Write-JobRow 'js-jnew' 'done' ([datetime]::UtcNow.AddHours(-2)) 'within a day' 0 ([datetime]::UtcNow.AddHours(-3))
$r = @(Get-JobsFinishedSince 'js-24h')
Check 'a job older than 24 h is ignored even when newer than the cursor' ((-not ($r | Where-Object { $_.id -eq 'js-jold' })) -and ($r | Where-Object { $_.id -eq 'js-jnew' })) "ids=$($r.id -join ',')"

# --- 6. truncation to the newest -max (and the default max of 5) --------------------------------------
# The registry is SHARED with the earlier sessions' rows (by design), so the truncation jobs are placed
# in the last seconds - strictly newer than every other terminal row - to make "the newest N" decidable
# without relying on tie order between two different sessions' jobs.
$null = @(Get-JobsFinishedSince 'js-T')
Set-JobsSeenCursor 'js-T' ([datetime]::UtcNow.AddHours(-3))
for ($i = 1; $i -le 8; $i++) { Write-JobRow "js-t$i" 'done' ([datetime]::UtcNow.AddSeconds(-$i)) "trunc $i" 0 }
$r3 = @(Get-JobsFinishedSince 'js-T' 3)
Check '-max truncates to the newest N' ($r3.Count -eq 3 -and ($r3.id -join ',') -eq 'js-t1,js-t2,js-t3') "ids=$($r3.id -join ',')"
$r5 = @(Get-JobsFinishedSince 'js-T')
Check 'default max is 5' ($r5.Count -eq 5 -and ($r5.id -join ',') -eq 'js-t1,js-t2,js-t3,js-t4,js-t5') "ids=$($r5.id -join ',')"
$r0m = @(Get-JobsFinishedSince 'js-T' 0)
Check 'a bad -max (0) is clamped, not a silent off switch' ($r0m.Count -eq 1 -and $r0m[0].id -eq 'js-t1') "count=$($r0m.Count)"
# The truncation rows are noise for the verb-level arms below (the registry is shared): remove them so
# the notice a spawned `agentq status` prints is deterministic.
Get-ChildItem -LiteralPath $jobsDir -Filter 'js-t*.json' | Remove-Item -Force

# --- 7. a fresh session on a BUSY registry never dumps history ----------------------------------------
$rB = @(Get-JobsFinishedSince 'js-B')
Check 'a new session never dumps history, even with a busy registry' ($rB.Count -eq 0 -and $null -ne (Read-Cursor 'js-B')) "count=$($rB.Count)"

# --- 8. the session id is sanitised for the file name -------------------------------------------------
$null = @(Get-JobsFinishedSince 'x/y z')
Check 'the session id is sanitised for the file name' (Test-Path -LiteralPath (CursorPath 'x/y z')) "expected=$(CursorPath 'x/y z')"

# --- 9. the cursor file never leaks into the registry (Get-AllJobs) ------------------------------------
$all = @(Get-AllJobs)
$bad = @($all | Where-Object { -not "$($_['id'])" -or "$($_['id'])".StartsWith('.') })
# The expected set is enumerated INDEPENDENTLY of the function (Get-ChildItem, not GetFiles): with the
# dotfile guard the cursors are invisible to BOTH sides, and without it the parsed cursor row (a bare
# `{seenAt}` object, so no id) trips `bad` and inflates the count.
$onDisk = @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' | Where-Object { -not $_.Name.StartsWith('.') }).Count
Check 'the .seen cursor file never leaks into Get-AllJobs' ($bad.Count -eq 0 -and $all.Count -eq $onDisk -and $onDisk -ge 7) "rows=$($all.Count) onDisk=$onDisk bad=$($bad.Count) written=$($script:JobCount)"

# --- 10. the real verbs: -Json is clean (no notice, no cursor), the human path reports ---------------
$rJson = Invoke-Aq 'js-json' @('status', '-Json')
$jsonOk = $false
try { $null = $rJson.Out | ConvertFrom-Json -ErrorAction Stop; $jsonOk = $true } catch { $jsonOk = $false }
Check 'status -Json still parses and carries no notice' ($rJson.Exit -eq 0 -and $jsonOk -and -not $rJson.Out.Contains('finished since your last check') -and -not $rJson.Out.Contains('job_wait')) "exit=$($rJson.Exit) json=$jsonOk"
Check 'status -Json never writes a cursor' (-not (Test-Path -LiteralPath (CursorPath 'js-json'))) "cursor=$(CursorPath 'js-json')"
# Human path through the REAL verb: first call silent (its own cursor), then a backdated cursor + a
# fresh terminal job -> reported, cursor advanced; an immediate repeat -> silent again.
$rH1 = Invoke-Aq 'js-human' @('status')
Check 'real agentq status: the first call is silent' ($rH1.Exit -eq 0 -and -not $rH1.Out.Contains('finished since your last check') -and $null -ne (Read-Cursor 'js-human')) "exit=$($rH1.Exit)"
Set-JobsSeenCursor 'js-human' ([datetime]::UtcNow.AddMinutes(-10))
$intEnded = [datetime]::UtcNow.AddSeconds(-2)
Write-JobRow 'js-intjob' 'done' $intEnded 'integration job' 0 ([datetime]::UtcNow.AddMinutes(-2))
$rH2 = Invoke-Aq 'js-human' @('status')
$hasMarker = $rH2.Out.Contains('finished since your last check'); $hasJob = $rH2.Out.Contains('js-intjob')
Check 'real agentq status reports the new job with the hint' ($rH2.Exit -eq 0 -and $hasMarker -and $hasJob -and $rH2.Out.Contains('done(0)') -and $rH2.Out.Contains('(job_wait js-intjob for the verdict)')) "exit=$($rH2.Exit) marker=$hasMarker job=$hasJob"
$cur = Read-Cursor 'js-human'
$exp = $intEnded.ToUniversalTime().ToString('o')
Check 'real agentq status advanced the cursor to the job endedAt' ($cur -eq $exp) "cursor=$cur expected=$exp"
$rH3 = Invoke-Aq 'js-human' @('status')
Check 'real agentq status does not repeat the same notice' ($rH3.Exit -eq 0 -and -not $rH3.Out.Contains('finished since your last check')) "exit=$($rH3.Exit)"
# `agentq since` inherits the notice through Show-Status (its last section is `== live queues`). A bare
# temp repo keeps this local: no remote -> git fetch and the @{u} log fail instantly and the fallback
# log runs; nothing leaves the machine.
$gitrepo = Join-Path $tmp 'gitrepo'
$null = New-Item -ItemType Directory -Force -Path $gitrepo
& git -C $gitrepo init -q -b main 2>&1 | Out-Null
Write-JobRow 'js-sincejob' 'killed' ([datetime]::UtcNow.AddSeconds(-1)) 'since job' $null
$oldCwd = (Get-Location).Path
try { Set-Location $gitrepo; $rS = Invoke-Aq 'js-human' @('since', '-Hours', '1') } finally { Set-Location $oldCwd }
Check 'agentq since carries the notice too' ($rS.Exit -eq 0 -and $rS.Out.Contains('finished since your last check') -and $rS.Out.Contains('js-sincejob')) "exit=$($rS.Exit) marker=$($rS.Out.Contains('finished since your last check')) job=$($rS.Out.Contains('js-sincejob'))"

# One temp root per run and this suite runs inside every land gate: whoever runs it cleans it up.
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_SESSION -ErrorAction SilentlyContinue
Write-Host ''
if ($script:Fail) { Write-Host "jobs since: $($script:Pass) passed, $($script:Fail) FAILED" -ForegroundColor Red; exit 1 }
Write-Host "jobs since: $($script:Pass) passed, 0 failed" -ForegroundColor Green
exit 0
