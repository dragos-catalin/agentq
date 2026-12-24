# 2026-12-20 (codai/task-1): the reaper broke a chat's lease at 01:50Z (owner pid gone), the chat kept writing
# in the slot, and at 14:08Z a plain `agentq lease` of another chat was handed that slot as free and reset it
# under the writer (the work was backed up, the writer was on the wrong base for 12 minutes).
# An UNLEASED task slot whose tree has FRESH unsaved work is never handed to another lease (B2, 2026-12-24, ADR
# 0017 - it used to be tried last and still handed out when nothing else was free, which is the slot every new
# lease then failed on: codai/task-10, 2026-12-24 07:15-07:17Z). It is QUARANTINED for its last holder:
#   A. another slot is free            -> the caller gets the other one, the slot is quarantined for its writer;
#   B. the unsaved work then ages      -> it stays quarantined (the age of the work does not release it);
#   C. no other slot is free           -> the caller is refused (exit 3, QUARANTINED) instead of resetting the
#                                         writer's tree; the holder takes it back AS IT IS;
#   D. `slotFreshWorkMin: 0`           -> the fresh-work test is off (first free slot, backed up and reset).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'), [string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$Guard = (Resolve-Path $Guard).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqfw-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:CODAI_WT_ROOT = Join-Path $tmp 'wt'; $env:CODAI_GH_ROOT = Join-Path $tmp 'gh'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_PRUNE = '1'; $env:AGENTQ_NO_FETCH = '1'
# Every holder of this suite must look ALIVE (the fixture is about a slot with NO lease, not a dead owner).
$env:AGENTQ_OWNER_PID = "$PID"
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
Remove-Item Env:AGENTQ_CHAT_ID -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
function SetCfg([int]$fresh) { "{`"taskSlotsPerRepo`":3,`"taskSlotsMachine`":5,`"minFreeCommitGB`":0,`"scratchIdleMin`":900,`"slotFreshWorkMin`":$fresh,`"fairShare`":{`"enabled`":false}}" | Set-Content $cfg }
SetCfg 30
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Lease([string]$session, [string]$purpose) {
  $env:AGENTQ_SESSION = $session
  $script:out = AQ lease -Purpose $purpose -Json -TimeoutMin 1
  $j = @($script:out -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
  if ($j.Count) { try { return ($j[0] | ConvertFrom-Json) } catch { } }
  $null
}
function Journal([string]$event) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $event }) }
# What the reaper leaves behind: the lease record is gone, the tree (with its unsaved work) stays.
function DropLease([string]$slot) { Get-ChildItem -LiteralPath (Join-Path $env:AGENTQ_HOME 'leases\repo') -Filter "$slot.json*" -Force | Remove-Item -Force }
function Wip($path, [string]$what) { $f = Join-Path $path "wip-$what.txt"; [IO.File]::WriteAllText($f, "unsaved $what`n"); $f }
# One edit call through the guard hook, as chat $chat; returns what the hook printed.
function HookEdit([string]$chat, [string]$path) {
  $j = @{ hook_event_name = 'PreToolUse'; tool_name = 'replace_string_in_file'; session_id = $chat; tool_input = @{ filePath = $path; oldString = 'x'; newString = 'y' } } | ConvertTo-Json -Compress -Depth 5
  @($j | & pwsh -NoProfile -File $Guard 2>$null | ForEach-Object { "$_" }) -join "`n"
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
Push-Location $repo
try {
  # ---- 0. chat A works in task-1, then loses its lease while its unsaved file is seconds old
  $la = Lease 'owner-A' 'work A'
  Check '0 first lease is task-1' ($la -and $la.slot -eq 'task-1' -and (Test-Path $la.path)) $out
  $wipA = Wip $la.path 'A'
  DropLease 'task-1'

  # ---- A. another slot is free: the fresh slot is left alone
  $lb = Lease 'owner-B' 'work B'
  Check 'A1 the caller gets task-2, not the slot with fresh work' ($lb -and $lb.slot -eq 'task-2') $out
  Check 'A2 the unsaved file in task-1 is untouched' ((Test-Path -LiteralPath $wipA) -and ((Get-Content -LiteralPath $wipA -Raw) -match 'unsaved A')) ''
  $d = Journal 'slot-defer-fresh-work'
  Check 'A3 the deferral is journalled once, naming task-1' ($d.Count -eq 1 -and "$($d[0].resource)" -eq 'slot:repo:task-1') ($d | ConvertTo-Json -Compress)
  Check 'A4 no backup was needed (nothing was reset)' ((Journal 'backup').Count -eq 0) ((Journal 'backup') | ConvertTo-Json -Compress)
  $qa = @(Journal 'slot-quarantine' | Where-Object { "$($_.resource)" -eq 'slot:repo:task-1' })
  Check 'A5 task-1 is quarantined for its last holder (owner-A)' ($qa.Count -eq 1 -and "$($qa[0].holderSession)" -eq 'owner-A') ($qa | ConvertTo-Json -Compress)

  # ---- B. the same unsaved work, but OLD: it stays quarantined for its holder - nothing is reset
  [IO.File]::SetLastWriteTimeUtc($wipA, [DateTime]::UtcNow.AddMinutes(-90))
  $lc = Lease 'owner-C' 'work C'
  Check 'B1 old work in a quarantined slot is still not handed out: the caller gets task-3' ($lc -and $lc.slot -eq 'task-3') $out
  Check 'B2 nothing was backed up or reset' ((Journal 'backup').Count -eq 0 -and (Test-Path -LiteralPath $wipA)) ((Journal 'backup') | ConvertTo-Json -Compress)
  Check 'B3 no second deferral was journalled' ((Journal 'slot-defer-fresh-work').Count -eq 1) ''

  # ---- C. no other slot is free: the quarantined slot is STILL not handed out; its holder takes it back
  $env:AGENTQ_SESSION = 'owner-D'
  $o = AQ lease -Purpose 'work D' -NoWait -Json
  Check 'C1 with no other free slot the caller is refused, naming the quarantine (exit 3)' ($code -eq 3 -and $o -match 'QUARANTINED') "exit=$code :: $o"
  Check 'C2 the writer''s tree was not touched (no backup, the file is there)' ((Journal 'backup').Count -eq 0 -and ((Get-Content -LiteralPath $wipA -Raw) -match 'unsaved A')) ''
  $env:AGENTQ_SESSION = 'owner-A'
  $o = AQ lease -Slot task-1 -Purpose 'back to my work' -Json
  $lA2 = @($o -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1) | ForEach-Object { $_ | ConvertFrom-Json }
  Check 'C3 its holder gets it back AS IT IS (hand-back, the unsaved file intact)' ($lA2 -and $lA2.slot -eq 'task-1' -and $lA2.handBack -eq $true -and ((Get-Content -LiteralPath $wipA -Raw) -match 'unsaved A')) $o

  # ---- D. slotFreshWorkMin = 0 switches the fresh-work test off: the first free slot is backed up and reset
  SetCfg 0
  $null = Wip $lc.path 'C'
  DropLease 'task-3'
  $lf = Lease 'owner-F' 'work F'
  Check 'D1 with the test off the first free slot is taken (task-3)' ($lf -and $lf.slot -eq 'task-3') $out
  Check 'D2 and nothing new was deferred' ((Journal 'slot-defer-fresh-work').Count -eq 1) ''
  Check 'D3 the displaced work was backed up first' ((Journal 'backup').Count -eq 1 -and "$((Journal 'backup')[0].ref)" -match 'refs/backup/wt/repo/task-3/') ((Journal 'backup') | ConvertTo-Json -Compress)

  # ---- E. the guard hook tells a chat that edits in a slot with NO lease (task-2 loses its lease here)
  DropLease 'task-2'
  $h1 = HookEdit 'chat-lost' (Join-Path $lb.path 'a.txt')
  Check 'E1 an edit in a slot without a lease is announced' ($h1 -match 'NO LEASE on repo/task-2') $h1
  $h2 = HookEdit 'chat-lost' (Join-Path $lb.path 'a.txt')
  Check 'E2 the same chat is not told again within 10 minutes' ($h2 -notmatch 'NO LEASE') $h2
  $h3 = HookEdit 'chat-other' (Join-Path $lb.path 'a.txt')
  Check 'E3 another chat editing there is told too' ($h3 -match 'NO LEASE on repo/task-2') $h3
  $h4 = HookEdit 'chat-holder' (Join-Path $lf.path 'a.txt')
  Check 'E4 an edit in a LEASED slot is not flagged' ($h4 -notmatch 'NO LEASE') $h4
} finally {
  Pop-Location
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
