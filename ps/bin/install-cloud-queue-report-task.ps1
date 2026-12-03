# (Re)register the codai-cloud-queue-report scheduled task.
#
# WHY THIS EXISTS: cloud-queue-report.ps1 is only useful if something runs it. An unclaimed queue entry
# is invisible by construction - the runner deletes a spec the instant it claims it, so an entry that
# stays means no workspace ever took the job, and the client has already printed a job id to whoever
# queued it (job 20261126-081241-fda408 left nothing else at all). The client now marks such a spec
# `abandonedAt` when it gives up, but a client killed with its terminal never gets to, so the queue has to
# be looked at on a schedule rather than when an agent happens to think of it.
#
# Registered against the INSTALLED copy when it is there (the agentq-install-sync task keeps it current),
# and against the repository copy otherwise, so this works before the next install too.
#
# The console EXE must be launched through wscript + hidden-run.vbs: a scheduled task whose action is
# pwsh.exe directly flashes a console window on every run under an Interactive logon.
[CmdletBinding()]
param(
  [string]$Time = '06:10',
  [int]$MinAge = 60,
  [string]$Source = '',
  [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'

if (-not $Source) {
  $installed = Join-Path $env:USERPROFILE '.copilot\bin\cloud-queue-report.ps1'
  $repo = Join-Path $PSScriptRoot 'cloud-queue-report.ps1'
  $Source = if (Test-Path -LiteralPath $installed) { $installed } else { $repo }
}
if (-not (Test-Path -LiteralPath $Source)) {
  throw "cloud-queue-report.ps1 not found at $Source - copy it to ~/.copilot/bin first (agentq ps/install.ps1), or pass -Source"
}

$vbs = 'E:\gh\vmui\scripts\hidden-run.vbs'
$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe' }
foreach ($p in @($vbs, $pwsh)) { if (-not (Test-Path -LiteralPath $p)) { throw "missing: $p" } }

$tr = 'wscript.exe "{0}" "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" -MinAge {3}' -f $vbs, $pwsh, $Source, $MinAge
Write-Host "task to run:`n  $tr"

if ($WhatIf) { Write-Host '(WhatIf: not registering)'; return }

& schtasks.exe /Create /TN codai-cloud-queue-report /SC DAILY /ST $Time /RU $env:USERNAME /F /TR $tr | Out-String | Write-Host

# Read the definition back: /Create reporting SUCCESS says nothing about what was stored.
$back = (& schtasks.exe /query /tn codai-cloud-queue-report /v /fo list 2>&1) -join "`n"
foreach ($k in 'Task To Run', 'Schedule Type', 'Start Time', 'Run As User', 'Status') {
  $line = ($back -split "`r?`n" | Where-Object { $_ -match "^\s*$([regex]::Escape($k))" } | Select-Object -First 1)
  if ($line) { Write-Host $line.Trim() }
}
if ($back -notmatch [regex]::Escape($Source)) { throw 'read-back does not name the report script - registration did not land' }
Write-Host 'OK: codai-cloud-queue-report registered and read back.'
