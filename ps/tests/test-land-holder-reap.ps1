# B4 extension + B4c (2026-12-24): the land HOLDER reapers broke LIVE holders, then chained. Measured from the
# journal (coordinator + ffad2294):
#   08:38:47Z 47d7fe6e reaped as STALLED - "held 35.2 min with no step event" - while its in-lock gate waited
#             in verify:codai and its own land-gate-progress said `until` 09:09:20Z;
#   08:40:53Z cb8b0c4d reaped as STALLED 2 min after it was GRANTED ("held 37.2 min" = its queue wait);
#   08:43:18Z / 08:48:48Z two holders reaped as FUTILE minutes after their grant, for failures OTHER holders
#             (and an environment push failure) had produced while they still waited in the queue;
#   and reaped-but-alive holders kept going: one bisected and pushed, two polled for the land slot ticketless.
# Root causes pinned here, each against the REAL ticket shape (`repo` is the clone PATH, which the old fixture of
# test-land-reap planted as a bare name and so hid the first one):
#   R1 the stall reaper filtered the journal by the ticket's `repo` (a path) - it read no step event and no gate
#      declaration for ANY real ticket, so only the CPU sample decided;
#   R2 "held" was measured from the ticket's creation (queue time), not from the grant;
#   R3 FUTILE counted every failure on the resource since creation, any holder's, environment failures included;
#   R4 nothing made a reaped holder stop (or stop beating its land lease).
# Isolated in %TEMP%. Planted holders are owned by idle sleeper processes (alive, ~0 CPU - a parked holder's
# exact signature), so the only thing between them and the reaper is the protection under test.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [string]$FakeGate = (Join-Path $PSScriptRoot 'fake-gate.ps1')
)
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlhr-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'; $env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_RUN_BUILD = $FakeGate
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
foreach ($v in 'FAKE_GATE_HOLD', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS', 'AGENTQ_GATE_FOR', 'AGENTQ_GATE_CLASS', 'AGENTQ_HELD', 'COPILOT_AGENT_SESSION_ID', 'COPILOT_SESSION_ID', 'AGENTQ_CHAT_ID', 'AGENTQ_OWNER_PID', 'AGENTQ_NO_LAND_WEDGE_REAP') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
$procs = [System.Collections.Generic.List[object]]::new()
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function JFile { Join-Path $env:AGENTQ_HOME 'journal.jsonl' }
function JAll([string]$event) { if (-not (Test-Path (JFile))) { return @() }; @(Get-Content (JFile) | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and (-not $event -or $_.event -eq $event) }) }
function JW([hashtable]$e, [double]$minAgo = 0) {
  $o = [ordered]@{ ts = [DateTime]::UtcNow.AddMinutes(-$minAgo).ToString('o') }
  foreach ($k in $e.Keys) { $o[$k] = $e[$k] }
  New-Item -ItemType Directory -Force $env:AGENTQ_HOME | Out-Null
  Add-Content -LiteralPath (JFile) -Value ($o | ConvertTo-Json -Compress -Depth 4)
}
# Every case starts from an EMPTY journal: a `land` row left by an earlier case is a resource-level progress
# event and would shield the next holder for reasons that are not the one under test.
function Reset-Journal { Remove-Item -LiteralPath (JFile) -Force -ErrorAction SilentlyContinue }
function Reaped([string]$id) { @(JAll | Where-Object { $_.event -in 'holder-reap', 'land-autoreap' -and "$($_.ticket)" -eq $id }) }
function DevHas([string]$f) { [bool]("$(git --git-dir=$bare ls-tree --name-only dev $f 2>$null)".Trim()) }
function DevTip { "$(git --git-dir=$bare rev-parse dev)".Trim() }
function SetCfg([double]$stallMin = 30, [string]$extra = '') { "{`"taskSlotsPerRepo`":2,`"taskSlotsMachine`":3,`"minFreeCommitGB`":0,`"landBatchMax`":1,`"landRequeueMax`":0,`"landStallMin`":$stallMin,`"landStallStreak`":1,`"landFutileMin`":25$extra}" | Set-Content $cfg }
function Start-Proc([string]$body) {
  $p = Start-Process pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $body) -PassThru -WindowStyle Hidden
  $script:procs.Add($p); Start-Sleep -Milliseconds 400; $p
}
function New-Sleeper { Start-Proc 'Start-Sleep -Seconds 1800' }
$qdir = Join-Path $env:AGENTQ_HOME 'queues\land_repo'
$vdir = Join-Path $env:AGENTQ_HOME 'queues\verify_repo'
function Clean-Queues { foreach ($d in $qdir, $vdir) { if (Test-Path $d) { Get-ChildItem $d -File -Filter '*.json*' -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } } } }
# A land HOLDER in the real shape: `repo` = the clone PATH (New-Ticket's $repoTop), granted `acquired` ago.
function Plant-Holder([string]$id, $owner, [double]$createdMinAgo, [double]$acquiredMinAgo, [string]$branch = 'hold') {
  New-Item -ItemType Directory -Force $qdir | Out-Null
  [IO.File]::WriteAllText((Join-Path $qdir 'capacity'), '1'); [IO.File]::WriteAllText((Join-Path $qdir 'seq'), '5')
  $t = [ordered]@{
    id = $id; seq = 1; resource = 'land:repo'; pid = $owner.Id; procStart = $owner.StartTime.ToUniversalTime().ToString('o')
    session = "holder-$id"; purpose = "holder $id"; cmd = 'land'; repo = $repo; host = [Environment]::MachineName
    created = [DateTime]::UtcNow.AddMinutes(-$createdMinAgo).ToString('o'); acquired = [DateTime]::UtcNow.AddMinutes(-$acquiredMinAgo).ToString('o')
    v = 3; lane = 'quick'; prio = 0; bump = 0; held = $true; ready = $true; landBranch = $branch; landOnto = 'dev'; landGate = ''; claims = @()
  }
  $f = Join-Path $qdir ("{0:D8}-{1}.json" -f 1, $id)
  [IO.File]::WriteAllText($f, ($t | ConvertTo-Json -Compress)); [IO.File]::WriteAllText("$f.hb", '')
  $f
}
# A land WAITER in the real shape (not held), queued `createdMinAgo` minutes ago with queue sequence $seq.
function Plant-Waiter([string]$id, $owner, [double]$createdMinAgo, [int]$seq, [string]$branch) {
  New-Item -ItemType Directory -Force $qdir | Out-Null
  $t = [ordered]@{
    id = $id; seq = $seq; resource = 'land:repo'; pid = $owner.Id; procStart = $owner.StartTime.ToUniversalTime().ToString('o')
    session = "waiter-$id"; purpose = "waiter $id"; cmd = 'land'; repo = $repo; host = [Environment]::MachineName
    created = [DateTime]::UtcNow.AddMinutes(-$createdMinAgo).ToString('o')
    v = 3; lane = 'quick'; prio = 0; bump = 0; held = $false; ready = $true; landBranch = $branch; landOnto = 'dev'; landGate = ''; claims = @()
  }
  $f = Join-Path $qdir ("{0:D8}-{1}.json" -f $seq, $id)
  [IO.File]::WriteAllText($f, ($t | ConvertTo-Json -Compress)); [IO.File]::WriteAllText("$f.hb", '')
  $f
}
# One poll of a land waiter: -TimeoutMin 0 gives every reaper exactly one verdict on the planted holder, then the
# waiter either takes the freed lock and lands (exit 0) or gives up at once (exit 3).
function Run-Waiter([string]$session, [string]$branch) {
  $env:AGENTQ_SESSION = $session
  Push-Location $repo
  try { $o = @(& pwsh -NoProfile -File $Aq land -Branch $branch -Onto dev -Gate none -TimeoutMin 0 -Purpose "waiter $branch" 2>&1 | ForEach-Object { "$_" }) -join "`n"; $c = $LASTEXITCODE } finally { Pop-Location }
  [pscustomobject]@{ code = $c; out = $o }
}
function Start-Land([string]$session, [string[]]$landArgs) {
  $log = Join-Path $tmp ("land-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  $prev = $env:AGENTQ_SESSION; $env:AGENTQ_SESSION = $session
  # Start-Process joins -ArgumentList with spaces and does NOT quote: an argument with a space must carry its own quotes.
  $q = @($landArgs | ForEach-Object { if ("$_" -match '\s') { '"' + $_ + '"' } else { "$_" } })
  try { $p = Start-Process pwsh -ArgumentList (@('-NoProfile', '-NonInteractive', '-File', "`"$Aq`"", 'land') + $q) -WorkingDirectory $repo -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -WindowStyle Hidden } finally { $env:AGENTQ_SESSION = $prev }
  $script:procs.Add($p)
  [pscustomobject]@{ p = $p; log = $log }
}
function Land-Out($l) { ((@(Get-Content $l.log -ErrorAction SilentlyContinue) + @(Get-Content "$($l.log).err" -ErrorAction SilentlyContinue)) -join "`n") }
# What a reaper does to a ticket (Remove-Ticket): the file and its heartbeat go, a `break` row is journaled.
function Break-Ticket([string]$file, [string]$why) {
  $t = Get-Content $file -Raw | ConvertFrom-Json
  Remove-Item -LiteralPath $file, "$file.hb" -Force -ErrorAction SilentlyContinue
  JW @{ event = 'break'; resource = 'land:repo'; ticket = "$($t.id)"; holderSession = "$($t.session)"; reason = $why; session = 'test-reaper' }
}
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
[IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "a`n"); git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$cfg = Join-Path $tmp 'cfg.json'; $env:AGENTQ_CONFIG = $cfg
$src = Join-Path $tmp 'src'
git clone -q $bare $src 2>$null; git -C $src config core.autocrlf false
function Topic([string]$name) {
  git -C $src fetch -q origin 2>$null; git -C $src checkout -q -B $name origin/dev
  [IO.File]::WriteAllText((Join-Path $src "$name.txt"), "$name`n"); git -C $src add "$name.txt"; git -C $src commit -qm "topic $name"
  git -C $src push -q -f origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
try {
  foreach ($n in 'w1', 'w2', 'w3', 'w4', 'w5', 'w6', 'w7', 'w8', 'w9', 'w10', 'w11', 'w12', 'w13', 'mine13', 'c2') { Topic $n }
  $sl = New-Sleeper

  # ---- H1 (R1): a holder whose OWN gate declared itself in flight (until in the future) is never reaped ---------
  Clean-Queues; Reset-Journal; SetCfg 30
  $f1 = Plant-Holder 'decl01' $sl 55 40
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-decl01' } 1
  $r = Run-Waiter 'waiter-1' 'w1'
  Check 'H1 a holder inside its own declared gate window is NOT reaped (real ticket shape: repo = clone path)' (-not (Reaped 'decl01').Count -and (Test-Path $f1)) "exit=$($r.code) :: $($r.out)"
  Check 'H1 ... and the waiter does not take its lock (exit 3, nothing landed)' ($r.code -eq 3 -and -not (DevHas 'w1.txt')) "exit=$($r.code)"

  # ---- H2 (R1): a holder whose gate TICKET is alive in verify:<repo> (queued behind pre-gates) is never reaped ---
  Clean-Queues; Reset-Journal; SetCfg 30
  $f2 = Plant-Holder 'gate02' $sl 55 40
  $sl2 = New-Sleeper
  New-Item -ItemType Directory -Force $vdir | Out-Null
  [IO.File]::WriteAllText((Join-Path $vdir 'capacity'), '1')
  $gt = [ordered]@{ id = 'vgate02'; seq = 3; resource = 'verify:repo'; pid = $sl2.Id; procStart = $sl2.StartTime.ToUniversalTime().ToString('o'); session = 'holder-gate02'; purpose = 'land gate hold'; cmd = 'gate'; repo = (Join-Path $env:CODAI_WT_ROOT 'repo\land'); created = [DateTime]::UtcNow.AddMinutes(-20).ToString('o'); v = 3; lane = 'gate'; prio = 0; bump = 0; held = $false; ready = $true; pclass = 'high'; gateFor = 'gate02' }
  $gf = Join-Path $vdir '00000003-vgate02.json'; [IO.File]::WriteAllText($gf, ($gt | ConvertTo-Json -Compress)); [IO.File]::WriteAllText("$gf.hb", '')
  $r = Run-Waiter 'waiter-2' 'w2'
  Check 'H2 a holder whose own gate ticket is alive in verify:repo is NOT reaped' (-not (Reaped 'gate02').Count -and (Test-Path $f2)) "exit=$($r.code) :: $($r.out)"
  Remove-Item -LiteralPath $gf, "$gf.hb" -Force -ErrorAction SilentlyContinue

  # ---- H3 (control): a PARKED holder - its own declaration expired, a SIBLING's pre-gate declaration is fresh, no
  #      gate ticket - is still reaped: the protections are the holder's own, never the resource's ---------------
  Clean-Queues; Reset-Journal; SetCfg 30
  $f3 = Plant-Holder 'park03' $sl 55 40
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(-5).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-park03' } 50
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(30).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = 424242; session = 'sibling-pregate' } 2
  $r = Run-Waiter 'waiter-3' 'w3'
  $r3 = @(Reaped 'park03')
  Check 'H3 a parked holder (expired own window, idle tree) is still reaped and the waiter lands' ($r3.Count -ge 1 -and $r.code -eq 0 -and (DevHas 'w3.txt')) "exit=$($r.code) reaps=$($r3.Count) :: $($r.out)"
  Check 'H3 ... a sibling''s fresh pre-gate declaration did not shield it' ($r3.Count -ge 1 -and "$($r3[0].reason)" -match 'stalled holder') ($r3 | ConvertTo-Json -Compress)

  # ---- H4 (R2): the stall budget runs from the GRANT, not the queue: 50 min queued, granted 1 min ago -----------
  Clean-Queues; Reset-Journal; SetCfg 30
  $f4 = Plant-Holder 'grant04' $sl 50 1
  $r = Run-Waiter 'waiter-4' 'w4'
  Check 'H4 a holder granted 1 min ago (after a 50 min queue) is NOT reaped as stalled' (-not (Reaped 'grant04').Count -and (Test-Path $f4)) "exit=$($r.code) :: $($r.out)"

  # ---- H5 (R3, B4c): FUTILE counts only THIS holder's OWN single-topic, non-environment failures ----------------
  Clean-Queues; Reset-Journal; SetCfg 120
  $f5 = Plant-Holder 'futile05' $sl 40 30 'mine05'
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'prev01'; paths = @('other'); reason = 'an earlier holder''s push'; repo = 'repo' } 20
  JW @{ event = 'land-gate-failed'; resource = 'land:repo'; exit = 6; ticket = 'prev01'; paths = @('other'); kind = 'red'; reason = 'an earlier holder''s gate'; repo = 'repo' } 19
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'futile05'; paths = @('mine05', 'absorbed-a'); reason = 'a batch push of this holder (an absorbed member''s fault)'; repo = 'repo' } 10
  JW @{ event = 'land-push-env'; resource = 'land:repo'; exit = 12; kind = 'env'; ticket = 'futile05'; paths = @('mine05'); reason = 'environment, not a budget verdict (os error 448)'; repo = 'repo' } 8
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; kind = 'env'; ticket = 'futile05'; paths = @('mine05'); reason = 'environment error, not a typecheck result'; repo = 'repo' } 7
  $r = Run-Waiter 'waiter-5' 'w5'
  Check 'H5 other holders'', absorbed members'' and environment failures do not make a holder FUTILE' (-not (Reaped 'futile05').Count -and (Test-Path $f5)) "exit=$($r.code) :: $($r.out)"

  # ---- H6 (control): two of its OWN single-topic push rejections still make a holder FUTILE ---------------------
  Clean-Queues; Reset-Journal; SetCfg 120
  $f6 = Plant-Holder 'futile06' $sl 40 30 'mine06'
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'futile06'; paths = @('mine06'); reason = 'pre-push failed: lint'; repo = 'repo' } 12
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'futile06'; paths = @('mine06'); reason = 'pre-push failed: lint'; repo = 'repo' } 6
  $r = Run-Waiter 'waiter-6' 'w6'
  $r6 = @(Reaped 'futile06')
  Check 'H6 a holder looping its own rejected push is still reaped as FUTILE and the waiter lands' ($r6.Count -ge 1 -and "$($r6[0].reason)" -match 'futile' -and $r.code -eq 0) "exit=$($r.code) :: $($r.out)"

  # ---- H7 (B4c): ...but never while its push is in flight (declared, bounded) ---------------------------------
  Clean-Queues; Reset-Journal; SetCfg 120
  $f7 = Plant-Holder 'push07' $sl 40 30 'mine07'
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'push07'; paths = @('mine07'); reason = 'pre-push failed: lint'; repo = 'repo' } 12
  JW @{ event = 'land-push-failed'; resource = 'land:repo'; exit = 7; ticket = 'push07'; paths = @('mine07'); reason = 'pre-push failed: lint'; repo = 'repo' } 6
  JW @{ event = 'land-push-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(25).ToString('o'); holderPid = $sl.Id; ticket = 'push07'; repo = 'repo' } 1
  $r = Run-Waiter 'waiter-7' 'w7'
  Check 'H7 a live holder is never reaped while its push runs (land-push-progress window)' (-not (Reaped 'push07').Count -and (Test-Path $f7)) "exit=$($r.code) :: $($r.out)"

  # ---- HA (throughput 2, coordinator 56d6cfca 2026-12-26): a LONG hold is announced, never broken ---------------
  # A holder past landHoldAlert.minutes of HOLD - from the GRANT, never the queue (a 90-min wait read as a "94-min
  # hold" on the status row that morning) - raises ONE `land-hold-long` per everyMin for the whole queue, with a notice
  # to the holder's session and to every notify session.
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landHoldAlert":{"minutes":30,"everyMin":15,"notify":["session:coord-A"]}'
  Remove-Item -LiteralPath (Join-Path $env:AGENTQ_HOME 'notices') -Recurse -Force -ErrorAction SilentlyContinue
  $fa = Plant-Holder 'long08' $sl 90 35 'mine08'
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-long08' } 1
  $r = Run-Waiter 'waiter-8' 'w8'
  $al = @(JAll 'land-hold-long')
  Check 'HA1 a holder held 35 min (granted after a 55 min queue) raises ONE land-hold-long, measured from the grant' ($al.Count -eq 1 -and "$($al[0].ticket)" -eq 'long08' -and [double]$al[0].heldMin -ge 34 -and [double]$al[0].heldMin -lt 40 -and [double]$al[0].waitedMin -ge 50 -and [double]$al[0].waitedMin -lt 60) "$($al | ConvertTo-Json -Compress) :: $($r.out)"
  Check 'HA1 ... the alert breaks nothing (the holder keeps its lock)' (-not (Reaped 'long08').Count -and (Test-Path $fa) -and $r.code -eq 3) "exit=$($r.code)"
  $nh = Join-Path $env:AGENTQ_HOME 'notices\holder-long08.jsonl'; $nc = Join-Path $env:AGENTQ_HOME 'notices\coord-A.jsonl'
  Check 'HA1 ... the holder''s session and the notify session each get a notice' ((Test-Path $nh) -and (Test-Path $nc) -and (Get-Content $nc -Raw) -match 'land-hold-long' -and (Get-Content $nh -Raw) -match 'held 3\d') "holder=$(Test-Path $nh) notify=$(Test-Path $nc)"
  $r = Run-Waiter 'waiter-9' 'w9'
  Check 'HA1 a second waiter''s poll within everyMin does not repeat the alert' (@(JAll 'land-hold-long').Count -eq 1) "alerts=$(@(JAll 'land-hold-long').Count)"
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landHoldAlert":{"minutes":30,"everyMin":15,"notify":[]}'
  $fb = Plant-Holder 'short09' $sl 100 10 'mine09'
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-short09' } 1
  $r = Run-Waiter 'waiter-10' 'w10'
  Check 'HA2 a holder granted 10 min ago after a 90 min queue raises no alert' (@(JAll 'land-hold-long').Count -eq 0) "$(@(JAll 'land-hold-long') | ConvertTo-Json -Compress)"
  # ---- HB (throughput 1): every reader shows the HOLD as "held Xm, waited Ym", never the ticket's age as a hold ---
  Check 'HB the waiter''s "held by" line says held 10m, waited 90m (not the ticket''s 100 min age)' ($r.out -match "holder-short09 'holder short09' \[quick\] held 10(\.\d)?m, waited (89|90|91)(\.\d)?m") $r.out
  $env:AGENTQ_SESSION = 'status-reader'
  Push-Location $repo
  try {
    $stj = @(& pwsh -NoProfile -File $Aq status -Json 2>$null) -join "`n" | ConvertFrom-Json
    $stt = @(& pwsh -NoProfile -File $Aq status 2>&1 | ForEach-Object { "$_" }) -join "`n"
  } finally { Pop-Location }
  $hrow = @($stj.tickets | Where-Object { "$($_.resource)" -eq 'land:repo' -and "$($_.role)" -eq 'HOLD' })
  Check 'HB status -Json: the HOLD row carries heldMin (from the grant) and waitedMin (the queue)' ($hrow.Count -eq 1 -and [math]::Abs([double]$hrow[0].heldMin - 10) -lt 2 -and [math]::Abs([double]$hrow[0].waitedMin - 90) -lt 2) ($hrow | ConvertTo-Json -Compress)
  Check 'HB status text: the HOLD row reads "held Xm, waited Ym"' ($stt -match 'held 10(\.\d)?m, waited (89|90|91)(\.\d)?m') $stt

  # ---- HT (throughput 3, default OFF): past landHoldTimeoutMin a holder gives the lock up - never mid-push - and the
  #      re-run of its topic re-queues at the HEAD (class critical + its original queue time) --------------------------
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landHoldAlert":{"minutes":0}'
  $ft1 = Plant-Holder 'tmo11' $sl 120 50 'mine11'
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-tmo11' } 1
  $r = Run-Waiter 'waiter-11' 'w11'
  Check 'HT1 OFF by default: a 50-min hold (its gate declared in flight) is never broken' (-not (Reaped 'tmo11').Count -and (Test-Path $ft1) -and @(JAll 'land-hold-timeout').Count -eq 0 -and $r.code -eq 3) "exit=$($r.code)"
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landHoldAlert":{"minutes":0},"landHoldTimeoutMin":45'
  $ft2 = Plant-Holder 'tmo12' $sl 120 50 'mine12'
  JW @{ event = 'land-push-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(10).ToString('o'); holderPid = $sl.Id; ticket = 'tmo12'; repo = 'repo' } 1
  $r = Run-Waiter 'waiter-12' 'w12'
  Check 'HT2 ON: a holder whose PUSH is in flight is never broken by the timeout' ((Test-Path $ft2) -and @(JAll 'land-hold-timeout').Count -eq 0 -and $r.code -eq 3) "exit=$($r.code) :: $($r.out)"
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landHoldAlert":{"minutes":0},"landHoldTimeoutMin":45'
  $ft3 = Plant-Holder 'tmo13' $sl 120 50 'mine13'
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl.Id; session = 'holder-tmo13' } 1
  $r = Run-Waiter 'waiter-13' 'w13'
  $to = @(JAll 'land-hold-timeout')
  Check 'HT3 ON: a 50-min hold past landHoldTimeoutMin 45 gives the lock up and the waiter lands' ($to.Count -eq 1 -and "$($to[0].ticket)" -eq 'tmo13' -and "$($to[0].branch)" -eq 'mine13' -and -not (Test-Path $ft3) -and $r.code -eq 0 -and (DevHas 'w13.txt')) "exit=$($r.code) :: $($r.out)"
  Check 'HT3 ... the break tells the holder why and that its re-run re-queues at the head' (@(JAll 'break' | Where-Object { "$($_.ticket)" -eq 'tmo13' -and "$($_.reason)" -match 'land-hold-timeout' -and "$($_.reason)" -match 'head' }).Count -eq 1) "$(JAll 'break' | ConvertTo-Json -Compress)"
  # the re-run of the timed-out topic: a current holder and a waiter queued 30 min ago are in front of a NEW ticket,
  # yet the re-run ranks FIRST among the waiters
  Clean-Queues
  $sl3 = New-Sleeper; $sl4 = New-Sleeper
  $null = Plant-Holder 'hold14' $sl3 5 2 'other14'
  JW @{ event = 'land-gate-progress'; resource = 'land:repo'; until = [DateTime]::UtcNow.AddMinutes(20).ToString('o'); declareMin = 45; gate = 'gate'; holderPid = $sl3.Id; session = 'holder-hold14' } 0
  $null = Plant-Waiter 'wait15' $sl4 30 2 'other15'
  $r = Run-Waiter 'requeue-13' 'mine13'
  $rq = @(JAll 'land-requeue-head')
  Check 'HT4 the re-run of a timed-out topic re-queues at the HEAD: rank 1, ahead of a waiter queued 30 min ago' ($r.out -match 'rank 1 by priority' -and $rq.Count -eq 1 -and "$($rq[0].from)" -eq 'tmo13' -and "$($rq[0].branch)" -eq 'mine13') "$($rq | ConvertTo-Json -Compress) :: $($r.out)"
  $r = Run-Waiter 'requeue-13b' 'mine13'
  Check 'HT5 a head requeue is used ONCE: a second re-run of the topic ranks by its own queue time again (rank 2)' ($r.out -match 'rank 2 by priority' -and @(JAll 'land-requeue-head').Count -eq 1) $r.out

  # ---- C1 (R4): a holder whose ticket is broken mid-gate stops BEFORE the push, and stops beating its land lease -
  Clean-Queues; Reset-Journal; SetCfg 30
  $env:FAKE_GATE_HOLD = Join-Path $tmp 'hold'; New-Item -ItemType File -Force $env:FAKE_GATE_HOLD | Out-Null
  Topic 'blocker-c1'
  $t0 = DevTip
  $L1 = Start-Land 'land-c1' @('-Branch', 'blocker-c1', '-Onto', 'dev', '-Gate', 'gate', '-Purpose', 'land reaped mid-gate')
  $started = $false
  foreach ($n in 1..180) { Start-Sleep -Milliseconds 500; if ((Test-Path $env:FAKE_GATE_LOG) -and @(Get-Content $env:FAKE_GATE_LOG | Where-Object { $_ -match '^land gate blocker-c1' }).Count) { $started = $true; break } }
  Check 'C1 fixture: the land holds the lock and its in-lock gate is running' $started
  $tk = @(Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
  $lhb = Join-Path $env:AGENTQ_HOME 'leases\repo\land.json.hb'
  if ($tk.Count) { Break-Ticket $tk[0].FullName 'test: reaped while its gate ran' }
  $tBreak = [DateTime]::UtcNow
  Start-Sleep -Seconds 45
  $hbAt = if (Test-Path $lhb) { [IO.File]::GetLastWriteTimeUtc($lhb) } else { [datetime]::MinValue }
  Check 'C1 the land lease heartbeat stops once the ticket is gone (a parked reaped land''s slot goes stale)' ($hbAt -le $tBreak.AddSeconds(25)) "hb=$($hbAt.ToString('o')) break=$($tBreak.ToString('o'))"
  Remove-Item -LiteralPath $env:FAKE_GATE_HOLD -Force -ErrorAction SilentlyContinue
  $d1 = $L1.p.WaitForExit(150000); if (-not $d1) { Stop-Process -Id $L1.p.Id -Force -ErrorAction SilentlyContinue }
  $o1 = Land-Out $L1
  $lost1 = @(JAll 'land-ticket-lost')
  Check 'C1 the reaped holder stops before the push (exit 3) and says why' ($d1 -and $L1.p.ExitCode -eq 3 -and $o1 -match 'is gone' -and $o1 -match 'reaped while its gate ran') "done=$d1 exit=$(if ($d1) { $L1.p.ExitCode }) :: $o1"
  Check 'C1 ... nothing pushed, land-ticket-lost journaled at the push, the land slot given back' ((DevTip) -eq $t0 -and $lost1.Count -ge 1 -and "$($lost1[-1].step)" -match 'push' -and -not (Test-Path (Join-Path $env:AGENTQ_HOME 'leases\repo\land.json'))) ($lost1 | ConvertTo-Json -Compress)
  Remove-Item Env:\FAKE_GATE_HOLD -ErrorAction SilentlyContinue

  # ---- C2 (R4): a land whose ticket is broken while it waits for the land slot stops polling at once -----------
  Clean-Queues; Reset-Journal; SetCfg 30 ',"landSlotAdmission":false'
  $lf = Join-Path $env:AGENTQ_HOME 'leases\repo\land.json'
  $hold = Start-Proc "while (`$true) { try { [IO.File]::SetLastWriteTimeUtc('$lf.hb', [DateTime]::UtcNow) } catch {}; Start-Sleep -Seconds 2 }"
  $env:AGENTQ_SESSION = 'holder-land'; Push-Location $repo; try { $null = & pwsh -NoProfile -File $Aq lease -Slot land -Purpose 'a live land process' -Json 2>&1 } finally { Pop-Location }
  $l = Get-Content $lf -Raw | ConvertFrom-Json; $l.pid = $hold.Id; $l.procStart = $hold.StartTime.ToUniversalTime().ToString('o'); [IO.File]::WriteAllText($lf, ($l | ConvertTo-Json -Compress))
  $jN = @(JAll).Count
  $L2 = Start-Land 'land-c2' @('-Branch', 'c2', '-Onto', 'dev', '-Gate', 'none', '-Purpose', 'land waiting for the slot')
  $acq = $false
  foreach ($n in 1..120) { Start-Sleep -Milliseconds 500; if (@(JAll 'acquired' | Where-Object { "$($_.resource)" -eq 'land:repo' }).Count) { $acq = $true; break } }
  Start-Sleep -Seconds 6
  $tk2 = @(Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
  Check 'C2 fixture: the land holds the lock and waits for the land slot' ($acq -and $tk2.Count -eq 1)
  if ($tk2.Count) { Break-Ticket $tk2[0].FullName 'test: reaped while it waited for the land slot' }
  $d2 = $L2.p.WaitForExit(45000); if (-not $d2) { Stop-Process -Id $L2.p.Id -Force -ErrorAction SilentlyContinue }
  $o2 = Land-Out $L2
  $lt2 = @(JAll 'lease-timeout' | Select-Object -Skip 0 | Where-Object { "$($_.resource)" -eq 'slot:repo:land' })
  Check 'C2 a ticketless land stops polling for the slot within seconds (exit 3, says why)' ($d2 -and $L2.p.ExitCode -eq 3 -and $o2 -match 'is gone') "done=$d2 exit=$(if ($d2) { $L2.p.ExitCode }) :: $o2"
  Check 'C2 ... it stopped on the lost ticket, not on the slot bound (land-ticket-lost, no lease-timeout)' (@(JAll 'land-ticket-lost' | Where-Object { "$($_.step)" -match 'land slot' }).Count -ge 1 -and $lt2.Count -eq 0) ($lt2 | ConvertTo-Json -Compress)
  Stop-Process -Id $hold.Id -Force -ErrorAction SilentlyContinue

  # ---- T1 (PowerShell 7.6 #28299): the land heartbeat ENDS BY ITSELF, it is never stopped asynchronously ----------
  # Stop-Job stops a ThreadJob on a new thread; when that stop meets a pipeline being disposed (the beat's own inner
  # pipelines, or the beat ending because its ticket is gone, B4), pwsh dies with an unhandled ObjectDisposedException
  # AFTER the land's work: release full run #7 had a land that had landed and pushed exit 0xE0434352. The engine's own
  # beat and teardown, taken from agentq-v2.ps1, must leave the job COMPLETED - a Stopped job means the racy async stop
  # ran - and no land heartbeat may be torn down with a raw Stop-Job.
  $v2src = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $Aq) 'agentq-v2.ps1') -Raw
  $hbDef = [regex]::Match($v2src, '\$hbScript = \{[^\r\n]+').Value
  $stopDef = [regex]::Match($v2src, '(?s)function Stop-HeartbeatJob\(.*?\r?\n\}').Value
  Check 'T1 the engine has its heartbeat script and a heartbeat teardown' ([bool]$hbDef -and [bool]$stopDef) "hbScript=$([bool]$hbDef) Stop-HeartbeatJob=$([bool]$stopDef)"
  $rawStop = @([regex]::Matches($v2src, 'Stop-Job \$hb(Ticket)?\b') | ForEach-Object { $_.Value })
  Check 'T1 no land heartbeat is torn down with a raw Stop-Job' ($rawStop.Count -eq 0) ($rawStop -join ', ')
  if ($hbDef -and $stopDef) {
    Invoke-Expression $hbDef; Invoke-Expression $stopDef
    $tkT1 = Join-Path $tmp 't1-ticket.json'; $hbT1 = "$tkT1.hb"
    [IO.File]::WriteAllText($tkT1, '{}'); [IO.File]::WriteAllText($hbT1, ''); [IO.File]::SetLastWriteTimeUtc($hbT1, [DateTime]::UtcNow.AddMinutes(-5))
    $stopT1 = [Threading.ManualResetEventSlim]::new($false)
    $jobT1 = Start-ThreadJob -ArgumentList @(@($hbT1), $tkT1, $stopT1) -ScriptBlock $hbScript
    $beatT1 = $false; $swT1 = [Diagnostics.Stopwatch]::StartNew()
    while (-not $beatT1 -and "$($jobT1.State)" -in 'NotStarted', 'Running' -and $swT1.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 250; $beatT1 = [IO.File]::GetLastWriteTimeUtc($hbT1) -gt [DateTime]::UtcNow.AddMinutes(-1) }
    Check 'T1 the heartbeat beats' $beatT1 "job state=$($jobT1.State)"
    Stop-HeartbeatJob $jobT1 $stopT1
    Check 'T1 the teardown leaves the beat COMPLETED (it ended by itself), never Stopped' ("$($jobT1.State)" -eq 'Completed') "state=$($jobT1.State)"
  }

  # ---- T2: the same for `agentq run`'s heartbeat (agentq.ps1) - every gate and build holds one --------------------
  # It slept in a loop and ran inner pipelines (Get-Process for the idle watchdog), and its teardown was a raw Stop-Job:
  # the same #28299 crash after the command's work, on the most used verb. The beat - found by its parameters, so the
  # check runs whatever shape the engine gives it - must end by itself on its stop event, and the teardown must leave it
  # COMPLETED.
  $aqsrc = Get-Content -LiteralPath $Aq -Raw
  $tokR = $null; $errR = $null
  $astR = [System.Management.Automation.Language.Parser]::ParseInput($aqsrc, [ref]$tokR, [ref]$errR)
  $beatR = $astR.Find({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $n.ScriptBlock.ParamBlock -and (@($n.ScriptBlock.ParamBlock.Parameters | ForEach-Object { "$($_.Name)" }) -join ',') -like '$files,$mfile,$rootPid,*' }, $true)
  Check 'T2 agentq run has its heartbeat beat' ([bool]$beatR) ''
  $rawRun = @([regex]::Matches($aqsrc, 'Stop-Job \$hb\b') | ForEach-Object { $_.Value })
  Check 'T2 no run heartbeat is torn down with a raw Stop-Job' ($rawRun.Count -eq 0) ($rawRun -join ', ')
  if ($beatR -and $stopDef) {
    if (-not (Get-Command Stop-HeartbeatJob -ErrorAction SilentlyContinue)) { Invoke-Expression $stopDef }
    $runBeat = [scriptblock]::Create($beatR.ScriptBlock.Extent.Text.Trim().Substring(1).TrimEnd().TrimEnd('}'))
    $hbR = Join-Path $tmp 't2-run.hb'
    [IO.File]::WriteAllText($hbR, ''); [IO.File]::SetLastWriteTimeUtc($hbR, [DateTime]::UtcNow.AddMinutes(-5))
    $stopR = [Threading.ManualResetEventSlim]::new($false)
    $jobR = Start-ThreadJob -ArgumentList @($hbR), $null, $PID, 0, 0.0, (Join-Path $tmp 't2-journal.jsonl'), 't2', $stopR -ScriptBlock $runBeat
    $beatOk = $false; $swR = [Diagnostics.Stopwatch]::StartNew()
    while (-not $beatOk -and "$($jobR.State)" -in 'NotStarted', 'Running' -and $swR.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 250; $beatOk = [IO.File]::GetLastWriteTimeUtc($hbR) -gt [DateTime]::UtcNow.AddMinutes(-1) }
    Check 'T2 the run heartbeat beats' $beatOk "job state=$($jobR.State)"
    $swR.Restart()
    Stop-HeartbeatJob $jobR $stopR
    Check 'T2 the teardown leaves the run beat COMPLETED (it ended by itself on its stop event), never Stopped' ("$($jobR.State)" -eq 'Completed') "state=$($jobR.State) after $([int]$swR.Elapsed.TotalSeconds)s"
  }
} finally {
  foreach ($p in $procs) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RUN_BUILD', 'FAKE_GATE_LOG', 'FAKE_GATE_HOLD', 'AGENTQ_LAND_NO_PREGATE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 500
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
