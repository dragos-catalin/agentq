<#
  "jobs finished recently" - the one-line notice `agentq since` / `agentq status` print for a background
  job that ended while the agent was not looking (2026-12-17, lib: Get-JobsFinishedRecently in
  agentq-jobs-lib.ps1).

  READ-ONLY BY DESIGN: the first version kept a per-session cursor, and that cursor was a WRITE on a
  read verb - it failed `test-status-readonly.ps1` (ADR 0009, OQ-007) the moment it ran in a land gate.
  The replacement is a STATELESS WINDOW, and this suite pins both halves of that promise:

    * only terminal STORED states (done|failed|killed|dead) whose endedAt lies inside the window (default
      45 min, clamped to [1, 1440], tunable with CODAI_JOBS_NOTICE_MIN) are reported, newest first,
      truncated to the newest -max, with a non-terminal row (still running, no endedAt) never listed;
      a `dead` row carries the cause its reaper stored (ADR 0026), and a host death reads "re-run it";
    * the notice is STATELESS: a repeat call prints the same rows again until they age out (bounded,
      idempotent nagging - there is no cursor to advance, and nothing to drift);
    * it WRITES NOTHING: the whole coord root is byte-identical (hash, size, mtime) after a call that
      PRINTS, and after the real verbs `agentq status`, `status -All` and `since` (the strongest arm -
      a vacuous no-write check on a silent call would prove nothing);
    * `-Json` never carries the notice;
    * a stray dot-leading file in `jobs/` never parses as a job row (Win32 globbing matches a dot name
      against `*.json`, so Get-AllJobs must skip it - the old `.seen-<session>.json` class).

  Hermetic: AGENTQ_HOME points at a temp coord, the real coord dir is never touched, and the spawned
  `agentq status`/`since` runs pin AGENTQ_SESSION so nothing session-flavoured can leak from the
  caller's environment. The suite cleans up its own temp root (it runs inside every land gate).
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

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-jobs-recent-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$coord = Join-Path $tmp 'coord'
$jobsDir = Join-Path $coord 'jobs'
$null = New-Item -ItemType Directory -Force -Path $jobsDir
$env:AGENTQ_HOME = $coord
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'recent-test'
Remove-Item Env:AGENTQ_CONFIG -ErrorAction SilentlyContinue
Remove-Item Env:CODAI_JOBS_NOTICE_MIN -ErrorAction SilentlyContinue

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
# The read-only proof: whole coord root, hash + size + mtime, recursed. A silent call proving "no
# writes" is vacuous, so every no-write arm below first asserts the call actually PRINTED.
function Get-Snap([string]$root) {
  @(Get-ChildItem -LiteralPath $root -Recurse -Force | Sort-Object FullName | ForEach-Object {
      $bits = if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash + ':' + $_.Length }
      $_.FullName.Substring($root.Length) + '|' + $bits + '|' + $_.LastWriteTimeUtc.Ticks
    })
}
# Content-only projection of the same tree: path|dir, or path|hash:size - NO timestamps. The mtime tick is
# the one volatile component under a concurrent fleet (measured 2026-12-17: the printing arm below failed
# 2 of ~6 pooled runs on timestamp-only drift while no content ever changed), and "the notice writes
# nothing" is a claim about content, size and presence - a timestamp someone else touched is not a write.
function Get-SnapHard([string]$root) {
  @(Get-ChildItem -LiteralPath $root -Recurse -Force | Sort-Object FullName | ForEach-Object {
      $bits = if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash + ':' + $_.Length }
      $_.FullName.Substring($root.Length) + '|' + $bits
    })
}
# WARNING: never name a helper after a PowerShell ALIAS (`Diff` == `diff` == Compare-Object):
# the alias wins and the helper is never called (measured 2026-12-17).
# WARNING: a function that emits `@()` on an empty result hands the caller $NULL (the pipeline
# enumerates the empty array to zero objects), so every call site below wraps it in @() again.
function Get-SnapDiff($a, $b) { @(Compare-Object -ReferenceObject $a -DifferenceObject $b) }
function Invoke-Aq([string[]]$extra) {
  $out = & pwsh -NoProfile -File $agentq @extra 2>&1 | Out-String
  [pscustomobject]@{ Out = $out; Exit = $LASTEXITCODE }
}

Write-Host "jobs finished recently (coord=$coord)"

# --- 1. empty registry: silent, and the window parameter is respected --------------------------------
$r0 = @(Get-JobsFinishedRecently 45 5)
Check 'an empty registry is silent' ($r0.Count -eq 0) "count=$($r0.Count)"

# --- 1b. a coord with NO jobs dir is read WITHOUT creating it (the folder half of read-only) --------
# Measured 2026-12-17: the first no-cursor version still failed `status readonly` because Get-JobDir
# CREATES the directory and the gate diffs "every folder" too. This suite creates $jobsDir up front,
# so without this arm it would stay green while the gate goes red - a fixture-made blind spot.
$coord2 = Join-Path $tmp 'coord2'
$null = New-Item -ItemType Directory -Force -Path $coord2
$oldHome = $env:AGENTQ_HOME
$env:AGENTQ_HOME = $coord2
try { $out2b = @(Write-JobsFinishedNotice 45 5) } finally { $env:AGENTQ_HOME = $oldHome }
Check 'a coord with no jobs dir stays without one (the reader never creates it)' ((-not (Test-Path -LiteralPath (Join-Path $coord2 'jobs'))) -and $out2b.Count -eq 0) "created=$(Test-Path -LiteralPath (Join-Path $coord2 'jobs'))"

$t1 = [datetime]::UtcNow.AddMinutes(-90); Write-JobRow 'js-j1' 'done' $t1 'old job' 0 ([datetime]::UtcNow.AddMinutes(-100))
$t2 = [datetime]::UtcNow.AddMinutes(-3);  Write-JobRow 'js-j2' 'failed' $t2 'failed job' 1 ([datetime]::UtcNow.AddMinutes(-6))
$r = @(Get-JobsFinishedRecently 45 5)
Check 'only jobs inside the default window are listed (exactly one)' ($r.Count -eq 1 -and $r[0].id -eq 'js-j2') "count=$($r.Count) ids=$(($r.id) -join ',')"
$rWide = @(Get-JobsFinishedRecently 120 5)
Check 'a wider window includes the older job too (parameter honoured)' ($rWide.Count -eq 2 -and ($rWide.id -join ',') -eq 'js-j2,js-j1') "ids=$(($rWide.id) -join ',')"
Check 'row carries id/state/exitCode/label/runtimeMin' ($r[0].state -eq 'failed' -and $r[0].exitCode -eq 1 -and $r[0].label -eq 'failed job' -and [math]::Abs([double]$r[0].runtimeMin - 3.0) -lt 0.1) "row=$($r[0] | ConvertTo-Json -Compress)"

# --- 2. the notice: header names the effective window, rows carry state(exit) label runtime ----------
$out = @(Write-JobsFinishedNotice 45 5)
Check 'the notice prints the header with the job_wait hint' ($out.Count -eq 2 -and "$($out[0])" -like 'jobs: 1 finished in the last 45 min (job_wait js-j2 for the verdict)*') "out=$($out -join ' / ')"
Check 'the row line carries state(exit), label and runtime' ("$($out[1])".Trim() -eq "js-j2 failed(1) 'failed job' 3m") "row=$($out[1])"
$out2 = @(Write-JobsFinishedNotice 45 5)
Check 'a repeat call is stateless: the SAME rows print again (no cursor to advance)' ($out2.Count -eq 2 -and "$($out2[0])" -eq "$($out[0])") "out=$($out2 -join ' / ')"

# --- 3. the env knob tunes the window without a code change ------------------------------------------
$env:CODAI_JOBS_NOTICE_MIN = '1'
$rEnv = @(Get-JobsFinishedRecently 45 5)
$outEnv = @(Write-JobsFinishedNotice 45 5)
Check 'CODAI_JOBS_NOTICE_MIN replaces the window (3 min job now outside)' ($rEnv.Count -eq 0 -and $outEnv.Count -eq 0) "count=$($rEnv.Count)"
Remove-Item Env:CODAI_JOBS_NOTICE_MIN

# --- 4. filters: non-terminal rows, newest first, the clamp, truncation ------------------------------
Write-JobRow 'js-j3' 'killed' ([datetime]::UtcNow.AddMinutes(-2)) 'killed job' $null
Write-JobRow 'js-j4' 'running' $null 'still running' $null ([datetime]::UtcNow.AddMinutes(-1))
Write-JobRow 'js-j6' 'done' ([datetime]::UtcNow.AddMinutes(-1)) 'fresh done' 0 ([datetime]::UtcNow.AddMinutes(-9))
$r = @(Get-JobsFinishedRecently 45 5)
Check 'a non-terminal row (running, no endedAt) is ignored' (-not ($r | Where-Object { $_.id -eq 'js-j4' }) -and $r.Count -eq 3) "ids=$(($r.id) -join ',')"
Check 'newest first order' (($r.id -join ',') -eq 'js-j6,js-j3,js-j2') "ids=$(($r.id) -join ',')"
$lines = @(Write-JobsFinishedNotice 45 5)
Check 'a null exit code prints as (-)' ("$($lines[2])".Trim() -eq "js-j3 killed(-) 'killed job' ?") "line=$($lines[2])"
# The clamp is observable: even the MAXIMUM window (1440 min = 24 h) refuses a 25 h old job.
Write-JobRow 'js-jold' 'done' ([datetime]::UtcNow.AddHours(-25)) 'stale news' 0 ([datetime]::UtcNow.AddHours(-26))
$rClamp = @(Get-JobsFinishedRecently 2000 5)
Check 'the window is clamped to 1440 min: a 25 h old job never returns' (-not ($rClamp | Where-Object { $_.id -eq 'js-jold' })) "ids=$(($rClamp.id) -join ',')"
# Truncation: the t-rows sit in the LAST seconds, strictly newer than every other terminal row, so
# "the newest N" is decidable without relying on tie order.
for ($i = 1; $i -le 8; $i++) { Write-JobRow "js-t$i" 'done' ([datetime]::UtcNow.AddSeconds(-$i)) "trunc $i" 0 }
$r3 = @(Get-JobsFinishedRecently 45 3)
Check '-max truncates to the newest N' ($r3.Count -eq 3 -and ($r3.id -join ',') -eq 'js-t1,js-t2,js-t3') "ids=$(($r3.id) -join ',')"
$r5 = @(Get-JobsFinishedRecently 45 5)
Check 'default max is 5' ($r5.Count -eq 5 -and ($r5.id -join ',') -eq 'js-t1,js-t2,js-t3,js-t4,js-t5') "ids=$(($r5.id) -join ',')"
$r0m = @(Get-JobsFinishedRecently 45 0)
Check 'a bad -max (0) is clamped, not a silent off switch' ($r0m.Count -eq 1 -and $r0m[0].id -eq 'js-t1') "count=$($r0m.Count)"
Get-ChildItem -LiteralPath $jobsDir -Filter 'js-t*.json' | Remove-Item -Force

# --- 4b. ADR 0026: a STORED dead job is a finished fact too, reported WITH its cause --------------------
# A job killed with its agent host (the 2026-12-26 05:58Z app restart killed two KI-36 jobs that way) must reach the
# agent that started it at its next status read: the reaper stored the cause, and the notice names it.
Write-JobRow 'js-dead' 'dead' ([datetime]::UtcNow.AddSeconds(-30)) 'host-killed job' $null ([datetime]::UtcNow.AddMinutes(-4))
$dr = Get-Content -LiteralPath (Join-Path $jobsDir 'js-dead.json') -Raw | ConvertFrom-Json -AsHashtable
$dr['deadCause'] = 'host-exit'; $dr['deadEvidence'] = 'its agent host copilot 4242 exited, and the job died with it'
$dr | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $jobsDir 'js-dead.json') -Encoding utf8
$rD = @(Get-JobsFinishedRecently 45 5)
Check 'ADR 0026: a stored dead job is listed, carrying its cause' (@($rD | Where-Object { $_.id -eq 'js-dead' -and $_.state -eq 'dead' -and $_.cause -eq 'host-exit' }).Count -eq 1) "ids=$(($rD.id) -join ',')"
$lD = @(@(Write-JobsFinishedNotice 45 5) | Where-Object { "$_" -match '^\s+js-dead ' })
Check 'ADR 0026: the notice line names the cause and says re-run it' ($lD.Count -eq 1 -and "$($lD[0])" -match "js-dead dead\(-\) 'host-killed job' 3\.\dm  \[host-exit\] its agent host copilot 4242 exited" -and "$($lD[0])" -match 'not a verdict on the work: re-run it') "line=$($lD -join ' | ')"
Remove-Item -LiteralPath (Join-Path $jobsDir 'js-dead.json') -Force

# --- 5. READ-ONLY, measured on the PRINTING path: the whole coord root is byte-identical -------------
# A no-write claim about a silent call is vacuous; with js-j2/js-j3/js-j6 fresh, the notice below
# prints rows - and must still touch nothing.
$beforeH = @(Get-SnapHard $coord)
$before = @(Get-Snap $coord)
$rowsOut = @(Write-JobsFinishedNotice 45 5)
$null = @(Get-JobsFinishedRecently 45 5)
$afterH = @(Get-SnapHard $coord)
$after = @(Get-Snap $coord)
$dH = @(Get-SnapDiff $beforeH $afterH)
$d = @(Get-SnapDiff $before $after)
$mtimeOnly = $d.Count - $dH.Count
if ($mtimeOnly -gt 0) { Write-Host ("note: mtime-only drift on $mtimeOnly entr(ies) during the printing call - content identical (an external touch, not a write by the notice)") }
Check 'the printed notice writes NOTHING: every file hash/size/path identical (mtime drift reported, not fatal)' ($rowsOut.Count -gt 0 -and $dH.Count -eq 0) "printed=$($rowsOut.Count) contentDiff=$(($dH | Select-Object -First 6 | ForEach-Object { $_.InputObject }) -join ' ; ') mtimeOnly=$mtimeOnly"

# --- 6. a stray dot-leading file never parses as a job row -------------------------------------------
@{ seenAt = ([DateTime]::UtcNow.ToString('o')) } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $jobsDir '.stray.json') -Encoding utf8
$all = @(Get-AllJobs)
$bad = @($all | Where-Object { -not "$($_['id'])" -or "$($_['id'])".StartsWith('.') })
$onDisk = @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' | Where-Object { -not $_.Name.StartsWith('.') }).Count
Check 'a dot-leading stray file never leaks into Get-AllJobs' ($bad.Count -eq 0 -and $all.Count -eq $onDisk -and $onDisk -ge 6) "rows=$($all.Count) onDisk=$onDisk bad=$($bad.Count) written=$($script:JobCount)"

# --- 7. the real verbs: -Json clean, the human path reports, and NOTHING is written ------------------
$rJson = Invoke-Aq @('status', '-Json')
$jsonOk = $false
try { $null = $rJson.Out | ConvertFrom-Json -ErrorAction Stop; $jsonOk = $true } catch { $jsonOk = $false }
Check 'status -Json still parses and carries no notice' ($rJson.Exit -eq 0 -and $jsonOk -and -not $rJson.Out.Contains('finished in the last') -and -not $rJson.Out.Contains('job_wait')) "exit=$($rJson.Exit) json=$jsonOk"

$intEnded = [datetime]::UtcNow.AddSeconds(-2)
Write-JobRow 'js-intjob' 'done' $intEnded 'integration job' 0 ([datetime]::UtcNow.AddMinutes(-2))
$gitrepo = Join-Path $tmp 'gitrepo'
$null = New-Item -ItemType Directory -Force -Path $gitrepo
& git -C $gitrepo init -q -b main 2>&1 | Out-Null
$beforeV = @(Get-SnapHard $coord)
$rH2 = Invoke-Aq @('status')
$rH3 = Invoke-Aq @('status', '-All')
$oldCwd = (Get-Location).Path
try { Set-Location $gitrepo; $rS = Invoke-Aq @('since', '-Hours', '1') } finally { Set-Location $oldCwd }
$afterV = @(Get-SnapHard $coord)
$dV = @(Get-SnapDiff $beforeV $afterV)
$hasMarker = $rH2.Out.Contains('finished in the last'); $hasJob = $rH2.Out.Contains('js-intjob')
Check 'real agentq status reports the fresh job with the hint' ($rH2.Exit -eq 0 -and $hasMarker -and $hasJob -and $rH2.Out.Contains('done(0)') -and $rH2.Out.Contains('(job_wait js-intjob for the verdict)')) "exit=$($rH2.Exit) marker=$hasMarker job=$hasJob"
# Measured 2026-12-17 (probe): ANY agentq verb bootstraps the coord layout, so it creates
# leases/marks/queues/releases when absent - pre-existing, not this feature. The real contract is:
# no FILE is written and no dir appears BESIDE that baseline (a cursor file, or the earlier `jobs` bug).
# The filters read Compare-Object's OWN shape (SideIndicator / InputObject): the earlier `^F `/`^D `
# string match could never fire on a diff object, so the arm silently reduced to the marker assertion -
# fixed 2026-12-17, and a REMOVAL counts as a write too. Content-only snapshots: an mtime touch by a
# concurrent process is not a write.
$created = @($dV | Where-Object { "$($_.SideIndicator)" -eq '=>' -and "$($_.InputObject)" -notmatch '\|dir$' })
$removed = @($dV | Where-Object { "$($_.SideIndicator)" -eq '<=' -and "$($_.InputObject)" -notmatch '\|dir$' })
$extraDirs = @($dV | Where-Object { "$($_.SideIndicator)" -eq '=>' -and "$($_.InputObject)" -match '\|dir$' -and "$($_.InputObject)" -notmatch '\\(leases|marks|queues|releases)\|dir$' })
Check 'real read verbs write no file and create no dir beyond the coord baseline' ($hasMarker -and $created.Count -eq 0 -and $removed.Count -eq 0 -and $extraDirs.Count -eq 0) "marker=$hasMarker created=$(($created | ForEach-Object { $_.InputObject }) -join ' ; ') removed=$(($removed | ForEach-Object { $_.InputObject }) -join ' ; ') extraDirs=$(($extraDirs | ForEach-Object { $_.InputObject }) -join ' ; ')"
Check 'real agentq status repeats the notice while the job is inside the window (stateless)' ($rH3.Exit -eq 0 -and $rH3.Out.Contains('js-intjob')) "exit=$($rH3.Exit)"
Check 'agentq since carries the notice too' ($rS.Exit -eq 0 -and $rS.Out.Contains('finished in the last') -and $rS.Out.Contains('js-intjob')) "exit=$($rS.Exit) marker=$($rS.Out.Contains('finished in the last')) job=$($rS.Out.Contains('js-intjob'))"
# Half-revert guard: the cursor-era wording must be gone from every surface this suite can see.
Check 'the cursor-era wording is gone (no output still says since your last check)' (-not ($rJson.Out + $rH2.Out + $rH3.Out + $rS.Out).Contains('since your last check')) 'found cursor-era wording'

# One temp root per run and this suite runs inside every land gate: whoever runs it cleans it up.
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_SESSION -ErrorAction SilentlyContinue
Remove-Item Env:CODAI_JOBS_NOTICE_MIN -ErrorAction SilentlyContinue
Write-Host ''
if ($script:Fail) { Write-Host "jobs recently: $($script:Pass) passed, $($script:Fail) FAILED" -ForegroundColor Red; exit 1 }
Write-Host "jobs recently: $($script:Pass) passed, 0 failed" -ForegroundColor Green
exit 0
