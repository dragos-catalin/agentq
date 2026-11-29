# The GENERIC stalled-holder reaper (2026-11-29 crash recovery).
#
# Why this exists as its own suite, next to test-land-reap.ps1 (F/G): that suite proves the PREDICATE
# (Get-StalledHolderReason really discriminates a parked holder from a long gate) through a real land
# waiter, which costs a full land run per case. THIS suite covers the WIRING the land suite cannot reach:
#   * the reaper fires for a NON-land resource (the whole point - a stall on commit:/verify:/build: used to
#     be unfixable because only land waiters had a per-poll hook),
#   * it is fail-closed (a '' reason, a ticket it does not hold, an unheld waiter),
#   * the journal event, its fields, and the Remove-Ticket KIND are exactly what the readers expect,
#   * the call site actually exists in Wait-All and the flag that gates it is set by agentq-v2.ps1.
# It is fast (no git, no land, no child process) and it has MUTATIONS: the function text is rewritten and
# the suite must go red for each one, so a passing run means the assertions bite.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [ValidateSet('none', 'm1', 'm2', 'm3', 'm4')][string]$Mutate = 'none'
)
$ErrorActionPreference = 'Stop'
$bin = Split-Path -Parent (Resolve-Path $Aq).Path
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { Write-Host "PASS $name" }
  else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ }
}

# ---- 1. the function text is present, and the call site is wired -------------------------------
$v2 = [IO.File]::ReadAllText((Join-Path $bin 'agentq-v2.ps1'))
$core = [IO.File]::ReadAllText((Join-Path $bin 'agentq.ps1'))
$m = [regex]::Match($v2, "(?ms)^function Invoke-StalledHolderReap.*?^}")
Check 'wiring: agentq-v2.ps1 defines Invoke-StalledHolderReap' $m.Success
if (-not $m.Success) { Write-Host 'cannot continue without the function'; exit 1 }
$fnText = $m.Value
if ($Mutate -eq 'm1') { $fnText = $fnText.Replace("      if (-not `$why) { continue }`r`n", '').Replace("      if (-not `$why) { continue }`n", '') }
if ($Mutate -eq 'm2') { $fnText = $fnText.Replace("'break'", "'reap'") }
if ($Mutate -eq 'm3') { $fnText = $fnText.Replace("      `$n++`r`n      break`r`n", "      `$n++`r`n").Replace("      `$n++`n      break`n", "      `$n++`n") }
if ($Mutate -eq 'm4') { $fnText = $fnText.Replace('if ($script:ReadOnly) { return 0 }', '') }
if ($Mutate -ne 'none' -and $fnText -eq $m.Value) { Write-Host "mutation $Mutate did not apply (text not matched)" -ForegroundColor Red; exit 1 }

# The call site must live INSIDE Wait-All's poll loop (not somewhere that never runs), and the flag it is
# gated on must be set by the v2 file - a call site behind a flag nobody sets is a dead branch.
$waitBody = [regex]::Match($core, "(?ms)^function Wait-All.*?^}").Value
Check 'wiring: the call site is inside Wait-All' ($waitBody -match 'Invoke-StalledHolderReap \$tickets')
Check 'wiring: it is gated on $script:HasStalledReap' ($waitBody -match '\$script:HasStalledReap')
Check 'wiring: the poll loop also still has the older WaitPoll hook' ($waitBody -match '\$script:WaitPoll')
Check 'wiring: agentq-v2.ps1 sets $script:HasStalledReap = $true' ($v2 -match '(?m)^\$script:HasStalledReap = \$true')
Check 'wiring: the call is prefixed with $null = (it returns a count)' ($waitBody -match '\$null = Invoke-StalledHolderReap')

# ---- 2. load the real function text against stubs ----------------------------------------------
$script:ReadOnly = $false
$script:journal = New-Object System.Collections.ArrayList
$script:removed = New-Object System.Collections.ArrayList
$script:live = @()
$script:reason = ''
$script:liveCalls = New-Object System.Collections.ArrayList
function Get-LandStallMin { 30.0 }
function Get-Live([string]$r) { [void]$script:liveCalls.Add($r); @($script:live) }
function Get-Capacity([string]$r) { 1 }
function Test-Held($h, $l, $c) { -not $h.self }
function Get-StalledHolderReason($h, $r, $m) { $script:reason }
function Now { [datetime]::UtcNow }
# Mirrors the real helper (agentq.ps1:553) EXACTLY. It must: `[datetime]$iso` returns Kind=Local, and
# since DateTime subtraction ignores Kind and takes the raw ticks, a Local-kind holder timestamp minus
# a Utc `Now` is skewed by the machine's offset - this stub first read heldSec = -4800 s (-(120-40) min
# on a UTC+2 machine) for a holder planted 40 min ago, i.e. it reported a nonsense age as a real number.
function ParseUtc($s) {
  if ($s -is [datetime]) { return $s.ToUniversalTime() }
  try { [DateTimeOffset]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { [datetime]::UtcNow }
}
function Write-Journal([hashtable]$e) { [void]$script:journal.Add($e) }
function Remove-Ticket($t, [string]$why, [string]$kind) { [void]$script:removed.Add([pscustomobject]@{ id = $t.id; why = $why; kind = $kind }) }
function P($o, $k, $d) { if ($o.PSObject.Properties[$k]) { $o.$k } else { $d } }
function Reset-Stubs {
  $script:journal.Clear(); $script:removed.Clear(); $script:liveCalls.Clear()
  $script:live = @(); $script:reason = ''; $script:ReadOnly = $false
  $env:AGENTQ_NO_LAND_WEDGE_REAP = $null
}
Invoke-Expression $fnText
Check 'the function loaded from text' ([bool](Get-Command Invoke-StalledHolderReap -ErrorAction SilentlyContinue))

# ---- 3. the behaviour ---------------------------------------------------------------------------
# A NON-land resource with a stalled holder: the generality property. If this reaped only land:*, the
# suite would be testing the branch that already existed.
Reset-Stubs
$script:live = @([pscustomobject]@{ id = 'h-commit'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().AddMinutes(-40).ToString('o'); beatAgeMin = 0.5; session = 's-holder'; pid = 4242 })
$script:reason = 'held 40 min with no step event - fixture'
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'reaps a stalled holder on a NON-land resource (returns 1)' ($got -eq 1) "got=$got"
Check 'journals exactly one holder-reap' ($script:journal.Count -eq 1) ($script:journal | ConvertTo-Json -Compress)
Check 'the journal event is named holder-reap' ($script:journal.Count -eq 1 -and $script:journal[0].event -eq 'holder-reap') ($script:journal | ConvertTo-Json -Compress)
Check 'the journal names the RESOURCE that was stalled' ($script:journal.Count -eq 1 -and $script:journal[0].resource -eq 'commit:repo') ($script:journal | ConvertTo-Json -Compress)
Check 'the journal carries reason + holderSession + staleMin + heldSec' ($script:journal.Count -eq 1 -and $script:journal[0].reason -eq 'held 40 min with no step event - fixture' -and $script:journal[0].holderSession -eq 's-holder' -and $null -ne $script:journal[0].staleMin -and [int]$script:journal[0].heldSec -ge 2300) ($script:journal | ConvertTo-Json -Compress)
Check 'Remove-Ticket is called with the break KIND' ($script:removed.Count -eq 1 -and $script:removed[0].kind -eq 'break') ($script:removed | ConvertTo-Json -Compress)
Check 'the why string is prefixed holder-reap:' ($script:removed.Count -eq 1 -and $script:removed[0].why -like 'holder-reap:*') ($script:removed | ConvertTo-Json -Compress)
Check 'the reaped ticket is the holder that was found' ($script:removed.Count -eq 1 -and $script:removed[0].id -eq 'h-commit') ($script:removed | ConvertTo-Json -Compress)

# Fail-closed 1: the predicate says no -> nothing is touched. This is the assertion mutation m1 kills.
Reset-Stubs
$script:live = @([pscustomobject]@{ id = 'h-long'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 1 })
$script:reason = ''
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'a long-but-working gate is never reaped (predicate says no)' (($got -eq 0) -and $script:removed.Count -eq 0 -and $script:journal.Count -eq 0) "got=$got removed=$($script:removed.Count)"

# Fail-closed 2: the only live ticket is the WAITER itself -> Test-Held false -> no self-reap.
Reset-Stubs
$script:live = @([pscustomobject]@{ id = 'h-self'; resource = 'commit:repo'; self = $true; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 1 })
$script:reason = 'would say stalled'
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'a waiter never reaps its own ticket (Test-Held false)' (($got -eq 0) -and $script:removed.Count -eq 0) "got=$got"

# Fail-closed 3: read-only mode (a forensics reader must not mutate the queue). Mutation m4 kills this.
Reset-Stubs
$script:ReadOnly = $true
$script:live = @([pscustomobject]@{ id = 'h-ro'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 1 })
$script:reason = 'stalled'
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'read-only mode reaps nothing' (($got -eq 0) -and $script:removed.Count -eq 0 -and $script:liveCalls.Count -eq 0) "got=$got"

# Fail-closed 4: the fleet-wide kill switch, the same one the land branches honour.
Reset-Stubs
$env:AGENTQ_NO_LAND_WEDGE_REAP = '1'
$script:live = @([pscustomobject]@{ id = 'h-env'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 1 })
$script:reason = 'stalled'
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'AGENTQ_NO_LAND_WEDGE_REAP=1 disables it' (($got -eq 0) -and $script:removed.Count -eq 0)

# ONE reap per resource per call: a queue with two parked holders must not lose two locks in one poll (the
# freed cap has to go to the waiter, then be re-evaluated). Mutation m3 kills this.
Reset-Stubs
$script:live = @(
  [pscustomobject]@{ id = 'h-a'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 1 },
  [pscustomobject]@{ id = 'h-b'; resource = 'commit:repo'; self = $false; created = (Get-Date).ToUniversalTime().ToString('o'); beatAgeMin = 0.1; session = 's'; pid = 2 }
)
$script:reason = 'stalled'
$got = Invoke-StalledHolderReap @([pscustomobject]@{ resource = 'commit:repo' })
Check 'at most ONE holder is reaped per resource per call' (($got -eq 1) -and $script:removed.Count -eq 1) "got=$got removed=$($script:removed.Count)"

# The resource set comes from the WAITER's own tickets, de-duplicated: two tickets on one resource must
# probe that resource once, and a ticket with no resource must be skipped rather than probed as ''.
Reset-Stubs
$script:live = @()
$null = Invoke-StalledHolderReap @(
  [pscustomobject]@{ resource = 'commit:repo' },
  [pscustomobject]@{ resource = 'commit:repo' },
  [pscustomobject]@{ resource = '' }
)
Check 'the resource list is de-duplicated' ($script:liveCalls.Count -eq 1 -and $script:liveCalls[0] -eq 'commit:repo') ("calls=" + ($script:liveCalls -join ','))

# No tickets at all (a caller can legitimately pass an empty set) must be a no-op, not an error.
Reset-Stubs
$got = Invoke-StalledHolderReap @()
Check 'an empty ticket set is a no-op' ($got -eq 0) "got=$got"

Write-Host ''
if ($Mutate -ne 'none') {
  Write-Host ("MUTATION {0}: {1}" -f $Mutate, $(if ($fail -gt 0) { "KILLED ($fail failure(s))" } else { 'SURVIVED - the assertions do not bite' }))
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
