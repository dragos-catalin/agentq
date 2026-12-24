# Suite: agentq-cloud on an EPHEMERAL Azure node (2026-12-24)
# An Azure node (az-provision.ps1, registry "provider": "azure") deletes itself when idle and the client holds
# no Azure credential, so the client must never call a lifecycle op on it: its state is its heartbeat
# (Get-AzureNodeStatus, pure - extracted from the real script and evaluated, the house pattern), a node that is
# not RUNNING at submit is "unavailable, nothing submitted" (exit 4), a dead one ends the wait instead of being
# healed, and -Suspend/-IdleSuspend never touch it. Mutation-checked at the end.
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
function New-Status([string]$fnText) { [scriptblock]::Create("$fnText`nGet-AzureNodeStatus -Heartbeat `$args[0] -Now `$args[1] -CreatedAt `"`$(`$args[2])`"") }

$now = [DateTime]::Parse('2026-12-24T10:00:00Z').ToUniversalTime()
function Hb([double]$ageSec, [string]$state = 'idle') { (@{ at = $now.AddSeconds(-$ageSec).ToString('o'); state = $state } | ConvertTo-Json -Compress) }

# --- the pure state ---
$fn = Get-FnText $src 'Get-AzureNodeStatus'
$st = New-Status $fn
Check 'a fresh heartbeat is RUNNING' ((& $st (Hb 20) $now) -eq 'RUNNING')
Check 'a busy fresh heartbeat is RUNNING' ((& $st (Hb 20 'busy') $now) -eq 'RUNNING')
Check 'just under the stale bound is RUNNING' ((& $st (Hb 299) $now) -eq 'RUNNING')
Check 'past the stale bound is STALE' ((& $st (Hb 301) $now) -eq 'STALE')
Check 'an announced deletion is DELETING' ((& $st (Hb 5 'deleting') $now) -eq 'DELETING')
Check 'an old announced deletion is still DELETING (the object outlives the node)' ((& $st (Hb 86400 'deleting') $now) -eq 'DELETING')
Check 'no heartbeat is GONE' ((& $st $null $now) -eq 'GONE')
Check 'an empty heartbeat is GONE' ((& $st '' $now) -eq 'GONE')
Check 'an unreadable heartbeat is GONE' ((& $st '{not json' $now) -eq 'GONE')
Check 'a heartbeat without at is GONE' ((& $st '{"state":"idle"}' $now) -eq 'GONE')
Check 'an object heartbeat works too' ((& $st ((Hb 10) | ConvertFrom-Json) $now) -eq 'RUNNING')
# A node that is still booting (no heartbeat yet, created minutes ago) takes a job like a starting GCE VM.
$c5 = $now.AddMinutes(-5).ToString('o'); $c40 = $now.AddMinutes(-40).ToString('o')
Check 'no heartbeat, created 5 min ago, is PROVISIONING' ((& $st $null $now $c5) -eq 'PROVISIONING')
Check 'no heartbeat, created 40 min ago, is GONE' ((& $st $null $now $c40) -eq 'GONE')
Check 'a previous incarnation''s deleting heartbeat is ignored while the new node boots' ((& $st (Hb 600 'deleting') $now $c5) -eq 'PROVISIONING')
Check 'the new node''s own heartbeat wins once it beats' ((& $st (Hb 20) $now $c5) -eq 'RUNNING')
Check 'the new node''s own deletion still reads DELETING' ((& $st (Hb 20 'deleting') $now $c5) -eq 'DELETING')

# --- the wiring a pure extract cannot see ---
Check 'Get-VmStatus reads the heartbeat on azure' ($src -match "function Get-VmStatus \{ if \(\`$Provider -eq 'azure'\) \{ return \(Get-AzureNodeStatus")
Check 'Invoke-VmOp refuses on azure' ($src -match "function Invoke-VmOp\(\[string\]\`$op\) \{ if \(\`$Provider -eq 'azure'\) \{ throw")
Check 'submit: a node neither RUNNING nor PROVISIONING throws before the queue entry' ($src -match "(?s)\`$st = Get-VmStatus; \`$resumeFrom.*?if \(\`$Provider -eq 'azure' -and \`$st -notin 'RUNNING', 'PROVISIONING'\) \{ throw")
Check 'heal: a dead azure node ends the labelled wait (a booting one does not)' ($src -match "(?s):wait while .*?if \(\`$Provider -eq 'azure' -and \`$vst -notin 'RUNNING', 'PROVISIONING'\) \{ \`$stallReason = .*?break wait")
Check 'Get-VmStatus passes the registry createdAt' ($src -match "Get-AzureNodeStatus -Heartbeat \(Read-Obj ""ws/\`$Ws/heartbeat""\) -CreatedAt")
Check 'heal: no reset/resume is chosen for azure' ($src -match "\`$act = if \(\`$Provider -eq 'azure'\) \{ \`$null \}")
Check 'the registry keeps the provider' ($src -match "provider = \`$\(if \(\`$p\.Value\.PSObject\.Properties\['provider'\]")

# --- the CLI: suspend verbs never touch an Azure node (they exit before any network call) ---
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('agentq-cloud-azure-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
  $cfg = Join-Path $tmp 'agentq-config.json'
  @{ cloudRegistry = @{ 'az-t1' = @{ provider = 'azure'; project = 'sub-1'; zone = 'swedencentral'; resourceGroup = 'dc-az-t1' } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cfg
  $env:AGENTQ_CONFIG = $cfg; $env:AGENTQ_HOME = $tmp
  $o = @(& pwsh -NoProfile -File $Cloud -Ws az-t1 -Suspend 2>&1) -join "`n"; $code = $LASTEXITCODE
  Check '-Suspend on an Azure node exits 2' ($code -eq 2) "exit=$code out=$o"
  Check '-Suspend says why' ($o -match 'deletes itself when idle') $o
  $o = @(& pwsh -NoProfile -File $Cloud -Ws az-t1 -IdleSuspend 2>&1) -join "`n"; $code = $LASTEXITCODE
  Check '-IdleSuspend on an Azure node is a no-op (exit 0)' ($code -eq 0 -and $o -match 'no suspend') "exit=$code out=$o"
} finally {
  Remove-Item Env:AGENTQ_CONFIG, Env:AGENTQ_HOME -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

# --- mutation: the assertions must be able to FAIL ---
$mut = $fn.Replace("return 'DELETING'", "return 'RUNNING'")
Check 'mutation 1 changed the text' ($mut -ne $fn)
Check 'mutant 1 caught (deleting reads RUNNING)' ((& (New-Status $mut) (Hb 5 'deleting') $now) -ne 'DELETING')
$mut2 = $fn.Replace('-gt $StaleSec', '-gt ($StaleSec * 100)')
Check 'mutation 2 changed the text' ($mut2 -ne $fn)
Check 'mutant 2 caught (a stale node reads RUNNING)' ((& (New-Status $mut2) (Hb 301) $now) -ne 'STALE')
$mut3 = $fn.Replace('if ($at -and $created -and $at -lt $created) { return $none }', '')
Check 'mutation 3 changed the text' ($mut3 -ne $fn)
Check 'mutant 3 caught (a previous incarnation''s deletion kills the booting node)' ((& (New-Status $mut3) (Hb 600 'deleting') $now $c5) -ne 'PROVISIONING')

Write-Host ""
if ($fail -eq 0) { Write-Host "ALL OK ($pass passed)" } else { Write-Host "$fail FAILED of $($pass + $fail)" }
exit ([int]($fail -gt 0))
