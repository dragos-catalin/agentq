# ADR 0014 D1: a commit must not queue behind the pre-push gates.
# Measured before: `commit:codai` was HELD 9.2 h over 7 days, because one ticket covered add+commit AND
# fetch+merge+push, and a repo's pre-push hook (husky lint/typecheck) runs inside the push - minutes per
# commit. Every other agent's `git add` waited for the length of someone else's gates.
# Contract now: the index phase holds commit:<repo> (capacity 1, the index is shared state) and releases it
# the moment HEAD moves; the push phase holds push:<repo> (capacity 2) and the pre-push gates run there.
# This suite proves it with a slow pre-push hook: while commit #1 is inside the hook, the commit queue is
# EMPTY, the push queue is OCCUPIED, and commit #2 (another agent) finishes while #1 is still pushing.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqcf-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"minFreeCommitGB":0,"sharedCloneMode":"off"}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); [IO.File]::WriteAllText("$repo\b.txt", "b`n"); [IO.File]::WriteAllText("$repo\c.txt", "c`n")
git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
# a pre-push gate that takes 8 s (LF only: a CRLF shebang/sh script fails under Git for Windows)
[IO.File]::WriteAllText("$repo\.git\hooks\pre-push", "#!/bin/sh`nsleep 8`nexit 0`n")
[IO.File]::WriteAllText("$repo\a.txt", "a2`n"); [IO.File]::WriteAllText("$repo\b.txt", "b2`n"); [IO.File]::WriteAllText("$repo\c.txt", "c2`n")
$qc = Join-Path $env:AGENTQ_HOME 'queues\commit_repo'
$qp = Join-Path $env:AGENTQ_HOME 'queues\push_repo'
function Tickets([string]$d) { @(Get-ChildItem -LiteralPath $d -Filter '*.json' -File -ErrorAction SilentlyContinue).Count }
# who holds a ticket in a resource queue (a peer may legitimately hold the same resource)
function TicketsOf([string]$d, [string]$session) {
  @(Get-ChildItem -LiteralPath $d -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.session -eq $session }).Count
}
Push-Location $repo
try {
  $env:AGENTQ_SESSION = 'agent-1'
  $p1 = Start-Process pwsh -ArgumentList '-NoProfile', '-File', $Aq, 'commit', '-Purpose', 'slow-push-1', '-Message', 'test:one', '-Paths', 'a.txt' -PassThru -WindowStyle Hidden
  $env:AGENTQ_SESSION = 'agent-3'
  $p3 = Start-Process pwsh -ArgumentList '-NoProfile', '-File', $Aq, 'commit', '-Purpose', 'slow-push-3', '-Message', 'test:three', '-Paths', 'c.txt' -PassThru -WindowStyle Hidden
  # wait until agent-1 is inside its push (the push ticket appears) - or until its process has exited, after which
  # nothing can change. A precondition, never a clock: the 8 s pre-push hook keeps agent-1 in its push long enough for
  # a 250 ms poll to see it once it gets there, and 600 s only bounds a hung process. It was a 15 s bound, the verdict
  # itself: release full run #7 (pooled, the box at 100 % CPU) read agent-1 still in its index phase, because its pwsh
  # start alone (10-40 s here at times) outlasted the bound.
  $inPush = $false; $sw1 = [Diagnostics.Stopwatch]::StartNew()
  while (-not $inPush -and -not $p1.HasExited -and $sw1.Elapsed.TotalSeconds -lt 600) { Start-Sleep -Milliseconds 250; if ((TicketsOf $qp 'agent-1') -ge 1) { $inPush = $true } }
  Check '1 agent-1 reached the push phase' $inPush "commit=$(Tickets $qc) push=$(Tickets $qp) agent-1 exited=$($p1.HasExited) after $([int]$sw1.Elapsed.TotalSeconds) s"
  # agent-1 must have RELEASED commit:repo (a peer in its own index phase may legitimately hold it)
  Check '2 agent-1 released the commit ticket' ((TicketsOf $qc 'agent-1') -eq 0) "agent-1 commit tickets: $(TicketsOf $qc 'agent-1')"
  Check '2 agent-1 holds the push ticket' ((TicketsOf $qp 'agent-1') -ge 1) "agent-1 push tickets: $(TicketsOf $qp 'agent-1')"
  # agent-2 COMMITS (no push) a different path while two peers are inside their 8 s pre-push gates.
  # This is the whole point: the index phase must not queue behind anyone's gates. With the old single
  # `commit:repo` ticket this call waited for a full gate (>= 8 s here).
  $env:AGENTQ_SESSION = 'agent-2'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $o2 = @(& pwsh -NoProfile -File $Aq commit -Purpose 'second' -Message 'test:two' -Paths 'b.txt' -NoPush 2>&1 | ForEach-Object { "$_" }) -join "`n"
  $c2 = $LASTEXITCODE; $sw.Stop()
  Check '3 agent-2 committed' ($c2 -eq 0 -and $o2 -match 'committed') "exit=$c2 after $([int]$sw.Elapsed.TotalSeconds)s`n$o2"
  # Causal, load-independent proof that the index phase did not queue behind the 8 s gates: the gap between
  # this call writing its commit ticket (`queued`) and that ticket being GRANTED (`acquired`) is the QUEUE WAIT
  # only - pwsh startup, the gate and this call's own git add/commit all sit outside it. The old single
  # `commit:repo` ticket produced >= 8 s here. Until 2026-12-24 the gap ran to the `commit` row, so it also
  # counted this call's own index work under peer load (3.6 s measured that day, against 8 s for one gate). A
  # wall-clock bound on the whole process measures pwsh startup on a shared machine (measured 9.5 s under load
  # 2026-11-21 with the contract respected), which is a load test, not a contract test.
  $jr2 = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.purpose -eq 'second' })
  $tQueued = @($jr2 | Where-Object { $_.event -eq 'queued' -and $_.resource -like 'commit*' } | Select-Object -First 1).ts
  $tGrant = @($jr2 | Where-Object { $_.event -eq 'acquired' -and "$($_.resource)" -like 'commit*' } | Select-Object -First 1).ts
  $tCommit = @($jr2 | Where-Object { $_.event -eq 'commit' } | Select-Object -First 1).ts
  $waitSec2 = if ($tQueued -and $tGrant) { ([DateTime]$tGrant - [DateTime]$tQueued).TotalSeconds } else { $null }
  $idxSec2 = if ($tGrant -and $tCommit) { [math]::Round((([DateTime]$tCommit - [DateTime]$tGrant).TotalSeconds), 1) } else { '?' }
  Check '3 the index phase did NOT wait for the gates' ($null -ne $waitSec2 -and $waitSec2 -lt 3.5) "queue->grant $(if ($null -ne $waitSec2) { [math]::Round($waitSec2,1) } else { '?' })s, grant->commit ${idxSec2}s (whole process $([math]::Round($sw.Elapsed.TotalSeconds,1))s; one gate alone is 8 s)"
  # let the two pushers finish: they race for the same branch, the loser must auto-retry (fetch+merge+push). Their own
  # exit codes are the verdict; the wait only bounds a HUNG process (600 s, killed = exit -1). A 90 s bound would judge
  # this box's process starts (10-40 s here at times), not the push.
  foreach ($p in @($p1, $p3)) { if (-not $p.WaitForExit(600000)) { $p.Kill() } }
  Check '4 agent-1 pushed' ($p1.ExitCode -eq 0) "exit=$($p1.ExitCode)"
  Check '4 agent-3 pushed too (lost the ref race and retried)' ($p3.ExitCode -eq 0) "exit=$($p3.ExitCode)"
  $log = @(& git -C $repo log --oneline -3 2>$null | ForEach-Object { "$_" }) -join ' | '
  Check '4 all three commits are in history' ($log -match 'test:one' -and $log -match 'test:two' -and $log -match 'test:three') $log
  $remote = @(& git --git-dir=$bare log --oneline -5 2>$null | ForEach-Object { "$_" }) -join ' | '
  Check '4 origin has both pushed commits' ($remote -match 'test:one' -and $remote -match 'test:three') $remote
  $jr = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
  $qpj = @($jr | Where-Object { $_.event -eq 'queued' -and $_.resource -eq 'push:repo' })
  Check '5 the push phase is a first-class resource' ($qpj.Count -ge 2) ($jr | Where-Object { $_.event -eq 'queued' } | ConvertTo-Json -Depth 3)
  $pushEv = @($jr | Where-Object { $_.event -eq 'push' })
  Check '5 pushes are journalled' ($pushEv.Count -ge 2) ($pushEv | ConvertTo-Json -Depth 3)
  $capf = Join-Path $qp 'capacity'
  Check '5 push capacity is 2' ((Test-Path $capf) -and ([int](Get-Content $capf -Raw) -eq 2)) "capacity file: $(if (Test-Path $capf) { Get-Content $capf -Raw } else { 'missing' })"
  # 6. A repo with NO 'origin' (frontiers-index and most research repos) must not report a broken push: the
  # commit lands locally and the command says so. Before 2026-11-25 it exited 1 with "push failed (not a
  # race...)", which made a landed commit look like a refused gate.
  $lonely = Join-Path $tmp 'no-origin'
  git init -q -b main $lonely
  [IO.File]::WriteAllText("$lonely\x.txt", "x`n")
  $env:AGENTQ_SESSION = 'agent-4'
  Push-Location $lonely
  try {
    $o4 = @(& pwsh -NoProfile -File $Aq commit -Purpose 'no-origin' -Message 'test:local-only' -Paths 'x.txt' 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $c4 = $LASTEXITCODE
  } finally { Pop-Location }
  Check '6 a repo without origin commits locally and exits 0' ($c4 -eq 0 -and $o4 -match 'stays LOCAL') "exit=$c4`n$o4"
  $l4 = @(& git -C $lonely log --oneline -2 2>$null | ForEach-Object { "$_" }) -join ' | '
  Check '6 the commit is in that repo' ($l4 -match 'test:local-only') $l4
  # 7. CHANGE 1 (2026-11-29): a listed path whose WORKING TREE differs from HEAD carries hunks that are
  #    not necessarily the caller's - a sibling's uncommitted change rides into `git commit -- <path>`
  #    (measured: a dot-source of an untracked file in ps/bin/agentq.ps1 killed a fresh clone). The verb
  #    must WARN (naming the path and its +A/-D) and still commit - never refuse, never prompt.
  #    b.txt was committed as 'b2' by agent-2 above; writing 'b3' makes it dirty and NOT ours.
  $env:AGENTQ_SESSION = 'agent-7'
  Push-Location $repo
  try {
    [IO.File]::WriteAllText("$repo\b.txt", "b3`n")
    $o7 = @(& pwsh -NoProfile -File $Aq commit -Purpose 'foreign-hunks:fires' -Message 'test:seven' -Paths 'b.txt' -NoPush 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $c7 = $LASTEXITCODE
  } finally { Pop-Location }
  Check '7 a dirty path warns before staging and still commits (exit 0)' ($c7 -eq 0 -and $o7 -match 'committed') "exit=$c7`n$o7"
  Check '7 the warning names the path and its +A/-D' ($o7 -match 'WARNING -Paths b\.txt carries UNCOMMITTED changes \(\+\d+/-1\)') $o7
  Check '7 the warning says the hunks ride into the commit whatever their author' ($o7 -match 'ride into this commit even if') $o7
  $blob7 = (@(& git -C $repo cat-file blob HEAD:b.txt) -join "`n")
  Check '7 the warning is truthful - the sibling hunk IS in the commit' ($blob7 -match 'b3' -and $blob7 -notmatch 'b2') $blob7

  # 8. NEGATIVE: the warning is PER PATH and silent on a clean path. With b.txt dirty again and d.txt
  #    committed clean, only b.txt is named (an untracked NEW path has no `git diff --numstat` line and
  #    stays silent too - the same silent branch the clean d.txt exercises here).
  $env:AGENTQ_SESSION = 'agent-8'
  Push-Location $repo
  try {
    [IO.File]::WriteAllText("$repo\d.txt", "d1`n"); & git -C $repo add d.txt; & git -C $repo commit -qm 'test:d-clean'
    [IO.File]::WriteAllText("$repo\b.txt", "b4`n")
    $o8 = @(& pwsh -NoProfile -File $Aq commit -Purpose 'foreign-hunks:clean' -Message 'test:eight' -Paths 'd.txt,b.txt' -NoPush 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $c8 = $LASTEXITCODE
  } finally { Pop-Location }
  Check '8 the mixed commit still succeeds' ($c8 -eq 0 -and $o8 -match 'committed') "exit=$c8`n$o8"
  Check '8 it warns for the dirty path' ($o8 -match 'WARNING -Paths b\.txt') $o8
  Check '8 it does NOT warn for the clean path' ($o8 -notmatch 'WARNING -Paths d\.txt') $o8
} finally {
  Pop-Location
  foreach ($p in @($p1, $p3)) { if ($p -and -not $p.HasExited) { $p.Kill() } }
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL OK'
