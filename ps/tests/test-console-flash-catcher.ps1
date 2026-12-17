# The console-flash catcher is the machine's safety net against visible cmd/powershell windows, and a
# safety net that dies silently is not one (2026-12-16: the catcher crashed and the ensure script kept
# "seeing" a heartbeat that a dead process had left behind). This suite proves the RESURRECTION path
# end to end where the catcher is installed: kill it, run the ensure script, require a NEW pid that is
# alive with a fresh heartbeat. Where the catcher is not installed (a fresh machine, another box) the
# live stages print SKIP - the source and registration checks still run.
[CmdletBinding()]
param(
  [string]$Bin = (Join-Path $env:USERPROFILE '.copilot\bin')
)
$ErrorActionPreference = 'Continue'
$fail = 0
function Check([string]$n, [bool]$ok, [string]$d = '') {
  if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fail++ }
}
$src = Join-Path $PSScriptRoot '..\bin'

# 1. versioned sources exist and parse (a broken copy is a net with a hole in it)
foreach ($f in 'console-flash-catcher.ps1', 'ensure-console-flash-catcher.ps1', 'register-console-flash-catcher.ps1') {
  $p = Join-Path $src $f
  Check "source $f present" (Test-Path $p) $p
  if (Test-Path $p) {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$t, [ref]$e)
    Check "source $f parses" (@($e).Count -eq 0) (($e | Select-Object -First 1).Message)
  }
}

# 2. the register script pins BOTH halves of the no-flash convention
$regPath = Join-Path $src 'register-console-flash-catcher.ps1'
if (Test-Path $regPath) {
  $reg = Get-Content $regPath -Raw
  Check 'register script routes the task through hidden-run.vbs' ($reg -match 'hidden-run') ''
  Check 'register script points at the ensure script' ($reg -match 'ensure-console-flash-catcher') ''
}

# 3. resurrection, only where a catcher is actually running
$hb = Join-Path $Bin 'console-flash-catcher.hb'
$ensure = Join-Path $Bin 'ensure-console-flash-catcher.ps1'
# Self-match trap (measured 2026-12-16): this suite's OWN file name contains the string it searches
# for, so a naive -match killed the suite's own process (exit -1, the real catcher untouched). Exclude
# the current process, this suite and the ensure/register helpers by name.
$live = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
  $_.ProcessId -ne $PID -and
  $_.CommandLine -match '(?<![\w-])console-flash-catcher\.ps1' -and
  $_.CommandLine -notmatch 'ensure-|register-|test-|testconsole'
  })
if (-not (Test-Path $ensure)) {
  Write-Host 'SKIP resurrection: catcher not installed on this machine'
} else {
  # No live catcher is NOT a reason to skip: a dead catcher is exactly what this stage must heal
  # (measured 2026-12-16 - a crashed catcher left the net down and the skip reported it as fine).
  $oldPid = ((Get-Content $hb -Raw -ErrorAction SilentlyContinue) + '').Trim()
  foreach ($p in $live) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 1
  & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ensure | Out-Null
  $ok = $false; $newPid = ''
  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    if (-not (Test-Path $hb)) { continue }
    $newPid = ((Get-Content $hb -Raw -ErrorAction SilentlyContinue) + '').Trim()
    if ($newPid -match '^\d+$' -and $newPid -ne $oldPid -and (Get-Process -Id ([int]$newPid) -ErrorAction SilentlyContinue)) { $ok = $true; break }
  }
  Check 'ensure resurrects the catcher (new pid, alive, fresh heartbeat)' $ok "old=$oldPid new=$newPid"
  $age = if (Test-Path $hb) { ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds } else { 9999 }
  Check 'heartbeat is fresh after resurrection' ($age -lt 60) "age=$([int]$age)s"
}

# 4. task readback, only where the task exists
$q = & schtasks.exe /query /tn codai-console-flash-catcher /fo list /v 2>$null | Out-String
if ($LASTEXITCODE -eq 0) {
  Check 'task action goes through wscript hidden-run' ($q -match 'hidden-run') ''
  Check 'task action points at the ensure script' ($q -match 'ensure-console-flash-catcher') ''
} else {
  Write-Host 'SKIP task readback: codai-console-flash-catcher not registered on this machine'
}

# 5. app-error contract (owner, 2026-12-17): the "<exe> - Application Error (0xc0000142)" dialogs MUST
# stay VISIBLE - the catcher OBSERVES them (APPERROR record with the blocked process + parent chain)
# and never dismisses. A dismissal regression would re-hide the signal the owner wants to see.
$catSrc = Get-Content (Join-Path $src 'console-flash-catcher.ps1') -Raw
Check 'app-error titles are matched (Test-AppErrorTitle)' ($catSrc -match 'function Test-AppErrorTitle') ''
Check 'app-error events are recorded (kind=APPERROR)' ($catSrc -match "kind='APPERROR'") ''
Check 'app-error records say the dialog was KEPT VISIBLE' ($catSrc -match 'kept-visible') ''
Check 'the catcher never dismisses a dialog (no Dismiss call)' ($catSrc -notmatch 'Dismiss\(') ''
Check 'the catcher samples session resources (SessionObjects)' ($catSrc -match 'SessionObjects') ''
Check 'the catcher counts console windows at each event (CountConsoles)' ($catSrc -match 'CountConsoles') ''

if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
