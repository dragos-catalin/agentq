# Suite: agentq-cloud -Prewake (2026-11-29)
# The verb that wakes a named cloud workspace and RETURNS without submitting a job - the primitive the
# alarm->agent path needs. The decision is a PURE function, so the suite extracts its TEXT from the real
# script and evaluates it (the house pattern: fail-closed if the text cannot be found), then mutation-
# checks that the assertions can actually fail. It also pins that the parser accepts the two flags and
# that the handler keeps the exit-4 contract, because those are the parts a pure extract cannot see.
[CmdletBinding()]
param([string]$Cloud = (Join-Path $PSScriptRoot '..\bin\agentq-cloud.ps1'))
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Host "PASS $name" } else { $script:fail++; Write-Host "FAIL $name  $detail" }
}
if (-not (Test-Path -LiteralPath $Cloud)) { Write-Host "FAIL cloud script not found: $Cloud"; exit 2 }
$src = Get-Content -LiteralPath $Cloud -Raw

function Get-FnText([string]$text, [string]$name) {
  $m = [regex]::Match($text, "(?ms)^function $name \{.*?^\}")
  if (-not $m.Success) { throw "cannot extract function $name" }
  $m.Value
}
function New-Action([string]$fnText) {
  # Define the function AND call it inside ONE scriptblock, so the definition lives in the block's own
  # scope (an Invoke-Expression inside a function would define it locally and lose it on return).
  return [scriptblock]::Create("$fnText`nGet-PrewakeAction -Status `$args[0]")
}

# --- parse the script syntax (the edit must not break the file) ---
$tokens = $null; $errs = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$tokens, [ref]$errs)
Check 'script parses (no syntax errors)' (@($errs).Count -eq 0) ("errors: " + (@($errs) | ForEach-Object { $_.Message } | Select-Object -First 3))

# --- the pure mapping ---
$fn = Get-FnText $src 'Get-PrewakeAction'
$act = New-Action $fn
Check 'RUNNING -> none'   ((& $act 'RUNNING') -eq 'none')
Check 'SUSPENDED -> resume' ((& $act 'SUSPENDED') -eq 'resume')
Check 'TERMINATED -> start' ((& $act 'TERMINATED') -eq 'start')
Check 'STOPPED -> start'  ((& $act 'STOPPED') -eq 'start')
Check 'STOPPING -> start' ((& $act 'STOPPING') -eq 'start')
Check 'SUSPENDING -> wait' ((& $act 'SUSPENDING') -eq 'wait')
Check 'STAGING -> wait'   ((& $act 'STAGING') -eq 'wait')
Check 'PROVISIONING -> wait' ((& $act 'PROVISIONING') -eq 'wait')
Check 'REPAIRING -> wait' ((& $act 'REPAIRING') -eq 'wait')
Check 'unknown -> wait (never an op)' ((& $act 'GARBAGE') -eq 'wait')
Check 'empty -> wait'     ((& $act '') -eq 'wait')
Check 'case-insensitive'  ((& $act 'suspended') -eq 'resume')
Check 'trims whitespace'  ((& $act '  running ') -eq 'none')

# --- mutation: the assertions must be able to FAIL (a tautology is not a test) ---
$mut = $fn -replace "'resume'", "'start'"
Check 'mutation changed the text' ($mut -ne $fn)
try {
  $mact = New-Action $mut
  Check 'mutant is caught (SUSPENDED no longer resume)' ((& $mact 'SUSPENDED') -ne 'resume')
} catch { Check 'mutant is caught (SUSPENDED no longer resume)' $true }

# another mutant: make RUNNING fall through to an op
$mut2 = $fn -replace "'^RUNNING\$'", "'^__never__\$'"
if ($mut2 -ne $fn) {
  try { $m2 = New-Action $mut2; Check 'mutant2 caught (RUNNING no longer none)' ((& $m2 'RUNNING') -ne 'none') }
  catch { Check 'mutant2 caught (RUNNING no longer none)' $true }
}

# --- the wiring a pure extract cannot see ---
Check 'parser accepts -Prewake'        ($src -match "'prewake'\s*\{\s*\`$Prewake\s*=\s*\`$true")
Check 'parser accepts -PrewakeWaitSec' ($src -match "'prewakewaitsec'")
Check 'handler calls Get-PrewakeAction' ($src -match 'Get-PrewakeAction -Status')
Check 'handler has the exit 4 contract' ($src -match "(?s)if \(\`$Prewake\).*?exit 4")
Check 'handler writes cloud-prewake journal' ($src -match "cloud-prewake")
Check 'PrewakeWaitSec has a default'   ($src.Contains('$Prewake = $false') -and $src.Contains('$PrewakeWaitSec = 300'))

Write-Host ""
if ($fail -eq 0) { Write-Host "ALL OK ($pass passed)" } else { Write-Host "$fail FAILED of $($pass + $fail)" }
exit ([int]($fail -gt 0))
