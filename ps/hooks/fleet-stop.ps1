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
  [switch]$NoBroadcast,
  [switch]$CloseMessages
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
      $out = (& $q ask -To any -Message $msg | Out-String)
      $out.Trim()
      # agentq answers "asked <id> to any (...)"; the id is recorded in the latch so -Clear can
      # close this exact message instead of leaving a nag that says the opposite of the truth.
      $mid = ''
      if ($out -match 'asked\s+([0-9A-Za-z]{6,12})\s+to') { $mid = $Matches[1] }
      if ($mid -and (Set-FleetStopLatch -Reason $r -By 'owner' -MsgId $mid)) { "recorded message id: $mid" }
      else { "WARN: the broadcast id could not be recorded; -Clear will not be able to close the message" }
    } else { "WARN: agentq.ps1 not found; latch armed, message not broadcast" }
  }
  Show-Status
  exit 0
}

if ($Clear) {
  # Read the latch BEFORE clearing it: the message id it recorded is the only way to close the exact
  # broadcast, and a clear without a reason deletes the file outright.
  $before = Get-FleetStopLatch
  $mid = ''
  if ($before -and $before.ContainsKey('msgId')) { $mid = "$($before['msgId'])" }
  [void](Clear-FleetStopLatch -Reason $Reason)
  "LATCH cleared" + $(if ($Reason) { " ($Reason)" } else { '' })
  if ($mid) { "message $mid : $(Close-FleetStopMessage -Id $mid)" }
  elseif ($CloseMessages) { "open stop messages : $(Close-FleetStopMessage -All)" }
  else { "note: this arm recorded no message id; pass -CloseMessages to answer every open [STOP FLEET] message" }
  Show-Status
  exit 0
}
