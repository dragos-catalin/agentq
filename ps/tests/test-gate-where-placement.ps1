# Placement of a GATE wrapper: a Windows-only command must never be sent to a Linux workspace.
#
# The defect this pins (measured 2026-11-26): `landGate.<repo>` is `pwsh -NoProfile -File <script>`, and
# when `build:machine` was saturated the `auto` placement escalated the wrapper to `ws-codai`, which
# answered `{"exit":64,"event":"cloud-fail","phases":{"sync":0.4,"install":0,"run":0.1},"host":"ws-codai"}`
# in 0.1 s having executed nothing. agentq read that 64 as a pre-gate FAILURE, failed the land BEFORE the
# queue and quarantined the topic, so no later batch absorbed it either - the lane looked held and the exit
# code described the runner, not the gate.
#
# Get-GateRunWhere is the fix: `local` for a PowerShell host, `auto` for anything a pool can really run.
# It is extracted from the LIVE bin/agentq-v2.ps1 by regex (not paraphrased), so the suite fails if the
# rule is renamed away, weakened, or left in a form whose own bug makes it inert - which is exactly what
# happened once: a missing @() turned `('pwsh' -split '[\\/]')[-1]` into the last CHARACTER 'h', and the
# pwsh rule silently stopped matching while the file still LOOKED right.
#
# Offline, no agentq ticket, no network.
#   -V2   path to agentq-v2.ps1 (default: <parent of this file>\bin\agentq-v2.ps1)
param([string]$V2)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
if (-not $V2) { $V2 = Join-Path (Join-Path $root 'bin') 'agentq-v2.ps1' }

$pass = 0; $fail = 0
function Check([string]$name, $ok, [string]$extra = '') {
  if ($ok) { $script:pass++; Write-Host "PASS $name" }
  else { $script:fail++; Write-Host "FAIL $name  $extra" }
}

if (-not (Test-Path -LiteralPath $V2)) { Write-Host "FAIL agentq-v2.ps1 not found: $V2"; exit 1 }
$raw = Get-Content -LiteralPath $V2 -Raw

# 1. The file must still parse - the extraction below would happily read a syntactically broken function.
$tok = $null; $err = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($V2, [ref]$tok, [ref]$err)
Check 'agentq-v2.ps1 parses (0 errors)' (@($err).Count -eq 0) (@($err) | ForEach-Object { $_.Message } | Select-Object -First 3 | Join-String -Separator '; ')

# 2. Exactly one definition - two would mean the extraction tested the wrong one.
$defs = [regex]::Matches($raw, '(?ms)^function Get-GateRunWhere\(').Count
Check 'exactly one Get-GateRunWhere definition' ($defs -eq 1) "count=$defs"

$m = [regex]::Match($raw, '(?ms)^function Get-GateRunWhere\(\[string\]\$GateCommand\).*?^\}')
Check 'Get-GateRunWhere extracted' $m.Success
if (-not $m.Success) { Write-Host "--- $pass pass / $fail fail"; exit 1 }
Invoke-Expression $m.Value

# 3. The placement decision, case by case. `local` = the wrapper runs on this host; `auto` = the pool may
#    take it. A Windows path in an ARGUMENT must NOT force local: the gate command's executable is what
#    decides, so `bash -c 'run E:\gh\x'` is still pool-eligible.
$cases = @(
  @{ c = 'pwsh -NoProfile -File C:\Users\x\.copilot\hooks\run-build.ps1'; w = 'local'; y = 'the shipped landGate form' }
  @{ c = 'pwsh.exe -NoProfile -File x.ps1';                             w = 'local'; y = 'pwsh.exe' }
  @{ c = 'powershell -File x.ps1';                                      w = 'local'; y = 'Windows PowerShell' }
  @{ c = 'cmd /c gate.bat';                                             w = 'local'; y = 'bare cmd is a Windows-only interpreter' }
  @{ c = 'C:\Windows\System32\cmd.exe /c gate.bat';                     w = 'local'; y = 'fully-qualified cmd' }
  @{ c = 'C:\Program Files\PowerShell\7\pwsh.exe -NoProfile -File x.ps1'; w = 'local'; y = 'fully-qualified pwsh (the @() bug hid here)' }
  @{ c = 'C:\tools\gate.ps1';                                           w = 'local'; y = 'Windows path as the executable' }
  @{ c = '\\srv\share\gate.cmd /run';                                   w = 'local'; y = 'UNC executable' }
  @{ c = 'bash scripts/cloud-gate.sh';                                  w = 'auto';  y = 'POSIX command stays pool-eligible' }
  @{ c = 'bash -c "run E:\gh\x"';                                       w = 'auto';  y = 'Windows path only in an ARGUMENT' }
  @{ c = 'node scripts/gate.mjs';                                       w = 'auto';  y = 'node is pool-eligible' }
  @{ c = 'pnpm --filter x test';                                        w = 'auto';  y = 'a package manager is pool-eligible' }
)
foreach ($t in $cases) {
  $got = ''
  try { $got = [string](Get-GateRunWhere $t.c) } catch { $got = "threw: $($_.Exception.Message)" }
  Check "where='$($t.w)' for [$($t.c)]" ($got -eq $t.w) "got='$got' ($($t.y))"
}

# 4. Wiring: a rule nobody calls is decorative. Invoke-GateRun must set AGENTQ_WHERE from it, and must do
#    so only when the caller left the variable unset (an explicit -Where / AGENTQ_WHERE is the caller's).
# ORDER, not spacing. This used to pin the whole condition to ONE literal line; 2026-11-26 and 2026-12-01
# both reformatted this block (the second when the `gateCloudEligible` opt-in was added), each time leaving
# a test red while the guarantee was intact. The guarantee the names state is asserted by the exact TOKENS
# plus their ORDER: the placement is COMPUTED from Get-GateRunWhere, USED only when the caller left
# AGENTQ_WHERE unset, and the caller's env is RESTORED inside the finally that follows - any of which a
# rename, a deletion, or a hoist breaks.
$assignAt = $raw.IndexOf('$gateWhere = Get-GateRunWhere $Gate')
$useAt = $raw.IndexOf('elseif (-not $prevWhere) { $env:AGENTQ_WHERE = $gateWhere }')
Check 'Invoke-GateRun computes the gate placement from Get-GateRunWhere' ($assignAt -ge 0)
Check 'Invoke-GateRun uses it when the caller left AGENTQ_WHERE unset' ($useAt -gt $assignAt)
$finAt = if ($useAt -ge 0) { $raw.IndexOf('finally {', $useAt) } else { -1 }
$resAt = if ($finAt -ge 0) { $raw.IndexOf('if ($prevWhere) { $env:AGENTQ_WHERE = $prevWhere }', $finAt) } else { -1 }
Check 'Invoke-GateRun restores the caller env in a finally block' ($finAt -gt $useAt -and $resAt -gt $finAt -and ($resAt - $finAt) -lt 2000)
Check 'the gate placement is read from $Gate, not a hard-coded value' ($raw -match 'Get-GateRunWhere \$Gate')

# 5. The cloud gate switch (2026-12-01). The gate WRAPPER is pool-eligible by DEFAULT (Get-GateRunWhere ->
#    `auto` for a non-Windows command, also pinned by ps/tests/test-land-pregate.ps1 case A), and
#    `gateCloudEligible` is the ONE knob an operator uses to PIN it local (`false`) or allow it explicitly
#    (`true`) without touching the machine cloud default - so a gate is never silently moved, and a machine
#    cloud default can never turn it into an infra failure. Extract the LIVE function and drive it with a
#    synthetic config: a wrong default or a missing call site both go red.
$defs2 = [regex]::Matches($raw, '(?m)^function Get-GateCloudMode\b').Count
Check 'exactly one Get-GateCloudMode definition' ($defs2 -eq 1) "count=$defs2"
$mg = [regex]::Match($raw, '(?ms)^function Get-GateCloudMode.*?^\}')
Check 'Get-GateCloudMode extracted' $mg.Success
if ($mg.Success) {
  $script:Cfg = @{}
  function Get-Config { return $script:Cfg }
  Invoke-Expression $mg.Value
  $script:Cfg = @{}
  Check 'unset gateCloudEligible -> inherit (today: Get-GateRunWhere decides)' ((Get-GateCloudMode) -eq 'inherit')
  $script:Cfg = @{ gateCloudEligible = $false }
  Check 'gateCloudEligible=false -> local (pins the wrapper local)' ((Get-GateCloudMode) -eq 'local')
  $script:Cfg = @{ gateCloudEligible = $true }
  Check 'gateCloudEligible=true -> auto (allows the pool-eligible path)' ((Get-GateCloudMode) -eq 'auto')
  $script:Cfg = @{ gateCloudEligible = 'local' }
  Check "gateCloudEligible='local' -> local (string form)" ((Get-GateCloudMode) -eq 'local')
}
Check 'Invoke-GateRun consults Get-GateCloudMode before any cloud placement' ($raw -match 'if \(\$gateWhere -eq ''local'' -or -not \$Gate -or \(Get-GateCloudMode\) -eq ''local''\)')

Write-Host "--- $pass pass / $fail fail"
if ($fail) { exit 1 }
exit 0
