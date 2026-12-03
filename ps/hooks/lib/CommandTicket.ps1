<#
.SYNOPSIS
  Owner command-ticket: the ONLY path that lets a HARD destructive command through
  the PreToolUse guard (guard-tooluse.ps1). Dot-sourced by the guard and by
  command-ticket.ps1 (the interactive minting tool).

.DESCRIPTION
  An object-storage delete / destructive SQL / force-push is a HARD block: the
  guard denies it with no agent-side override (owner, 2026-10-19). This adds an
  explicit OWNER authorisation for ONE command shape, so an owner can pre-approve
  a destructive action and let the agent run exactly that command:

    & "~\.copilot\hooks\command-ticket.ps1" -Issue -Hours 1 -Reason '<why>' -Match '<regex>'

  Ticket file  <RulesDir>\command-ticket.json
    { issued_at, expires_at, reason, match:[regex,...], hmac }
  hmac = HMAC-SHA256 over a hand-built canonical JSON, keyed by a 32-byte secret
  in <RulesDir>\command-ticket.key stored as a DPAPI blob (CurrentUser). Issuing
  is interactive (typed YES on a real console); the minting script refuses when
  stdin is redirected, which is how every agent terminal runs.

  RulesDir = $env:CODAI_RULES_DIR (test isolation only) or ~\.copilot\rules.

  FAIL-CLOSED: a missing / unreadable / expired / tampered ticket returns $false,
  so the hard block stands. Test-CommandTicketCovers is the single query the guard
  makes; the New-/Get- functions are used by the minting tool and the suite only
  and never appear on the guard's hot path.
#>
Set-StrictMode -Off

$script:CtRulesHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }

function Get-CommandTicketDir {
  if ($env:CODAI_RULES_DIR) { return $env:CODAI_RULES_DIR }
  return (Join-Path $script:CtRulesHome '.copilot\rules')
}

function Get-CommandTicketCanonical {
  param($Ticket)
  # Hand-built canonical form: ConvertTo-Json unrolls single-element arrays and
  # differs between pwsh versions, so it is not a stable signing input.
  $match = @(@($Ticket.match) | ForEach-Object { "$_" } | Sort-Object -Unique)
  $enc = { param($s) '"' + ($s -replace '\\', '\\' -replace '"', '\"') + '"' }
  $matchJson = '[' + (($match | ForEach-Object { & $enc $_ }) -join ',') + ']'
  return '{"issued_at":' + (& $enc "$($Ticket.issued_at)") + ',"expires_at":' + (& $enc "$($Ticket.expires_at)") + ',"reason":' + (& $enc "$($Ticket.reason)") + ',"match":' + $matchJson + '}'
}

function Get-CommandTicketHmac {
  param([byte[]]$Secret, [string]$Text)
  $h = New-Object System.Security.Cryptography.HMACSHA256 (, $Secret)
  try { return ([BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLowerInvariant() }
  finally { $h.Dispose() }
}

function Get-CommandTicketSecret {
  param([string]$Dir = (Get-CommandTicketDir))
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $keyFile = Join-Path $Dir 'command-ticket.key'
  if (-not (Test-Path $keyFile)) { return $null }
  try {
    $blob = [IO.File]::ReadAllBytes($keyFile)
    return [System.Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  } catch { return $null }
}

function Initialize-CommandTicketKey {
  param([string]$Dir = (Get-CommandTicketDir))
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $keyFile = Join-Path $Dir 'command-ticket.key'
  if (Test-Path $keyFile) { return $keyFile }
  New-Item -ItemType Directory -Force $Dir | Out-Null
  $secret = New-Object byte[] 32
  [System.Security.Cryptography.RandomNumberGenerator]::Fill($secret)
  $blob = [System.Security.Cryptography.ProtectedData]::Protect($secret, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  [IO.File]::WriteAllBytes($keyFile, $blob)
  return $keyFile
}

function New-CommandTicket {
  param([Parameter(Mandatory)][string[]]$Match, [double]$Hours = 1, [string]$Reason = '', [string]$Dir = (Get-CommandTicketDir), [byte[]]$Secret)
  if ($Hours -le 0 -or $Hours -gt 24) { throw 'command-ticket lifetime must be in (0, 24] hours' }
  $pats = @($Match | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object -Unique)
  if (-not $pats.Count) { throw 'a command-ticket needs at least one -Match pattern' }
  foreach ($p in $pats) {
    if ($p.Length -lt 6) { throw "pattern too short to be a specific authorisation: '$p'" }
    $matchesEmpty = $false
    try { $matchesEmpty = ('' -match $p) } catch { throw "pattern is not a valid regex: '$p'" }
    if ($matchesEmpty) { throw "pattern matches the EMPTY string, so it authorises every command: '$p'" }
  }
  if (-not $Secret) { $Secret = Get-CommandTicketSecret -Dir $Dir }
  if (-not $Secret) { throw "no command-ticket key at $Dir\command-ticket.key" }
  $now = [DateTimeOffset]::UtcNow
  $t = [ordered]@{
    issued_at  = $now.ToString('o')
    expires_at = $now.AddHours($Hours).ToString('o')
    reason     = $Reason
    match      = $pats
  }
  $t.hmac = Get-CommandTicketHmac $Secret (Get-CommandTicketCanonical ([pscustomobject]$t))
  New-Item -ItemType Directory -Force $Dir | Out-Null
  $file = Join-Path $Dir 'command-ticket.json'
  [IO.File]::WriteAllText($file, ([pscustomobject]$t | ConvertTo-Json -Depth 4))
  return $file
}

# Returns @{ Valid; Ticket; Reason }
function Get-CommandTicket {
  param([string]$Dir = (Get-CommandTicketDir))
  $file = Join-Path $Dir 'command-ticket.json'
  if (-not (Test-Path $file)) { return @{ Valid = $false; Ticket = $null; Reason = 'no command-ticket' } }
  # ConvertFrom-Json turns ISO-8601 strings into [datetime] and loses the exact
  # text that was signed, so the timestamps are re-read as raw strings.
  try {
    $rawT = Get-Content $file -Raw
    $t = $rawT | ConvertFrom-Json
    foreach ($k in 'issued_at', 'expires_at') {
      $m = [regex]::Match($rawT, '"' + $k + '"\s*:\s*"([^"]*)"')
      if ($m.Success) { $t.$k = $m.Groups[1].Value }
    }
  } catch { return @{ Valid = $false; Ticket = $null; Reason = 'command-ticket unreadable' } }
  $secret = Get-CommandTicketSecret -Dir $Dir
  if (-not $secret) { return @{ Valid = $false; Ticket = $t; Reason = 'command-ticket key missing or not decryptable for this user' } }
  $expect = Get-CommandTicketHmac $secret (Get-CommandTicketCanonical $t)
  if ("$($t.hmac)".ToLowerInvariant() -ne $expect) { return @{ Valid = $false; Ticket = $t; Reason = 'bad HMAC' } }
  try { $exp = [DateTimeOffset]::Parse("$($t.expires_at)"); $iss = [DateTimeOffset]::Parse("$($t.issued_at)") } catch { return @{ Valid = $false; Ticket = $t; Reason = 'bad timestamps' } }
  if (($exp - $iss).TotalHours -gt 24.01) { return @{ Valid = $false; Ticket = $t; Reason = 'lifetime > 24h' } }
  if ($exp -le [DateTimeOffset]::UtcNow) { return @{ Valid = $false; Ticket = $t; Reason = "expired at $($t.expires_at)" } }
  return @{ Valid = $true; Ticket = $t; Reason = 'ok' }
}

# The single query the guard makes for a HARD destructive command. Fail-closed:
# anything but a valid, unexpired ticket whose -Match regex matches $Command is $false.
function Test-CommandTicketCovers {
  param([string]$Command, [string]$Reason = '')
  if (-not $Command) { return $false }
  $r = Get-CommandTicket
  if (-not $r.Valid) { return $false }
  foreach ($p in @($r.Ticket.match)) {
    $one = "$p"
    if (-not $one) { continue }
    try { if ($Command -match $one) { return $true } } catch { }
  }
  return $false
}
