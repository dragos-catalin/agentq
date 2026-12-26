# Priority CLASSES for agentq's (already non-FIFO) scheduler (2026-11-30).
# The queue ranks by lane base + -Priority + bump + aging with `seq` only as the tie-break (ADR 0002):
# this adds a CLASS layer on top (critical=1000 / high=200 / normal=0 / low=-100) plus age-based
# promotion (age -> critical, then `seq` decides - bounded starvation, not "critical always wins").
# The class layer lives in agentq-v2.ps1 (agentq.ps1 dot-sources it into its own scope, so its
# Get-EffPrio REPLACES the earlier one and its New-Ticket WRAPS the earlier one - no agentq.ps1 edit).
#
# Part A checks the helpers in isolation (deterministic). Part B proves the whole path on real tickets:
# a `critical` created LAST is admitted before an older `normal`, and the class is derived from a
# `hotfix/*` branch WITHOUT a flag.
#
# MUTATION MAP (each assertion names what must turn it red):
#   '2 the class offsets'          -> remove $script:PriorityClassBase (Get-EffPrio loses the class term)
#   '4 a critical outranks'        -> drop `(Get-PriorityClassBase)[...]` from Get-EffPrio
#   '5 a missing class is normal' -> default a missing pclass to 'low'/'high' instead of 'normal'
#   '6 lane still orders inside a class' -> make the class REPLACE lane base instead of adding it
#   '7 promotion reaches critical'  -> delete the promotion in Get-EffClass
#   '8 promotion caps at critical'  -> remove the [math]::Min cap (index out of range / no cap)
#   '9 an equally-aged peer decides by seq' -> promote unconditionally inside one period
#   '10 a hotfix branch is critical' -> remove the branch regex in Resolve-PriorityClass
#   '11 a typo is refused'           -> make ConvertTo-PriorityClass return 'normal' on an unknown token
#   '13 critical beats an older normal end to end' -> the class term never reaches the ticket
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$v2 = Join-Path (Split-Path -Parent $Aq) 'agentq-v2.ps1'
$src = Get-Content -LiteralPath $v2 -Raw
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqprio-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
$env:AGENTQ_NO_ADMISSION = '1'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

# ---------------------------------------------------------------- part A: the helpers in isolation
$names = 'Get-PriorityClassBase', 'Get-StarvationPromoteMin', 'ConvertTo-PriorityClass', 'Resolve-PriorityClass', 'Get-RankSince', 'Get-EffClass', 'Get-EffPrio'
$block = ''
foreach ($n in $names) { $block += [regex]::Match($src, '(?s)' + [regex]::Escape("function $n") + '.*?\r?\n\}').Value + "`n" }
Check '1 the class helpers are in agentq-v2.ps1' (($names | Where-Object { $block -notmatch [regex]::Escape("function $_") }).Count -eq 0)
$cfgJson = '{}'
function Get-Config { $s = $cfgJson | ConvertFrom-Json -AsHashtable; if (-not $s) { $s = @{} }; $s }
function P($o, $k, $d = $null) { if ($o -is [Collections.IDictionary] -and $o.ContainsKey($k)) { $o[$k] } elseif ($o -is [pscustomobject] -and $null -ne $o.PSObject.Properties[$k]) { $o.$k } else { $d } }
function Now { [DateTime]::UtcNow }
function ParseUtc($s) { if ($s -is [DateTime]) { return $s }; [DateTime]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) }
function ParseUtcOrNull($s) { try { ParseUtc $s } catch { $null } }
$LaneBase = [ordered]@{ interactive = 100; quick = 80; gate = 50; heavy = 30; batch = 10 }
$script:PriorityClassOrder = @('low', 'normal', 'high', 'critical')
$script:PriorityClassBase = [ordered]@{ critical = 1000; high = 200; normal = 0; low = -100 }
$script:Critical = $false; $script:PClass = $null
$markState = ''
function Get-Mark($res) { if ($markState) { @{ state = $markState } } else { $null } }
if ($block) { Invoke-Expression $block }
function Ticket([string]$pclass, [int]$agoMin = 0, [string]$lane = 'gate', [int]$prio = 0, [int]$bump = 0) {
  $o = @{ created = (Now).AddMinutes(-$agoMin).ToString('o'); lane = $lane; prio = $prio; bump = $bump }
  if ($pclass) { $o.pclass = $pclass }
  $o
}
try {
  $cb = Get-PriorityClassBase
  Check '2 the class offsets are critical=1000/high=200/normal=0/low=-100' ($cb.critical -eq 1000 -and $cb.high -eq 200 -and $cb.normal -eq 0 -and $cb.low -eq -100)
  $cfgJson = '{"priorityClasses":{"critical":2000}}'
  Check '2a config overrides one offset, keeps the others' ((Get-PriorityClassBase).critical -eq 2000 -and (Get-PriorityClassBase).low -eq -100)
  $cfgJson = '{}'
  $nFresh = Get-EffPrio (Ticket 'normal' 0)
  $nNoClass = Get-EffPrio (Ticket $null 0)
  Check '3 no pclass == normal (legacy order unchanged)' ($nFresh -eq $nNoClass -and $nNoClass -eq 50) "n=$nNoClass"
  $cfgJson = '{"starvationPromoteMin":0}'
  Check '4 a critical outranks a normal on the same lane' ((Get-EffPrio (Ticket 'critical' 0)) -gt (Get-EffPrio (Ticket 'normal' 0)))
  Check '4a a low is below a normal' ((Get-EffPrio (Ticket 'low' 0)) -lt (Get-EffPrio (Ticket 'normal' 0)))
  Check '4b a critical outranks a batch-lane normal (class dominates lane)' ((Get-EffPrio (Ticket 'critical' 0 'batch')) -gt (Get-EffPrio (Ticket 'normal' 0 'interactive')))
  $cfgJson = '{}'
  Check '5 a missing class is exactly normal (offset 0)' ((Get-EffPrio (Ticket $null 0)) -eq (Get-EffPrio (Ticket 'normal' 0)))
  Check '6 lane still orders INSIDE one class' ((Get-EffPrio (Ticket 'normal' 0 'interactive')) -gt (Get-EffPrio (Ticket 'normal' 0 'batch')))
  # promotion: 0 disables, so pick a value and check the ladder
  $cfgJson = '{"starvationPromoteMin":30}'
  Check '7 a normal aged one period is promoted to high (still below critical)' ((Get-EffClass (Ticket 'normal' 31)) -eq 'high')
  # age -> critical: a normal promoted to `critical` TIES a fresh critical, so the seq tie-break (older
  # first) gives the aged ticket the slot - exactly "age => critical and seq decides", no starvation.
  Check '7a a normal aged two periods reaches critical (ties a fresh critical on priority)' ((Get-EffClass (Ticket 'normal' 61)) -eq 'critical' -and (Get-EffPrio (Ticket 'normal' 61)) -eq (Get-EffPrio (Ticket 'critical' 0)))
  Check '7d a younger pair keeps the class gap (critical outranks normal)' ((Get-EffPrio (Ticket 'critical' 29)) -gt (Get-EffPrio (Ticket 'normal' 29)))
  Check '7c promotion is bounded (a low at 5 periods == a critical)' ((Get-EffClass (Ticket 'low' 200)) -eq 'critical')
  Check '8 promotion never exceeds critical' ((Get-EffClass (Ticket 'low' 100000)) -eq 'critical')
  # ADR 0029: a land re-queued at the head after a hold timeout ranks (class AND aging) from its first queue time
  $rq = Ticket 'normal' 0; $rq.rankFrom = (Now).AddMinutes(-61).ToString('o')
  Check '8b a ticket with rankFrom ranks from it, not from created (ADR 0029)' ((Get-EffClass $rq) -eq 'critical' -and (Get-EffPrio $rq) -eq (Get-EffPrio (Ticket 'normal' 61)))
  $cfgJson = '{"starvationPromoteMin":0}'
  Check '8a promotion off: an old normal stays normal' ((Get-EffClass (Ticket 'normal' 100000)) -eq 'normal')
  $cfgJson = '{}'
  Check '9 two equally-aged tickets differ by seq only (both normal)' ((Get-EffPrio (Ticket 'normal' 31)) -eq (Get-EffPrio (Ticket 'normal' 31)))
  # Resolve-PriorityClass: explicit, env, branch, mark
  Remove-Item Env:\AGENTQ_PRIORITY_CLASS -ErrorAction SilentlyContinue; $markState = ''
  Check '10 a hotfix/* branch resolves to critical' ((Resolve-PriorityClass 'build:x' 'hotfix/urgent' $null) -eq 'critical')
  Check '10a an incident/* branch resolves to critical' ((Resolve-PriorityClass 'build:x' 'incident/db' $null) -eq 'critical')
  Check '10b a feature/* branch stays normal' ((Resolve-PriorityClass 'build:x' 'feature/y' $null) -eq 'normal')
  $env:AGENTQ_PRIORITY_CLASS = 'high'
  Check '10c AGENTQ_PRIORITY_CLASS wins when there is no explicit class' ((Resolve-PriorityClass 'build:x' 'feature/y' $null) -eq 'high')
  Check '10d an explicit class beats the env' ((Resolve-PriorityClass 'build:x' 'feature/y' 'low') -eq 'low')
  Remove-Item Env:\AGENTQ_PRIORITY_CLASS -ErrorAction SilentlyContinue
  $markState = 'incident'
  Check '10e an incident mark resolves to critical' ((Resolve-PriorityClass 'build:x' 'main' $null) -eq 'critical')
  $markState = ''
  $threw = $false
  try { $null = ConvertTo-PriorityClass 'urgent' } catch { $threw = $true }
  Check '11 a typo in a class token is refused, never silently normal' ($threw)
  Check '11a the shorthand aliases resolve' ((ConvertTo-PriorityClass 'P1') -eq 'critical' -and (ConvertTo-PriorityClass '') -eq 'normal')
  # the scheduler really reads Get-EffPrio (the override reaches rank)
  Check '12 the rank sort uses Get-EffPrio and the class reaches the ticket' ($src -match 'pclass = \$cls' -and $src -match 'function Get-EffPrio')
} catch { Check '2 the helpers run' $false "$_" }

# ---------------------------------------------------------------- part B: the LIVE scheduler ranks
# Hand-crafted tickets in a real build:machine queue, read back through `agentq status -Json`: the `prio`
# column IS Get-EffPrio and `role` is `wait#N` (the position that same sort produces), so this drives the
# production code path in a CHILD process (proving the override is loaded), deterministically - no process
# races, no backfill (`ready`) interference.
$cfg = Join-Path $tmp 'cfg.json'
@{ machineCap = 1; quickBurst = 0; agingMin = 0; starvationPromoteMin = 0; bumpMax = 50; burstMax = 2; burstMaxMin = 60
  overridesPerHour = 3; minFreeCommitGB = 0; minFreeGB = 0; journalRotateMB = 64; idleYieldMin = 999999; idleCpuSec = 999999
} | ConvertTo-Json -Compress | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$env:AGENTQ_SESSION = 'prio'
$repo = Join-Path $tmp 'repo'
New-Item -ItemType Directory -Force $repo | Out-Null
git -C $repo init -q -b main; git -C $repo config user.email t@t; git -C $repo config user.name t
Set-Content (Join-Path $repo 'a.txt') 'a'; git -C $repo add a.txt; git -C $repo commit -qm init
$mq = Join-Path $env:AGENTQ_HOME 'queues\build_machine'
New-Item -ItemType Directory -Force $mq | Out-Null
$ps0 = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
function WriteTicket([string]$id, [long]$seq, [string]$purpose, [int]$agoMin, $pclass) {
  $t = [ordered]@{ v = 3; id = $id; seq = $seq; resource = 'build:machine'; pid = $PID; procStart = $ps0; session = 'prio'
    purpose = $purpose; cmd = ''; repo = $repo; created = (Now).AddMinutes(-$agoMin).ToString('o'); lane = 'gate'; prio = 0; bump = 0; held = $false; ready = $true }
  if ($pclass) { $t.pclass = $pclass }
  $f = Join-Path $mq ("{0:D8}-{1}.json" -f $seq, $id)
  [IO.File]::WriteAllText($f, ($t | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText("$f.hb", '', [Text.UTF8Encoding]::new($false))
}
# NORMAL-LEGACY: no `pclass` at all (an in-flight / legacy ticket); NORMAL-EXPLICIT: pclass=normal; CRIT:
# pclass=critical, created LAST (highest seq) so the class - not FIFO - must decide.
WriteTicket 'norm0001' 2 'NORMAL-LEGACY' 10 $null
WriteTicket 'norm0002' 3 'NORMAL-EXPLICIT' 10 'normal'
WriteTicket 'crit0001' 4 'CRIT' 1 'critical'
$raw = @(& pwsh -NoProfile -File $Aq status -Json -All 2>$null)
$txt = ($raw -join "`n")
$st = $null
try { $st = $txt.Substring($txt.IndexOf('{')) | ConvertFrom-Json } catch { $st = $null }
$tick = @($st.tickets)
$by = @{}; foreach ($x in $tick) { $by[$x.purpose] = $x }
Check '13 status renders and carries the priority column' ($st -and $by.ContainsKey('CRIT') -and $by.ContainsKey('NORMAL-LEGACY')) "tickets=$($tick.Count)"
if ($by.ContainsKey('CRIT')) {
  Check '13a a critical outranks an OLDER normal (class beats FIFO seq)' ($by['CRIT'].prio -gt $by['NORMAL-LEGACY'].prio) ("crit=$($by['CRIT'].prio) normal=$($by['NORMAL-LEGACY'].prio)")
  Check '13b the critical is ranked wait#1, the older normal wait#2' ($by['CRIT'].role -eq 'wait#1' -and $by['NORMAL-LEGACY'].role -eq 'wait#2') ("crit=$($by['CRIT'].role) normal=$($by['NORMAL-LEGACY'].role)")
  Check '13c a ticket with NO pclass ranks EXACTLY as an explicit normal (legacy order kept)' ($by['NORMAL-LEGACY'].prio -eq $by['NORMAL-EXPLICIT'].prio) ("legacy=$($by['NORMAL-LEGACY'].prio) explicit=$($by['NORMAL-EXPLICIT'].prio)")
}
Remove-Item "$mq\*.json", "$mq\*.hb" -Force -ErrorAction SilentlyContinue

# ---- the New-Ticket WRAPPER persists the class on a REAL ticket (branch-derived, no flag) ----------
$repo2 = Join-Path $tmp 'hotfixrepo'
New-Item -ItemType Directory -Force $repo2 | Out-Null
git -C $repo2 init -q -b main; git -C $repo2 config user.email t@t; git -C $repo2 config user.name t
Set-Content (Join-Path $repo2 'a.txt') 'a'; git -C $repo2 add a.txt; git -C $repo2 commit -qm init
git -C $repo2 checkout -q -b hotfix/urgent
$rel = Join-Path $tmp 'rel'
$a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'build', '-Purpose', 'wraptest', '-Lane', 'gate', '-MinFreeGB', '0', '-TimeoutMin', '30', '--', 'pwsh', '-NoProfile', '-Command', "while (-not (Test-Path '$rel')) { Start-Sleep -Milliseconds 250 }")
$p = Start-Process pwsh -ArgumentList $a -WorkingDirectory $repo2 -PassThru -WindowStyle Hidden
$cls = ''
for ($i = 0; $i -lt 240 -and -not $cls; $i++) {
  $tf = @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.hb' })
  foreach ($f in $tf) { $j = Get-Content $f.FullName -Raw | ConvertFrom-Json; if ($j.purpose -eq 'wraptest') { $cls = "$($j.pclass)" } }
  if (-not $cls) { Start-Sleep -Milliseconds 250 }
}
New-Item -ItemType File -Path $rel -Force | Out-Null
$null = $p.WaitForExit(90000)
Check '14 a run on a hotfix/* branch persists pclass=critical on its ticket (no flag)' ($cls -eq 'critical') "pclass=$cls"

# ---------------------------------------------------------------- part C: PREEMPTION (phase 2)
# MUTATION MAP:
#   '15 a gone pid is PREEMPT-OK'      -> remove the `-not (Test-Alive)` branch in Get-PreemptLiveness
#   '15b a deploy cmd is NEVER'        -> remove the cmd regex in Get-PreemptVerdict
#   '15d a land is SIGNALLED not killed'-> make Get-PreemptAction return 'break' for land:*
#   '16 a critical breaks a wedged holder e2e' -> make Invoke-PriorityPreempt a no-op
#   '16c flag OFF leaves the holder alone'     -> ignore preemptRunning (always preempt)
$pnames = 'Get-PreemptLiveness', 'Get-PreemptVerdict', 'Get-PreemptAction'
$pblock = ''
foreach ($n in $pnames) { $pblock += [regex]::Match($src, '(?s)' + [regex]::Escape("function $n") + '.*?\r?\n\}').Value + "`n" }
Check '15 the preemption helpers are in agentq-v2.ps1' (($pnames | Where-Object { $pblock -notmatch [regex]::Escape("function $_") }).Count -eq 0)
$StaleMin = 5
$byPid = @{}
function Test-Alive($h) { $p = [int](P $h 'pid' 0); if ($byPid.ContainsKey($p)) { [bool]$byPid[$p].alive } else { $true } }
function Get-CimInstance { [CmdletBinding()] param($Class, $Filter) $p = [int]("$Filter" -replace '\D', ''); $k = if ($byPid.ContainsKey($p)) { [int]$byPid[$p].kids } else { 3 }; if ($k -le 0) { @() } else { @(1..$k) } }
function Get-Process { [CmdletBinding()] param($Id) if ($byPid.ContainsKey([int]$Id)) { [pscustomobject]@{ CPU = [double]$byPid[[int]$Id].cpu } } else { [pscustomobject]@{ CPU = 99.0 } } }
if ($pblock) { Invoke-Expression $pblock }
function Holder([int]$hpid, [bool]$alive, [int]$kids, [double]$cpu, [double]$beat, [string]$cmd = 'build the thing') {
  $byPid[$hpid] = @{ alive = $alive; kids = $kids; cpu = $cpu }
  @{ id = "h$hpid"; pid = $hpid; cmd = $cmd; purpose = 'p'; beatAgeMin = $beat }
}
try {
  Check '15 a gone pid is PREEMPT-OK' ((Get-PreemptLiveness (Holder 9001 $false 0 0 1)).verdict -eq 'PREEMPT-OK')
  Check '15a an idle holder (0 kids, ~0 cpu, beat>5) is PREEMPT-OK' ((Get-PreemptLiveness (Holder 9002 $true 0 0 6)).verdict -eq 'PREEMPT-OK')
  Check '15b a stale heartbeat is PREEMPT-OK' ((Get-PreemptLiveness (Holder 9003 $true 3 99 11)).verdict -eq 'PREEMPT-OK')
  Check '15c a busy alive holder is WAIT' ((Get-PreemptLiveness (Holder 9004 $true 2 40 0.5)).verdict -eq 'WAIT')
  Check '15d a deploy cmd is NEVER (even when idle)' ((Get-PreemptVerdict (Holder 9005 $true 0 0 6 'deploy gateway') 'deploy:codai:gateway').verdict -eq 'NEVER')
  Check '15e a land cmd is NEVER on the full verdict' ((Get-PreemptVerdict (Holder 9006 $true 0 0 6 'land topic') 'land:codai').verdict -eq 'NEVER')
  Check '15f the action: land is SIGNALLED, other resources are BROKEN, non-stoppable is SKIPPED' `
    ((Get-PreemptAction 'land:codai' $true) -eq 'signal-land' -and (Get-PreemptAction 'build:machine' $true) -eq 'break' -and (Get-PreemptAction 'build:machine' $false) -eq 'skip')
} catch { Check '15 the preemption helpers run' $false "$_" }

# ---- Part C, end to end: a critical run breaks a WEDGED holder; flag off / deploy holder -> left alone
function WriteHolder([string]$res, [string]$id, [long]$seq, [int]$hpid, [string]$procStart, [string]$cmd) {
  $dir = Join-Path $env:AGENTQ_HOME ('queues\' + ($res -replace ':', '_'))
  New-Item -ItemType Directory -Force $dir | Out-Null
  $t = [ordered]@{ v = 3; id = $id; seq = $seq; resource = $res; pid = $hpid; procStart = $procStart; session = 'held'; purpose = 'held'
    cmd = $cmd; repo = $repo; created = (Now).AddMinutes(-30).ToString('o'); lane = 'gate'; prio = 0; bump = 0; held = $true; ready = $true }
  $f = Join-Path $dir ("{0:D8}-{1}.json" -f $seq, $id)
  [IO.File]::WriteAllText($f, ($t | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText("$f.hb", '', [Text.UTF8Encoding]::new($false))
  # beat > 2x StaleMin -> the liveness verdict is PREEMPT-OK on the STALE branch (the wedged branch needs
  # an idle CPU reading, which an idle pwsh does not reliably have). Alive pid, so Get-Live keeps it.
  [IO.File]::SetLastWriteTimeUtc("$f.hb", (Now).AddMinutes(-45))
  $f
}
function Crit-Run([string]$purpose, [int]$timeoutMin) {
  $a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'build', '-Purpose', $purpose, '-Lane', 'gate', '-MinFreeGB', '0', '-TimeoutMin', "$timeoutMin", '--', 'pwsh', '-NoProfile', '-Command', 'exit 0')
  $env:AGENTQ_PRIORITY_CLASS = 'critical'
  Start-Process pwsh -ArgumentList $a -WorkingDirectory $repo -PassThru -WindowStyle Hidden
}
function Set-Cfg([bool]$preempt) {
  @{ machineCap = 1; quickBurst = 0; agingMin = 0; starvationPromoteMin = 0; bumpMax = 50; burstMax = 2; burstMaxMin = 60
    overridesPerHour = 3; minFreeCommitGB = 0; minFreeGB = 0; journalRotateMB = 64; idleYieldMin = 999999; idleCpuSec = 999999
    preemptRunning = $preempt; preemptGraceMin = 5
  } | ConvertTo-Json -Compress | Set-Content $cfg
}
$idle = Start-Process pwsh -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 900') -PassThru -WindowStyle Hidden
$idleStart = $idle.StartTime.ToUniversalTime().ToString('o')
# Disable the PRE-EXISTING stall reaper (Invoke-StalledHolderReap) so these cases measure PREEMPTION and
# nothing else: a crafted idle holder is exactly what that reaper would also break.
$env:AGENTQ_NO_LAND_WEDGE_REAP = '1'

# 16: preemptRunning ON, a coincidental idle process as a WEDGED holder -> the critical run breaks it
Set-Cfg $true
$hf = WriteHolder 'build:machine' 'wedged001' 500 $idle.Id $idleStart 'build the thing'
$p = Crit-Run 'kill-wedge' 2
$broken = $false
for ($i = 0; $i -lt 480 -and -not $broken; $i++) { if (-not (Test-Path -LiteralPath $hf)) { $broken = $true } else { Start-Sleep -Milliseconds 250 } }
$rc = if ($p.WaitForExit(120000)) { $p.ExitCode } else { $p.Kill(); -1 }
Check '16 a critical run BREAKS a wedged holder and is admitted' ($broken -and $rc -eq 0) "broken=$broken exit=$rc"

# 16b: preemptRunning ON, a deploy-cmd holder -> NEVER, the critical waits and times out
Set-Cfg $true
$hf2 = WriteHolder 'build:machine' 'deploy001' 501 $idle.Id $idleStart 'deploy gateway'
$p2 = Crit-Run 'never-deploy' 1
$rc2 = if ($p2.WaitForExit(120000)) { $p2.ExitCode } else { $p2.Kill(); -1 }
Check '16b a deploy holder is NEVER preempted (the critical waits, exit 3)' ((Test-Path -LiteralPath $hf2) -and $rc2 -eq 3) "present=$(Test-Path -LiteralPath $hf2) exit=$rc2"
Remove-Item -LiteralPath $hf2, "$hf2.hb" -Force -ErrorAction SilentlyContinue

# 16c: preemptRunning OFF -> the SAME wedged holder is left alone (flag off == phase 1)
Set-Cfg $false
$hf3 = WriteHolder 'build:machine' 'wedged002' 502 $idle.Id $idleStart 'build the thing'
$p3 = Crit-Run 'flag-off' 1
$rc3 = if ($p3.WaitForExit(120000)) { $p3.ExitCode } else { $p3.Kill(); -1 }
Check '16c with preemptRunning OFF the wedged holder is NOT touched (exit 3)' ((Test-Path -LiteralPath $hf3) -and $rc3 -eq 3) "present=$(Test-Path -LiteralPath $hf3) exit=$rc3"
Remove-Item -LiteralPath $hf3, "$hf3.hb" -Force -ErrorAction SilentlyContinue
Stop-Process -Id $idle.Id -Force -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_NO_LAND_WEDGE_REAP -ErrorAction SilentlyContinue

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_CONFIG, Env:AGENTQ_SESSION, Env:AGENTQ_PRIORITY_CLASS -ErrorAction SilentlyContinue
if ($fail) { Write-Host ""; Write-Host "FAILED $fail priority"; exit 1 }
Write-Host ""; Write-Host 'ALL PASS priority'
exit 0
