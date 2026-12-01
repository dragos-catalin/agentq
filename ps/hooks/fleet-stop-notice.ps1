# fleet-stop-notice.ps1 - UserPromptSubmit hook: hand a LATCHED fleet stop to every chat on every prompt.
#
# Part of the "stop the fleet" delivery (2026-11-30). The signal is a LATCH (lib/FleetStop.ps1), not a
# time-windowed message: it stays in force until the owner clears it. This hook fires on EVERY submitted
# prompt, in every chat and subagent, so (a) a chat that never calls agentq still hears it and (b) a chat
# that tries to RESUME ("continue") is countered again. It also CLEARS the session's Stop ack, so the
# finishing turn is gated once more.
#
# Advisory, READ-ONLY apart from that marker. It prints AT MOST one thing and ONLY while the latch is
# armed; every other case, and every error, exits 0 with no output. ASCII only; PowerShell 5.1 compatible.
$ErrorActionPreference = 'SilentlyContinue'

try {
  $raw = ''
  try {
    $in = [Console]::OpenStandardInput()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
    $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  } catch { $raw = '' }
  if (-not $raw) { exit 0 }

  $p = $null
  try { $p = $raw | ConvertFrom-Json } catch { exit 0 }
  if (-not $p) { exit 0 }

  $ev = "$($p.hook_event_name)$($p.hookEventName)"
  if ($ev -and $ev -ne 'UserPromptSubmit') { exit 0 }
  if ($env:CODAI_STOP_STATE_DIR) { exit 0 }

  . (Join-Path $PSScriptRoot 'lib\FleetStop.ps1')

  $fleet = Get-FleetStop
  if (-not $fleet) { exit 0 }
  $notice = Format-FleetStopNotice $fleet
  if (-not $notice) { exit 0 }

  $sid = ''
  if ($p.PSObject.Properties.Name -contains 'session_id') { $sid = "$($p.session_id)" }
  # re-arm the Stop gate for this session: whatever the chat did before, the NEXT turn end is gated.
  Clear-FleetStopAck -SessionId $sid -Kind 'stop'

  @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $notice } } |
    ConvertTo-Json -Compress -Depth 5
  exit 0
} catch { exit 0 }
