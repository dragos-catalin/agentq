# fleet-stop.ps1 - arm, inspect or CLEAR the fleet-stop LATCH.
#
# The latch (lib/FleetStop.ps1, ~/.codai/coord/fleet-stop.json) is what keeps a "stop the fleet" signal
# in force. It does NOT expire; the hooks force every chat to finish while it is armed. Clear it ONLY
# after you have confirmed the whole fleet stopped and no background command can wake an agent.
#
#   pwsh -NoProfile -File fleet-stop.ps1 -Arm   -Reason "machine restart"
#   pwsh -NoProfile -File fleet-stop.ps1 -Status
#   pwsh -NoProfile -File fleet-stop.ps1 -Clear -Reason "confirmed: all agents stopped"
#
# -Arm also broadcasts the agentq message (the textual instruction every registered session reads), so
# one command arms the latch AND notifies the fleet.
[CmdletBinding()]
param(
  [switch]$Arm,
  [switch]$Clear,
  [switch]$Status,
  [string]$Reason = '',
  [switch]$NoBroadcast
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\FleetStop.ps1')

function Show-Status {
  $latch = Get-FleetStopLatch
  $f = Get-FleetStopLatchPath
  if ($latch) {
    "LATCH: ARMED"
    "  file  : $f"
    "  at    : $($latch['at'])"
    "  by    : $($latch['by'])"
    "  reason: $($latch['reason'])"
  } else {
    "LATCH: clear ($f)"
  }
  $msgs = @(Get-ChildItem -LiteralPath (Get-FleetStopDir) -Filter '*.json' -File -ErrorAction SilentlyContinue)
  "messages in store: $($msgs.Count)"
}

if ($Status -or (-not $Arm -and -not $Clear)) { Show-Status; exit 0 }

if ($Arm) {
  $r = $Reason; if (-not $r) { $r = 'fleet stop armed' }
  [void](Set-FleetStopLatch -Reason $r -By 'owner')
  if (-not $NoBroadcast) {
    $q = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1'
    if (Test-Path $q) {
      $msg = "[STOP FLEET] " + $r + ". All chats: finish or shelve the step in flight, START NOTHING NEW (no new slot, job, build or subagent), commit, land what is ready, write the handoff + the continuation prompt, release your lane, and STOP. The stop is LATCHED: it stays in force until the owner clears it. Do not ask another round of questions."
      & $q ask -To any -Message $msg | Out-String
    } else { "WARN: agentq.ps1 not found; latch armed, message not broadcast" }
  }
  Show-Status
  exit 0
}

if ($Clear) {
  [void](Clear-FleetStopLatch -Reason $Reason)
  "LATCH cleared" + $(if ($Reason) { " ($Reason)" } else { '' })
  Show-Status
  exit 0
}
