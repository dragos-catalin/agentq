# "Orphan lock -> wait, not refuse" (2026-12-01). A land launched from an agent's terminal is torn down
# when that terminal is reaped, but its pre-gate BUILD survives as an orphan and keeps holding the
# per-repo build lock. The next `agentq land` (or `run-build`) used to hit #3 and refuse with "Not
# starting a second build" and exit 3 - so the repo was wedged until a human cleared the lock by hand.
#
# run-build.ps1 now records the LAUNCHER (ownerPid/ownerStart/ownerShell) in the lock and, when the
# holder is ALIVE but its launcher is GONE, treats it as an ORPHAN: a bounded, logged wait, then a
# reclaim - never the refusal. This suite pins both halves of that contract and its discriminating
# controls (a healthy holder still refuses; a dead holder is still reclaimed silently).
#
# It drives the REAL hooks/run-build.ps1 with RUN_BUILD_NO_AGENTQ=1 (no queue ticket) against a
# throwaway repo, and fabricates the lock file with a LIVE holder of our own, so no real build runs.
param([string]$RunBuild = (Join-Path $PSScriptRoot '..\hooks\run-build.ps1'))
$ErrorActionPreference = 'Stop'
$RunBuild = (Resolve-Path -LiteralPath $RunBuild).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqrborphan-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
$kids = @()
function New-Holder([int]$seconds = 15) {
  $p = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', "Start-Sleep -Seconds $seconds" -PassThru -WindowStyle Hidden
  $script:kids += $p
  # Give it a moment so StartTime is populated and the process is really running.
  for ($i = 0; $i -lt 20 -and $p.HasExited; $i++) { Start-Sleep -Milliseconds 100 }
  $p
}
function Write-Lock([string]$repo, [hashtable]$rec) {
  $dir = Join-Path $repo '.copilot-tmp'
  New-Item -ItemType Directory -Force $dir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dir 'build.lock'), ($rec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
}
function RunBuildOnce([string]$repo, [string[]]$extra) {
  $o = @(& pwsh -NoProfile -File $RunBuild -Root $repo -Command 'exit 0' -TimeoutMin 1 @extra 2>&1 | ForEach-Object { "$_" })
  [pscustomobject]@{ code = $LASTEXITCODE; out = ($o -join "`n") }
}
try {
  $repo = Join-Path $tmp 'rb-orphan'
  git init -q -b main $repo 2>$null
  [IO.File]::WriteAllText("$repo\a.txt", "a`n")
  $env:RUN_BUILD_NO_AGENTQ = '1'
  $env:RUN_BUILD_ORPHAN_WAIT_SEC = '6'
  $prevSession = $env:AGENTQ_SESSION; $env:AGENTQ_SESSION = 'orphan-suite'

  # ---- 1: ORPHAN (holder alive, launcher gone) -> wait, then reclaim; NEVER the refusal ------------
  $h1 = New-Holder 15
  if ($h1.HasExited) { $h1 = New-Holder 20 }
  Write-Lock $repo @{
    pid = $h1.Id; procStart = $h1.StartTime.ToUniversalTime().ToString('o'); session = 'orphan-fake'; command = 'pnpm build'
    cwd = $repo; log = (Join-Path $repo '.copilot-tmp\x.log'); startedUtc = (Get-Date).ToUniversalTime().ToString('o')
    ownerPid = 999999; ownerStart = (Get-Date).ToUniversalTime().ToString('o'); ownerShell = $true
  }
  $r = RunBuildOnce $repo @()
  Check '1 an orphaned lock does NOT refuse a re-launch' (-not ($r.out -match 'Not starting a second build')) "exit=$($r.code)"
  Check '1a the orphan is named as such' ($r.out -match 'ORPHANED build lock') $r.out
  Check '1b the orphan is reclaimed after the bounded wait' ($r.out -match 'reclaiming the ORPHANED lock')
  Check '1c the re-launched build then runs' ($r.code -eq 0) "exit=$($r.code)"
  if (-not $h1.HasExited) { & taskkill /PID $h1.Id /T /F 2>&1 | Out-Null }

  # ---- 2: CONTROL - a healthy holder (its launcher is ALIVE) still refuses -------------------------
  $h2 = New-Holder 15
  if ($h2.HasExited) { $h2 = New-Holder 20 }
  Write-Lock $repo @{
    pid = $h2.Id; procStart = $h2.StartTime.ToUniversalTime().ToString('o'); session = 'orphan-fake'; command = 'pnpm build'
    cwd = $repo; log = (Join-Path $repo '.copilot-tmp\x.log'); startedUtc = (Get-Date).ToUniversalTime().ToString('o')
    ownerPid = $PID; ownerStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'); ownerShell = $true
  }
  $r = RunBuildOnce $repo @()
  Check '2 a HEALTHY holder still refuses (the orphan branch is not vacuous)' ($r.code -eq 3 -and $r.out -match 'Not starting a second build') "exit=$($r.code)"
  if (-not $h2.HasExited) { & taskkill /PID $h2.Id /T /F 2>&1 | Out-Null }

  # ---- 3: CONTROL - a dead holder is still reclaimed silently, without the orphan wait -------------
  Write-Lock $repo @{
    pid = 999998; procStart = (Get-Date).ToUniversalTime().ToString('o'); session = 'orphan-fake'; command = 'pnpm build'
    cwd = $repo; log = (Join-Path $repo '.copilot-tmp\x.log'); startedUtc = (Get-Date).ToUniversalTime().ToString('o')
    ownerPid = 999997; ownerStart = (Get-Date).ToUniversalTime().ToString('o'); ownerShell = $true
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = RunBuildOnce $repo @()
  $sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  Check '3 a dead holder is reclaimed (exit 0)' ($r.code -eq 0) "exit=$($r.code)"
  # 3a judges run-build's own account, not the clock around it. The dead-pid branch reclaims at once (it prints the
  # line below and breaks), and the orphan wait exists ONLY in the orphan branch, which always prints 'ORPHANED build
  # lock' before it waits. The wall clock used to stand in for this (`sec < 6`, the wait being 6 s here), but it also
  # timed a whole pwsh start, and on this box a start takes 10-40 s at times: release full run #5 (pooled) read 6.3 s,
  # and 3a was red in the first pooled run (92e3ca8c) too, although the planted holder (pid 999998, not a multiple of
  # 4, so never a live Windows pid) cannot take the orphan branch at all.
  Check '3a a dead holder is reclaimed without the orphan wait' ($r.out -match 'reclaiming stale lock from dead pid 999998' -and $r.out -notmatch 'ORPHANED') "sec=$sec (not judged); output: $($r.out)"
} finally {
  foreach ($k in $kids) { try { if (-not $k.HasExited) { & taskkill /PID $k.Id /T /F 2>&1 | Out-Null } } catch {} }
  if ($prevSession) { $env:AGENTQ_SESSION = $prevSession } else { Remove-Item Env:AGENTQ_SESSION -ErrorAction SilentlyContinue }
  Remove-Item Env:RUN_BUILD_NO_AGENTQ -ErrorAction SilentlyContinue
  Remove-Item Env:RUN_BUILD_ORPHAN_WAIT_SEC -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
