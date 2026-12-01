<#
.SYNOPSIS
  Tests hook-stop.ps1 - the SINGLE Stop entry the whole Stop chain was folded into (2026-12-01).

.DESCRIPTION
  The fusion replaced five registered Stop hooks with one powershell.exe that reads stdin once,
  feeds the children through CODAI_HOOK_PAYLOAD, runs the blockers first and stops early if one
  answers, then runs the observers. The law it must keep: EXACTLY ONE JSON object on stdout, and
  only when the turn is blocked. This suite also owns the registration assertions the
  config-integrity check ("registered hooks with no test") would otherwise miss:
  hook-stop.ps1 under Stop and fleet-stop-notice.ps1 under userPromptSubmitted.

  Run: pwsh -NoProfile -File test-hook-stop.ps1
#>
[CmdletBinding()]
param([switch]$Quiet, [string]$HookRoot)
if (-not $HookRoot) { $HookRoot = $PSScriptRoot }
$ErrorActionPreference = 'Stop'

$hook = Join-Path $HookRoot 'hook-stop.ps1'
if (-not (Test-Path $hook)) { Write-Host "FAIL  missing $hook" -ForegroundColor Red; exit 1 }

$script:Pass = 0; $script:Fail = 0
$prevState = $env:CODAI_STOP_STATE_DIR
$stateDir = Join-Path ([IO.Path]::GetTempPath()) "hookstop-$PID"
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
$env:CODAI_STOP_STATE_DIR = $stateDir

function Add-Pass([string]$Name) { $script:Pass++; if (-not $Quiet) { Write-Host "  PASS  $Name" -ForegroundColor DarkGreen } }
function Add-Fail([string]$Name, [string]$Why) { $script:Fail++; Write-Host "  FAIL  $Name ($Why)" -ForegroundColor Red }
function Invoke-Stop([hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Compress -Depth 8
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = $json | pwsh -NoProfile -File $hook 2>$null } finally { $ErrorActionPreference = $prev }
    return @("$o" -split "`n" | Where-Object { $_.Trim() })
}

# 1. A blocking ending: exactly ONE JSON object, decision=block.
$sid = "hookstop-$([guid]::NewGuid())"
$blocking = 'Am reparat validarea si testele trec. Vrei sa continui cu restul modulelor?'
$out = @(Invoke-Stop @{ hook_event_name = 'Stop'; session_id = $sid; assistant_response = $blocking })
$okOne = $false
if ($out.Count -eq 1) {
  try { $okOne = (($out[0] | ConvertFrom-Json).decision -eq 'block') } catch { $okOne = $false }
}
if ($okOne) { Add-Pass 'blocking ending emits exactly one JSON object with decision=block' }
else { Add-Fail 'blocking ending emits exactly one JSON object with decision=block' "got $($out.Count) line(s): $out" }

# 2. A clean ending: NO output at all.
$out = @(Invoke-Stop @{ hook_event_name = 'Stop'; session_id = "hookstop-clean-$([guid]::NewGuid())"; assistant_response = 'Am reparat importurile si am rulat testele. Toate cele 14 teste trec.' })
if ($out.Count -eq 0) { Add-Pass 'clean ending emits nothing' } else { Add-Fail 'clean ending emits nothing' "got: $out" }

# 3. A subagent stop is never blocked.
$out = @(Invoke-Stop @{ hook_event_name = 'SubagentStop'; session_id = "hookstop-sub-$([guid]::NewGuid())"; assistant_response = $blocking })
if ($out.Count -eq 0) { Add-Pass 'SubagentStop emits nothing' } else { Add-Fail 'SubagentStop emits nothing' "got: $out" }

# 4. Empty payload fails open.
$out = @(Invoke-Stop @{ })
if ($out.Count -eq 0) { Add-Pass 'empty payload emits nothing' } else { Add-Fail 'empty payload emits nothing' "got: $out" }

# 5. Registration: the fused entry is the ONLY Stop entry, and the notice hook is registered.
$cfg = Join-Path $HookRoot 'codai-hooks.json'
if (Test-Path $cfg) {
    try { $c = Get-Content $cfg -Raw | ConvertFrom-Json } catch { Add-Fail 'codai-hooks.json parses' $_.Exception.Message; $c = $null }
    if ($c) {
        $stopEntries = @($c.hooks.Stop)
        $names = @($stopEntries | ForEach-Object { [IO.Path]::GetFileName("$($_.powershell)") })
        if ($stopEntries.Count -eq 1 -and $names[0] -eq 'hook-stop.ps1') { Add-Pass 'Stop has exactly ONE entry: hook-stop.ps1' }
        else { Add-Fail 'Stop has exactly ONE entry: hook-stop.ps1' "got $($stopEntries.Count): $($names -join ', ')" }
        $ups = @($c.hooks.userPromptSubmitted | ForEach-Object { [IO.Path]::GetFileName("$($_.powershell)") })
        if ($ups -contains 'fleet-stop-notice.ps1') { Add-Pass 'fleet-stop-notice.ps1 is registered under userPromptSubmitted' }
        else { Add-Fail 'fleet-stop-notice.ps1 is registered under userPromptSubmitted' "got: $($ups -join ', ')" }
    }
}
else { Add-Fail 'codai-hooks.json exists' "missing $cfg" }

Remove-Item $stateDir -Recurse -Force -ErrorAction SilentlyContinue
if ($prevState) { $env:CODAI_STOP_STATE_DIR = $prevState } else { Remove-Item Env:CODAI_STOP_STATE_DIR -ErrorAction SilentlyContinue }
Write-Host "PASS $script:Pass   FAIL $script:Fail" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $(if ($script:Fail) { 1 } else { 0 })
