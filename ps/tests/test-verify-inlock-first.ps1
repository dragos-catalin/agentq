# 2026-12-25 (coordinator ba444d3f): a land holder's IN-LOCK gate is admitted before every pre-gate on verify:<repo>.
# Measured: land:codai was held 54 min while its in-queue gate (prio 60) sat behind pre-gates (prio 65-75), and again
# at ~00:56Z at wait#7 behind six pre-gates; only a hand `agentq bump` moved it. The in-lock gate is the only waiter
# whose wait blocks every land of the repo. Two causes, one scenario each:
#   S1 (cap 1) starvation promotion: pre-gates that waited `starvationPromoteMin` climb to `critical`, the in-lock gate
#      climbs there too (it started at `high`, ADR 0017 B4), and on a class tie the OLDER ticket wins - a pre-gate.
#   S2 (cap 2) fair share: the holder's session already holds a slot, so its in-lock gate is "at its share" and is not
#      ranked at all; the freed slot goes to another session's pre-gate.
# The verdict is the journal's `acquired` order (causal), never wall clock: every agentq process spends 1-10 s in pwsh
# start on this box. Part A pins the helper and its three uses. Run against an engine without the fix, A1/A4-A6 and the
# two scenario verdicts (S1c, S2c) fail, and so does S1b unless its read happens to land after the late class write.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$src = Get-Content -LiteralPath $Aq -Raw
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqil-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
# A throwaway worktree root too (see test-agentq-fairshare.ps1): `agentq run` starts in the caller's cwd, and the B1
# slot-writer check would judge a real leased slot against THIS store and refuse.
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
foreach ($g in 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_ADMISSION') { Set-Item "Env:$g" '1' }
foreach ($v in 'AGENTQ_GATE_FOR', 'AGENTQ_GATE_CLASS', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS', 'AGENTQ_HELD', 'AGENTQ_SESSION') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

# ---------------------------------------------------------------- part A: the helper and its uses
$block = [regex]::Match($src, '(?s)function Sort-InLockFirst\(.*?\r?\n\}').Value
Check 'A1 the helper is in agentq.ps1' ($block -match 'function Sort-InLockFirst')
function P($o, $k, $d = $null) { if ($o -is [hashtable]) { if ($o.ContainsKey($k)) { return $o[$k] }; return $d }; if ($o -and $o.PSObject.Properties[$k]) { return $o.$k }; $d }
if ($block) {
  Invoke-Expression $block
  $ord = @(Sort-InLockFirst @(@{ id = 'p1'; gateFor = '' }, @{ id = 'p2' }, @{ id = 'g1'; gateFor = 'L1' }, @{ id = 'p3' }) | ForEach-Object { $_.id })
  Check 'A2 the in-lock gate goes first and the others keep their order' (($ord -join ',') -eq 'g1,p1,p2,p3') ($ord -join ',')
  $ord2 = @(Sort-InLockFirst @(@{ id = 'p1' }, @{ id = 'p2' }) | ForEach-Object { $_.id })
  Check 'A3 with no in-lock gate the order is untouched' (($ord2 -join ',') -eq 'p1,p2') ($ord2 -join ',')
}
$ta = [regex]::Match($src, '(?s)function Test-Admissible\(.*?\r?\n\}').Value
Check 'A4 admission pins in-lock gates after the priority sort AND after the fair-share round robin' (([regex]::Matches($ta, 'Sort-InLockFirst')).Count -ge 2) "uses=$(([regex]::Matches($ta, 'Sort-InLockFirst')).Count)"
Check 'A5 an in-lock gate is exempt from the per-session share (refusal and filter)' ($ta.Contains('(-not $tInLock)') -and $ta.Contains('"$(P $_ ''gateFor'' '''')" -or')) ''
Check 'A6 status ranks the queue the same way' ($src -match '\$wq = @\(Sort-InLockFirst')

# ---------------------------------------------------------------- part B: real tickets, journal order
$cfg = Join-Path $tmp 'cfg.json'
function Write-Cfg([double]$promoteMin) {
  $c = [ordered]@{
    taskSlotsPerRepo = 3; taskSlotsMachine = 5; sharedCloneMode = 'off'; machineCap = 4; quickBurst = 0; agingMin = 0; bumpMax = 50
    minFreeCommitGB = 0; minFreeRamGB = 0; idleCpuSec = 999999; idleYieldMin = 999999; fairShare = @{ enabled = $true }; starvationPromoteMin = $promoteMin
  }
  [IO.File]::WriteAllText($cfg, ($c | ConvertTo-Json -Compress -Depth 5))
}
$env:AGENTQ_CONFIG = $cfg
$jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
$qd = Join-Path $env:AGENTQ_HOME 'queues\verify_fx'
# `agentq run` resolves its repo from the cwd (the ticket records the repo's top), so every run starts in a throwaway
# repo of this suite's own, never in whatever directory the caller of the suite happens to be in.
$fxRepo = Join-Path $tmp 'fx'
git init -q -b main $fxRepo
git -C $fxRepo -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
function Journal { if (-not (Test-Path -LiteralPath $jf)) { return @() }; @(Get-Content -LiteralPath $jf | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
function Tickets { @(Get-ChildItem -LiteralPath $qd -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { try { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
function Wait-Tickets([int]$n, [int]$heldN) {
  for ($i = 0; $i -lt 240; $i++) { $t = @(Tickets); if ($t.Count -ge $n -and @($t | Where-Object { $_.held }).Count -ge $heldN) { return $true }; Start-Sleep -Milliseconds 250 }
  $false
}
# One `agentq run` on verify:fx as $session. $gateFor makes it an in-lock gate exactly the way Invoke-GateRun does
# (AGENTQ_GATE_FOR + AGENTQ_GATE_CLASS=high for that one call). $waitFile: hold the slot until that file exists.
function Start-Run([string]$session, [string]$purpose, [string]$waitFile = '', [string]$gateFor = '') {
  $cmd = if ($waitFile) { "while (-not (Test-Path -LiteralPath '$waitFile')) { Start-Sleep -Milliseconds 200 }" } else { 'exit 0' }
  # Start-Process joins -ArgumentList with spaces and quotes nothing: a multi-word purpose is quoted here, or its words
  # become stray arguments and `run` exits 2 (bad arguments). The command after `--` is re-joined by `run` itself.
  $a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'verify:fx', '-Purpose', "`"$purpose`"", '-Lane', 'gate', '-TimeoutMin', '5', '--', 'pwsh', '-NoProfile', '-Command', $cmd)
  $env:AGENTQ_SESSION = $session
  if ($gateFor) { $env:AGENTQ_GATE_FOR = $gateFor; $env:AGENTQ_GATE_CLASS = 'high' }
  try { return (Start-Process pwsh -ArgumentList $a -WorkingDirectory $fxRepo -PassThru -WindowStyle Hidden) }
  finally { Remove-Item Env:AGENTQ_GATE_FOR, Env:AGENTQ_GATE_CLASS, Env:AGENTQ_SESSION -ErrorAction SilentlyContinue }
}
function Acquired { @(Journal | Where-Object { $_.event -eq 'acquired' -and "$($_.resource)" -match '(^|,)verify:fx(,|$)' } | ForEach-Object { "$($_.purpose)" }) }
function Finish($procs) { $ok = $true; foreach ($p in @($procs)) { if (-not $p.WaitForExit(120000)) { try { $p.Kill($true) } catch { }; $ok = $false } }; $ok }

try {
  # ---- S1: cap 1, starvation promotion (0.02 min: a waiter climbs one class every 1.2 s)
  Write-Cfg 0.02
  New-Item -ItemType Directory -Force $qd | Out-Null
  [IO.File]::WriteAllText((Join-Path $qd 'capacity'), '1')
  $rel1 = Join-Path $tmp 'release-s1'
  $h1 = Start-Run 'HHH' 's1 holder' $rel1
  $okH = Wait-Tickets 1 1
  $b1 = Start-Run 'BBB' 'land pregate b'
  $c1 = Start-Run 'CCC' 'land pregate c'
  $okW = Wait-Tickets 3 1
  $a1 = Start-Run 'AAA' 'land gate a' '' 'land-ticket-a'
  $okG = Wait-Tickets 4 1
  $gate = @(Tickets | Where-Object { "$($_.purpose)" -eq 'land gate a' }) | Select-Object -First 1
  Check 'S1a fixture: a holder, two older pre-gates and the in-lock gate are queued' ($okH -and $okW -and $okG) "tickets=$(@(Tickets).Count)"
  # The FIRST read of the gate's ticket already carries the link: New-Ticket publishes it atomically with `gateFor`.
  # The class follows from the wrapper a moment later (after a git call), so that part waits (a tolerance).
  Check 'S1b the in-lock gate''s ticket carries gateFor from its first publication' ($gate -and "$(P $gate 'gateFor' '')" -eq 'land-ticket-a') ($gate | ConvertTo-Json -Compress)
  $gcls = $null
  for ($i = 0; $i -lt 240 -and -not $gcls; $i++) { $gcls = @(Tickets | Where-Object { "$($_.purpose)" -eq 'land gate a' -and "$(P $_ 'pclass' '')" }) | Select-Object -First 1; if (-not $gcls) { Start-Sleep -Milliseconds 250 } }
  Check 'S1b ...and ranks at class high' ($gcls -and "$($gcls.pclass)" -eq 'high') ($gcls | ConvertTo-Json -Compress)
  Start-Sleep -Seconds 4   # every waiter is promoted to `critical` now; the pre-gates are older
  [IO.File]::WriteAllText($rel1, 'go')
  $done1 = Finish @($h1, $b1, $c1, $a1)
  $order1 = @(Acquired)
  $next1 = @($order1 | Where-Object { $_ -ne 's1 holder' }) | Select-Object -First 1
  Check 'S1c the in-lock gate is admitted before both pre-gates (journal order)' ($next1 -eq 'land gate a') ("order: " + ($order1 -join ' -> '))
  Check 'S1d nothing deadlocked and every run ended 0' ($done1 -and (@(@($h1, $b1, $c1, $a1) | Where-Object { $_.ExitCode -ne 0 }).Count -eq 0)) ("exits: " + (@($h1, $b1, $c1, $a1) | ForEach-Object { $_.ExitCode }) -join ',')

  # ---- S2: cap 2, fair share - the holder's session already holds a slot
  Remove-Item -LiteralPath $jf -Force -ErrorAction SilentlyContinue
  Write-Cfg 0
  [IO.File]::WriteAllText((Join-Path $qd 'capacity'), '2')
  $relA = Join-Path $tmp 'release-s2-a'; $relH = Join-Path $tmp 'release-s2-h'
  $ah = Start-Run 'AAA' 's2 a holds a slot' $relA
  $hh = Start-Run 'HHH' 's2 h holds a slot' $relH
  $okH2 = Wait-Tickets 2 2
  $b2 = Start-Run 'BBB' 'land pregate b'
  $okB2 = Wait-Tickets 3 2
  $a2 = Start-Run 'AAA' 'land gate a' '' 'land-ticket-a2'
  $okA2 = Wait-Tickets 4 2
  Check 'S2a fixture: two holders (A and H), B''s pre-gate and A''s in-lock gate are queued' ($okH2 -and $okB2 -and $okA2) "tickets=$(@(Tickets).Count)"
  Start-Sleep -Seconds 2
  [IO.File]::WriteAllText($relH, 'go')   # the slot H frees: B's pre-gate or A's in-lock gate?
  $first2 = $null
  for ($i = 0; $i -lt 240 -and -not $first2; $i++) { $first2 = @(Acquired | Where-Object { $_ -in 'land pregate b', 'land gate a' }) | Select-Object -First 1; if (-not $first2) { Start-Sleep -Milliseconds 250 } }
  [IO.File]::WriteAllText($relA, 'go')
  $done2 = Finish @($ah, $hh, $b2, $a2)
  $order2 = @(Acquired)
  Check 'S2c the freed slot goes to the in-lock gate, though its session holds its share' ($first2 -eq 'land gate a') ("order: " + ($order2 -join ' -> '))
  Check 'S2d nothing deadlocked and every run ended 0' ($done2 -and (@(@($ah, $hh, $b2, $a2) | Where-Object { $_.ExitCode -ne 0 }).Count -eq 0)) ("exits: " + (@($ah, $hh, $b2, $a2) | ForEach-Object { $_.ExitCode }) -join ',')
} finally {
  Remove-Item Env:AGENTQ_SESSION, Env:AGENTQ_GATE_FOR, Env:AGENTQ_GATE_CLASS -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fail) { Write-Host "FAILED $fail" -ForegroundColor Red; exit 1 }
Write-Host 'PASS verify in-lock first'
