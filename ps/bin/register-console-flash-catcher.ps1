# Registers (or updates) the machine scheduled task that keeps the console-flash catcher alive.
# Idempotent: re-running replaces the task. The action goes through wscript + hidden-run.vbs so the
# task itself NEVER flashes a console window - the exact measured class this catcher exists for
# (a sibling chat's one-shot task flashed a foreground pwsh at 20:13 on 2026-12-16).
# Run after an install:  pwsh -NoProfile -File register-console-flash-catcher.ps1
[CmdletBinding()]
param(
  [int]$EveryMinutes = 15
)
$ErrorActionPreference = 'Stop'
$bin = $PSScriptRoot
$ensure = Join-Path $bin 'ensure-console-flash-catcher.ps1'
$vbs = Join-Path $bin 'hidden-run.vbs'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path $ensure)) { throw "missing $ensure" }
if (-not (Test-Path $vbs)) { throw "missing $vbs (the hidden runner, mapped by install.ps1)" }
if ($EveryMinutes -lt 1 -or $EveryMinutes -gt 1439) { throw 'EveryMinutes must be 1..1439 (schtasks /SC MINUTE cap)' }
$tr = 'wscript.exe "' + $vbs + '" --wait "' + $pwsh + '" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $ensure + '"'
$name = 'codai-console-flash-catcher'
& schtasks.exe /Create /TN $name /SC MINUTE /MO $EveryMinutes /F /TR $tr | Out-Host
if ($LASTEXITCODE -ne 0) { throw "schtasks /Create failed ($LASTEXITCODE)" }
# readback: the registered action must be the hidden-run form (a bare pwsh action would flash on every fire)
$q = & schtasks.exe /query /tn $name /fo list /v | Out-String
if ($q -notmatch 'hidden-run') { throw 'readback: task action does not reference hidden-run.vbs' }
if ($q -notmatch 'ensure-console-flash-catcher') { throw 'readback: task action does not reference the ensure script' }
Write-Host "registered '$name' (every $EveryMinutes min) through $vbs"
