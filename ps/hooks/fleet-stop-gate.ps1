# fleet-stop-gate.ps1 - Stop hook: while the fleet-stop LATCH is armed, force a chat to FINISH, not to ask.
#
# Part of the "stop the fleet" delivery (2026-11-30). Fires once per session while the latch is armed (the
# per-session 'stop' ack), then lets the chat end - the finishing turn has been forced. A NEW prompt clears
# that ack (fleet-stop-notice.ps1), so a chat that resumes is gated again. One JSON object on stdout at
# exit 0 forces the turn (GitHub hooks reference). Subagents are skipped (the parent's own Stop is gated).
# ASCII only; PowerShell 5.1 compatible.
$ErrorActionPreference = 'SilentlyContinue'

try {
  $raw = ''
  # 2026-12-01: in-process (hook-stop.ps1) the payload arrives through the environment.
  if ($env:CODAI_HOOK_PAYLOAD) { $raw = $env:CODAI_HOOK_PAYLOAD }
  else {
  try {
    $in = [Console]::OpenStandardInput()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
    $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
  } catch { $raw = '' }
  }
  if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  if (-not $raw) { exit 0 }

  $p = $null
  try { $p = $raw | ConvertFrom-Json } catch { exit 0 }
  if (-not $p) { exit 0 }

  $ev = "$($p.hook_event_name)$($p.hookEventName)"
  if ($ev -eq 'SubagentStop') { exit 0 }
  if ($ev -and $ev -ne 'Stop') { exit 0 }
  if ($env:CODAI_STOP_STATE_DIR) { exit 0 }

  . (Join-Path $PSScriptRoot 'lib\FleetStop.ps1')

  $sid = ''
  if ($p.PSObject.Properties.Name -contains 'session_id') { $sid = "$($p.session_id)" }

  $fleet = Get-FleetStop
  if (-not $fleet) { exit 0 }
  if (Test-FleetStopAck -SessionId $sid -Kind 'stop') { exit 0 }

  $notice = Format-FleetStopNotice $fleet
  if (-not $notice) { exit 0 }
  Set-FleetStopAck -SessionId $sid -Kind 'stop'

  $reason = $notice + "`nThis is the fleet-stop gate: end the turn by ACTING on the list above, not by asking the user."
  @{ decision = 'block'; reason = $reason; hookSpecificOutput = @{
      hookEventName = 'Stop'; decision = 'block'; reason = $reason
    } } | ConvertTo-Json -Compress -Depth 5 | Write-Output
  exit 0
} catch { exit 0 }
