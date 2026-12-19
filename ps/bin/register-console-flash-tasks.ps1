# Registers the console-flash AUXILIARY tasks (idempotent; run after an install):
#   codai-console-flash-report  weekly (Sun 04:20) - the dated report file
#   codai-console-spawn-scan    6-hourly (from 02:17) - machine-wide static scan, report only
#   codai-console-flash-sync    6-hourly (from 05:37) - keep the live helpers equal to the repo copy
# Every action goes through wscript + hidden-run.vbs, so no task can flash a console window itself
# (the exact class the whole subsystem exists for). Each registration is read back and REFUSED if the
# action does not reference hidden-run.vbs.
#
#   pwsh -NoProfile -File register-console-flash-tasks.ps1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$bin = $PSScriptRoot
$vbs = Join-Path $bin 'hidden-run.vbs'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path -LiteralPath $vbs)) { throw "missing $vbs (the hidden runner, mapped by install.ps1)" }

function Register-Hidden([string]$Name, [string]$Schedule, [string]$Script, [string[]]$Extra) {
    $scriptPath = Join-Path $bin $Script
    if (-not (Test-Path -LiteralPath $scriptPath)) { throw "missing $scriptPath" }
    $trArgs = @('--wait', '"' + $pwsh + '"', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $scriptPath + '"'))
    if ($Extra) { $trArgs += $Extra }
    $tr = 'wscript.exe "' + $vbs + '" ' + ($trArgs -join ' ')
    $full = @('schtasks.exe', '/Create', '/TN', $Name, '/F', '/TR', $tr)
    $full += $Schedule.Split(' ')
    & $full[0] $full[1..($full.Count - 1)] | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "schtasks /Create failed for $Name ($LASTEXITCODE)" }
    $q = & schtasks.exe /query /tn $Name /fo list /v | Out-String
    if ($q -notmatch 'hidden-run') { throw "readback: $Name does not reference hidden-run.vbs" }
    if ($q -notmatch [regex]::Escape((Split-Path -Leaf $Script))) { throw "readback: $Name does not reference $Script" }
    Write-Output ("registered '$Name'")
}

Register-Hidden 'codai-console-flash-report' '/SC WEEKLY /D SUN /ST 04:20' 'console-flash-report-weekly.ps1' @()
Register-Hidden 'codai-console-spawn-scan' '/SC MINUTE /MO 360 /ST 02:17' 'scan-console-spawns.ps1' @()
Register-Hidden 'codai-console-flash-sync' '/SC MINUTE /MO 360 /ST 05:37' 'sync-console-flash.ps1' @()
Write-Output 'done'
exit 0
