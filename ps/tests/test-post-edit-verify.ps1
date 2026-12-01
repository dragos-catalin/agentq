<#
.SYNOPSIS
  Tests for post-edit-verify.ps1 (PostToolUse structural check of the file just written).

.DESCRIPTION
  The regression guard for the owner's report (2026-12-01): an edit that leaves a file which no
  longer parses, or a write that silently produced a 0-byte file, must be reported in the SAME
  turn. Remove the parse check from the hook and the 'broken .ps1' / 'broken .json' cases FAIL.

  Run: pwsh -NoProfile -File test-post-edit-verify.ps1
#>
[CmdletBinding()]
param([switch]$Quiet, [string]$HookRoot)
if (-not $HookRoot) { $HookRoot = $PSScriptRoot }
$ErrorActionPreference = 'Stop'

$hook = Join-Path $HookRoot 'post-edit-verify.ps1'
if (-not (Test-Path $hook)) { Write-Host "FAIL  missing $hook" -ForegroundColor Red; exit 1 }

$script:Pass = 0; $script:Fail = 0
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) "postedit-$PID"
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null

function Invoke-Hook([hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Compress -Depth 8
  # Windows PowerShell 5.1 turns a native command's stderr into a TERMINATING error while
  # $ErrorActionPreference is Stop (NativeCommandError), so relax it around the call only.
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $o = $json | pwsh -NoProfile -File $hook 2>$null } finally { $ErrorActionPreference = $prev }
    return ("$o").Trim()
}
function Assert-Case([string]$Name, [bool]$ExpectWarning, [string]$Out) {
    $has = [bool]($Out -match 'post-edit-verify')
    if ($has -eq $ExpectWarning) { $script:Pass++; if (-not $Quiet) { Write-Host "  PASS  $Name" -ForegroundColor DarkGreen } }
    else { $script:Fail++; Write-Host "  FAIL  $Name (expectWarning=$ExpectWarning got='$Out')" -ForegroundColor Red }
}

$goodPs = Join-Path $tmpRoot 'good.ps1'
[IO.File]::WriteAllText($goodPs, "`$x = 1`nWrite-Output `$x`n", [Text.UTF8Encoding]::new($false))
$badPs = Join-Path $tmpRoot 'bad.ps1'
[IO.File]::WriteAllText($badPs, "function f {`n  if (`$true {`n    x`n  }`n", [Text.UTF8Encoding]::new($false))
$goodJson = Join-Path $tmpRoot 'good.json'
[IO.File]::WriteAllText($goodJson, "{`"a`": 1}`n", [Text.UTF8Encoding]::new($false))
$badJson = Join-Path $tmpRoot 'bad.json'
[IO.File]::WriteAllText($badJson, "{`"a`": 1", [Text.UTF8Encoding]::new($false))
$empty = Join-Path $tmpRoot 'empty.ps1'
[IO.File]::WriteAllText($empty, '', [Text.UTF8Encoding]::new($false))

Assert-Case 'valid .ps1' $false (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'create_file'; tool_input = @{ filePath = $goodPs; content = 'ok' } })
Assert-Case 'broken .ps1' $true (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'create_file'; tool_input = @{ filePath = $badPs; content = 'x' } })
Assert-Case 'valid .json' $false (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'apply_patch'; tool_input = @{ filePath = $goodJson; patch = 'p' } })
Assert-Case 'broken .json' $true (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'apply_patch'; tool_input = @{ filePath = $badJson; patch = 'p' } })
Assert-Case 'zero-byte file with content' $true (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'create_file'; tool_input = @{ filePath = $empty; content = 'body' } })
Assert-Case 'non-target tool is ignored' $false (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'read_file'; tool_input = @{ filePath = $badPs } })
$patchText = "*** Begin Patch`n*** Update File: $badPs`n@@`n-a`n+b`n*** End Patch"
Assert-Case 'path extracted from the patch text' $true (Invoke-Hook @{ hook_event_name = 'PostToolUse'; tool_name = 'apply_patch'; tool_input = @{ patch = $patchText } })
Assert-Case 'CLI dialect (toolArgs, no filePath)' $false (Invoke-Hook @{ toolName = 'run_in_terminal'; toolArgs = '{"command":"echo hi"}' })

Remove-Item $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "PASS $script:Pass   FAIL $script:Fail" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $(if ($script:Fail) { 1 } else { 0 })
