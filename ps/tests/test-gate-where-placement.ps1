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
#    13ac7474 (2026-12-01) added one override: a Windows-only wrapper (or an unknown gate) is forced
#    'local' even over an inherited WHERE, because the Linux pool cannot run it. This suite still pinned
#    the pre-13ac7474 one-liner, so it was red at HEAD for four days and every agentq install refused.
$call = [regex]::Match($raw, '(?m)^\s*\$gateWhere = Get-GateRunWhere \$Gate\s*\r?\n\s*if \(\$gateWhere -eq ''local'' -or -not \$Gate\) \{ \$env:AGENTQ_WHERE = ''local'' \}\s*\r?\n\s*elseif \(-not \$prevWhere\) \{ \$env:AGENTQ_WHERE = \$gateWhere \}')
Check 'Invoke-GateRun sets AGENTQ_WHERE from Get-GateRunWhere when the caller left it unset' $call.Success
# ORDER, not spacing. This used to pin `finally { if ($prevWhere)` to ONE line; 2026-11-26 reformatted the
# block to a bare `finally {` plus two guarded restores, one per line, so it failed a test whose guarantee
# was intact (the suite was red at HEAD, 1 fail, while the behaviour was correct). The guarantee the name
# states is that the restore sits INSIDE the finally that follows the set - which a renamed `finally`, a
# deleted restore, or a restore hoisted above the try all break.
$setAt = $raw.IndexOf('elseif (-not $prevWhere) { $env:AGENTQ_WHERE = $gateWhere }')
$finAt = if ($setAt -ge 0) { $raw.IndexOf('finally {', $setAt) } else { -1 }
$resAt = if ($finAt -ge 0) { $raw.IndexOf('if ($prevWhere) { $env:AGENTQ_WHERE = $prevWhere }', $finAt) } else { -1 }
Check 'Invoke-GateRun restores the caller env in a finally block' ($setAt -ge 0 -and $finAt -gt $setAt -and $resAt -gt $finAt -and ($resAt - $finAt) -lt 1200)
Check 'the gate placement is read from $Gate, not a hard-coded value' ($raw -match 'Get-GateRunWhere \$Gate')

# 5. ps/devcloud/gate.ps1 - two ORDERING contracts on the -LocalOnly path (2026-12-16). Both are
#    regressions an agent pays for in wall-clock minutes, and both are invisible in the source unless the
#    ORDER is pinned:
#      (a) a repo whose configured gate carries -LocalOnly must not probe or wake a lane. The probe is a
#          `gcloud storage cat` per candidate plus, for a stale one, a Prewake bounded by 300 s; it used to
#          run BEFORE the -LocalOnly short-circuit, so a land spent ~60 s waking ws-agentq-lx and then
#          printed "-LocalOnly ... nothing is submitted to the pool".
#      (b) -DryRun must be honoured BEFORE the suites start on this path. The dry-run exit lived at the END
#          of the script (in the pool-argv block), which the -LocalOnly path never reaches, so a caller
#          asking "print the plan, submit nothing" had the WHOLE gate started: measured, 28 suites began.
#          Fixed and measured live: 1 s, 0 suites.
$gw = Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\gate.ps1'
Check 'ps/devcloud/gate.ps1 is present' (Test-Path -LiteralPath $gw) $gw
if (Test-Path -LiteralPath $gw) {
  $g = Get-Content -LiteralPath $gw -Raw
  $guardAt = $g.IndexOf("configured gate is -LocalOnly")
 $probeAt = $g.IndexOf('foreach ($w in $(if ($LocalOnly) { @() } else { $cands }))')
  Check 'the config-derived -LocalOnly guard exists' ($guardAt -ge 0)
  Check 'ORDER: the -LocalOnly guard sits BEFORE the lane-probe loop' ($guardAt -ge 0 -and $probeAt -gt $guardAt) "guard=$guardAt probe=$probeAt"
  $dryAt = $g.IndexOf('printing the plan only; no suite is started')
  $runAt = $g.IndexOf('& pwsh -NoProfile -File $runAll -RepoSuites')
  Check '-DryRun is handled on the -LocalOnly path' ($dryAt -ge 0)
  Check 'ORDER: the -DryRun exit sits BEFORE the local suite run' ($dryAt -ge 0 -and $runAt -gt $dryAt) "dry=$dryAt run=$runAt"
}

# 6. A RUNNING GATE MUST NOT BE READ AS A WEDGED HOLDER (2026-12-16). This one cost a whole land: the gate
#    journals NOTHING on land:<repo> while it works (its suite lines go to the slot's build log) and agentq's
#    own gate takes 22-26 min (a full-list run, over 45), so the stall reaper saw "no step event for 30 min"
#    AND a quiet CPU sample - a gate is I/O bound, so a 12 s CPU delta says nothing - broke the ticket and
#    the land's tree died with it. Three things make that impossible now, and each is pinned here:
#      (a) Invoke-GateRun DECLARES the gate in flight, with a bounded `until`;
#      (b) the declaration is honoured by the reaper BEFORE the CPU sample (the CPU check cannot judge a
#          gate, so the declared window - not the sample - must be what bounds the exemption);
#      (c) the window EXPIRES (`until` in the FUTURE decides it), so a crashed gate cannot hide for ever.
$fnDecl = [regex]::Match($raw, '(?ms)^function Test-GateDeclaredActive\(.*?^\}')
Check 'Test-GateDeclaredActive exists (the declaration predicate)' $fnDecl.Success
Check 'the declaration only counts while `until` is in the FUTURE (an expired one must not pass)' ($fnDecl.Success -and $fnDecl.Value -match '\$u\s+-and\s+\$u\s+-gt\s+\(Now\)')
Check 'Invoke-GateRun DECLARES the gate in flight (journals land-gate-progress with an until)' ($raw -match "(?s)function Invoke-GateRun.*?'land-gate-progress'.*?until\s*=")
Check 'the declaration names the TICKET resource (land:<repo>), which is what the reaper filters on' ($raw -match "resource\s*=\s*`"land:\`$repoName`"")
$rxProg = $raw.IndexOf('if ($prog.Count) { $script:StallStreak')
# B4 (2026-12-24): the call carries the HOLDER ($h) - the declaration is scoped to the holder's own gate/push
# (a sibling's pre-gate must not shield a parked holder). Same order pinned, same three checks.
$rxDecl = $raw.IndexOf('if (Test-GateDeclaredActive $hnRepo $Res $h)')
$rxCpu = $raw.IndexOf('$cpu = Measure-TreeCpu')
Check 'the reaper calls the predicate at all' ($rxDecl -ge 0) "decl=$rxDecl"
Check 'ORDER: it is checked AFTER the progress check and BEFORE the CPU sample' ($rxProg -ge 0 -and $rxDecl -gt $rxProg -and $rxCpu -gt $rxDecl) "prog=$rxProg decl=$rxDecl cpu=$rxCpu"

Write-Host "--- $pass pass / $fail fail"
if ($fail) { exit 1 }
exit 0
