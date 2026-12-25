# B1 (2026-12-24, ADR 0017): a lease's liveness follows its holder SESSION, not the owner PID.
#   03:10-03:15Z the scheduled dead-lease reaper freed codai task-1..12, pregate-2 and agentq task-1/2 after the agent
#   host restarted - every holder alive and working. 07:11Z codai/task-10 (WS9) was freed six minutes after its slot
#   was touched: the lease had been taken from a detached task, bound to a pid that exited at once. Sessions then wrote
#   into slots they no longer held (WS2's reset + commit in task-8 discarded WS9's edits to 7 tracked files).
# The contract (S1-S4, S5a and S8 are red on the engine before the fix; S6/S7 are the controls that must stay green):
#   S1  dead owner pid + a fresh holder-session beat: NOT stale; a foreign `unlease -Force` is refused (exit 3) and
#       journalled once an hour; the refused call, run inside the slot, does not refresh the lease's work clock;
#   S2  the verdict is visible: who -Json holderAlive/why; status -Json does not offer the foreign lease as reapable;
#       `reap -All -Apply` skips it;
#   S3  `lease -Slot` of that slot is not an inline dead-owner takeover; an unnamed lease gets another slot;
#   S4  slot writers: the broken ex-holder's `commit` and a stranger's `run` in the slot are REFUSED (exit 3);
#   S5  only a harness conversation id writes a session beat (AGENTQ_SESSION never does);
#   S6  once the session is quiet past the threshold the lease is stale and released as before;
#   S7  -ForceLive still breaks a live holder deliberately (lease-forcelive), and the holder is told;
#   S8  a live session's lease idle past leaseMaxIdleMin is kept by the sweep and its holder is told once.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqsl-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:CODAI_WT_ROOT = Join-Path $tmp 'wt'; $env:CODAI_GH_ROOT = Join-Path $tmp 'gh'
foreach ($g in 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_PRUNE', 'AGENTQ_NO_FETCH', 'AGENTQ_NO_AGENT_LIMIT') { Set-Item "Env:$g" '1' }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
foreach ($v in 'AGENTQ_CHAT_ID', 'AGENTQ_SYSTEM_HOME', 'AGENTQ_OWNER_PID', 'AGENTQ_SESSION', 'AGENTQ_NO_SLOT_WRITER_CHECK', 'AGENTQ_SUBAGENT_PARENT') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
# The harness ids of the session RUNNING this suite must not leak into the fixture's sessions.
$harness = @('COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID')
$savedHarness = @{}
foreach ($h in $harness) { $savedHarness[$h] = [Environment]::GetEnvironmentVariable($h); Remove-Item "Env:$h" -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":6,"minFreeCommitGB":0,"scratchIdleMin":900,"fairShare":{"enabled":false}}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# A harness conversation (beats) vs a plain test key (never beats).
function AsHarness([string]$id) { Remove-Item Env:AGENTQ_SESSION -ErrorAction SilentlyContinue; $env:COPILOT_AGENT_SESSION_ID = $id }
function AsPlain([string]$s) { Remove-Item Env:COPILOT_AGENT_SESSION_ID -ErrorAction SilentlyContinue; $env:AGENTQ_SESSION = $s }
function LeaseJson([string]$out) { $j = @($out -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1); if ($j.Count) { try { return ($j[0] | ConvertFrom-Json) } catch { } }; $null }
function DocJson([string]$out) { $i = $out.IndexOf('{'); if ($i -lt 0) { return $null }; try { $out.Substring($i) | ConvertFrom-Json } catch { $null } }
function LeaseFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\repo\$slot.json" }
function Backdate([string]$f, [double]$min) { if (-not (Test-Path -LiteralPath $f)) { [IO.File]::WriteAllText($f, '') }; [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddMinutes(-$min)) }
# The lease's own work clock (hb/work/chat) moved $min minutes into the past.
function Park([string]$slot, [double]$min) { $lf = LeaseFile $slot; foreach ($s in '.hb', '.work', '.chat') { if ($s -eq '.hb' -or (Test-Path -LiteralPath "$lf$s")) { Backdate "$lf$s" $min } } }
function Beat([string]$id) { Join-Path $env:AGENTQ_HOME "sessions\$id.beat" }
function Journal([string]$event) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $event }) }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
$dead = 999999   # never a Windows pid (not a multiple of 4): an owner that is dead for the whole run - an exited
                 # child's pid is recycled within minutes, and a recycled pid reads as a LIVE owner (procStart unknown)
Push-Location $repo
try {
  Check 'S0 fixture: the owner pid is not a live process' (-not (Get-Process -Id $dead -ErrorAction SilentlyContinue))
  # ---- S0/S5a: the holder is a harness conversation whose owner pid is already gone (a detached task's shell)
  AsHarness 'sess-live-1'; $env:AGENTQ_OWNER_PID = "$dead"
  $o = AQ lease -Purpose 'live holder' -Json
  $l1 = LeaseJson $o
  Check 'S0 the holder leased task-1' ($l1 -and $l1.slot -eq 'task-1') $o
  Check 'S5a a harness conversation id writes a session beat' (Test-Path -LiteralPath (Beat 'sess-live-1')) (Beat 'sess-live-1')
  # Without the session beat this lease is stale: dead owner pid, slot untouched for 90 min > leaseIdleMin 45.
  Park 'task-1' 90
  $hb0 = [IO.File]::GetLastWriteTimeUtc("$(LeaseFile 'task-1').hb")

  # ---- S1: the reaper's break (a dead pid, then -Force) is refused while the holder session is alive
  AsPlain 'reaper'; $env:AGENTQ_OWNER_PID = "$PID"
  Push-Location $l1.path
  try { $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId -Force -Reason 'pid does not exist (dead-lease reaper)' } finally { Pop-Location }
  Check 'S1a a foreign -Force break of a live session''s lease is refused (exit 3, says why)' ($code -eq 3 -and $o -match 'NOT released' -and $o -match 'STILL ALIVE') "exit=$code :: $o"
  Check 'S1b the lease record is still there' (Test-Path -LiteralPath (LeaseFile 'task-1'))
  Push-Location $l1.path
  try { $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId -Force -Reason 'again' } finally { Pop-Location }
  Check 'S1c refused again, journalled once an hour (one lease-break-refused)' ($code -eq 3 -and (Journal 'lease-break-refused').Count -eq 1) "exit=$code refused=$((Journal 'lease-break-refused').Count)"
  $hb1 = [IO.File]::GetLastWriteTimeUtc("$(LeaseFile 'task-1').hb")
  Check 'S1d the refused calls (cwd inside the slot) did not refresh the lease''s work clock' ($hb1 -eq $hb0) "hb0=$($hb0.ToString('o')) hb1=$($hb1.ToString('o'))"

  # ---- S2: the verdict is visible, and nothing that reaps acts on it
  $w = DocJson (AQ who -Json)
  $row = @($w.leases | Where-Object { $_.slot -eq 'task-1' }) | Select-Object -First 1
  Check 'S2a who -Json: holderAlive, why=session alive, a session beat minutes old' ($row -and $row.holderAlive -eq $true -and "$($row.why)" -eq 'session alive' -and $null -ne $row.sessionIdleMin -and [double]$row.sessionIdleMin -lt 10 -and -not $row.stale) ($row | ConvertTo-Json -Compress)
  $st = DocJson (AQ status -All -Json)
  $sr = @($st.leases | Where-Object { $_.slot -eq 'task-1' }) | Select-Object -First 1
  Check 'S2b status -Json: not stale, holderAlive, and not offered to another session as reapable' ($sr -and -not $sr.stale -and $sr.holderAlive -eq $true -and -not @($st.reapableLeases | Where-Object { $_.slot -eq 'task-1' }).Count) ($sr | ConvertTo-Json -Compress)
  $o = AQ reap -All -Apply -Reason 'idle slots'
  Check 'S2c reap -All -Apply skips it and the lease stays' ($o -match 'SKIP repo/task-1' -and (Test-Path -LiteralPath (LeaseFile 'task-1'))) $o

  # ---- S3: no inline dead-owner takeover of a live session's slot
  AsPlain 'taker'
  $o = AQ lease -Slot task-1 -Purpose 'take over' -NoWait -Json
  $still = try { (Get-Content -LiteralPath (LeaseFile 'task-1') -Raw | ConvertFrom-Json).leaseId } catch { '' }
  Check 'S3a lease -Slot task-1 does not take the live session''s slot (exit 3, the holder keeps it)' ($code -eq 3 -and $still -eq $l1.leaseId -and (Journal 'lease-dead-takeover').Count -eq 0) "exit=$code lease=$still :: $o"
  $o = AQ lease -Purpose 'another task' -Json
  $lt = LeaseJson $o
  Check 'S3b an unnamed lease gets another slot (task-2)' ($lt -and $lt.slot -eq 'task-2') $o

  # ---- S6: the session goes quiet past the threshold -> stale, released as before
  Backdate (Beat 'sess-live-1') 60
  AsPlain 'reaper'
  $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId -Force -Reason 'gone for an hour'
  Check 'S6 a holder whose session is quiet past the threshold is released (exit 0)' ($code -eq 0 -and -not (Test-Path -LiteralPath (LeaseFile 'task-1')) -and (Journal 'lease-break').Count -eq 1) "exit=$code :: $o"

  # ---- S7: -ForceLive is still the deliberate key (and the holder is told)
  AsHarness 'sess-live-1'; $env:AGENTQ_OWNER_PID = "$dead"
  $o = AQ lease -Slot task-1 -Purpose 'live again' -Json
  $l2 = LeaseJson $o
  Check 'S7 fixture: the holder leased task-1 again' ($l2 -and $l2.slot -eq 'task-1') $o
  AsPlain 'boss'; $env:AGENTQ_OWNER_PID = "$PID"
  $o = AQ unlease -Repo $l2.path -LeaseId $l2.leaseId -ForceLive -Reason 'deliberate steal'
  Check 'S7a -ForceLive breaks a live holder deliberately (exit 0, lease-forcelive journalled)' ($code -eq 0 -and (Journal 'lease-forcelive').Count -ge 1) "exit=$code :: $o"
  AsHarness 'sess-live-1'
  $o = AQ who
  Check 'S7b the broken holder is told on its next call' ($o -match "NOTICE your lease $($l2.leaseId)") $o

  # ---- S4: writers must hold the slot
  AsPlain 'taker2'; $env:AGENTQ_OWNER_PID = "$PID"
  $o = AQ lease -Slot task-1 -Purpose 'new holder' -Json
  $l3 = LeaseJson $o
  Check 'S4 fixture: a new holder has task-1' ($l3 -and $l3.slot -eq 'task-1') $o
  [IO.File]::WriteAllText((Join-Path $l3.path 'a.txt'), "ex-holder edit`n")
  AsHarness 'sess-live-1'; $env:AGENTQ_OWNER_PID = '424242'
  Push-Location $l3.path
  try { $o = AQ commit -Purpose 'late commit' -Message 'fix: late' -Paths a.txt } finally { Pop-Location }
  $headMsg = "$(git -C $l3.path log -1 --format=%s 2>$null)"
  Check 'S4a the broken ex-holder''s commit in the slot is REFUSED (exit 3) and nothing is committed' ($code -eq 3 -and $o -match 'REFUSED' -and $o -match 'ENDED' -and $headMsg -ne 'fix: late') "exit=$code head='$headMsg' :: $o"
  AsPlain 'stranger'; $env:AGENTQ_OWNER_PID = '424243'
  $marker = Join-Path $tmp 'ran.txt'
  $o = AQ run -Resource build -Purpose 'not mine' -Repo $l3.path '--' pwsh -NoProfile -Command "Set-Content -LiteralPath '$marker' -Value ran"
  Check 'S4b a stranger''s run in the slot is REFUSED (exit 3) and the command never ran' ($code -eq 3 -and $o -match 'REFUSED' -and -not (Test-Path -LiteralPath $marker)) "exit=$code :: $o"
  $refused = @(Journal 'slot-write-refused')
  Check 'S4c both refusals are journalled' ($refused.Count -ge 2) ($refused | ConvertTo-Json -Compress)
  AsPlain 'taker2'
  git -C $l3.path checkout -q -- a.txt 2>$null

  # ---- S8: a live session's lease idle past the cap is kept, and its holder is told once
  AsHarness 'sess-live-2'; $env:AGENTQ_OWNER_PID = "$PID"
  $o = AQ lease -Slot task-3 -Purpose 'long thinker' -Json
  $l4 = LeaseJson $o
  Check 'S8 fixture: a second live session holds task-3' ($l4 -and $l4.slot -eq 'task-3') $o
  Park 'task-3' 400
  AsPlain 'sweeper'
  $o = AQ sweep
  $o = AQ sweep
  $capN = @(Journal 'lease-idle-cap-notice')
  Check 'S8a the sweep keeps it (session alive) and journals the idle-cap notice ONCE' ((Test-Path -LiteralPath (LeaseFile 'task-3')) -and $capN.Count -eq 1) "notices=$($capN.Count) :: $o"
  AsHarness 'sess-live-2'
  $o = AQ who
  Check 'S8b the holder is told its idle slot is kept because its session is alive' ($o -match "NOTICE your lease $($l4.leaseId)" -and $o -match 'kept because your session is alive') $o

  # ---- S5b: a plain AGENTQ_SESSION key never wrote a beat
  Check 'S5b AGENTQ_SESSION keys never write a session beat' (-not (Test-Path -LiteralPath (Beat 'reaper')) -and -not (Test-Path -LiteralPath (Beat 'taker')) -and -not (Test-Path -LiteralPath (Beat 'sweeper')))
} finally {
  Pop-Location
  foreach ($h in $harness) { if ($savedHarness[$h]) { [Environment]::SetEnvironmentVariable($h, $savedHarness[$h]) } else { Remove-Item "Env:$h" -ErrorAction SilentlyContinue } }
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
