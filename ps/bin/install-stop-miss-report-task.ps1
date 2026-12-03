<#
.SYNOPSIS
  (Re)register the codai-stop-miss-report scheduled task (weekly).

.WHY THIS EXISTS
  Same reason as install-tracker-scan-task.ps1: a task definition typed once by hand
  is not recoverable from the script it runs, so the registration lives in the
  repository beside the runner. The weekly miss report exists so the NEXT class of
  "the chat stopped with work left" is visible without the user having to notice it
  (both fixes on 2026-11-29 were found only because he noticed).

.NOTES
  Uses wscript + hidden-run.vbs so an Interactive logon never sees a console flash,
  and passes --wait so the task's LastTaskResult is the RUNNER's exit code.
  Default: Monday 09:30 local, after the weekly release work has settled.
#>
[CmdletBinding()]
param([string]$Time = '09:30', [ValidateSet('MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN')][string]$Day = 'MON', [switch]$WhatIf)

$ErrorActionPreference = 'Stop'

$runner = Join-Path $env:USERPROFILE '.copilot\bin\stop-miss-report-task.ps1'
$vbs = @((Join-Path $PSScriptRoot 'hidden-run.vbs'), 'E:\gh\vmui\scripts\hidden-run.vbs') | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe' }
$taskName = 'codai-stop-miss-report'

foreach ($p in @($runner, $vbs, $pwsh)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "missing: $p" }
}

$tr = 'wscript.exe "{0}" --wait "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" -Days 7' -f $vbs, $pwsh, $runner
Write-Host "task to run:`n  $tr"
if ($WhatIf) { Write-Host '(WhatIf: not registering)'; return }

& schtasks.exe /Create /TN $taskName /SC WEEKLY /D $Day /ST $Time /RU $env:USERNAME /F /TR $tr | Out-String | Write-Host
& schtasks.exe /Query /TN $taskName /FO LIST | Select-String -Pattern 'TaskName|Next Run|Schedule|Start Time' | ForEach-Object { $_.Line }
