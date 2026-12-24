# Slot take-over safety (2026-11-20 incident): a new lease RESETS the worktree, so the previous holder's
# unsaved work is backed up first - but that backup used to be invisible (the ref was discarded with [void]
# and only expire/break wrote a notice). Consequence: 2026-11-20 21:59 another session leased codai/task-3,
# the work WAS saved to refs/backup/wt/codai/task-3/20261120-215948-8a2e and nobody was told, so the holder
# rebuilt it. This suite proves the four guarantees that close it:
#   1. the take-over prints a note naming the ref+sha and how to restore,
#   2. it is journalled (lease-takeover) and the previous holder is NOTIFIED (its next call shows it),
#   3. the slot history survives the lease record (a later take-over can still name the holder),
#   4. `agentq recover` lists and restores, refuses the shared clone, and never writes another session's slot,
#   5. `recover -Apply` writes ONLY the backup's own change, 3-way (2026-12-19): a slot at a NEWER base keeps
#      the upstream work, a conflict exits 5 naming the path, and the old whole-tree write is -WholeTree only.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqrc-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0,"scratchIdleMin":900}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Age($leaseJson, [int]$min) {
  $hb = "$leaseJson.hb"; [IO.File]::SetLastWriteTimeUtc($hb, [DateTime]::UtcNow.AddMinutes(-$min))
  $l = Get-Content $leaseJson -Raw | ConvertFrom-Json; $l.created = [DateTime]::UtcNow.AddMinutes(-$min - 5).ToString('o'); $l.pid = 999999; $l.procStart = $null
  [IO.File]::WriteAllText($leaseJson, ($l | ConvertTo-Json -Compress))
  $gd = ((Get-Content (Join-Path $l.path '.git') -Raw) -replace '^gitdir:\s*', '').Trim()
  foreach ($n in 'index', 'HEAD', 'logs\HEAD') { $p = Join-Path $gd $n; if (Test-Path $p) { [IO.File]::SetLastWriteTimeUtc($p, [DateTime]::UtcNow.AddMinutes(-$min)) } }
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
Push-Location $repo
try {
  # ---- the holder works in task-1 and has NOT committed
  # DISTINCT chat ids per owner (2026-12-16): with `-Preserve`, a takeover by the SAME chat is deliberately
  # NOT a takeover - the engine keeps the occupant's tree ("LEFT AS IT IS", a copy still backed up) - and this
  # suite's two owners shared one chat (neither set AGENTQ_CHAT_ID, so both resolved the same fallback id) and
  # drove the preserve path it does not mean to test. `owner-A`/`owner-B` are the same person's two SESSIONS on
  # purpose; their chats must differ for "another session takes the slot over" to be true.
  $env:AGENTQ_SESSION = 'owner-A'; $env:AGENTQ_CHAT_ID = 'chat-A'
  $la = (AQ lease -Purpose 'work A' -Json | Select-Object -Last 1 | ConvertFrom-Json)
  Check '0 slot leased' ($la.slot -eq 'task-1' -and (Test-Path $la.path)) ($la | ConvertTo-Json -Compress)
  [IO.File]::WriteAllText((Join-Path $la.path 'wip.txt'), "unsaved work`n")
  $lf = Join-Path $env:AGENTQ_HOME "leases\repo\$($la.slot).json"
  Age $lf 30   # holder gone: the lease is stale, so another session may take the slot
  # ... and so is its tree: nobody has written there since. A tree written seconds ago is a LIVE writer's work,
  # which is quarantined for it instead of taken over (B2, ADR 0017) - not this suite's subject.
  [IO.File]::SetLastWriteTimeUtc((Join-Path $la.path 'wip.txt'), [DateTime]::UtcNow.AddMinutes(-60))

  # ---- another session takes the slot over
  $env:AGENTQ_SESSION = 'owner-B'; $env:AGENTQ_CHAT_ID = 'chat-B'
  $out = AQ lease -Purpose 'work B' -Slot task-1
  Check '1 take-over prints the note' ($out -match 'still held another session') $out
  Check '1 note names the ref' ($out -match 'refs/backup/wt/repo/task-1/') $out
  Check '1 note names the previous holder' ($out -match 'last holder: owner-A') $out
  Check '1 note says how to restore' ($out -match 'agentq recover') $out
  Check '1 note gives the 3-way restore, not the whole-tree checkout' ($out -match '3-way' -and $out -match 'cherry-pick --no-commit') $out
  $ref = ([regex]::Match($out, 'refs/backup/wt/repo/task-1/\S+')).Value
  Check '1 ref captured' ([bool]$ref) $out

  # ---- journalled + slot history survives the lease record
  $jr = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
  Write-Host ("RAW lease-takeover: " + (@(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | Select-String -SimpleMatch 'lease-takeover') -join ''))
  $tk = @($jr | Where-Object { $_.event -eq 'lease-takeover' -and $_.resource -eq "slot:repo:$($ref.Split('/')[4])" })
  Check '2 journalled lease-takeover with the ref' ($tk.Count -ge 1 -and $tk[-1].ref -eq $ref -and $tk[-1].holderSession -eq 'owner-A') ($jr | Where-Object { $_.event -in 'lease-takeover', 'backup' } | ConvertTo-Json -Depth 3)
  $hist = Join-Path $env:AGENTQ_HOME 'slots\repo--task-1.jsonl'
  $hh = @(Get-Content $hist -ErrorAction SilentlyContinue)
  Check '2 slot history file written' ($hh.Count -ge 2) (($hh -join ' | '))
  Check '2 history names the holder and the ref' (($hh -join '') -match 'owner-A' -and ($hh -join '') -match 'refs/backup/wt/repo/task-1/') ($hh -join ' | ')
  Check '2 history records the lease that took over' (($hh -join '') -match '"event":"lease"' -and ($hh -join '') -match '"holder":"owner-B"') ($hh -join ' | ')

  # ---- the previous holder is told (its next agentq call prints the notice)
  $env:AGENTQ_SESSION = 'owner-A'; $env:AGENTQ_CHAT_ID = 'chat-A'
  # `status` is READ-ONLY and does not consume notices (that is the ADR 0009 stage 0 rule) - any verb that
  # does work prints them, which is exactly what a returning holder runs first.
  $st = AQ note -Message 'holder A is back'
  Check '3 previous holder is notified' ($st -match 'NOTICE your lease' -and $st -match 'lease-takeover' -and $st -match [regex]::Escape($ref)) $st
  $st2 = AQ status
  Check '3 the notice is consumed once' (-not ($st2 -match 'NOTICE your lease')) $st2

  # ---- recover: list
  $env:AGENTQ_SESSION = 'owner-B'; $env:AGENTQ_CHAT_ID = 'chat-B'
  $lst = AQ recover -Repo repo -Slot task-1
  Check '4 recover lists the ref' ([bool]$ref -and $lst -match [regex]::Escape($ref)) "ref='$ref' `n$lst"
  Check '4 recover lists the slot history' ($lst -match 'owner-A' -and $lst -match 'who was there') $lst
  # repo-wide listing (no -Slot) must find it too: for-each-ref matches with FNM_PATHNAME, so `<repo>/*`
  # silently returns nothing while `<repo>/<slot>/*` works - the bug this assertion exists for.
  $all = AQ recover -Repo repo
  Check '4 recover without -Slot lists it' ($all -match [regex]::Escape($ref)) $all
  Check '4 recover without -Slot is not empty' (-not ($all -match 'no backups for')) $all

  # ---- recover: preview writes nothing
  $sc = (AQ lease -Role scratch -Purpose 'recover target' -Json | Select-Object -Last 1 | ConvertFrom-Json)
  Check '4 scratch slot leased' (Test-Path $sc.path) ($sc | ConvertTo-Json -Compress)
  $prev = AQ recover -Repo repo -Ref $ref -To $sc.path
  Check '4 preview writes nothing' ($prev -match 'dry run' -and -not (Test-Path (Join-Path $sc.path 'wip.txt'))) $prev

  # ---- recover: refuses the shared clone
  $bad = AQ recover -Repo repo -Ref $ref -To $repo -Apply
  Check '4 refuses the shared clone' ($script:code -ne 0 -and $bad -match 'SHARED clone') "exit=$($script:code) $bad"

  # ---- recover: restore, and the file is back with its content
  $ap = AQ recover -Repo repo -Ref $ref -To $sc.path -Apply
  $restored = Join-Path $sc.path 'wip.txt'
  Check '4 restore applies' (Test-Path $restored) "$ap (slot=$($sc.path))"
  if (Test-Path $restored) { Check '4 restored content matches' ((Get-Content $restored -Raw).Trim() -eq 'unsaved work') (Get-Content $restored -Raw) }
  $rjr = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ } | Where-Object { $_.event -eq 'recover' })
  Check '4 restore journalled' ($rjr.Count -ge 1 -and $rjr[-1].sha) ($rjr | ConvertTo-Json -Depth 3)

  # ---- recover: refuses a slot leased by another live session
  $env:AGENTQ_SESSION = 'someone-else'; $env:AGENTQ_CHAT_ID = 'chat-X'
  $oth = AQ recover -Repo repo -Ref $ref -To $sc.path -Apply
  Check '4 refuses another session slot' ($script:code -ne 0 -and $oth -match 'leased by owner-B') "exit=$($script:code) $oth"

  # ---- a lease on a CLEAN, pushed slot must NOT claim a take-over
  $env:AGENTQ_SESSION = 'owner-C'
  $lc = (AQ lease -Purpose 'clean' -Json | Select-Object -Last 1 | ConvertFrom-Json)
  Check '5 clean slot lease' (Test-Path $lc.path) ($lc | ConvertTo-Json -Compress)
  $env:AGENTQ_SESSION = 'owner-D'
  $env:AGENTQ_SESSION = 'owner-C'
  $o2 = AQ unlease -Repo $lc.path -LeaseId $lc.leaseId
  Check '5 clean unlease says nothing to back up' ($o2 -match 'nothing to back up') $o2

  # ---- 6. a file MOVED out of the shared clone (2026-11-28): a shared-clone-janitor salvage commit lands
  # on a well-known ref + a SALVAGE.json manifest, and `agentq recover` must LIST and RESOLVE it, so an
  # agent whose deliverable was salvaged never reads "the work vanished".
  $env:AGENTQ_SESSION = 'owner-E'
  $env:AGENTQ_PARK = Join-Path $tmp 'parked'
  $ts = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
  [IO.File]::WriteAllText((Join-Path $repo 'vanished.md'), "salvaged content`n")
  git -C $repo add vanished.md; git -C $repo commit -qm 'chore(shared-clone): salvage unowned edits in repo (1 path(s))'
  $ssha = "$(git -C $repo rev-parse HEAD)".Trim()
  git -C $repo push -q --no-verify origin "${ssha}:refs/heads/salvage/repo/$ts" 2>$null
  $pd = Join-Path $env:AGENTQ_PARK "repo\$ts"; New-Item -ItemType Directory -Force $pd | Out-Null
  $sj = [ordered]@{ repo = 'repo'; at = $ts; session = 'scj-x'; tree = $repo; head = ''; topic = 'refs/heads/publish/x'
    salvageRef = "refs/heads/salvage/repo/$ts"; sha = $ssha; paths = @('vanished.md')
    reason = 'shared-clone-janitor salvaged unowned edits so the shared clone could fast-forward'
    backup = $pd; restored_with = 'agentq recover -Repo repo' }
  [IO.File]::WriteAllText((Join-Path $pd 'SALVAGE.json'), ($sj | ConvertTo-Json -Depth 6))
  $sal = AQ recover -Repo repo
  Check '6 recover shows the salvage section' ($sal -match 'salvaged / parked') $sal
  Check '6 recover lists the salvage ref' ($sal -match [regex]::Escape("refs/heads/salvage/repo/$ts")) $sal
  Check '6 recover names the salvaged path' ($sal -match 'vanished\.md') $sal
  $res = AQ recover -Repo repo -Ref "refs/heads/salvage/repo/$ts"
  Check '6 recover resolves the salvage ref (fetches the namespace)' ($script:code -eq 0 -and $res -match 'vanished') $res

  # ---- 7. `recover -Apply` writes ONLY the snapshot's own change, 3-way (2026-12-19). A file snapshot is the
  # slot's HEAD at backup time + the work; the old -Apply wrote its WHOLE tree (`checkout <sha> -- .`), so on
  # a slot at a NEWER base every file the work never touched went back to its old version - a silent revert of
  # upstream work. Fixture: base P (w/gone/c/up), the work on P = modify w + c, delete gone, add an UNTRACKED
  # new.txt; upstream after the backup: U1 = P + up changed, U2 = U1 + c changed (conflicts with the work).
  function Norm([string]$p) { if (Test-Path -LiteralPath $p) { ([IO.File]::ReadAllText($p)).Replace("`r`n", "`n") } else { '<absent>' } }
  function LastJson([string]$s) { @($s -split "`r?`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json }
  function Porcelain([string]$dir) { @(git -C $dir status --porcelain --untracked-files=all | Where-Object { $_ }) }
  function Staged([string]$dir) { @(git -C $dir diff --cached --name-only | Where-Object { $_ }) }
  function Reset-To([string]$dir, [string]$sha) { git -C $dir reset -q --hard; git -C $dir clean -fdq; git -C $dir checkout -q --detach $sha }
  # The tree of the WORKING TREE (tracked + untracked, not ignored), built in a throwaway index.
  function WtTree([string]$dir) {
    $ti = Join-Path $tmp ('wt-' + [guid]::NewGuid().ToString('N')); $prevIdx = $env:GIT_INDEX_FILE
    try { $env:GIT_INDEX_FILE = $ti; git -C $dir read-tree HEAD; git -C $dir add -A 2>$null; "$(git -C $dir write-tree)".Trim() }
    finally { if ($prevIdx) { $env:GIT_INDEX_FILE = $prevIdx } else { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue }; Remove-Item -LiteralPath $ti -Force -ErrorAction SilentlyContinue }
  }
  $env:AGENTQ_SESSION = 'owner-F'
  $up = Join-Path $tmp 'up'
  git clone -q $bare $up 2>$null
  foreach ($n in 'w', 'gone', 'c', 'up') { [IO.File]::WriteAllText("$up\$n.txt", "$n 1`n$n 2`n$n 3`n") }
  git -C $up add -A; git -C $up commit -qm 'base for the 3-way cases'; git -C $up push -q origin main 2>$null
  $P = "$(git -C $up rev-parse HEAD)".Trim()
  $lwOut = AQ lease -Purpose 'wip source' -Ref $P -Json
  $lw = LastJson $lwOut
  $ok7 = [bool]($lw -and $lw.path -and (Test-Path -LiteralPath $lw.path) -and "$(git -C $lw.path rev-parse HEAD)".Trim() -eq $P)
  Check '7 the work slot is leased at the base' $ok7 $lwOut
  if ($ok7) {
    $wip = @{ 'w.txt' = "w 1`nw WIP`nw 3`n"; 'c.txt' = "c 1`nc WIP`nc 3`n"; 'new.txt' = "untracked WIP file`n" }
    foreach ($k in $wip.Keys) { [IO.File]::WriteAllText((Join-Path $lw.path $k), $wip[$k]) }
    Remove-Item -LiteralPath (Join-Path $lw.path 'gone.txt')
    $ul = AQ unlease -Repo $lw.path -LeaseId $lw.leaseId
    $snapRef = ([regex]::Match($ul, 'refs/backup/wt/repo/[^\s)]+')).Value
    $snap = if ($snapRef) { "$(git -C $repo rev-parse --verify -q $snapRef)".Trim() } else { '' }
    Check '7 the release backed the work up, parent = the base' ($snap -and "$(git -C $repo rev-parse "$snap^1")".Trim() -eq $P) $ul
    [IO.File]::WriteAllText("$up\up.txt", "up 1`nup UPSTREAM`nup 3`n"); git -C $up commit -qam 'upstream: up'
    $U1 = "$(git -C $up rev-parse HEAD)".Trim()
    [IO.File]::WriteAllText("$up\c.txt", "c 1`nc UPSTREAM`nc 3`n"); git -C $up commit -qam 'upstream: c'
    $U2 = "$(git -C $up rev-parse HEAD)".Trim()
    git -C $up push -q origin main 2>$null
    $tgOut = AQ lease -Role scratch -Purpose 'recover target 3-way' -Ref $P -Json
    $tg = LastJson $tgOut
    $tgt = if ($tg -and $tg.path -and (Test-Path -LiteralPath $tg.path)) { $tg.path } else { '' }
    if ($tgt) { git -C $tgt fetch -q origin 2>$null }
    Check '7 the target slot is leased at the base' ($snap -and $tgt -and "$(git -C $tgt rev-parse HEAD)".Trim() -eq $P) $tgOut
  }
  if ($ok7 -and $snap -and $tgt) {
    # 7a the dry run names the 3-way by-hand form, never the whole-tree checkout
    $dr = AQ recover -Repo repo -Ref $snapRef
    Check '7a dry run gives the 3-way restore' ($dr -match '3-way' -and $dr -match 'cherry-pick --no-commit') $dr

    # 7b the target is AT the snapshot's parent: the restore is EXACT (untracked file included), left unstaged
    $snapTree = "$(git -C $repo rev-parse "$snap^{tree}")".Trim()
    $ap = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply
    Check '7b at the parent: exit 0' ($script:code -eq 0) "exit=$($script:code) $ap"
    Check '7b at the parent: the work tree IS the snapshot' ((WtTree $tgt) -eq $snapTree) "$ap`n$((Porcelain $tgt) -join ' | ')"
    Check '7b the untracked file is back, still untracked' ((Norm "$tgt\new.txt") -eq $wip['new.txt'] -and ((Porcelain $tgt) -contains '?? new.txt')) ((Porcelain $tgt) -join ' | ')
    Check '7b the deletion is applied' (-not (Test-Path -LiteralPath "$tgt\gone.txt")) ((Porcelain $tgt) -join ' | ')
    Check '7b the result is left unstaged (index == HEAD)' ((Staged $tgt).Count -eq 0) ((Staged $tgt) -join ', ')

    # 7c -WholeTree on a clean slot exactly at the parent gives the same result (deletion included)
    Reset-To $tgt $P
    $wt = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply -WholeTree
    Check '7c -WholeTree at the parent: the same tree, unstaged' ($script:code -eq 0 -and (WtTree $tgt) -eq $snapTree -and (Staged $tgt).Count -eq 0 -and -not (Test-Path -LiteralPath "$tgt\gone.txt")) "exit=$($script:code) $wt`n$((Porcelain $tgt) -join ' | ')"

    # 7d the target is at a NEWER base (U1: up.txt changed upstream after the backup)
    Reset-To $tgt $U1
    $upU1 = "up 1`nup UPSTREAM`nup 3`n"
    $pv = AQ recover -Repo repo -Ref $snapRef -To $tgt
    Check '7d the dry run on a newer base explains it and writes nothing' ($pv -match 'dry run' -and $pv -match "ONLY the backup's own change" -and (Porcelain $tgt).Count -eq 0) $pv
    $wr = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply -WholeTree
    Check '7d -WholeTree off the parent is REFUSED, nothing written' ($script:code -ne 0 -and $wr -match 'WholeTree REFUSED' -and (Porcelain $tgt).Count -eq 0 -and (Norm "$tgt\up.txt") -eq $upU1) "exit=$($script:code) $wr"
    [IO.File]::WriteAllText("$tgt\up.txt", "staged by the holder`n"); git -C $tgt add up.txt
    $sr = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply
    Check '7d a target with STAGED paths is refused, nothing written' ($script:code -ne 0 -and $sr -match 'STAGED' -and -not (Test-Path -LiteralPath "$tgt\new.txt") -and (Norm "$tgt\w.txt") -eq "w 1`nw 2`nw 3`n") "exit=$($script:code) $sr"
    Reset-To $tgt $U1
    [IO.File]::WriteAllText("$tgt\w.txt", "my local edit`n")
    $lr = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply
    Check '7d a local edit on a path the work touches: refused, nothing written' ($script:code -ne 0 -and $lr -match 'nothing written' -and (Norm "$tgt\w.txt") -eq "my local edit`n" -and -not (Test-Path -LiteralPath "$tgt\new.txt") -and (Porcelain $tgt).Count -eq 1) "exit=$($script:code) $lr`n$((Porcelain $tgt) -join ' | ')"
    Reset-To $tgt $U1
    $b = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply
    Check '7d newer base: exit 0' ($script:code -eq 0) "exit=$($script:code) $b"
    Check '7d newer base: the UPSTREAM change is kept, not reverted to the parent' ((Norm "$tgt\up.txt") -eq $upU1) (Norm "$tgt\up.txt")
    Check '7d newer base: the work is applied, untracked file included' ((Norm "$tgt\w.txt") -eq $wip['w.txt'] -and (Norm "$tgt\c.txt") -eq $wip['c.txt'] -and (Norm "$tgt\new.txt") -eq $wip['new.txt'] -and -not (Test-Path -LiteralPath "$tgt\gone.txt")) ((Porcelain $tgt) -join ' | ')
    Check '7d newer base: HEAD kept, only the 4 paths of the work changed, unstaged' ("$(git -C $tgt rev-parse HEAD)".Trim() -eq $U1 -and (Staged $tgt).Count -eq 0 -and (Porcelain $tgt).Count -eq 4 -and ((Porcelain $tgt) -contains '?? new.txt')) ((Porcelain $tgt) -join ' | ')

    # 7e a CONFLICTING upstream change (U2 also changed c.txt): exit 5, the path named, the half-applied state
    # said out loud, journalled - and the printed undo puts the slot back
    Reset-To $tgt $U2
    $cf = AQ recover -Repo repo -Ref $snapRef -To $tgt -Apply
    Check '7e conflict exits 5' ($script:code -eq 5) "exit=$($script:code) $cf"
    Check '7e conflict names the path and says HALF-APPLIED' ($cf -match 'CONFLICT' -and $cf -match 'HALF-APPLIED' -and $cf -match '(?m)^\s+c\.txt\s*$' -and $cf -match 'reset --merge') $cf
    Check '7e the conflicted file is unmerged and holds markers' (@(git -C $tgt ls-files -u -- c.txt).Count -ge 2 -and (Norm "$tgt\c.txt") -match '<<<<<<<') (Norm "$tgt\c.txt")
    Check '7e the clean part of the work is applied' ((Norm "$tgt\w.txt") -eq $wip['w.txt'] -and (Norm "$tgt\new.txt") -eq $wip['new.txt']) ((Porcelain $tgt) -join ' | ')
    $jc = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq 'recover-conflict' })
    Check '7e journalled recover-conflict naming the path' ($jc.Count -ge 1 -and @($jc[-1].conflicts) -contains 'c.txt') ($jc | ConvertTo-Json -Depth 4)
    git -C $tgt reset --merge 2>$null
    Check '7e the printed undo (reset --merge) puts the slot back' ((Porcelain $tgt).Count -eq 0 -and "$(git -C $tgt rev-parse HEAD)".Trim() -eq $U2) ((Porcelain $tgt) -join ' | ')

    # 7f the backup's parent carries a commit on NO remote (the previous holder's unpushed commit): -Apply
    # restores the work made on top of it and says BY NAME that the commit itself is not restored
    $src = Join-Path $tmp 'unpushed-src'
    git -C $repo worktree add -q --detach $src $P 2>$null
    [IO.File]::WriteAllText("$src\local-only.txt", "committed, never pushed`n"); git -C $src add local-only.txt; git -C $src commit -qm 'local only C1'
    [IO.File]::WriteAllText("$src\w.txt", "w 1`nw WIP on C1`nw 3`n")
    $bk = AQ backup -Path $src -Slot unpushed-src -Reason 'unpushed parent case'
    $uRef = ([regex]::Match($bk, 'refs/backup/wt/\S+')).Value
    $ud = AQ recover -Repo repo -Ref $uRef
    Check '7f the dry run names the unpushed commit' ([bool]$uRef -and $ud -match 'UNPUSHED' -and $ud -match 'local only C1') "ref='$uRef' $bk`n$ud"
    Reset-To $tgt $U1
    $ua = AQ recover -Repo repo -Ref $uRef -To $tgt -Apply
    Check '7f -Apply restores the work and says the unpushed commit is NOT restored' ($script:code -eq 0 -and $ua -match 'UNPUSHED' -and $ua -match 'local only C1' -and (Norm "$tgt\w.txt") -eq "w 1`nw WIP on C1`nw 3`n" -and -not (Test-Path -LiteralPath "$tgt\local-only.txt")) "exit=$($script:code) $ua"
  }
} finally { Pop-Location; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL OK'
