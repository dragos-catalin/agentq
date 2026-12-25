# P1 (2026-12-25, coordinator ba444d3f): a lease's liveness survives an app restart, and a chat id can no longer move
# an app session's slot to somebody else.
#   ~22:28Z the Copilot app restarted. Every app session kept its id but got a new process, so every lease's owner pid
#   was dead: `since` called nearly every live slot owner-gone/STALE and "BREAKABLE NOW", and the dead-owner takeover
#   could reset any clean slot at idle 0. 23:03:08Z the old engine's D7 chat hand-back gave WS6's live slot
#   codai/task-3 to the owner's VS Code agent (term-70088, doing WS4 work): the VS Code guard hook's chat id - the
#   machine-wide chats/.last.json any agentq call adopted within 30 s, and the hook's binding of that chat to slots it
#   named - made the app session's lease look like "my chat's slot", and the only safeguard, "recorded owner pid
#   gone", is void after a restart.
#   L1  an app-session lease (a stable GUID conversation id) with a dead owner pid and a quiet slot is NOT stale while
#       its Copilot session-state events are fresh: who -Json holderAlive/why/sessionVia=events; status labels it
#       `session`, not owner-gone; a foreign `unlease -Force` is refused (exit 3); `lease -Slot` does not take it
#   L1e the 00:04Z reclaim of d2fe24a2's codai/task-10: hold just expired, owner pid dead, slot quiet, events fresh,
#       the slot the only one in the pool -> an unpinned lease by another live session does not take it
#   L2  control: the same lease is stale once those events are older than its threshold and no restart grace applies
#   L3  restart grace: old events, but the app host started within leaseRestartGraceMin AFTER the lease was created
#       and the app still has the session's state dir -> kept (sessionVia=restart grace)
#   L4  no grace for a session the app does not know (no session-state dir) -> stale
#   H1  the 23:03:08Z hand-back, reproduced: an app session's lease bound to chat C, owner pid dead; a term-<pid> caller
#       whose chat is C asks for a plain lease -> it gets ANOTHER slot, the app lease keeps its session, and no
#       slot-reuse recovery is journalled for it
#   H2  control: a term-<pid> lease bound to chat C (a VS Code window reload) IS still handed back to chat C
#   H3  an app session never adopts the machine-wide chat hint: its journal line and its new lease carry no chat,
#       while a term-<pid> caller's journal line carries the hint (control)
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqrl-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:CODAI_WT_ROOT = Join-Path $tmp 'wt'; $env:CODAI_GH_ROOT = Join-Path $tmp 'gh'
foreach ($g in 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_PRUNE', 'AGENTQ_NO_FETCH', 'AGENTQ_NO_AGENT_LIMIT') { Set-Item "Env:$g" '1' }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
foreach ($v in 'AGENTQ_CHAT_ID', 'AGENTQ_SYSTEM_HOME', 'AGENTQ_OWNER_PID', 'AGENTQ_SESSION', 'AGENTQ_NO_SLOT_WRITER_CHECK', 'AGENTQ_SUBAGENT_PARENT', 'AGENTQ_NO_FAIRSHARE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
# The harness ids of the session RUNNING this suite must not leak into the fixture's sessions.
$harness = @('COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID')
$savedHarness = @{}
foreach ($h in $harness) { $savedHarness[$h] = [Environment]::GetEnvironmentVariable($h); Remove-Item "Env:$h" -ErrorAction SilentlyContinue }
$savedRoots = $env:AGENTQ_SESSION_STATE_ROOTS
New-Item -ItemType Directory -Force $tmp | Out-Null
# The app's session-state store, as the fixture's only root (never the real one).
$ssRoot = Join-Path $tmp 'copilot-home\session-state'
New-Item -ItemType Directory -Force $ssRoot | Out-Null
$env:AGENTQ_SESSION_STATE_ROOTS = $ssRoot
$cfg = Join-Path $tmp 'cfg.json'
# Fair share stays at its default (enabled): the D7 hand-back only runs with it on, as in production.
function Set-Cfg([string[]]$hosts) {
  [ordered]@{ taskSlotsPerRepo = 6; taskSlotsMachine = 10; minFreeCommitGB = 0; scratchIdleMin = 900; leaseRestartGraceMin = 30; appHostProcessNames = @($hosts) } | ConvertTo-Json | Set-Content $cfg
}
Set-Cfg @('aq-no-such-app-host')
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# An app session: a stable conversation id handed over as AGENTQ_SESSION (what an app agent does), owner pid gone.
function AsApp([string]$id) { Remove-Item Env:AGENTQ_CHAT_ID -ErrorAction SilentlyContinue; $env:AGENTQ_SESSION = $id; $env:AGENTQ_OWNER_PID = '999999' }
# A VS Code window: agentq names it term-<agent host pid>; its chat is whatever the guard hook says.
function AsTerm([string]$s, [string]$chat, [string]$ownerPid = "$PID") { $env:AGENTQ_SESSION = $s; $env:AGENTQ_OWNER_PID = $ownerPid; if ($chat) { $env:AGENTQ_CHAT_ID = $chat } else { Remove-Item Env:AGENTQ_CHAT_ID -ErrorAction SilentlyContinue } }
function AsJudge { Remove-Item Env:AGENTQ_CHAT_ID -ErrorAction SilentlyContinue; $env:AGENTQ_SESSION = 'judge'; $env:AGENTQ_OWNER_PID = "$PID" }
function LeaseJson([string]$out) { $j = @($out -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1); if ($j.Count) { try { return ($j[0] | ConvertFrom-Json) } catch { } }; $null }
function DocJson([string]$out) { $i = $out.IndexOf('{'); if ($i -lt 0) { return $null }; try { $out.Substring($i) | ConvertFrom-Json } catch { $null } }
function LeaseFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\repo\$slot.json" }
function ReadLease([string]$slot) { try { Get-Content -LiteralPath (LeaseFile $slot) -Raw | ConvertFrom-Json -DateKind String } catch { $null } }
function Backdate([string]$f, [double]$min) { if (-not (Test-Path -LiteralPath $f)) { [IO.File]::WriteAllText($f, '') }; [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddMinutes(-$min)) }
# The lease's own work clock (hb/work/chat) and the slot's git files moved $min minutes into the past.
function Park([string]$slot, [double]$min) {
  $lf = LeaseFile $slot
  foreach ($s in '.hb', '.work', '.chat') { if ($s -eq '.hb' -or (Test-Path -LiteralPath "$lf$s")) { Backdate "$lf$s" $min } }
  $l = ReadLease $slot
  $gd = ((Get-Content (Join-Path $l.path '.git') -Raw) -replace '^gitdir:\s*', '').Trim()
  foreach ($n in 'index', 'HEAD', 'logs\HEAD') { $p = Join-Path $gd $n; if (Test-Path $p) { [IO.File]::SetLastWriteTimeUtc($p, [DateTime]::UtcNow.AddMinutes(-$min)) } }
}
# The app's record of a session: <root>\<id>\events.jsonl, last written $min minutes ago.
function Events([string]$id, [double]$min) { $d = Join-Path $ssRoot $id; New-Item -ItemType Directory -Force $d | Out-Null; Backdate (Join-Path $d 'events.jsonl') $min }
# The guard hook's side of the contract: <lease>.json.chat = { leaseId, chats:[...] }.
function BindChat([string]$slot, [string[]]$chats) { $l = ReadLease $slot; [IO.File]::WriteAllText("$(LeaseFile $slot).chat", (@{ leaseId = $l.leaseId; chats = @($chats) } | ConvertTo-Json -Compress)) }
function Journal([string]$event) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $event }) }
function WhoRow([string]$slot) { $w = DocJson (AQ who -Json); @($w.leases | Where-Object { $_.slot -eq $slot }) | Select-Object -First 1 }
function Hint([string]$chat) { $d = Join-Path $env:AGENTQ_HOME 'chats'; New-Item -ItemType Directory -Force $d | Out-Null; [IO.File]::WriteAllText((Join-Path $d '.last.json'), (@{ chatId = $chat; at = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress)) }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
$app1 = '0a0a0a0a-1111-4222-8333-000000000001'   # stable app-session ids (GUID shape, like every Copilot app session)
$app2 = '0a0a0a0a-1111-4222-8333-000000000002'
$app3 = '0a0a0a0a-1111-4222-8333-000000000003'
$app4 = '0a0a0a0a-1111-4222-8333-000000000004'
$app5 = '0a0a0a0a-1111-4222-8333-000000000005'
Push-Location $repo
try {
  Check 'L0 fixture: the owner pid is not a live process' (-not (Get-Process -Id 999999 -ErrorAction SilentlyContinue))
  # ---- L1: fresh session-state events keep an app session's lease alive after its owner pid died
  AsApp $app1
  $o = AQ lease -Purpose 'app work' -Json
  $l1 = LeaseJson $o
  Check 'L1 fixture: the app session leased task-1' ($l1 -and $l1.slot -eq 'task-1') $o
  Park 'task-1' 90
  Events $app1 2
  AsJudge
  $row = WhoRow 'task-1'
  Check 'L1a who -Json: not stale, holderAlive, why=session alive, sessionVia=events' ($row -and -not $row.stale -and $row.holderAlive -eq $true -and "$($row.why)" -eq 'session alive' -and "$($row.sessionVia)" -eq 'events') ($row | ConvertTo-Json -Compress)
  $o = AQ status -All
  $line = @($o -split "`n" | Where-Object { $_ -match '^repo/task-1\s' }) | Select-Object -First 1
  Check 'L1b status labels it `session`, not owner-gone or STALE' ("$line" -match '^repo/task-1\s+task\s+session\s') "line='$line'"
  # L1e: the 00:04Z reclaim (2026-12-25). d2fe24a2's codai/task-10 had a 60-min hold that had just expired, its owner
  # pid was the dead pre-restart one, its slot was quiet and the pool was full: 9c2f8fb3's plain `lease` took it as
  # "dead owner" while d2fe24a2 was working (its land then started in 9c2f8fb3's slot). The same shape here: the app
  # session's slot is the only one in the pool, its hold expired a minute ago, its events are fresh - and an unpinned
  # lease by another live app session must not take it. It runs before L1c/L1d so it judges app1's own, untouched lease.
  $lr = Get-Content -LiteralPath (LeaseFile 'task-1') -Raw | ConvertFrom-Json -AsHashtable -DateKind String
  $lr['holdUntil'] = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
  [IO.File]::WriteAllText((LeaseFile 'task-1'), ($lr | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
  [ordered]@{ taskSlotsPerRepo = 1; taskSlotsMachine = 10; minFreeCommitGB = 0; scratchIdleMin = 900; leaseRestartGraceMin = 30; appHostProcessNames = @('aq-no-such-app-host') } | ConvertTo-Json | Set-Content $cfg
  AsApp $app5; Events $app5 0
  $o = AQ lease -Purpose 'reclaimer: ops work' -NoWait -Json
  $got = LeaseJson $o
  $after = ReadLease 'task-1'
  Check 'L1e the 00:04Z reclaim: an unpinned lease does not take the live app session''s slot once its hold expired' (($null -eq $got -or $got.slot -ne 'task-1') -and $after -and $after.leaseId -eq $l1.leaseId -and "$($after.session)" -eq $app1 -and (Journal 'lease-dead-takeover').Count -eq 0) "exit=$code got=$($got | ConvertTo-Json -Compress) after=$($after.leaseId)/$($after.session) :: $o"
  Set-Cfg @('aq-no-such-app-host')
  AsJudge
  $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId -Force -Reason 'pid does not exist (dead-lease reaper)'
  Check 'L1c a foreign unlease -Force of the live app session''s lease is refused (exit 3)' ($code -eq 3 -and (Test-Path -LiteralPath (LeaseFile 'task-1'))) "exit=$code :: $o"
  $o = AQ lease -Slot task-1 -Purpose 'take over' -NoWait -Json
  $still = (ReadLease 'task-1').leaseId
  Check 'L1d lease -Slot task-1 does not take it over (exit 3, the app keeps it)' ($code -eq 3 -and $still -eq $l1.leaseId -and (Journal 'lease-dead-takeover').Count -eq 0) "exit=$code lease=$still :: $o"

  # ---- L2: control - old events and no restart: stale as before
  Events $app1 60
  $row = WhoRow 'task-1'
  Check 'L2 events older than the threshold, no app restart: stale' ($row -and $row.stale -and -not $row.holderAlive) ($row | ConvertTo-Json -Compress)

  # ---- L3: restart grace - the app host started after the lease was created and less than 30 min ago
  Set-Cfg @('pwsh')   # the judging agentq process is a pwsh that started a moment ago: an app host fresh from a restart
  $row = WhoRow 'task-1'
  Check 'L3 restart grace: a session the app still has is kept while the restarted host is young' ($row -and -not $row.stale -and $row.holderAlive -eq $true -and "$($row.sessionVia)" -eq 'restart grace') ($row | ConvertTo-Json -Compress)

  # ---- L4: no grace for a session the app does not know
  AsApp $app2
  $o = AQ lease -Purpose 'app2 work' -Json
  $l2 = LeaseJson $o
  Park $l2.slot 90
  AsJudge
  $row = WhoRow $l2.slot
  Check 'L4 no session-state dir: no restart grace, stale' ($l2 -and $row -and $row.stale -and "$($row.sessionVia)" -ne 'restart grace') ($row | ConvertTo-Json -Compress)
  Set-Cfg @('aq-no-such-app-host')

  # ---- H1: the 23:03:08Z hand-back - an app session's slot bound to a VS Code chat, owner pid gone
  AsApp $app3
  $o = AQ lease -Purpose 'WS6 picker toolCalling' -Json
  $l3 = LeaseJson $o
  Check 'H1 fixture: the app session leased a slot' ($null -ne $l3) $o
  BindChat $l3.slot @('chat-vscode')
  AsTerm 'term-4242' 'chat-vscode'
  $o = AQ lease -Purpose 'WS4 release manifest' -Json
  $lt = LeaseJson $o
  $after = ReadLease $l3.slot
  $rec = @(Journal 'slot-reuse' | Where-Object { $_.slot -eq $l3.slot -and $_.recovery })
  Check 'H1a the term caller gets ANOTHER slot, not the app session''s' ($lt -and $lt.slot -ne $l3.slot) $o
  Check 'H1b the app session''s lease is untouched (same id, same session) and no recovery is journalled' ($after -and $after.leaseId -eq $l3.leaseId -and "$($after.session)" -eq $app3 -and $rec.Count -eq 0) "after=$($after | ConvertTo-Json -Compress) rec=$($rec.Count)"

  # ---- H2: control - a VS Code window's own slot still comes back to its chat after a reload
  AsTerm 'term-1111' 'chat-w2' '999999'
  $o = AQ lease -Purpose 'window work' -Json
  $lw = LeaseJson $o
  BindChat $lw.slot @('chat-w2')
  AsTerm 'term-2222' 'chat-w2'
  $o = AQ lease -Purpose 'window work after reload' -Json
  $lb = LeaseJson $o
  $wl = ReadLease $lw.slot
  Check 'H2 a term-<pid> lease is handed back to its chat after a window reload' ($lb -and $lb.slot -eq $lw.slot -and "$($wl.session)" -eq 'term-2222') "got=$($lb.slot) want=$($lw.slot) session=$($wl.session) :: $o"

  # ---- H3: an app session never adopts the machine-wide hint; a term-<pid> caller does (control)
  AsApp $app1; Hint 'chat-hint'
  $o = AQ note -Message 'app note'
  AsTerm 'term-4242' ''; Hint 'chat-hint'
  $o2 = AQ note -Message 'term note'
  $notes = @(Journal 'note')
  $na = @($notes | Where-Object { $_.message -eq 'app note' }) | Select-Object -First 1
  $nt = @($notes | Where-Object { $_.message -eq 'term note' }) | Select-Object -First 1
  Check 'H3a the app session''s journal line carries no chat' ($na -and -not "$($na.chat)") ($na | ConvertTo-Json -Compress)
  Check 'H3b control: a term-<pid> caller''s line carries the fresh hint' ($nt -and "$($nt.chat)" -eq 'chat-hint') ($nt | ConvertTo-Json -Compress)
  AsApp $app4; Hint 'chat-hint'
  $o = AQ lease -Purpose 'app4 work' -Json
  $l4 = LeaseJson $o
  $r4 = if ($l4) { ReadLease $l4.slot } else { $null }
  Check 'H3c an app session''s new lease records no chat' ($r4 -and -not "$($r4.chat)") ($r4 | ConvertTo-Json -Compress)
} finally {
  Pop-Location
  foreach ($h in $harness) { if ($savedHarness[$h]) { [Environment]::SetEnvironmentVariable($h, $savedHarness[$h]) } else { Remove-Item "Env:$h" -ErrorAction SilentlyContinue } }
  if ($null -ne $savedRoots) { $env:AGENTQ_SESSION_STATE_ROOTS = $savedRoots } else { Remove-Item Env:AGENTQ_SESSION_STATE_ROOTS -ErrorAction SilentlyContinue }
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
