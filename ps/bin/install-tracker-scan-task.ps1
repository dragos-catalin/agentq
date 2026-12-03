<#
.SYNOPSIS
  (Re)register the codai-tracker-scan scheduled task.

.WHY THIS EXISTS
  Same reason as install-stray-reaper-task.ps1: a task definition typed once by hand is not recoverable
  from the script it runs, so the registration lives in the repository beside the runner. Run it after
  restoring the scripts, or to change the schedule.

.NOTES
  Two things this gets right that a hand-typed `schtasks /Create` does not:
    * the console program is launched through wscript + hidden-run.vbs, because a task whose action is
      pwsh.exe directly flashes a console window on every run under an Interactive logon;
    * the launcher is passed `--wait`, so the task's LastTaskResult is the RUNNER's exit code. Without
      it the launcher returns 0 immediately and a scan that has been failing for weeks still looks green
      (measured 2026-11-22 on the hub mirror: HTTP 400 for 6.5 h, LastTaskResult 0).
#>
[CmdletBinding()]
param(
  [string]$Time = '04:20',
  [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'

$runner = Join-Path $env:USERPROFILE '.copilot\bin\tracker-scan-task.ps1'
$vbs = @((Join-Path $PSScriptRoot 'hidden-run.vbs'), 'E:\gh\vmui\scripts\hidden-run.vbs') | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe' }
$taskName = 'codai-tracker-scan'

foreach ($p in @($runner, $vbs, $pwsh)) {
  if (-not (Test-Path -LiteralPath $p)) { throw "missing: $p" }
}

# 04:20, deliberately before codai-stray-reaper (04:50): the reaper's report is easier to read against a
# day whose index is already rebuilt, and the two must not contend for the same minute.
$tr = 'wscript.exe "{0}" --wait "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}"' -f $vbs, $pwsh, $runner
Write-Host "task to run:`n  $tr"

if ($WhatIf) { Write-Host '(WhatIf: not registering)'; return }

& schtasks.exe /Create /TN $taskName /SC DAILY /ST $Time /RU $env:USERNAME /F /TR $tr | Out-String | Write-Host

# `schtasks /Create` gives the task NO execution time limit, and the default multiple-instances policy
# is IgnoreNew. Together those are a silent failure mode: one run that wedges (a git spawn waiting on a
# busy machine, measured 2026-11-29) makes every later run a no-op while Status reads "Running" and
# LastTaskResult keeps the stale value - the job looks alive and has stopped doing anything. A 30-minute
# bound turns that into a recorded failure, and the policy is stated rather than inherited.
$set = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
$set.Settings.ExecutionTimeLimit = 'PT30M'
$set.Settings.MultipleInstances = 'IgnoreNew'
# `Set-ScheduledTask -TaskName x -InputObject y` is a PARAMETER-SET conflict ("Parameter set cannot be
# resolved using the specified named parameters") and it fails the whole registration AFTER the task was
# created, so the settings silently kept their defaults (measured: ExecutionTimeLimit read back PT72H).
# -InputObject alone carries the name.
Set-ScheduledTask -InputObject $set | Out-Null

# Read back the SETTINGS too, not just the action: the first version of this installer reported success
# while the limit had never been applied.
$chk = Get-ScheduledTask -TaskName $taskName
if ($chk.Settings.ExecutionTimeLimit -ne 'PT30M') { throw "execution time limit did not apply (got '$($chk.Settings.ExecutionTimeLimit)')" }

# Read the definition back: /Create reporting SUCCESS says nothing about what was stored.
$back = (& schtasks.exe /query /tn $taskName /v /fo list 2>&1) -join "`n"
foreach ($k in 'Task To Run', 'Schedule Type', 'Start Time', 'Run As User', 'Status') {
  $line = ($back -split "`r?`n" | Where-Object { $_ -match "^\s*$([regex]::Escape($k))" } | Select-Object -First 1)
  if ($line) { Write-Host $line.Trim() }
}
if ($back -notmatch [regex]::Escape($runner)) { throw 'read-back does not name the runner script - registration did not land' }
if ($back -notmatch '--wait') { throw 'read-back does not carry --wait - LastTaskResult would be meaningless' }
Write-Host "OK: $taskName registered and read back."
