<#
.SYNOPSIS
  Owner-only: issue / show / verify / revoke the command-ticket that lets ONE
  destructive command shape through the PreToolUse guard's HARD block.

.DESCRIPTION
    command-ticket.ps1 -Issue -Hours 1 -Reason '<why>' -Match '<regex>' [-Match '<regex2>']
    command-ticket.ps1 -Show
    command-ticket.ps1 -Verify
    command-ticket.ps1 -Revoke

  The guard (guard-tooluse.ps1) hard-DENIES object-storage deletes, destructive
  SQL and force-pushes with no agent override. This ticket is the ONLY override:
  with a valid, unexpired ticket whose -Match regex matches the exact command, the
  guard ALLOWS it (and journals the use to <coord>\command-ticket-uses.jsonl).
  Without one the hard block stands.

  Issuing is interactive on purpose: it must run in a real console and the script
  refuses when stdin is redirected, which is how every agent terminal runs, so an
  agent cannot mint its own authorisation.

  Anchor -Match on the SPECIFIC target (e.g. the exact bucket prefix), never a
  broad pattern. A pattern that matches the empty string is refused.
#>
[CmdletBinding(DefaultParameterSetName = 'Show')]
param(
  [Parameter(ParameterSetName = 'Issue', Mandatory)] [switch]$Issue,
  [Parameter(ParameterSetName = 'Issue')] [string[]]$Match,
  [Parameter(ParameterSetName = 'Issue')] [ValidateRange(0.01, 24)] [double]$Hours = 1,
  [Parameter(ParameterSetName = 'Issue')] [string]$Reason = '',
  [Parameter(ParameterSetName = 'Show')] [switch]$Show,
  [Parameter(ParameterSetName = 'Verify', Mandatory)] [switch]$Verify,
  [Parameter(ParameterSetName = 'Revoke', Mandatory)] [switch]$Revoke
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\CommandTicket.ps1')
$dir = Get-CommandTicketDir
$file = Join-Path $dir 'command-ticket.json'

function Show-Ct {
  $r = Get-CommandTicket -Dir $dir
  if (-not $r.Ticket) { Write-Host "no command-ticket ($file)"; return 1 }
  $t = $r.Ticket
  Write-Host "ticket   : $(if ($r.Valid) { 'VALID' } else { "INVALID ($($r.Reason))" })"
  Write-Host "issued   : $($t.issued_at)"
  Write-Host "expires  : $($t.expires_at)"
  Write-Host "reason   : $($t.reason)"
  $i = 0
  foreach ($p in @($t.match)) { Write-Host ("  match[{0}] : {1}" -f $i, $p); $i++ }
  return $(if ($r.Valid) { 0 } else { 1 })
}

switch ($PSCmdlet.ParameterSetName) {
  'Show' { exit (Show-Ct) }

  'Verify' {
    $r = Get-CommandTicket -Dir $dir
    Write-Host "command-ticket : $(if ($r.Valid) { 'VALID' } else { "INVALID ($($r.Reason))" })"
    if (-not $r.Valid) { Write-Host 'verdict        : UNUSABLE'; exit 1 }
    $count = @($r.Ticket.match).Count
    Write-Host "patterns       : $count"
    if (-not $count) { Write-Host 'verdict        : UNUSABLE - no patterns'; exit 1 }
    Write-Host 'verdict        : USABLE'
    exit 0
  }

  'Revoke' {
    if (Test-Path $file) { Remove-Item $file -Force; Write-Host "revoked $file" } else { Write-Host 'no command-ticket to revoke' }
    exit 0
  }

  'Issue' {
    if (-not $Match) { throw '-Match <regex>[,<regex>] is required' }
    if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive) {
      [Console]::Error.WriteLine('refusing: command-ticket issuance requires an interactive console (stdin redirected or non-interactive session). Run this yourself in a terminal.')
      exit 3
    }
    $preview = @($Match | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ', '
    $why = if ($Reason) { $Reason } else { '(no reason given)' }
    $ans = Read-Host "Type YES to authorise agents to run commands matching [$preview] for $Hours h - $why"
    if ($ans -cne 'YES') { [Console]::Error.WriteLine('not confirmed'); exit 4 }
    Initialize-CommandTicketKey -Dir $dir | Out-Null
    $f = New-CommandTicket -Match $Match -Hours $Hours -Reason $Reason -Dir $dir
    Write-Host "issued $f"
    exit (Show-Ct)
  }
}
