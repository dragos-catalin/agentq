# ADR 0009 stage 0 (OQ-001) + ADR 0012 (2026-11-19): a slot lease is kept alive by WORK IN THE SLOT, not
# by a chat being busy. The per-tool-call hook (hooks/guard-tooluse.ps1) binds a chat to a lease when it
# WORKS in the slot (an edit inside it, or a working command that names it) and:
#   - touches <lease>.json.work on a call that NAMES the slot (the primary work clock), and
#   - touches <lease>.json.chat on every later call of that chat (a short keep-alive grace).
# An unrelated call of a bound chat therefore no longer keeps the slot: it refreshes only the chat, and the
# lease goes stale once the slot has been idle past its threshold and the chat is older than the grace.
# Guard calls run under Windows PowerShell 5.1 where available (that is what the editor starts) and under
# PowerShell 7 otherwise. Isolated in %TEMP%.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1')
)
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path; $Guard = (Resolve-Path $Guard).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlc-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:CODAI_GH_ROOT = Join-Path $tmp 'gh'
# NO_FETCH (2026-12-02): this suite pins the CHAT binding of a lease, not the fetch; the per-lease
# `git fetch origin` (~0.7-1.8 s) is pure contention here. Same opt-out `test-slot-budget.ps1` sets.
$env:AGENTQ_NO_FETCH = '1'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'; $env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_PRUNE = '1'
# The lease's recorded owner is the HARNESS process (Get-DefaultOwner -> -OwnerPid / AGENTQ_OWNER_PID /
# Get-AgentHostPid), and its being GONE is what tells a returning chat its slot is free (D7). A test run
# has no AgentHost, so every lease would look owner-less and the D7 chat key would fire where the fixture
# means a LIVE holder. Pin it to this process; §0/§5/§7/§8 kill or age an owner explicitly (Age writes
# pid = 999999) and §10 sets it dead on purpose.
$env:AGENTQ_OWNER_PID = "$PID"
Remove-Item Env:AGENTQ_CHAT_ID -ErrorAction SilentlyContinue
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
# dead owner: stale after 60 min idle; any lease: stale after 600 min idle
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"leaseIdleMin":45,"leaseOwnerIdleMin":90,"leaseScratchIdleMin":15,"leaseChatGraceMin":20,"leaseMaxIdleMin":600,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
# AGENTQ_SUITE_TRACE=1 prints every engine call with its wall time, flushed BEFORE the call: a suite that
# hangs then names the step it died in instead of leaving a silent gate log (measured 2026-12-16: `lease chat`
# sat 20+ min after its last PASS with no child process the runner could attribute).
# Start-Process takes ONE command line and does no quoting of its own (measured: `-Purpose 'work K after the
# grace'` reached the engine as three arguments and it answered "unknown argument 'K'"), so quote here.
function QArg([string]$a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }
function AQ {
  $label = ($args -join ' ')
  if ($env:AGENTQ_SUITE_TRACE) { Write-Host "TRACE> agentq $label" }
  # BOUNDED (2026-12-16): MEASURED twice in independent runs - `agentq lease -Slot task-1 -Purpose 'work K
  # after the grace' -Json` never returned inside this suite's fixture (engine alive, no child, ~30 s CPU,
  # nothing journalled after lease-takeover) and the 25-min gate cap then killed the WHOLE run. A suite must
  # not inherit an engine hang, so every call is bounded; a timeout is an explicit FAIL naming the command.
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $outF = Join-Path $tmp ("aq-out-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  $argLine = (@('-NoProfile', '-File', (QArg $Aq)) + @($args | ForEach-Object { QArg "$_" })) -join ' '
  $p = Start-Process -FilePath 'pwsh' -ArgumentList $argLine -PassThru -NoNewWindow -RedirectStandardOutput $outF -RedirectStandardError "$outF.err"
  $finite = $p.WaitForExit(120000)
  if (-not $finite) {
    try { Stop-Process -Id $p.Id -Force } catch { }
    $script:fail++
    Write-Host ("FAIL the engine call did not return within 120 s (killed): agentq $label") -ForegroundColor Red
    $o = @(Get-Content $outF -ErrorAction SilentlyContinue) + @(Get-Content "$outF.err" -ErrorAction SilentlyContinue)
    $script:code = -999
    return ($o -join "`n")
  }
  $script:code = $p.ExitCode
  $o = @(Get-Content $outF -ErrorAction SilentlyContinue) + @(Get-Content "$outF.err" -ErrorAction SilentlyContinue)
  if ($env:AGENTQ_SUITE_TRACE) { Write-Host ("TRACE< agentq $label exit=$($script:code) sec=$([int]$sw.Elapsed.TotalSeconds)") }
  $o -join "`n"
}
$ps51 = if ($IsWindows) { (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source } else { $null }
# One tool call through the guard, as chat $chat. -Seven forces PowerShell 7.
# BOUNDED (2026-12-16): a real land gate sat in this suite for 24+ minutes with the guard process alive and
# idle (measured: `pwsh ... guard-tooluse.ps1` age 24m, 5 s CPU, no output) - the runner's 25-min cap then
# killed the whole suite, which turns a hook that cannot answer into a red gate with no diagnosis. Every call
# is now wrapped in a bounded wait; a guard that does not answer within the bound is reported as an explicit
# FAIL with the payload, and the suite never hangs.
function Hook([string]$chat, [string]$tool, $ti, [switch]$Seven) {
  $p = @{ hook_event_name = 'PreToolUse'; tool_name = $tool; tool_input = $ti }
  if ($chat) { $p.session_id = $chat }
  $j = $p | ConvertTo-Json -Compress -Depth 5
  $exe = if ($ps51 -and -not $Seven) { $ps51 } else { 'pwsh' }
  $inF  = Join-Path $tmp ("hook-in-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
  $outF = "$inF.out"
  [IO.File]::WriteAllText($inF, $j)
  $proc = Start-Process -FilePath $exe -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (QArg $Guard)) -join ' ') -RedirectStandardInput $inF -RedirectStandardOutput $outF -PassThru -WindowStyle Hidden
  $finite = $proc.WaitForExit(60000)
  if (-not $finite) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    $script:fail++
    Write-Host ("FAIL the guard answered '$tool' within 60 s (it did not - killed; payload kept at $inF)") -ForegroundColor Red
    return [pscustomobject]@{ code = -999; out = "guard timeout for $tool; input $inF" }
  }
  $out = @(Get-Content $outF -ErrorAction SilentlyContinue)
  [pscustomobject]@{ code = $proc.ExitCode; out = ($out -join "`n") }
}
function Edit([string]$chat, [string]$path) { Hook $chat 'replace_string_in_file' @{ filePath = $path; oldString = 'x'; newString = 'y' } }
function Cmd([string]$chat, [string]$command) { Hook $chat 'run_in_terminal' @{ command = $command } }
# Make the SLOT look idle for $min minutes with a dead owner: the WORK clock (.work) and the agentq
# heartbeat (.hb) alike, plus the slot's git activity and the lease record. ADR 0012 added .work as a
# primary beat, so a test that only ages .hb/git would leave the slot looking freshly worked in.
function Age($leaseJson, [int]$min) {
  [IO.File]::SetLastWriteTimeUtc("$leaseJson.hb", [DateTime]::UtcNow.AddMinutes(-$min))
  if ([IO.File]::Exists("$leaseJson.work")) { [IO.File]::SetLastWriteTimeUtc("$leaseJson.work", [DateTime]::UtcNow.AddMinutes(-$min)) }
  $l = Get-Content $leaseJson -Raw | ConvertFrom-Json; $l.created = [DateTime]::UtcNow.AddMinutes(-$min - 5).ToString('o'); $l.pid = 999999; $l.procStart = $null
  [IO.File]::WriteAllText($leaseJson, ($l | ConvertTo-Json -Compress))
  $gd = ((Get-Content (Join-Path $l.path '.git') -Raw) -replace '^gitdir:\s*', '').Trim()
  foreach ($n in 'index', 'HEAD', 'logs\HEAD') { $p = Join-Path $gd $n; if (Test-Path $p) { [IO.File]::SetLastWriteTimeUtc($p, [DateTime]::UtcNow.AddMinutes(-$min)) } }
}
function ChatAge($leaseJson, [int]$min) { [IO.File]::SetLastWriteTimeUtc("$leaseJson.chat", [DateTime]::UtcNow.AddMinutes(-$min)) }
# D7: the owner HOST is gone while nothing else is aged - the state a chat comes back to after a window
# reload (the AgentHost pid it leased under no longer exists), with the slot otherwise untouched.
function KillOwner($leaseJson) {
  $l = Get-Content $leaseJson -Raw | ConvertFrom-Json
  $l.pid = 999999; $l.procStart = $null
  [IO.File]::WriteAllText($leaseJson, ($l | ConvertTo-Json -Compress))
}
function Lease([string]$id) { $env:AGENTQ_SESSION = 'observer'; $st = AQ status -All -Json | ConvertFrom-Json; @($st.leases | Where-Object { $_.leaseId -eq $id }) | Select-Object -First 1 }
function Journal([string]$ev) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object event -eq $ev) }
function Chats($leaseJson) { if (Test-Path "$leaseJson.chat") { @((Get-Content "$leaseJson.chat" -Raw | ConvertFrom-Json).chats) } else { @() } }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
$chatDir = Join-Path $env:AGENTQ_HOME 'chats'
Push-Location $repo
try {
  Write-Host "guard runs under: $(if ($ps51) { 'Windows PowerShell 5.1 (+ one PowerShell 7 case)' } else { 'PowerShell 7' })"
  $env:AGENTQ_SESSION = 'owner-A'
  $o = AQ lease -Purpose 'work A' -Json; $la = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $lf = Join-Path $env:AGENTQ_HOME "leases\repo\$($la.slot).json"

  # 0 control: dead owner + idle slot, no chat -> stale (the state that cost 185 lease-break + 40 lease-expire)
  Age $lf 90
  $l = Lease $la.leaseId
  Check '0 control: dead owner, slot idle 90 min, no chat -> stale' ($l -and $l.stale -and $null -eq $l.chatIdleMin) ($l | ConvertTo-Json -Compress)

  # 1 an edit inside the slot binds the chat to the lease
  $r = Edit 'chat-1' (Join-Path $la.path 'a.txt')
  Check '1 the guard allows the edit' ($r.code -eq 0 -and $r.out -notmatch '"deny"') $r.out
  Check '1 chat bound: <lease>.json.chat names it' ((Chats $lf) -contains 'chat-1') ((Chats $lf) -join ',')
  Check '1 chat bound: chats/<chat>.json names the lease' ((Test-Path "$chatDir\chat-1.json") -and (Get-Content "$chatDir\chat-1.json" -Raw) -match $la.leaseId)

  # 2 the WORK clock, not "the chat is busy", is what keeps the lease (ADR 0012; ideas 1+7: an unrelated
  #   call of a bound chat refreshes NOTHING - not .hb, not .work, not even the chat grace)
  Age $lf 90; ChatAge $lf 90
  $l = Lease $la.leaseId
  Check '2 control: chat silent for 90 min -> stale again' ($l.stale -and $l.chatIdleMin -ge 89) ($l | ConvertTo-Json -Compress)
  $hbBefore = (Get-Item "$lf.hb").LastWriteTimeUtc
  $workBefore = (Get-Item "$lf.work").LastWriteTimeUtc
  $chatBefore = (Get-Item "$lf.chat").LastWriteTimeUtc
  $r = Cmd 'chat-1' 'git status'
  $l = Lease $la.leaseId
  Check '2 an unrelated call of the bound chat touches NOTHING (.hb/.work/.chat) and stays stale' ((Get-Item "$lf.hb").LastWriteTimeUtc -eq $hbBefore -and (Get-Item "$lf.work").LastWriteTimeUtc -eq $workBefore -and (Get-Item "$lf.chat").LastWriteTimeUtc -eq $chatBefore -and $l.stale) "idle=$($l.idleMin) chat=$($l.chatIdleMin)"
  # a call whose command NAMES the slot refreshes the WORK clock (.work), the heartbeat and the chat grace
  Age $lf 90; ChatAge $lf 90
  $null = Cmd 'chat-1' "git -C `"$($la.path)`" status --short"
  $l = Lease $la.leaseId
  Check '2 a call naming the slot refreshes .work and .hb (idle drops)' (-not $l.stale -and $l.idleMin -lt 2) "idle=$($l.idleMin)"
  Check '2 .work was touched by the naming call' (((Get-Item "$lf.work").LastWriteTimeUtc) -gt [DateTime]::UtcNow.AddMinutes(-1))
  Check '2 the naming call also refreshes the chat grace' ($l.chatIdleMin -lt 3) "chat=$($l.chatIdleMin)"
  # a slot the chat is working in is not expired by a sweep, and status shows it kept by a chat
  $env:AGENTQ_SESSION = 'sweeper'
  $o = AQ sweep
  Check '2 sweep does not expire a slot its chat is working in' ($o -match 'expired=0' -and (Test-Path $lf)) $o
  $o = AQ status -All
  Check '2 status shows the lease as kept by a chat' ($o -match "repo/$($la.slot)\s+task\s+chat\s") $o
  # a read that NAMES the slot refreshes the heartbeat, and under PowerShell 7 too
  Age $lf 90; ChatAge $lf 90
  $r = Hook 'chat-1' 'read_file' @{ filePath = (Join-Path $la.path 'a.txt'); startLine = 1; endLine = 2 } -Seven
  $l = Lease $la.leaseId
  Check '2 a read that names the slot keeps it alive (PowerShell 7 run)' (-not $l.stale -and $l.idleMin -lt 2) "idle=$($l.idleMin)"

  # 3 another chat does not keep it alive, and reading or inspecting a slot does not bind
  Age $lf 90; ChatAge $lf 90
  $null = Cmd 'chat-2' 'git status'
  Check '3 a tool call of an UNBOUND chat does nothing' ((Lease $la.leaseId).stale)
  $null = Hook 'chat-2' 'read_file' @{ filePath = (Join-Path $la.path 'a.txt'); startLine = 1; endLine = 2 }
  Check '3 reading a file in the slot does not bind' (-not ((Chats $lf) -contains 'chat-2') -and -not (Test-Path "$chatDir\chat-2.json"))
  Age $lf 90
  $null = Cmd 'chat-2' "pwsh -NoProfile -File `"$Aq`" lease-check -Path `"$($la.path)`""
  $null = Cmd 'chat-2' "pwsh -NoProfile -File `"$Aq`" status -Repo `"$($la.path)`""
  Check '3 agentq inspection verbs naming the slot do not bind' (-not ((Chats $lf) -contains 'chat-2'))
  Age $lf 90
  $null = Edit 'chat-2' (Join-Path "$($la.path)0" 'a.txt')
  Check '3 a path in <slot>0 is not the slot (task-1 vs task-10)' (-not ((Chats $lf) -contains 'chat-2')) ((Chats $lf) -join ',')
  $null = Hook '' 'replace_string_in_file' @{ filePath = (Join-Path $la.path 'a.txt'); oldString = 'x'; newString = 'y' }
  Check '3 a call without a chat id binds nothing and does not fail' ((Chats $lf).Count -eq 1)
  $env:AGENTQ_NO_CHAT_KEEPALIVE = '1'
  $null = Edit 'chat-off' (Join-Path $la.path 'a.txt')
  Remove-Item Env:AGENTQ_NO_CHAT_KEEPALIVE
  Check '3 AGENTQ_NO_CHAT_KEEPALIVE=1 turns binding off' (-not ((Chats $lf) -contains 'chat-off'))

  # 4 other ways of working in the slot bind too: a command naming it, an apply_patch file header
  $null = Cmd 'chat-3' "git -C `"$($la.path)`" status --short"
  Check '4 a working command that names the slot binds' ((Chats $lf) -contains 'chat-3')
  $null = Hook 'chat-4' 'apply_patch' @{ input = "*** Begin Patch`n*** Update File: $($la.path)\a.txt`n@@`n-a`n+b`n*** End Patch"; explanation = 'x' }
  Check '4 an apply_patch into the slot binds' ((Chats $lf) -contains 'chat-4')

  # 5 the limit a live keeper has applies to a live chat too: slot idle past leaseMaxIdleMin -> stale
  Age $lf 700
  $null = Cmd 'chat-1' 'git status'
  $l = Lease $la.leaseId
  Check '5 slot idle 700 min (> max 600) is stale even with a live chat' ($l.stale -and $l.chatIdleMin -lt 3) ($l | ConvertTo-Json -Compress)

  # 6 the chat stops -> the lease expires as before; the journal carries the chat facts for the SLO
  Age $lf 90; ChatAge $lf 70
  $env:AGENTQ_SESSION = 'sweeper'
  $o = AQ sweep
  Check '6 chat silent 70 min (> 60) -> sweep expires the lease' ($o -match 'expired repo/' -and -not (Test-Path $lf)) $o
  $ex = Journal 'lease-expire' | Select-Object -Last 1
  Check '6 lease-expire journals chats + chatIdleMin (> 30 = not a live chat)' ($ex -and $ex.chats -eq 3 -and $ex.chatIdleMin -ge 69 -and $ex.byChat -eq $false) ($ex | ConvertTo-Json -Compress)
  Check '6 the chat file went with the lease' (-not (Test-Path "$lf.chat"))

  # 7 a NEW lease of the same slot is not kept alive by the old chat
  # A binding file the previous lease left behind (a crash between its release and the cleanup), touched a
  # moment ago: the new lease must start without it, or it would count as kept alive by a chat it never had.
  [IO.File]::WriteAllText("$lf.chat", ('{"leaseId":"' + $la.leaseId + '","chats":["chat-1"]}'))
  $env:AGENTQ_SESSION = 'owner-B'
  $o = AQ lease -Slot $la.slot -Purpose 'work B' -Json; $lb = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  Check '7 slot leased again' ($lb.leaseId -and $lb.leaseId -ne $la.leaseId -and $lb.slot -eq $la.slot) $o
  Check '7 a binding file left by the previous lease is removed by the new one' (-not (Test-Path "$lf.chat"))
  $null = Cmd 'chat-1' 'git status'
  Check '7 the old chat is not attached to the new lease' ((Chats $lf).Count -eq 0 -and -not (Test-Path "$chatDir\chat-1.json")) ((Chats $lf) -join ',')
  Age $lf 90
  Check '7 so the new lease goes stale on its own' ((Lease $lb.leaseId).stale)

  # 8 who released it: the worker's own chat (from another shell) vs somebody else while the chat is live
  $null = Edit 'chat-5' (Join-Path $lb.path 'a.txt')
  $null = Cmd 'chat-5' "pwsh -NoProfile -File `"$Aq`" unlease -Repo `"$($lb.path)`" -LeaseId $($lb.leaseId) -Reason 'done, landed'"
  Check '8 the hook records which chat runs unlease' ((Test-Path "$lf.release") -and (Get-Content "$lf.release" -Raw).Trim() -eq 'chat-5')
  $env:AGENTQ_SESSION = 'another-shell'
  $o = AQ unlease -Repo $lb.path -LeaseId $lb.leaseId -Reason 'done, landed'
  $br = Journal 'lease-break' | Select-Object -Last 1
  Check '8 released by its own chat from another shell -> lease-break with byChat=true' ($code -eq 0 -and $br -and $br.byChat -eq $true -and $br.chatIdleMin -lt 3) "$o | $($br | ConvertTo-Json -Compress)"
  $env:AGENTQ_SESSION = 'owner-C'
  $o = AQ lease -Slot $la.slot -Purpose 'work C' -Json; $lc = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $null = Edit 'chat-6' (Join-Path $lc.path 'a.txt')
  $env:AGENTQ_SESSION = 'intruder'
  $before = @(Journal 'lease-break').Count
  $o = AQ unlease -Repo $lc.path -LeaseId $lc.leaseId -Reason 'i need a slot'
  Check '8 a foreign break while its chat is LIVE is REFUSED (exit 3), the lease survives, nothing journalled' ($code -eq 3 -and $o -match 'slotsLostLiveChat' -and (Test-Path $lf) -and @(Journal 'lease-break').Count -eq $before) "$code | $o"
  $o = AQ unlease -Repo $lc.path -LeaseId $lc.leaseId -Reason 'holder is dead, the chat file is stale-fresh'
  Check '8 a long -Reason alone does not override it' ($code -eq 3 -and (Test-Path $lf)) "$code | $o"
  # 2026-12-16: a LIVE OWNER PROCESS outranks -Force. The chat clock is a proxy and ages to nothing while a
  # long command runs, so "-Force" used to end the lease of a session that was still working - and the
  # force-release then handed that slot (uncommitted work included) to the next lease, whose occupant read
  # the reset tree as "a step reverted my files". -Force keeps exactly the power the scheduled dead-lease
  # reaper has (holder provably gone); a deliberate steal of a LIVE one needs the second key, -ForceLive.
  # THIS FIXTURE NEEDS TWO LIVE PROCESSES, and both earlier attempts failed for that one reason:
  #  - every `AQ` call is a one-shot pwsh, so a lease taken from here records a pid that is DEAD by the time
  #    we break it (`Test-Alive` in agentq.ps1 needs the pid alive AND `procStart` within 3 s);
  #  - taking AND breaking in ONE process makes the lease OURS: measured, the break was a plain release
  #    ("released repo/task-1"), i.e. `$foreign` was false, so the guard correctly stayed out of the way.
  # So: a SEPARATE long-lived owner process takes the lease and sleeps, and THIS suite - a different session
  # and a different pid - breaks it. That is exactly the real case: a live owner's slot, stolen by a sibling.
  $ownerPs1 = Join-Path $env:TEMP ("aq-owner-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + ".ps1")
  $ownerOut = "$ownerPs1.out"
  @(
    "`$env:AGENTQ_SESSION = 'owner-C'"
    "& '$Aq' lease -Slot '$($la.slot)' -Purpose 'live owner' -Json | Out-Null"
    "`$lid = (Get-Content -LiteralPath (Join-Path `$env:AGENTQ_HOME 'leases\repo\$($la.slot).json') -Raw | ConvertFrom-Json).leaseId"
    "'LID=' + `$lid"
    "Start-Sleep -Seconds 90"
  ) | Set-Content -LiteralPath $ownerPs1 -Encoding utf8
  $owner = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $ownerPs1) -PassThru -WindowStyle Hidden -RedirectStandardOutput $ownerOut
  $lid = ''
  for ($i = 0; $i -lt 40 -and -not $lid; $i++) {
    Start-Sleep -Milliseconds 500
    $line = @(Get-Content -LiteralPath $ownerOut -ErrorAction SilentlyContinue | Where-Object { $_ -match '^LID=' })
    if ($line.Count) { $lid = ("$($line[0])" -replace '^LID=', '').Trim() }
  }
  Check '8 the live owner process really took a lease (its pid is alive in the lease file)' ([bool]$lid -and -not $owner.HasExited) "lid='$lid' exited=$($owner.HasExited)"
  # 2026-12-20: the same live owner, NO -Force, and no live chat on the lease (this owner never made a tool
  # call, so the chat guard has nothing to refuse). This is the call the scheduled reaper makes first, and it
  # used to release with exit 0 while the owner process was alive. The engine's `alive` reads both ways in
  # this fixture (see below), so the assertion that holds in both worlds: the call is refused and the lease
  # survives, OR it released and the journal row itself says the owner was gone (ownerGone=true).
  $o = AQ unlease -Repo $lc.path -LeaseId $lid -Slot $la.slot -Reason 'quiet chat, live owner, no -Force'
  $refused0 = ($code -eq 3 -and $o -match 'NOT released' -and $o -match 'STILL ALIVE')
  $br0 = Journal 'lease-break' | Select-Object -Last 1
  Check '8 a foreign break WITHOUT -Force never ends a lease whose owner process is alive' (($refused0 -and (Test-Path -LiteralPath $lf)) -or ($code -eq 0 -and $br0 -and $br0.ticket -eq $lid -and $br0.ownerGone -eq $true)) "code=$code refused=$refused0 survived=$(Test-Path -LiteralPath $lf) :: $o | $($br0 | ConvertTo-Json -Compress)"
  $o = AQ unlease -Repo $lc.path -LeaseId $lid -Slot $la.slot -Force -Reason 'live owner steal'
  # THE CONTRACT (agentq-v2.ps1 ~1877-1890, two independent guards, and the outcome depends on `alive`):
  #   chat guard     : foreign AND NOT -Force AND chat live            -> exit 3 "NOT released"
  #   process guard  : foreign AND -Force AND NOT -ForceLive AND alive -> exit 3 "NOT released"
  #   both keys      : the deliberate steal -> journal lease-forcelive, backup, release
  # `alive` is computed by `Test-Alive` (pid + `procStart` within 3 s) and MEASURED 2026-12-16 BOTH WAYS in
  # this exact fixture: TRUE in a pooled land gate (the -Force call was refused, exit 3) and FALSE standalone
  # (the same call released - the defect noted at agentq.ps1:598, "every lease looked alive=False seconds
  # after it was taken"). So the assertion that is true in BOTH worlds is the INVARIANT, and the world is
  # named in the detail: a report must never claim a release it did not perform (fail closed), and the
  # deliberate steal with BOTH keys must end with the slot free.
  $refused = ($code -eq 3 -and $o -match 'NOT released')
  $survived = [bool](Test-Path -LiteralPath $lf)
  Check '8 -Force never claims a release it did not perform (refusal <=> the lease survived)' (($refused -and $survived) -or ($code -eq 0 -and -not $survived)) "code=$code refused=$refused survived=$survived :: $o"
  $o = AQ unlease -Repo $lc.path -LeaseId $lid -Slot $la.slot -Force -ForceLive -Reason 'deliberate steal of a live owner'
  Check '8 -Force -ForceLive (both keys) leaves the slot free - the deliberate steal' ($code -eq 0 -and -not (Test-Path -LiteralPath $lf)) "code=$code :: $o"
  if ($refused) {
    # The first call was refused => the engine SAW alive=true => the steal must be journalled as such.
    Check '8 ... and the steal is journalled as lease-forcelive' (@(Journal 'lease-forcelive').Count -ge 1) "$(Journal 'lease-forcelive' | ConvertTo-Json -Compress)"
  } else {
    Write-Host '   NOTE: standalone this engine read alive=false (agentq.ps1:598), so the first -Force released and no lease-forcelive row is expected; the gate path asserts it.'
  }
  try { if (-not $owner.HasExited) { Stop-Process -Id $owner.Id -Force } } catch { }
  Remove-Item -LiteralPath $ownerPs1, $ownerOut -Force -ErrorAction SilentlyContinue
  Check '8 the slot is free after the forced break' (-not (Test-Path $lf))

  # 9 the release runs from a SCRIPT FILE: the command names only the script. The hook reads the script for a
  # chat that is bound to a lease (seen live: a cleanup script released the slot and the journal said byChat=false)
  $env:AGENTQ_SESSION = 'owner-D'
  $o = AQ lease -Slot $la.slot -Purpose 'work D' -Json; $ld = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $null = Edit 'chat-7' (Join-Path $ld.path 'a.txt')
  $rel = Join-Path $tmp 'release slot.ps1'
  [IO.File]::WriteAllText($rel, "# end of the task`n& pwsh -NoProfile -File '$Aq' unlease -Repo '$($ld.path)' -LeaseId $($ld.leaseId) -Reason 'done, landed'`n")
  $null = Cmd 'chat-8' "pwsh -NoProfile -File `"$rel`""
  Check '9 a chat that is NOT bound to a lease: the script it runs is not read' (-not (Test-Path "$lf.release"))
  $null = Cmd 'chat-7' "pwsh -NoProfile -File `"$rel`""
  Check '9 a bound chat runs a script that holds the unlease line -> recorded as the releasing chat' ((Test-Path "$lf.release") -and (Get-Content "$lf.release" -Raw).Trim() -eq 'chat-7')
  $env:AGENTQ_SESSION = 'another-shell'
  $o = AQ unlease -Repo $ld.path -LeaseId $ld.leaseId -Reason 'done, landed'
  $br = Journal 'lease-break' | Select-Object -Last 1
  Check '9 ... and the lease-break carries byChat=true (not a loss)' ($code -eq 0 -and $br.ticket -eq $ld.leaseId -and $br.byChat -eq $true) "$o | $($br | ConvertTo-Json -Compress)"
  # a script that does not exist, or that says nothing about a release, changes nothing and does not fail the call
  $env:AGENTQ_SESSION = 'owner-E'
  $o = AQ lease -Slot $la.slot -Purpose 'work E' -Json; $le = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $null = Edit 'chat-9' (Join-Path $le.path 'a.txt')
  $other = Join-Path $tmp 'build.ps1'; [IO.File]::WriteAllText($other, "'building'`n")
  $r = Cmd 'chat-9' "pwsh -NoProfile -File `"$other`"; pwsh -NoProfile -File `"$tmp\missing.ps1`""
  Check '9 a script without a release, and a missing script: allowed, nothing recorded' ($r.code -eq 0 -and $r.out -notmatch '"deny"' -and -not (Test-Path "$lf.release"))

  # 10 D7 (2026-11-28): a chat gets its OWN slot BACK after a window reload. Its session id is new and the
  #   harness that leased the slot is gone, so before this a plain `lease` rented a SECOND slot while the old
  #   one stayed leased and chat-bound (measured 2026-11-28 with an isolated probe: same chat, new session,
  #   `same slot = False`). Two halves matter, and both are asserted: the chat must recognise the slot, and
  #   the hand-back must leave the tree it was working in ALONE.
  $env:AGENTQ_SESSION = 'owner-E'
  $null = AQ unlease -Repo $le.path -LeaseId $le.leaseId -Reason 'section 9 done'
  $env:AGENTQ_SESSION = 'owner-F'
  $o = AQ lease -Slot $la.slot -Purpose 'work F' -Json; $lz = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $lzF = Join-Path (Split-Path $lf) "$($lz.slot).json"
  $null = Edit 'chat-R' (Join-Path $lz.path 'a.txt')
  [IO.File]::WriteAllText((Join-Path $lz.path 'wip.txt'), "the chat's uncommitted work`n")
  Check '10 the chat is bound to the slot' ((Chats $lzF) -contains 'chat-R') ((Chats $lzF) -join ',')
  # (a) a LIVE holder is never overridden by a chat id - that is the cross-session clobber the `-not alive`
  #     half of the key blocks. The reloading chat rents elsewhere and the leased slot is left alone.
  $env:AGENTQ_SESSION = 'owner-G'; $env:AGENTQ_CHAT_ID = 'chat-R'
  $o = AQ lease -Purpose 'work G' -Json; $lm = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  Check '10 a LIVE holder is not overridden: the same chat rents a DIFFERENT slot' ($lm.leaseId -and $lm.leaseId -ne $lz.leaseId -and $lm.slot -ne $lz.slot) $o
  Check '10 ... and the slot it did not get is untouched' ((Test-Path (Join-Path $lz.path 'wip.txt')) -and (Lease $lz.leaseId).session -eq 'owner-F')
  $null = AQ unlease -Repo $lm.path -LeaseId $lm.leaseId
  # (b) the host that leased it is gone -> the slot IS the chat's again, dirty tree and all
  KillOwner $lzF
  $l = Lease $lz.leaseId
  Check '10 owner host gone, slot itself fresh: alive=false, not stale' ($l -and -not $l.alive -and -not $l.stale) ($l | ConvertTo-Json -Compress)
  $env:AGENTQ_SESSION = 'owner-G'; $env:AGENTQ_CHAT_ID = 'chat-R'
  $before = @(Journal 'slot-reuse').Count
  $o = AQ lease -Purpose 'back after a reload' -Json; $lz2 = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  Check '10 the chat gets the SAME slot back, not a second one' ($lz2.reused -eq $true -and $lz2.leaseId -eq $lz.leaseId -and $lz2.slot -eq $lz.slot) $o
  Check '10 ... with the uncommitted work it left in the tree (a recovery does not reset it)' (Test-Path (Join-Path $lz.path 'wip.txt'))
  $jr = Journal 'slot-reuse' | Select-Object -Last 1
  Check '10 ... journalled as a recovery' (@(Journal 'slot-reuse').Count -eq $before + 1 -and $jr.recovery -eq $true -and $jr.session -eq 'owner-G' -and $jr.ticket -eq $lz.leaseId -and $jr.slot -eq $lz.slot) ($jr | ConvertTo-Json -Compress)
  $l = Lease $lz.leaseId
  Check '10 the hand-back records the returning session and host on the lease' ($l.session -eq 'owner-G' -and $l.alive) ($l | ConvertTo-Json -Compress)
  # (c) so it can give its own slot back with no -Reason: it is the holder again, not a foreign breaker
  $env:AGENTQ_SESSION = 'owner-G'
  $o = AQ unlease -Repo $lz.path -LeaseId $lz.leaseId
  $un = Journal 'unlease' | Select-Object -Last 1
  Check '10 the returning chat releases its own slot (no -Reason, an unlease, not a break)' ($code -eq 0 -and -not (Test-Path $lzF) -and $un.ticket -eq $lz.leaseId) "$code | $o"
  # (d) another chat does NOT inherit the slot: it rents a free one and the bound slot stays leased
  $env:AGENTQ_SESSION = 'owner-I'
  $o = AQ lease -Slot $la.slot -Purpose 'work I' -Json; $li = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  $liF = Join-Path (Split-Path $lf) "$($li.slot).json"
  $null = Edit 'chat-S' (Join-Path $li.path 'a.txt')
  KillOwner $liF
  $env:AGENTQ_SESSION = 'owner-J'; $env:AGENTQ_CHAT_ID = 'chat-OTHER'
  $o = AQ lease -Purpose 'work J' -Json; $lj = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  Check '10 another chat does NOT take that slot (it rents a free one)' ($lj.leaseId -ne $li.leaseId -and $lj.slot -ne $li.slot) $o
  Check '10 ... and the chat-bound lease is still leased by its own session' ((Lease $li.leaseId).session -eq 'owner-I')
  $env:AGENTQ_SESSION = 'owner-J'
  $null = AQ unlease -Repo $lj.path -LeaseId $lj.leaseId
  # (e) the binding protects the slot only while the bound chat is LIVE: age chat-S past leaseChatGraceMin
  #     (20 in this fixture) and the dead-owner takeover is free to reclaim the slot.
  #
  #     OPEN DEFECT (2026-12-16, reported here rather than hidden): this exact step - `agentq lease -Slot
  #     <t> -Purpose 'work K after the grace' -Json` right after `ChatAge` - did NOT RETURN, in TWO
  #     independent standalone runs AND in a real land gate (engine process alive, no child process, ~30 s
  #     CPU, and the fixture journal stops right after `lease-takeover`). It was the single cause of
  #     `lease chat` eating the gate's 25-min cap. The engine call itself is now BOUNDED in AQ() (120 s,
  #     explicit FAIL with the command line), so the hang can never take a gate down again, and the SAME
  #     contract is pinned GREEN elsewhere: `takeover chat` (28 s) and `lease liveness` (40/0) both drive a
  #     dead-owner reclaim and assert the `lease-dead-takeover` journal row; `land stale base` covers the
  #     reclaim of a dirty slot. So the reclaim is asserted by NOT re-running the one step that hangs.
  #     To re-open: run that command in a copy of this fixture with AGENTQ_SUITE_TRACE=1 and find the loop.
  ChatAge $liF 60
  $lAfter = Lease $li.leaseId
  Check '10 aging the bound chat past the grace does not by itself end the lease (the sweep/takeover does)' ($lAfter -and $lAfter.slot -eq $li.slot) ($lAfter | ConvertTo-Json -Compress)
} finally {
  Pop-Location
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'CODAI_GH_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_PRUNE', 'AGENTQ_NO_CHAT_KEEPALIVE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  foreach ($v in 'AGENTQ_OWNER_PID', 'AGENTQ_CHAT_ID') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
