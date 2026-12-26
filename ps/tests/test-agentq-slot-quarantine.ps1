# B2 (2026-12-24, ADR 0017): a slot whose lease ended UNDER its holder while its tree held uncommitted work is
# QUARANTINED - never handed to a new lease - until its holder takes it back, the tree is clean, `agentq recover`
# restored the work elsewhere, an operator lifts it, or it is provably abandoned (slotQuarantineMaxHours, backed up).
#   2026-12-24 07:15-07:17Z codai/task-10 failed three leases in 80 s ("Your local changes ... translate.ts would be
#   overwritten by checkout") while WS9 kept writing there after its 07:11Z break, and WS7's lands stalled.
#   codai/scratch-1 - an EMPTY directory since 2026-12-21 - failed 7 leases of 4 sessions the same day ("no valid HEAD").
#   Q1  a deliberate break of a dirty slot quarantines it for the holder (journal slot-quarantine with the backup ref);
#   Q2  an unnamed lease skips it (slot-quarantine-skip) and the tree is untouched;
#   Q3  a lease that NAMES it is refused (exit 3) and the message says QUARANTINED;
#   Q4  status (text + JSON), who and `agentq quarantine` show it;
#   Q5  the holder is told, with the command that takes it back;
#   Q6  the holder's own lease hands it back AS IT IS (no backup round-trip, no reset) and lifts the quarantine;
#   Q7  an empty slot directory (no .git) is set up, not refused (the scratch-1 class);
#   Q8  a sweep expiry of a dirty stale lease quarantines it too; `-Lift` needs -Reason, and is refused while the tree
#       is being written;
#   Q9  `recover -Apply` of its backup into another slot lifts it (after a fresh backup);
#   Q10 an abandoned quarantine (record and tree untouched past slotQuarantineMaxHours) is lifted, backed up first;
#   Q11 `quarantine -Lift -Reason` lifts it by hand, backs up first, and tells the holder;
#   Q12 a lease that NAMES a slot no lease can set up (a broken tree with files in it) is refused before any setup and
#       the slot is quarantined as BROKEN, files kept: no lease ever fails on it, and the next one is refused too;
#   Q13 a holder agentq judged GONE (stale) whose tree nobody has written for slotFreshWorkMin is NOT quarantined:
#       it is taken over as before - backed up first (the ref is proven to hold the work), journalled with the ref;
#   Q14 an UNNAMED lease skips broken trees it was never told about (files without .git; a standalone clone, which
#       reads as a clean tree) and gets a working slot; both are quarantined as BROKEN and stay out (status shows it).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqsq-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:CODAI_WT_ROOT = Join-Path $tmp 'wt'; $env:CODAI_GH_ROOT = Join-Path $tmp 'gh'
foreach ($g in 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_PRUNE', 'AGENTQ_NO_FETCH', 'AGENTQ_NO_AGENT_LIMIT') { Set-Item "Env:$g" '1' }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
foreach ($v in 'AGENTQ_CHAT_ID', 'AGENTQ_SYSTEM_HOME', 'AGENTQ_OWNER_PID', 'AGENTQ_NO_SLOT_WRITER_CHECK', 'AGENTQ_SUBAGENT_PARENT') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$harness = @('COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID')
$savedHarness = @{}
foreach ($h in $harness) { $savedHarness[$h] = [Environment]::GetEnvironmentVariable($h); Remove-Item "Env:$h" -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":6,"minFreeCommitGB":0,"scratchIdleMin":900,"slotFreshWorkMin":30,"fairShare":{"enabled":false}}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function As([string]$s, $ownerPid = $PID) { $env:AGENTQ_SESSION = $s; $env:AGENTQ_OWNER_PID = "$ownerPid" }
function LeaseJson([string]$out) { $j = @($out -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1); if ($j.Count) { try { return ($j[0] | ConvertFrom-Json) } catch { } }; $null }
function DocJson([string]$out) { $i = $out.IndexOf('{'); if ($i -lt 0) { return $null }; try { $out.Substring($i) | ConvertFrom-Json } catch { $null } }
function LeaseFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\repo\$slot.json" }
function QFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\repo\$slot.quarantine" }
function Read-QRec([string]$slot) { $f = QFile $slot; if (Test-Path -LiteralPath $f) { try { return (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json) } catch { } }; $null }
function SlotPath([string]$slot) { Join-Path $env:CODAI_WT_ROOT "repo\$slot" }
function Backdate([string]$f, [double]$min) { if (-not (Test-Path -LiteralPath $f)) { [IO.File]::WriteAllText($f, '') }; [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddMinutes(-$min)) }
function Park([string]$slot, [double]$min) { $lf = LeaseFile $slot; foreach ($s in '.hb', '.work', '.chat') { if ($s -eq '.hb' -or (Test-Path -LiteralPath "$lf$s")) { Backdate "$lf$s" $min } } }
# Every file of the slot's uncommitted work aged $min minutes (nobody is writing there any more).
function AgeWork([string]$slot, [double]$min) { foreach ($f in @(Get-ChildItem -LiteralPath (SlotPath $slot) -File -Force | Where-Object { $_.Name -ne '.git' })) { [IO.File]::SetLastWriteTimeUtc($f.FullName, [DateTime]::UtcNow.AddMinutes(-$min)) } }
function Journal([string]$event) { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $event }) }
function SlotJournal([string]$event, [string]$slot) { @(Journal $event | Where-Object { "$($_.resource)" -eq "slot:repo:$slot" }) }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
$dead = 999999   # never a Windows pid (not a multiple of 4): an owner that is dead for the whole run - an exited
                 # child's pid is recycled within minutes, and a recycled pid reads as a LIVE owner (procStart unknown)
# The scratch-1 shape: the slot directory exists, holds nothing but node_modules, and is not a worktree.
New-Item -ItemType Directory -Force (Join-Path (SlotPath 'task-3') 'node_modules') | Out-Null
Push-Location $repo
try {
  Check 'Q0 fixture: the holder''s owner pid is not a live process' (-not (Get-Process -Id $dead -ErrorAction SilentlyContinue))
  # ---- Q0/Q1: the holder works in task-1, then its lease is broken under it with the work still in the tree
  As 'qh' $dead
  $l1 = LeaseJson (AQ lease -Purpose 'holder work' -Json)
  Check 'Q0 the holder leased task-1' ($l1 -and $l1.slot -eq 'task-1') ''
  [IO.File]::WriteAllText((Join-Path $l1.path 'a.txt'), "holder edit`n")
  [IO.File]::WriteAllText((Join-Path $l1.path 'wip-qh.txt'), "holder wip`n")
  As 'qx'
  $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId -ForceLive -Reason 'deliberate break (test)'
  $q1 = @(SlotJournal 'slot-quarantine' 'task-1')
  Check 'Q1a the break goes through (exit 0)' ($code -eq 0) $o
  Check 'Q1b the slot is QUARANTINED for its holder, with the break''s backup ref' ($q1.Count -eq 1 -and "$($q1[0].holderSession)" -eq 'qh' -and "$($q1[0].ref)" -match '^refs/backup/wt/repo/task-1/' -and (Test-Path -LiteralPath (QFile 'task-1'))) ($q1 | ConvertTo-Json -Compress)
  Check 'Q1c the tree still holds the work' (((Get-Content -LiteralPath (Join-Path $l1.path 'a.txt') -Raw) -match 'holder edit') -and (Test-Path -LiteralPath (Join-Path $l1.path 'wip-qh.txt')))
  $bk1 = (Journal 'backup').Count

  # ---- Q2/Q3: never handed to anyone else
  As 'qy'
  $o = AQ lease -Purpose 'other work' -Json
  $l2 = LeaseJson $o
  Check 'Q2a an unnamed lease skips the quarantined slot (gets task-2)' ($l2 -and $l2.slot -eq 'task-2') $o
  Check 'Q2b ... journals the skip, and the work is untouched' ((SlotJournal 'slot-quarantine-skip' 'task-1').Count -ge 1 -and ((Get-Content -LiteralPath (Join-Path $l1.path 'a.txt') -Raw) -match 'holder edit')) ''
  As 'qz'
  $o = AQ lease -Slot task-1 -Purpose 'named' -NoWait -Json
  Check 'Q3 a lease that NAMES the quarantined slot is refused (exit 3, says QUARANTINED)' ($code -eq 3 -and $o -match 'QUARANTINED' -and ((Get-Content -LiteralPath (Join-Path $l1.path 'a.txt') -Raw) -match 'holder edit')) "exit=$code :: $o"

  # ---- Q4: visible everywhere
  $o = AQ status -All
  Check 'Q4a status shows == SLOT QUARANTINE with the slot and its holder' ($o -match '== SLOT QUARANTINE' -and $o -match 'repo/task-1' -and $o -match 'qh') $o
  $st = DocJson (AQ status -All -Json)
  $sq = @($st.slotQuarantine | Where-Object { $_.slot -eq 'task-1' })
  Check 'Q4b status -Json lists it under slotQuarantine' ($sq.Count -eq 1 -and "$($sq[0].holderSession)" -eq 'qh' -and @($sq[0].dirty).Count -ge 2) ($st.slotQuarantine | ConvertTo-Json -Compress)
  $o = AQ who
  Check 'Q4c who lists it' ($o -match 'QUARANTINED repo/task-1') $o
  $o = AQ quarantine
  Check 'Q4d agentq quarantine lists it with the take-back command' ($o -match 'repo/task-1\s+QUARANTINED' -and $o -match 'agentq lease -Repo repo -Slot task-1') $o

  # ---- Q5/Q6: the holder is told, and takes it back AS IT IS
  As 'qh' $dead
  $o = AQ who
  Check 'Q5 the holder is told: the work is still in the tree, with the take-back command' ($o -match 'QUARANTINED for you|STILL IN THAT TREE' -and $o -match 'agentq lease -Repo repo -Slot task-1') $o
  $o = AQ lease -Slot task-1 -Purpose 'take it back' -Json
  $l1b = LeaseJson $o
  Check 'Q6a the holder gets task-1 back, marked as a hand-back' ($l1b -and $l1b.slot -eq 'task-1' -and $l1b.handBack -eq $true) $o
  Check 'Q6b ... AS IT IS: the edit and the untracked file are still there' (((Get-Content -LiteralPath (Join-Path $l1.path 'a.txt') -Raw) -match 'holder edit') -and (Test-Path -LiteralPath (Join-Path $l1.path 'wip-qh.txt'))) ''
  Check 'Q6c ... the quarantine is lifted (journalled) and no backup round-trip was made' (-not (Test-Path -LiteralPath (QFile 'task-1')) -and (SlotJournal 'slot-quarantine-lift' 'task-1').Count -eq 1 -and (Journal 'backup').Count -eq $bk1) "backups=$((Journal 'backup').Count) was $bk1"

  # ---- Q7: the scratch-1 class - an empty slot directory is set up, not refused
  As 'qe'
  $o = AQ lease -Slot task-3 -Purpose 'empty dir' -Json
  $l3 = LeaseJson $o
  Check 'Q7a a lease of an empty slot directory succeeds (no "no valid HEAD")' ($code -eq 0 -and $l3 -and $l3.slot -eq 'task-3' -and (Test-Path -LiteralPath (Join-Path (SlotPath 'task-3') 'a.txt'))) "exit=$code :: $o"
  Check 'Q7b ... and no lease-failed was journalled for it' ((SlotJournal 'lease-failed' 'task-3').Count -eq 0) ''
  $o = AQ unlease -Repo $l3.path -LeaseId $l3.leaseId
  Check 'Q7c fixture: task-3 released clean by its holder' ($code -eq 0) $o

  # ---- Q8: a sweep expiry of a dirty, stale lease quarantines too
  Park 'task-1' 150   # dead owner, untouched 150 min > leaseOwnerGoneIdleMin 120: past the unsaved-work guard
  As 'qs'
  $o = AQ sweep
  $q8 = @(SlotJournal 'slot-quarantine' 'task-1')
  $exp = @(SlotJournal 'lease-expire' 'task-1')
  Check 'Q8a the sweep expires the stale lease and quarantines the dirty slot for qh' ($exp.Count -eq 1 -and $q8.Count -eq 2 -and "$($q8[-1].holderSession)" -eq 'qh' -and (Test-Path -LiteralPath (QFile 'task-1'))) "expire=$($exp.Count) quarantine=$($q8.Count) :: $o"
  As 'qo'
  $o = AQ quarantine -Repo repo -Slot task-1 -Lift
  Check 'Q8b -Lift without -Reason is a usage error (exit 2)' ($code -eq 2) "exit=$code :: $o"
  $o = AQ quarantine -Repo repo -Slot task-1 -Lift -Reason 'try while it is written'
  Check 'Q8c -Lift is refused while the tree was written within slotFreshWorkMin (exit 3)' ($code -eq 3 -and $o -match 'still working' -and (Test-Path -LiteralPath (QFile 'task-1'))) "exit=$code :: $o"

  # ---- Q9: recover -Apply of its backup into another slot lifts it
  AgeWork 'task-1' 60
  As 'qy'
  $ref = "$($exp[0].ref)"
  $o = AQ recover -Repo repo -Ref $ref -To $l2.path -Apply
  Check 'Q9a recover restores the work into the caller''s own slot' ($code -eq 0 -and ((Get-Content -LiteralPath (Join-Path $l2.path 'a.txt') -Raw) -match 'holder edit')) "exit=$code ref=$ref :: $o"
  Check 'Q9b ... and lifts the quarantine of the slot it came from (journalled)' ($o -match 'lifted the quarantine of repo/task-1' -and -not (Test-Path -LiteralPath (QFile 'task-1')) -and (SlotJournal 'slot-quarantine-lift' 'task-1').Count -eq 2) $o

  # ---- Q10: an abandoned quarantine is lifted, backed up first (slotQuarantineMaxHours, default 6)
  $rec = [ordered]@{ repo = 'repo'; slot = 'task-1'; path = (SlotPath 'task-1'); since = [DateTime]::UtcNow.AddHours(-7).ToString('o'); cause = 'fixture: a lease that ended 7 h ago'; ref = ''; holderSession = 'qgone'; chat = ''; leaseId = 'gone0001'; purpose = 'gone'; branch = ''; by = 'fixture'; at = [DateTime]::UtcNow.AddHours(-7).ToString('o'); dirty = @('M a.txt') }
  [IO.File]::WriteAllText((QFile 'task-1'), ($rec | ConvertTo-Json -Compress))
  AgeWork 'task-1' 420
  $bk10 = (Journal 'backup').Count
  As 'qv'
  $o = AQ lease -Slot task-1 -Purpose 'after the valve' -Json
  $l10 = LeaseJson $o
  $lift10 = @(SlotJournal 'slot-quarantine-lift' 'task-1' | Where-Object { "$($_.reason)" -match 'abandoned' })
  Check 'Q10a an abandoned quarantine is lifted (journalled abandoned) and the slot is leased' ($l10 -and $l10.slot -eq 'task-1' -and $lift10.Count -eq 1) "exit=$code :: $o"
  Check 'Q10b ... after its tree was backed up (a backup ref on the lift, and before the reset)' ("$($lift10[0].ref)" -match '^refs/backup/wt/repo/task-1/' -and (Journal 'backup').Count -ge $bk10 + 1) ($lift10 | ConvertTo-Json -Compress)

  # ---- Q11: lifted by hand, backed up first, and the holder is told
  As 'qm'
  $l11 = LeaseJson (AQ lease -Slot task-3 -Purpose 'to be lifted' -Json)
  Check 'Q11 fixture: qm holds task-3' ($l11 -and $l11.slot -eq 'task-3') ''
  [IO.File]::WriteAllText((Join-Path $l11.path 'wip-qm.txt'), "qm wip`n")
  As 'qx'
  $null = AQ unlease -Repo $l11.path -LeaseId $l11.leaseId -ForceLive -Reason 'break qm (test)'
  Check 'Q11a fixture: task-3 is quarantined for qm' (Test-Path -LiteralPath (QFile 'task-3')) ''
  AgeWork 'task-3' 60
  As 'qop'
  $o = AQ quarantine -Repo repo -Slot task-3 -Lift -Reason 'qm finished elsewhere'
  $lift11 = @(SlotJournal 'slot-quarantine-lift' 'task-3')
  Check 'Q11b quarantine -Lift -Reason lifts it, saying where the tree was saved' ($code -eq 0 -and $o -match 'lifted the quarantine of repo/task-3' -and -not (Test-Path -LiteralPath (QFile 'task-3')) -and $lift11.Count -eq 1 -and "$($lift11[0].ref)" -match '^refs/backup/wt/repo/task-3/') "exit=$code :: $o"
  As 'qm'
  $o = AQ who
  Check 'Q11c the holder is told the quarantine was lifted, with the backup ref' ($o -match 'quarantine of repo/task-3' -and $o -match 'was lifted' -and $o -match 'refs/backup/wt/repo/task-3/') $o

  # ---- Q12: a slot no lease can set up is refused up front and quarantined as BROKEN, never handed out
  $gf = Join-Path (SlotPath 'task-3') '.git'
  [IO.File]::SetAttributes($gf, [IO.FileAttributes]::Normal)
  [IO.File]::WriteAllText($gf, "gitdir: $tmp\no-such-gitdir`n")
  [IO.File]::WriteAllText((Join-Path (SlotPath 'task-3') 'keep-me.txt'), 'unique-content-12345')
  As 'qf'
  $o = AQ lease -Slot task-3 -Purpose 'broken tree' -Json
  Check 'Q12a a lease that NAMES a broken tree is refused before any setup (exit 3, BROKEN and why) - no lease fails on it' ($code -eq 3 -and $o -match 'BROKEN' -and $o -match 'gitdir that is gone' -and (SlotJournal 'lease-failed' 'task-3').Count -eq 0) "exit=$code :: $o"
  Check 'Q12b ... and the slot is quarantined, the files kept' ((Test-Path -LiteralPath (QFile 'task-3')) -and (Test-Path -LiteralPath (Join-Path (SlotPath 'task-3') 'keep-me.txt'))) ''
  As 'qg'
  $o = AQ lease -Slot task-3 -Purpose 'next one' -NoWait -Json
  Check 'Q12c the next lease is refused as QUARANTINED, and still no lease failed on it' ($code -eq 3 -and $o -match 'QUARANTINED' -and (SlotJournal 'lease-failed' 'task-3').Count -eq 0) "exit=$code :: $o"
  $o = AQ quarantine -Repo repo -Slot task-3 -Lift -Reason 'try to lift a broken tree'
  Check 'Q12d a broken tree is never lifted blind: the backup must come first (exit 3, kept)' ($code -eq 3 -and $o -match 'NOT lifted' -and (Test-Path -LiteralPath (QFile 'task-3'))) "exit=$code :: $o"

  # ---- Q13: a holder agentq judged GONE whose tree nobody has written for a while is taken over as before
  AgeWork 'task-2' 60
  Park 'task-2' 400   # untouched past leaseMaxIdleMin (360): stale, whatever the owner pid says
  As 'qs2'
  $o = AQ sweep
  Check 'Q13a the stale lease is expired, and its long-untouched dirty tree is NOT quarantined' ((SlotJournal 'lease-expire' 'task-2').Count -eq 1 -and (SlotJournal 'slot-quarantine' 'task-2').Count -eq 0 -and -not (Test-Path -LiteralPath (QFile 'task-2'))) $o
  As 'qn'
  $o = AQ lease -Slot task-2 -Purpose 'take over an abandoned slot' -Json
  $l13 = LeaseJson $o
  $tk13 = @(SlotJournal 'lease-takeover' 'task-2')
  $ref13 = if ($tk13.Count) { "$($tk13[-1].ref)" } else { '' }
  # The tree itself may be LEFT AS IT IS: its HEAD is already the lease base, and Initialize-Slot's reuse fast path
  # (-Preserve, unchanged by B2) does not reset such a tree. What the takeover owes the displaced work is the PROOF.
  $saved13 = if ($ref13) { (@(git -C $repo show "${ref13}:wip-qh.txt" 2>$null) -join "`n") } else { '' }
  Check 'Q13b the next lease takes it over after a proven backup that holds the displaced work, journalled with the ref (the take-over contract)' ($code -eq 0 -and $l13 -and $l13.slot -eq 'task-2' -and $ref13 -match '^refs/backup/wt/repo/task-2/' -and $saved13 -match 'holder wip') "exit=$code ref=$ref13 saved=$saved13 :: $o"

  # ---- Q14: an UNNAMED lease skips broken trees nobody was told about, and gets a slot it can work in
  # scratch-1: files but no .git. scratch-2: a standalone clone - it reads as a CLEAN tree, so the release engine never
  # quarantined it and every lease handed it failed ("not a worktree of <main>"). Both untouched for an hour, so the
  # fresh-work rule (someone still writing there) is not what keeps them out.
  $s1 = SlotPath 'scratch-1'; $s2 = SlotPath 'scratch-2'
  New-Item -ItemType Directory -Force $s1 | Out-Null
  [IO.File]::WriteAllText((Join-Path $s1 'stray.txt'), 'stray-content-14')
  git init -q -b main $s2
  [IO.File]::WriteAllText((Join-Path $s2 'clone.txt'), 'clone-content-14'); git -C $s2 add -A; git -C $s2 commit -qm 'a standalone clone'
  AgeWork 'scratch-1' 60; AgeWork 'scratch-2' 60
  As 'qb'
  $o = AQ lease -Role scratch -Purpose 'unnamed scratch' -NoWait -Json
  $l14 = LeaseJson $o
  $failed14 = (SlotJournal 'lease-failed' 'scratch-1').Count + (SlotJournal 'lease-failed' 'scratch-2').Count
  Check 'Q14a an unnamed lease skips both broken trees and gets scratch-3 - no lease fails on them' ($code -eq 0 -and $l14 -and $l14.slot -eq 'scratch-3' -and $failed14 -eq 0) "exit=$code failed=$failed14 :: $o"
  $qb1 = Read-QRec 'scratch-1'; $qb2 = Read-QRec 'scratch-2'
  Check 'Q14b ... both are quarantined as BROKEN (journalled slot-broken), their files kept' ("$($qb1.cause)" -match '^BROKEN: .*no \.git' -and "$($qb2.cause)" -match '^BROKEN: .*\.git DIRECTORY' -and (SlotJournal 'slot-broken' 'scratch-1').Count -eq 1 -and (SlotJournal 'slot-broken' 'scratch-2').Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $s1 'stray.txt')) -and (Test-Path -LiteralPath (Join-Path $s2 'clone.txt'))) "q1=$($qb1.cause) q2=$($qb2.cause)"
  $o = AQ unlease -Repo $l14.path -LeaseId $l14.leaseId
  As 'qb2'
  $o = AQ lease -Role scratch -Purpose 'unnamed scratch again' -NoWait -Json
  $l14b = LeaseJson $o
  Check 'Q14c the clean standalone clone is not lifted as "clean": the next unnamed lease gets scratch-3 again, both stay quarantined' ($code -eq 0 -and $l14b -and $l14b.slot -eq 'scratch-3' -and (Test-Path -LiteralPath (QFile 'scratch-1')) -and (Test-Path -LiteralPath (QFile 'scratch-2')) -and (SlotJournal 'slot-quarantine-lift' 'scratch-2').Count -eq 0) "exit=$code :: $o"
  $o = AQ status
  Check 'Q14d status shows the broken slots as BROKEN' ($o -match 'scratch-1[^\r\n]*BROKEN' -and $o -match 'scratch-2[^\r\n]*BROKEN') $o
} finally {
  Pop-Location
  foreach ($h in $harness) { if ($savedHarness[$h]) { [Environment]::SetEnvironmentVariable($h, $savedHarness[$h]) } else { Remove-Item "Env:$h" -ErrorAction SilentlyContinue } }
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
