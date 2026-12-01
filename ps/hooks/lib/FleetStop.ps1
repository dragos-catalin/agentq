# FleetStop.ps1 - deliver a LATCHED "stop the fleet" signal to every chat, and keep it in force until
# the owner confirms the whole fleet has stopped.
#
# Why it exists (2026-11-30): `agentq ask -To any` writes one durable message every REGISTERED session
# prints on its next agentq call. Measured live: 8 reached while 18-22 chats were active - a chat that
# works without calling agentq never runs that code path. Hooks DO fire in every chat, so they carry the
# signal. But a MESSAGE with an age window EXPIRES, and a chat that saw it expire said "no STOP FLEET
# broadcast is active, I can continue" and RESUMED. So the signal is not a message: it is a LATCH.
#
# The latch is a file, `~/.codai/coord/fleet-stop.json`. While it exists (and `armed` is true) the fleet
# stop is IN FORCE - no time window, no pruning, no store rotation can clear it. It is cleared ONLY by an
# explicit owner action (`fleet-stop.ps1 -Clear`), run after confirming every agent is stopped and no
# background command can wake one. A chat that stops correctly stays stopped: the latch remains, so a
# later prompt re-injects the signal and a later turn end is gated again.
#
# Contract: no output on failure, never throws. A delivery hook that breaks a turn is worse than none.
# ASCII only; PowerShell 5.1 compatible (VS Code invokes hooks as powershell.exe).

function Get-FleetStopRoot {
  $state = $env:AGENTQ_HOME
  if (-not $state) {
    $userHome = $env:USERPROFILE
    if (-not $userHome) { $userHome = $HOME }
    if (-not $userHome) { return $null }
    $state = Join-Path $userHome '.codai\coord'
  }
  return $state
}

function Get-FleetStopDir { return (Join-Path (Get-FleetStopRoot) 'msgs') }
function Get-FleetStopLatchPath { return (Join-Path (Get-FleetStopRoot) 'fleet-stop.json') }

function ConvertTo-FleetSafe([string]$s) {
  if ($null -eq $s) { return '' }
  return ($s -replace '[^A-Za-z0-9._-]', '_')
}

# Armed when the latch file exists and its `armed` is not explicitly false.
function Get-FleetStopLatch {
  try {
    $f = Get-FleetStopLatchPath
    if (-not $f -or -not [IO.File]::Exists($f)) { return $null }
    $j = $null
    try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable } catch { return $null }
    if (-not $j) { return $null }
    if ($j.ContainsKey('armed') -and -not [bool]$j['armed']) { return $null }
    return $j
  } catch { return $null }
}

# Arm the latch. Idempotent; re-arming refreshes the timestamp but keeps the original reason unless given.
function Set-FleetStopLatch {
  param([string]$Reason = '', [string]$By = 'agent')
  try {
    $f = Get-FleetStopLatchPath
    if (-not $f) { return $false }
    $dir = Split-Path $f -Parent
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $prev = Get-FleetStopLatch
    $reason = $Reason
    if (-not $reason -and $prev) { $reason = "$($prev['reason'])" }
    $rec = [ordered]@{
      v = 1; armed = $true
      at = (Get-Date).ToUniversalTime().ToString('o')
      by = $By
      reason = $reason
      note = 'Cleared ONLY by fleet-stop.ps1 -Clear, after the owner confirms the whole fleet stopped.'
    }
    [IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
    return $true
  } catch { return $false }
}

function Clear-FleetStopLatch {
  param([string]$Reason = '')
  try {
    $f = Get-FleetStopLatchPath
    if ($f -and [IO.File]::Exists($f)) {
      if ($Reason) {
        $rec = [ordered]@{ v = 1; armed = $false; at = (Get-Date).ToUniversalTime().ToString('o'); reason = $Reason }
        [IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
      } else {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
      }
    }
    return $true
  } catch { return $false }
}

# The newest broadcast that carries the instruction text (for the notice body); the LATCH decides whether
# a stop is in force, this only supplies the wording.
function Get-FleetStopTextFallback {
  param([int]$MaxAgeMin = 1440)
  try {
    $dir = Get-FleetStopDir
    if (-not $dir -or -not [IO.Directory]::Exists($dir)) { return '' }
    $cut = (Get-Date).ToUniversalTime().AddMinutes(-1 * $MaxAgeMin)
    $best = ''; $bestAt = [DateTime]::MinValue
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      if ($f.Name -like '.ack-*') { continue }
      $j = $null
      try { $j = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json -AsHashtable } catch { continue }
      if (-not $j) { continue }
      if ("$($j['to'])" -ne 'any') { continue }
      $msg = "$($j['message'])"
      if ($msg -notmatch '\[STOP FLEET') { continue }
      $atUtc = (Get-Item -LiteralPath $f.FullName).LastWriteTime.ToUniversalTime()
      if ($atUtc -lt $cut) { continue }
      if ($atUtc -gt $bestAt) { $bestAt = $atUtc; $best = $msg }
    }
    return $best
  } catch { return '' }
}

# The single question a hook asks: is a fleet stop in force RIGHT NOW? The LATCH decides (never ages
# out). The message store is only consulted for the instruction text. Returns @{ latched; id; text;
# ageMin } or $null.
function Get-FleetStop {
  param([int]$MaxAgeMin = 0, [string]$SessionId)
  try {
    $latch = Get-FleetStopLatch
    $msg = Get-FleetStopTextFallback
    if (-not $latch -and -not $msg) { return $null }
    if (-not $msg) { $msg = 'Fleet stop in force (latched).' }
    $age = -1
    if ($latch -and $latch['at']) {
      $dto = [DateTimeOffset]::MinValue
      if ([DateTimeOffset]::TryParse("$($latch['at'])", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$dto)) {
        $age = [int]((Get-Date).ToUniversalTime() - $dto.UtcDateTime).TotalMinutes
      }
    }
    return @{ latched = [bool]$latch; id = 'latch'; text = $msg; ageMin = $age }
  } catch { return $null }
}

# Per-session markers, so the STOP gate fires once (the finishing turn) and then lets the chat stop, while
# a NEW prompt re-arms it: the prompt notice CLEARS the stop ack, the stop hooks SET it.
function Get-FleetStopAckPath {
  param([string]$SessionId, [string]$Kind)
  $dir = Get-FleetStopDir
  $sid = ConvertTo-FleetSafe $SessionId
  if (-not $dir -or -not $sid) { return $null }
  return (Join-Path $dir ('.ack-' + $sid + '-' + $Kind))
}

function Test-FleetStopAck {
  param([string]$SessionId, [string]$Kind)
  $p = Get-FleetStopAckPath -SessionId $SessionId -Kind $Kind
  if (-not $p) { return $false }
  return [IO.File]::Exists($p)
}

function Set-FleetStopAck {
  param([string]$SessionId, [string]$Kind)
  try {
    $p = Get-FleetStopAckPath -SessionId $SessionId -Kind $Kind
    if (-not $p) { return }
    $dir = Split-Path $p -Parent
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    [IO.File]::WriteAllText($p, ((Get-Date).ToUniversalTime().ToString('o')), [Text.UTF8Encoding]::new($false))
  } catch { }
}

function Clear-FleetStopAck {
  param([string]$SessionId, [string]$Kind)
  $p = Get-FleetStopAckPath -SessionId $SessionId -Kind $Kind
  if ($p -and [IO.File]::Exists($p)) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}

# The instruction handed to a chat. Short on purpose: additionalContext and a Stop reason are re-sent and
# billed on every later model call. It says exactly what the owner asked for on 2026-11-30.
function Format-FleetStopNotice {
  param($FleetStop)
  if (-not $FleetStop) { return '' }
  $age = 'unknown'
  if ($null -ne $FleetStop['ageMin'] -and [int]$FleetStop['ageMin'] -ge 0) { $age = "$($FleetStop['ageMin']) min" }
  $mode = 'active'
  if ($FleetStop['latched']) { $mode = 'LATCHED - it stays in force until the owner clears it, it does NOT expire' }
  $lines = @(
    'FLEET STOP IS IN FORCE (' + $mode + '; armed ' + $age + ' ago).',
    'This is NOT a cue to resume. Do this, in this order, then end the turn:',
    '  1. finish or shelve the step in flight; START NOTHING NEW (no new slot, job, build or subagent);',
    '  2. commit what is worth keeping, and land it if it is ready (agentq commit / agentq land);',
    '  3. write the handoff note (repository memory, repo/handoffs/<date>-<slug>.md) with what is done,',
    '     what is left and where the state lives, plus a ready-to-paste continuation prompt;',
    '  4. release any lane you hold;',
    '  5. STOP. Do NOT ask the user another round of questions, do not ask whether to stop, and do not',
    '     treat an absent message as permission to continue - the latch is the signal, and it is present.',
    'Instruction: ' + $FleetStop['text']
  )
  return ($lines -join "`n")
}
