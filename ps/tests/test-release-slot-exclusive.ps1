<#
.SYNOPSIS
  `agentq lease -Role release -Exclusive`: two deploy TARGETS of one repo carry SEPARATE tickets
  (deploy:auth, deploy:pay - so they do NOT exclude each other) but they all reset the SAME release
  worktree, so a second deploy that is handed the slot a sibling is running in kills it with
  `Deploy refused: checkout is not at <sha> (DEPLOY_SHA). Run via deploy-clean.ps1.` - a ~25 min race
  observed 2026-11-29, won back only by luck on a retry.

  The deploy/land queues were NOT at fault (land is a separate cap-1 FIFO): it was the D5 "reuse before
  renting", which hands a session the CLEAN slot it already holds. A release slot is CLEAN the moment
  its deploy has checked out, so a second deploy's lease call returned the SAME slot and its
  `reset --hard` moved HEAD out from under the first.

  The fix is per-SLOT exclusivity, keyed by the slot the caller receives:
    * -Exclusive never reuses a slot this session already holds, and
    * never takes a slot whose holder is still ALIVE (an idle holder has not gone).
  The caller then gets ANOTHER release slot (release-2) or WAITS, and the refusal names the holder.

    test-release-slot-exclusive.ps1 [-Bin <ps\bin>] [-Hooks <ps\hooks>]

  MUTATION detectors (each case is the one that goes red; proven on scratch copies):
    * drop `-not $Exclusive` from the reuse guard in Invoke-Lease -> A2, C1, B1/B2, B3 red;
    * drop the alive-guard line in New-Lease -> C1 red;
    * drop `-Exclusive` from the lease call in deploy-clean.ps1 -> the wiring case red;
    * drop the 'exclusive' parser case in agentq.ps1 -> A1 red (an unknown flag is a hard exit 2).
#>
param(
  [string]$Bin = (Join-Path $PSScriptRoot '..\bin'),
  [string]$Hooks = (Join-Path $PSScriptRoot '..\hooks')
)
$ErrorActionPreference = 'Stop'
$Bin = (Resolve-Path $Bin).Path; $Hooks = (Resolve-Path $Hooks).Path
$Aq = Join-Path $Bin 'agentq.ps1'; $Deploy = Join-Path $Hooks 'deploy-clean.ps1'
$fx = Join-Path $env:TEMP ('relslot-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:CODAI_WT_ROOT = "$fx\.wt"; $env:AGENTQ_HOME = "$fx\coord"
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_SESSION = 'relslot-test'; $env:AGENTQ_BIN = $Bin
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }
function Run { $o = @(& pwsh -NoProfile @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# ONE release-role lease; returns its exit code, the raw output and the parsed -Json record (if any).
function Lease([string]$repo, [string]$purpose, [string[]]$extra = @()) {
  $a = @('-File', $Aq, 'lease', '-Repo', $repo, '-Role', 'release', '-Purpose', $purpose, '-Json') + @($extra)
  $o = Run @a
  $j = $null
  try { $j = $o -split "`r?`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json } catch { $j = $null }
  [pscustomobject]@{ Code = $script:code; Out = $o; Json = $j }
}
# A minimal fixture per fixture-root, so the same repo LEAF name is fine (each root has its own
# AGENTQ_HOME) and the release pool size is decided by that root's own config file.
function NewFixture([string]$root, [string]$cfg) {
  New-Item -ItemType Directory -Force "$root\remote.git", "$root\repo" | Out-Null
  git -C "$root\remote.git" init -q --bare -b main
  git -C "$root\repo" init -q -b main; git -C "$root\repo" config user.email t@t; git -C "$root\repo" config user.name t
  'x' | Set-Content "$root\repo\a.txt"; git -C "$root\repo" add a.txt; git -C "$root\repo" commit -q -m init
  git -C "$root\repo" remote add origin "$root\remote.git"; git -C "$root\repo" push -q -u origin main 2>$null
  Set-Content "$root\cfg.json" $cfg
}
function Use([string]$root) { $env:CODAI_WT_ROOT = "$root\.wt"; $env:AGENTQ_HOME = "$root\coord"; $env:AGENTQ_CONFIG = "$root\cfg.json" }
function LeaseRecord([string]$root) { Get-Content "$root\coord\leases\repo\release.json" -Raw | ConvertFrom-Json }
# Backdate a lease's heartbeat so its slot reads IDLE past the bound (the thresholds the fixture config sets
# to 1 min), which is what makes a lease STALE - the only thing either half of the guard turns on.
function Age-Lease([string]$root, [int]$min) { (Get-Item -LiteralPath "$root\coord\leases\repo\release.json.hb").LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-$min) }
# Comments are stripped before a wiring assertion: a rule text that MENTIONS the flag must not satisfy
# (or break) the check that the CODE passes it.
function Remove-PsComments([string]$text) {
  $t = [regex]::Replace($text, '(?s)<#.*?#>', '')
  @($t -split "`r?`n" | Where-Object { "$_".TrimStart() -notmatch '^#' }) -join "`n"
}
try {
  # ---- fixture A: ONE release slot, holder = THIS session -> the reuse half of the guard -------------
  $a = "$fx\a"; NewFixture $a '{"minFreeCommitGB":0,"taskSlotsPerRepo":8}'
  Use $a
  $r1 = Lease "$a\repo" 'deploy auth' @('-Exclusive', '-OwnerPid', "$PID")
  Check 'A1 the first exclusive deploy owns the release slot' ($r1.Code -eq 0 -and $r1.Json -and $r1.Json.slot -eq 'release' -and -not $r1.Json.reused) $r1.Out
  $head1 = "$(git -C "$a\.wt\repo\release" rev-parse HEAD)".Trim()
  $rec1 = LeaseRecord $a

  # The holder is CLEAN and belongs to this very session, so without exclusivity the D5 reuse hands it
  # back - the exact 2026-11-29 clobber. It must be refused instead.
  $r2 = Lease "$a\repo" 'deploy pay' @('-Exclusive', '-OwnerPid', "$PID", '-TimeoutMin', '0')
  Check 'A2 a second exclusive deploy is REFUSED while the holder lives (NOT reused)' ($r2.Code -eq 3 -and $null -eq $r2.Json) "exit=$($r2.Code) $($r2.Out)"
  Check 'A2 ... and the refusal names the holder and its slot' ($r2.Out -match 'release' -and $r2.Out -match 'deploy auth') $r2.Out
  $rec1b = LeaseRecord $a
  $head1b = "$(git -C "$a\.wt\repo\release" rev-parse HEAD)".Trim()
  Check 'A2 ... the held lease is untouched' ($rec1b.leaseId -eq $rec1.leaseId -and "$($rec1b.created)" -eq "$($rec1.created)") "$($rec1b.leaseId) vs $($rec1.leaseId)"
  Check 'A2 ... and its worktree was not reset (HEAD unchanged)' ($head1b -eq $head1) "HEAD $head1b vs $head1"

  # The flag waits, it does not deadlock: once the holder releases, the slot is granted.
  $null = Run -File $Aq unlease -Repo "$a\.wt\repo\release" -LeaseId $rec1.leaseId
  $r4 = Lease "$a\repo" 'deploy later' @('-Exclusive', '-OwnerPid', "$PID")
  Check 'A3 once the holder releases, an exclusive deploy takes the freed release slot' ($r4.Code -eq 0 -and $r4.Json -and $r4.Json.slot -eq 'release') $r4.Out

  # ---- fixture B: TWO release slots -> concurrent deploys get SEPARATE worktrees --------------------
  $b = "$fx\b"; NewFixture $b '{"minFreeCommitGB":0,"taskSlotsPerRepo":8,"releaseSlots":{"repo":2}}'
  Use $b
  $q1 = Lease "$b\repo" 'deploy auth' @('-Exclusive', '-OwnerPid', "$PID")
  $q2 = Lease "$b\repo" 'deploy pay' @('-Exclusive', '-OwnerPid', "$PID")
  Check 'B1/B2 two exclusive deploys get DISTINCT release slots (never one shared worktree)' ($q1.Code -eq 0 -and $q2.Code -eq 0 -and $q1.Json.slot -ne $q2.Json.slot) "slot1=$($q1.Json.slot) slot2=$($q2.Json.slot)"
  Check 'B1/B2 ... and both come from the release pool (release / release-2)' (@('release', 'release-2') -contains $q1.Json.slot -and @('release', 'release-2') -contains $q2.Json.slot) "slot1=$($q1.Json.slot) slot2=$($q2.Json.slot)"
  $q3 = Lease "$b\repo" 'deploy gateway' @('-Exclusive', '-OwnerPid', "$PID", '-TimeoutMin', '0')
  Check 'B3 a THIRD deploy is refused and the message names BOTH holders' ($q3.Code -eq 3 -and $q3.Out -match 'deploy auth' -and $q3.Out -match 'deploy pay') "exit=$($q3.Code) $($q3.Out)"

  # ---- fixture C: the alive half of the guard ------------------------------------------------------
  # The holder is a process THIS test starts, so the fixture can prove both halves on one slot: REFUSED
  # while that process lives (C1), TAKEN once it is gone (C2). The holder's session is deliberately
  # FOREIGN: Renew-ForSession touches the heartbeat of every lease of the CALLER's session, which would
  # keep resetting the idle clock this fixture needs to age.
  $c = "$fx\c"; NewFixture $c '{"minFreeCommitGB":0,"taskSlotsPerRepo":8,"leaseOwnerIdleMin":1,"leaseIdleMin":1,"leaseMaxIdleMin":360,"leaseOwnerGoneIdleMin":120}'
  $holder = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 600' -PassThru -WindowStyle Hidden
  Use $c
  $env:AGENTQ_SESSION = 'relslot-holder'
  $c0 = Lease "$c\repo" 'deploy auth' @('-OwnerPid', "$($holder.Id)")
  $env:AGENTQ_SESSION = 'relslot-test'
  Check 'C0 fixture: the holder leased the release slot' ($c0.Code -eq 0 -and $c0.Json.slot -eq 'release') $c0.Out
  $recC = LeaseRecord $c
  Age-Lease $c 5
  $c1 = Lease "$c\repo" 'deploy pay' @('-Exclusive', '-OwnerPid', "$PID", '-TimeoutMin', '0')
  $recC1 = LeaseRecord $c
  Check 'C1 an idle-but-ALIVE holder is NOT taken over (idle is not gone)' ($c1.Code -eq 3 -and $recC1.leaseId -eq $recC.leaseId) "exit=$($c1.Code) lease $($recC1.leaseId) vs $($recC.leaseId)`n$($c1.Out)"

  # C2 non-vacuity: the SAME slot IS taken once the owner is gone - and with an UNPUSHED commit in the
  # tree neither the "no unsaved work" nor the "gone for leaseOwnerGoneIdleMin (120 min)" half of the
  # dead-owner branch can apply, so the ONLY path that frees it is the STALE one. A green C1 therefore
  # proves something: this fixture really reaches the stale takeover, and only "alive" held it back.
  git -C "$c\.wt\repo\release" commit -q --allow-empty -m 'unpushed work'
  Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 400
  Age-Lease $c 5
  $c2 = Lease "$c\repo" 'deploy gateway' @('-Exclusive', '-OwnerPid', "$PID", '-TimeoutMin', '0')
  $recC2 = LeaseRecord $c
  Check 'C2 control: the same holder GONE -> the stale slot IS taken over (so C1 is not vacuous)' ($c2.Code -eq 0 -and $c2.Json.slot -eq 'release' -and $recC2.leaseId -ne $recC.leaseId) "exit=$($c2.Code) lease $($recC2.leaseId) vs $($recC.leaseId)`n$($c2.Out)"

  # ---- wiring: the real caller must ASK for it -----------------------------------------------------
  # A1/A2/C1 prove the flag is PARSED and honoured (an unparsed flag is a hard exit 2, and a silently
  # ignored one would have reused the slot and exited 0), so the only remaining hole is deploy-clean
  # not passing it at all.
  $deployCode = Remove-PsComments (Get-Content -LiteralPath $Deploy -Raw)
  Check 'deploy-clean leases the release slot with -Exclusive' ($deployCode -match 'lease\s+-Repo\s+\$Root\s+-Role\s+release\s+-Exclusive') 'the deploy-clean release-slot lease call must carry -Exclusive'
} finally {
  if ($holder) { Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue }
  foreach ($v in 'CODAI_WT_ROOT', 'AGENTQ_HOME', 'AGENTQ_SESSION', 'AGENTQ_BIN', 'AGENTQ_CONFIG') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  cmd /c rmdir /s /q "`"$fx`"" 2>$null
}
if ($fails) { Write-Host "$fails FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
