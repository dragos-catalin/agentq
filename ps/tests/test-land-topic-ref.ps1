# B3 (2026-12-24): WHICH tip of <topic> a land merges. `Resolve-LandRef` always preferred the LOCAL
# refs/heads/<topic>, so after `agentq publish` pushed the real commit to origin ONLY, the stale local branch
# that `lease -Branch` had created at an old main made the land a silent no-op: the pre-gate said "nothing to
# land", the land said "already on origin (nothing to pick)" and exited 0. Measured live on P7a c8fe61a42668
# and P7b fce777446384 (WS9). The rule now:
#   only one side, or both equal            -> that tip
#   one side contains the other (ancestry)  -> the DESCENDANT
#   diverged, but one side's unlanded work is all in the other (patch-equivalent) -> the other side
#   diverged with work on both sides        -> exit 5 BEFORE queueing, both tips named, `-Ref` to choose
#   a land that would pick NOTHING while origin/<topic> still has unlanded work -> exit 5, never success
# Isolated in %TEMP%: bare origin, a main clone (where the land runs) and a separate source clone that
# publishes (so a pushed branch never appears as refs/heads/<topic> in the main clone by accident).
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [string]$FakeGate = (Join-Path $PSScriptRoot 'fake-gate.ps1')
)
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
if (-not (Test-Path $FakeGate)) { throw "the fake gate is not there: $FakeGate" }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqltr-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'
$env:AGENTQ_SESSION = 'test-ltr'
$env:AGENTQ_RUN_BUILD = $FakeGate
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_TREE_LOG = Join-Path $tmp 'gate-trees.log'
foreach ($v in 'FAKE_GATE_HOLD', 'AGENTQ_LAND_NO_PREGATE', 'AGENTQ_NO_GREEN', 'AGENTQ_LAND_NO_PRECHECK', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Short([string]$s, [int]$n = 12) { if (-not $s) { return '' }; $s.Substring(0, [math]::Min($n, $s.Length)) }
function JLines { $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'; if (Test-Path $jf) { @(Get-Content $jf).Count } else { 0 } }
function JSince([int]$from, [string]$event) { $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'; if (-not (Test-Path $jf)) { return @() }; @(Get-Content $jf | Select-Object -Skip $from | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and (-not $event -or $_.event -eq $event) }) }
function OnMain([string]$f) { git -C $repo fetch -q origin 2>$null; [bool]("$(git -C $repo ls-tree --name-only origin/main $f 2>$null)".Trim()) }
function MainTip { git -C $repo fetch -q origin 2>$null; "$(git -C $repo rev-parse origin/main)".Trim() }
function GateTrees([string]$rx) { if (Test-Path $env:FAKE_GATE_TREE_LOG) { @(Get-Content $env:FAKE_GATE_TREE_LOG | Where-Object { $_ -match $rx } | ForEach-Object { $p = $_ -split '\|'; [pscustomobject]@{ purpose = $p[0]; tree = $p[1]; root = $p[2] } }) } else { @() } }
# a commit on a fresh branch of the SOURCE clone, based on the current origin/main, pushed to origin
function Publish([string]$b, [string]$file, [string]$base = 'origin/main') {
  git -C $src fetch -q origin 2>$null
  git -C $src checkout -q -B $b $base
  [IO.File]::WriteAllText((Join-Path $src $file), "$b $file`n"); git -C $src add -A; git -C $src commit -qm "$b adds $file"
  git -C $src push -q -f origin $b 2>$null
  "$(git -C $src rev-parse HEAD)".Trim()
}
function MoveMain([string]$file) {
  git -C $src fetch -q origin 2>$null; git -C $src checkout -q -B main origin/main
  [IO.File]::WriteAllText((Join-Path $src $file), "main $file`n"); git -C $src add -A; git -C $src commit -qm "main adds $file"; git -C $src push -q origin main 2>$null
  git -C $repo fetch -q origin 2>$null
}
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo; git -C $repo config core.autocrlf false
[IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "a`n"); git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
$repoName = Split-Path -Leaf $repo
$cfg = Join-Path $tmp 'cfg.json'
"{`"taskSlotsPerRepo`":4,`"taskSlotsMachine`":6,`"scratchSlotsMax`":3,`"minFreeCommitGB`":0,`"landPregateScratchWaitMin`":0,`"landGate`":{`"$repoName`":`"pnpm land:gate`"}}" | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$src = Join-Path (Join-Path $tmp 'clone-src') $repoName
New-Item -ItemType Directory -Force (Split-Path -Parent $src) | Out-Null
git clone -q $bare $src 2>$null; git -C $src config core.autocrlf false
Push-Location $repo
try {
  # ---- 1. stale LOCAL branch at the old main + the real commit published to origin only ---------------
  # exactly what `lease -Branch p7a` then `publish` leaves behind. WITH the gate, so the precheck, the
  # pre-gate and the land are all seen to judge the same tip.
  git -C $repo branch p7a main
  MoveMain 'm1.txt'
  $pub = Publish 'p7a' 'p7a.txt'
  $j0 = JLines
  $o = AQ land -Branch p7a -Onto main -Purpose 'land the published P7a'
  Check '1 stale local + published origin: lands the PUBLISHED commit (exit 0, p7a.txt on origin/main)' ($code -eq 0 -and (OnMain 'p7a.txt')) "exit=$code published=$(Short $pub) :: $o"
  Check '1 ... and says which tip it chose' ($o -match 'origin/p7a' -and $o -match 'ahead of the local branch') $o
  $pg = @(GateTrees 'land pregate p7a')
  $wantTree = "$(git -C $repo merge-tree --write-tree --no-messages "$(git -C $repo rev-parse 'origin/main~1')" $pub 2>$null | Select-Object -First 1)".Trim()
  Check '1 ... the pre-gate judged the published tip merged, not the empty local one' ($pg.Count -eq 1 -and "$($pg[0].tree)" -eq $wantTree) "gated=$(($pg | ConvertTo-Json -Compress)) want=$wantTree"
  Check '1 ... journaled land-topic-ref (chosen=remote)' (@(JSince $j0 'land-topic-ref' | Where-Object { "$($_.chosen)" -eq 'remote' }).Count -ge 1)

  # ---- 2. DIVERGED: local and origin each carry work the other lacks -> exit 5 before queueing --------
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p7b origin/main
  git -C $repo checkout -q p7b; [IO.File]::WriteAllText((Join-Path $repo 'local.txt'), "local only`n"); git -C $repo add local.txt; git -C $repo commit -qm 'p7b local'; git -C $repo checkout -q main
  $remB = Publish 'p7b' 'remote.txt'
  $locB = "$(git -C $repo rev-parse refs/heads/p7b)".Trim()
  $t0 = MainTip
  $j0 = JLines
  $o = AQ land -Branch p7b -Onto main -Gate none -Purpose 'land a diverged topic'
  $jq = @(JSince $j0 'queued' | Where-Object { "$($_.resource)" -like 'land:*' })
  Check '2 diverged local/origin: REFUSED loudly (exit 5)' ($code -eq 5) "exit=$code :: $o"
  Check '2 ... names both tips and the -Ref way out' ($o -match (Short $locB) -and $o -match (Short $remB) -and $o -match '-Ref') $o
  Check '2 ... nothing queued, nothing pushed' ($jq.Count -eq 0 -and (MainTip) -eq $t0) "queued=$($jq.Count)"
  Check '2 ... journaled land-topic-diverged' (@(JSince $j0 'land-topic-diverged').Count -eq 1)

  # ---- 3. -Ref picks the tip explicitly ----------------------------------------------------------------
  $j0 = JLines
  $o = AQ land -Branch p7b -Onto main -Gate none -Ref 'refs/remotes/origin/p7b' -Purpose 'land the published p7b explicitly'
  Check '3 -Ref refs/remotes/origin/p7b lands exactly that tip' ($code -eq 0 -and (OnMain 'remote.txt') -and -not (OnMain 'local.txt')) "exit=$code :: $o"
  Check '3 ... journaled land-ref-explicit' (@(JSince $j0 'land-ref-explicit').Count -eq 1)

  # ---- 4. an EMPTY land of a published topic never reports success -------------------------------------
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p9 origin/main
  MoveMain 'm2.txt'
  $null = Publish 'p9' 'p9.txt'
  $t0 = MainTip
  $j0 = JLines
  $o = AQ land -Branch p9 -Onto main -Gate none -Ref 'refs/heads/p9' -Purpose 'land the stale local p9 explicitly'
  Check '4 a land with nothing to pick while origin/p9 has unlanded work: exit 5, not success' ($code -eq 5 -and -not (OnMain 'p9.txt') -and (MainTip) -eq $t0) "exit=$code :: $o"
  Check '4 ... journaled land-empty-refused and says how to land the published tip' (@(JSince $j0 'land-empty-refused').Count -ge 1 -and $o -match 'refs/remotes/origin/p9') $o

  # ---- 5. INVARIANT: a local branch AHEAD of origin (unpushed follow-up commit) lands the local tip -----
  $null = Publish 'p10' 'p10.txt'
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p10 origin/p10
  git -C $repo checkout -q p10; [IO.File]::WriteAllText((Join-Path $repo 'p10b.txt'), "follow-up`n"); git -C $repo add p10b.txt; git -C $repo commit -qm 'p10 follow-up (local only)'; git -C $repo checkout -q main
  $o = AQ land -Branch p10 -Onto main -Gate none -Purpose 'local ahead of origin'
  Check '5 local ahead of origin: lands the local tip, both commits (exit 0)' ($code -eq 0 -and (OnMain 'p10.txt') -and (OnMain 'p10b.txt')) "exit=$code :: $o"

  # ---- 6. INVARIANT: diverged only by a REBASE (same patches) -> the local, rebased tip lands -----------
  $null = Publish 'p11' 'p11.txt'
  MoveMain 'm3.txt'
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p11 origin/main
  git -C $repo checkout -q p11; git -C $repo cherry-pick origin/p11 *> $null; git -C $repo checkout -q main
  Check '6 fixture: the local p11 is a rebase of origin/p11 (same patch, different parent)' ("$(git -C $repo rev-parse 'p11^')".Trim() -ne "$(git -C $repo rev-parse 'origin/p11^')".Trim() -and "$(git -C $repo diff origin/p11^ origin/p11 | git -C $repo patch-id --stable)".Split(' ')[0] -eq "$(git -C $repo diff p11^ p11 | git -C $repo patch-id --stable)".Split(' ')[0])
  $o = AQ land -Branch p11 -Onto main -Gate none -Purpose 'rebased local, same patch'
  Check '6 a rebase-only divergence (same patch) is not refused: lands (exit 0)' ($code -eq 0 -and (OnMain 'p11.txt')) "exit=$code :: $o"

  # ---- 7. INVARIANT: origin/<b> is an OLD topic whose work already landed; local reuses the name -------
  $oldSha = Publish 'p12' 'p12-old.txt'
  git -C $src checkout -q -B main origin/main; git -C $src cherry-pick $oldSha *> $null; git -C $src push -q origin main 2>$null
  Check '7 fixture: the old p12 commit is already on origin/main (as a pick)' ("$(git -C $src ls-tree --name-only HEAD p12-old.txt)".Trim() -eq 'p12-old.txt')
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p12 origin/main
  git -C $repo checkout -q p12; [IO.File]::WriteAllText((Join-Path $repo 'p12-new.txt'), "new work`n"); git -C $repo add p12-new.txt; git -C $repo commit -qm 'p12 new work'; git -C $repo checkout -q main
  $o = AQ land -Branch p12 -Onto main -Gate none -Purpose 'name reused after an earlier land'
  Check '7 origin side already landed, local has new work: lands the local tip (exit 0)' ($code -eq 0 -and (OnMain 'p12-new.txt')) "exit=$code :: $o"

  # ---- 8. -WhatIf answers which tip it would land, with nothing queued -------------------------------
  git -C $repo fetch -q origin 2>$null
  git -C $repo branch -f p13 origin/main
  MoveMain 'm4.txt'
  $pub13 = Publish 'p13' 'p13.txt'
  $j0 = JLines
  $o = AQ land -Branch p13 -Onto main -Gate none -WhatIf -Purpose 'dry run'
  Check '8 -WhatIf names the published tip it would land, queues nothing' ($code -eq 0 -and $o -match 'refs/remotes/origin/p13' -and $o -match 'ahead of the local branch' -and @(JSince $j0 'queued').Count -eq 0) "exit=$code :: $o"
} finally {
  Pop-Location
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RUN_BUILD', 'FAKE_GATE_LOG', 'FAKE_GATE_TREE_LOG') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
