# DEAD-OWNER INLINE TAKEOVER (2026-11-29). A lease whose owner pid is PROVABLY dead is reclaimed by the
# very `agentq lease` call that needs the slot (seconds), not only by the 1-minute reaper, WITHOUT ever
# resetting a tree that carries unsaved work. This suite drives the discriminating cases over real files,
# isolated in a unique %TEMP% dir (two sessions share %TEMP%):
#   a0. dead-owner lease, CLEAN tree, slot touched a moment ago            -> NOT taken over (B1, 2026-12-24)
#   a.  dead-owner lease, CLEAN tree, slot untouched past leaseIdleMin      -> `lease` TAKES OVER (journals it)
#   b.  dead-owner lease, slot tree HAS unsaved work, idle < leaseOwnerGoneIdleMin -> NOT taken over
#   c.  LIVE-owner lease (a real Start-Sleep child, pid + real start time)  -> NOT taken over
# B1 (2026-12-24, ADR 0017): a dead owner PID is not a dead holder. The pid is the agent host (or a detached task's
# shell that exits at once) and agent tool calls run in fresh processes, so a lease whose slot was just touched
# belongs to a holder that is still working: 2026-12-24 07:11Z codai/task-10 was taken six minutes after its holder
# touched it. (a0) pins that; (a) is the takeover once agentq itself judges the lease stale.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqdt-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
$env:AGENTQ_CONFIG = $cfg
$script:pass = 0
$script:fail = 0
$sleeper = $null
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name"; $script:pass++ } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function AQJson { $o = @(& pwsh -NoProfile -File $Aq @args 2>$null | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; ($o -join "`n") }
# slotFreshWorkMin 0: case (b) leaves a dirty tree and Clear-Leases drops its record; (c) expects task-1 back (test-lease-fresh-work owns the deferral).
function Set-Cfg([string]$json) { [IO.File]::WriteAllText($cfg, ($json -replace '^\{', '{"slotFreshWorkMin":0,')) }
function LFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\repo\$slot.json" }
function Lease([string]$slot) { Get-Content (LFile $slot) -Raw | ConvertFrom-Json }
function Clear-Leases { Get-ChildItem (Join-Path $env:AGENTQ_HOME 'leases\repo') -Filter '*.json*' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
# Owner pid PROVABLY dead: a high unused pid (Get-ProcStart -> $null makes Test-Alive false) AND a procStart
# decades away so even a recycled pid could not fall inside Test-Alive's 3 s window.
function Set-OwnerDead([string]$slot) {
  $lf = LFile $slot; $l = Get-Content $lf -Raw | ConvertFrom-Json
  $l.pid = 999999; $l.procStart = [DateTime]::UtcNow.AddYears(20).ToString('o')
  [IO.File]::WriteAllText($lf, ($l | ConvertTo-Json -Compress))
}
function Set-OwnerLive([string]$slot, [int]$procId, [string]$procStart) {
  $lf = LFile $slot; $l = Get-Content $lf -Raw | ConvertFrom-Json
  $l.pid = $procId; $l.procStart = $procStart
  [IO.File]::WriteAllText($lf, ($l | ConvertTo-Json -Compress))
}
function Journal([string]$event) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq $event }) }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null

# A dead TASK owner only becomes stale past leaseIdleMin (45), so a FRESH dead lease is not stale - the
# inline branch is the only reclaim path. leaseOwnerGoneIdleMin (120) bounds the unsaved-work protection;
# leaseDirtyIdleMin (240) keeps that guard active below it, which is why case (b) must stay under 120.
Set-Cfg '{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"leaseIdleMin":45,"leaseOwnerIdleMin":90,"leaseScratchIdleMin":15,"leaseChatGraceMin":20,"leaseDirtyIdleMin":240,"leaseOwnerGoneIdleMin":120,"leaseMaxIdleMin":1440,"minFreeCommitGB":0}'

Push-Location $repo
try {
  # ------------------------------ (a0) dead owner + CLEAN tree, touched a moment ago -> NOT taken (B1)
  Clear-Leases
  $env:AGENTQ_SESSION = 'owner-dead-a0'
  $o = AQ lease -Purpose 'dead owner pid, holder still working'
  Check 'a0: seed lease granted on task-1' ($script:code -eq 0 -and (Test-Path (LFile 'task-1'))) $o
  $oldIdA0 = (Lease 'task-1').leaseId
  Set-OwnerDead 'task-1'
  $env:AGENTQ_SESSION = 'claimant-a0'
  $o = AQ lease -Slot task-1 -Purpose 'must not take a slot its holder just touched' -NoWait
  Check 'a0: refused (nonzero exit), the recently active holder keeps task-1' ($script:code -ne 0 -and (Lease 'task-1').leaseId -eq $oldIdA0) "exit=$($script:code) :: $o"
  Check 'a0: no lease-dead-takeover for it' (@(Journal 'lease-dead-takeover' | Where-Object { $_.ticket -eq $oldIdA0 }).Count -eq 0) (@(Journal 'lease-dead-takeover') | ConvertTo-Json -Compress)

  # ------------------------------ (a) dead owner + CLEAN tree, untouched past leaseIdleMin -> takeover
  Clear-Leases
  $env:AGENTQ_SESSION = 'owner-dead-a'
  $o = AQ lease -Purpose 'dead owner, clean tree'
  Check 'a: seed lease granted on task-1' ($script:code -eq 0 -and (Test-Path (LFile 'task-1'))) $o
  $oldIdA = (Lease 'task-1').leaseId
  Set-OwnerDead 'task-1'
  # Nobody touched the slot for 60 min (> leaseIdleMin 45): agentq itself now judges the dead holder gone.
  [IO.File]::SetLastWriteTimeUtc("$(LFile 'task-1').hb", [DateTime]::UtcNow.AddMinutes(-60))
  $env:AGENTQ_SESSION = 'claimant-a'
  $jsonA = AQJson lease -Purpose 'take over the dead slot' -Json
  $newA = $jsonA | ConvertFrom-Json
  Check 'a: inline takeover granted (exit 0)' ($script:code -eq 0) "exit=$($script:code) :: $jsonA"
  Check 'a: caller owns task-1' ($newA.slot -eq 'task-1' -and (Lease 'task-1').session -eq 'claimant-a') $jsonA
  Check 'a: the dead record was replaced (new leaseId)' ((Lease 'task-1').leaseId -ne $oldIdA) "old=$oldIdA new=$((Lease 'task-1').leaseId)"
  Check 'a: journaled lease-dead-takeover for the dead ticket' (@(Journal 'lease-dead-takeover' | Where-Object { $_.ticket -eq $oldIdA }).Count -ge 1) (@(Journal 'lease-dead-takeover') | ConvertTo-Json -Compress)

  # ------------------------------ (b) dead owner + UNSAVED work, idle < leaseOwnerGoneIdleMin -> refused
  Clear-Leases
  $env:AGENTQ_SESSION = 'owner-dead-b'
  $o = AQ lease -Purpose 'dead owner with unsaved work'
  Check 'b: seed lease granted on task-1' ($script:code -eq 0 -and (Test-Path (LFile 'task-1'))) $o
  $oldIdB = (Lease 'task-1').leaseId
  $slotB = (Lease 'task-1').path
  Set-OwnerDead 'task-1'
  'dirty' | Set-Content (Join-Path $slotB 'dirty.txt')
  # idle ~0 (< 120) and NOT stale (< 45): the unsaved-work guard must DECLINE the inline takeover.
  $env:AGENTQ_SESSION = 'claimant-b'
  $o = AQ lease -Slot task-1 -Purpose 'must not take the dirty dead slot' -NoWait
  Check 'b: refused (nonzero exit), slot not taken' ($script:code -ne 0) "exit=$($script:code) :: $o"
  Check 'b: the dead-owner record survives' ((Lease 'task-1').leaseId -eq $oldIdB) "id=$((Lease 'task-1').leaseId)"
  Check 'b: no lease-dead-takeover for the dirty dead slot' (@(Journal 'lease-dead-takeover' | Where-Object { $_.ticket -eq $oldIdB }).Count -eq 0) (@(Journal 'lease-dead-takeover') | ConvertTo-Json -Compress)

  # ------------------------------ (c) LIVE owner (real Start-Sleep child) -> refused
  Clear-Leases
  $env:AGENTQ_SESSION = 'owner-live-c'
  $o = AQ lease -Purpose 'live owner'
  Check 'c: seed lease granted on task-1' ($script:code -eq 0 -and (Test-Path (LFile 'task-1'))) $o
  $oldIdC = (Lease 'task-1').leaseId
  $sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -WindowStyle Hidden -PassThru
  $pst = $null
  for ($i = 0; $i -lt 20 -and -not $pst; $i++) { $pst = try { (Get-Process -Id $sleeper.Id -ErrorAction Stop).StartTime.ToUniversalTime() } catch { $null }; if (-not $pst) { Start-Sleep -Milliseconds 100 } }
  Check 'c: sleeper process is live' ([bool]$pst -and @(Get-Process -Id $sleeper.Id -ErrorAction SilentlyContinue).Count -ge 1) "pid=$($sleeper.Id)"
  Set-OwnerLive 'task-1' $sleeper.Id $pst.ToString('o')
  $env:AGENTQ_SESSION = 'claimant-c'
  $o = AQ lease -Slot task-1 -Purpose 'must not take a live slot' -NoWait
  Check 'c: live owner -> refused (nonzero exit)' ($script:code -ne 0) "exit=$($script:code) :: $o"
  Check 'c: the live-owner record survives' ((Lease 'task-1').leaseId -eq $oldIdC) "id=$((Lease 'task-1').leaseId)"
  Check 'c: no lease-dead-takeover for the live slot' (@(Journal 'lease-dead-takeover' | Where-Object { $_.ticket -eq $oldIdC }).Count -eq 0) (@(Journal 'lease-dead-takeover') | ConvertTo-Json -Compress)
} finally {
  Pop-Location
  if ($sleeper) { Stop-Process -Id $sleeper.Id -Force -ErrorAction SilentlyContinue }
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_AGENT_LIMIT', 'AGENTQ_NO_PRUNE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
"checks: $pass passed, $fail failed"
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL PASS'; exit 0 }
