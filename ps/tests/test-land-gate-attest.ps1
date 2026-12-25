# P1 (2026-12-25, coordinator ba444d3f; ADR 0023): a gate verdict is credited ONLY to the tree its evidence attests.
# The incident: codai land of retention-budget-sweeps, 15:34Z. The pre-gate detached the LANDER'S OWN slot onto its merge
# commit (tree 23f233c2); 7 s later the lander itself checked out a new branch at origin/main in that slot; the cloud gate
# ran there and attested main's tree 31dec912; agentq credited 23f233c2 anyway (land-pregate-ok, green ledger,
# land-gate-skipped-green, AGENTQ_LAND_GREEN_TREE), and its restore moved the lander's slot back under it.
# Isolated in %TEMP%; the gate is fake-gate.ps1 with FAKE_GATE_ATTEST=1, which writes the log a CLOUD gate leaves
# (`[agentq-cloud] queued <id>` + `[devcloud] attest sha S delta D tree T` for the tree it actually saw).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$v2 = Join-Path (Split-Path -Parent $Aq) 'agentq-v2.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqga-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'
$env:AGENTQ_SESSION = 'test-ga'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_TREE_LOG = Join-Path $tmp 'gate-trees.log'
$env:FAKE_GATE_GATE_TREE_LOG = Join-Path $tmp 'gate-claimed.log'
$env:FAKE_GATE_ATTEST = '1'
$fakeVars = 'FAKE_GATE_MOVE_FOR', 'FAKE_GATE_MOVE_TO', 'FAKE_GATE_ATTEST_FOR', 'FAKE_GATE_ATTEST_TREE', 'FAKE_GATE_EXIT64_FOR', 'FAKE_GATE_HOLD'
foreach ($v in @($fakeVars) + @('AGENTQ_LAND_NO_PREGATE', 'AGENTQ_NO_GREEN', 'AGENTQ_WHERE', 'AGENTQ_GATE_TREE')) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Gates([string]$rx) { if (Test-Path $env:FAKE_GATE_LOG) { @(Get-Content $env:FAKE_GATE_LOG | Where-Object { $_ -match $rx }) } else { @() } }
# The regex is matched against the PURPOSE field only, so it can be anchored ('^land pregate g1$').
function GateTrees([string]$rx) { if (Test-Path $env:FAKE_GATE_TREE_LOG) { @(Get-Content $env:FAKE_GATE_TREE_LOG | ForEach-Object { $p = $_ -split '\|'; [pscustomobject]@{ purpose = $p[0]; tree = $p[1]; root = $p[2] } } | Where-Object { $_.purpose -match $rx }) } else { @() } }
function TreeOf([string]$rx) { (@(GateTrees $rx | Select-Object -First 1 | ForEach-Object { $_.tree }) -join '') }
function Claimed([string]$rx) { if (Test-Path $env:FAKE_GATE_GATE_TREE_LOG) { @(Get-Content $env:FAKE_GATE_GATE_TREE_LOG | Where-Object { ($_ -split '\|')[0] -match $rx } | ForEach-Object { ($_ -split '\|')[1] }) } else { @() } }
function Journal { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json }) }
function Ev([string]$name, [string]$branch) { @(Journal | Where-Object { $_.event -eq $name -and (-not $branch -or "$($_.PSObject.Properties['branch'].Value)" -eq $branch) }) }
function Tip { (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0] }
function Remote([string]$f) { git -C $repo fetch -q origin 2>$null; (git -C $repo show "origin/dev:$f" 2>$null) -join '' }
function DevTree { git -C $repo fetch -q origin 2>$null; "$(git -C $repo rev-parse 'origin/dev^{tree}')".Trim() }
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
# Real repos ignore .copilot-tmp/ (run-build's logs, and the fake gate's cloud-evidence log, are written there).
Set-Content (Join-Path $repo '.gitignore') '.copilot-tmp/'
Set-Content (Join-Path $repo 'a.txt') 'a'; git -C $repo add a.txt .gitignore; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$repoName = Split-Path -Leaf $repo
$gateCmd = 'pnpm land:gate'
$cfg = Join-Path $tmp 'cfg.json'
function WriteCfg([string]$extra = '') { "{`"taskSlotsPerRepo`":15,`"taskSlotsMachine`":17,`"scratchSlotsMax`":3,`"pregateSlots`":0,`"minFreeCommitGB`":0,`"landGate`":{`"$repoName`":`"$gateCmd`"}$extra}" | Set-Content $cfg }
WriteCfg
$env:AGENTQ_CONFIG = $cfg
$script:slotN = 0
function Slot([string]$branch) {
  $script:slotN++
  Push-Location $repo
  try { $o = AQ lease -Purpose "work $branch" -Branch $branch -Ref origin/dev -Slot "task-$($script:slotN)" -Json } finally { Pop-Location }
  $l = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  if (-not $l -or -not $l.path) { Write-Host "FAIL Slot '$branch' got no lease (exit $code): $o" -ForegroundColor Red; $script:fail++; throw "Slot '$branch' got no lease (exit $code)" }
  git -C $l.path config core.autocrlf false
  $l
}
function Commit($l, [string]$file, [string]$text, [string]$branch) {
  Set-Content (Join-Path $l.path $file) $text; git -C $l.path add $file; git -C $l.path commit -qm "topic $branch"
  git -C $l.path push -q origin $branch 2>$null
}
# origin/dev moves behind the slot's back, so the land's tree is a MERGE the pre-gate has to check out in the slot.
function AdvanceDev([string]$file, [string]$text) {
  git -C $repo fetch -q origin; git -C $repo checkout -q -B dev origin/dev
  Set-Content (Join-Path $repo $file) $text; git -C $repo add $file; git -C $repo commit -qm "other $file"; git -C $repo push -q origin dev 2>$null
}
# The tree the land will push: the topic merged onto the current origin/dev (what the pre-gate computes).
function LandTree($l) { git -C $repo fetch -q origin 2>$null; (@(git -C $repo merge-tree --write-tree --no-messages origin/dev "$(git -C $l.path rev-parse HEAD)") | Select-Object -First 1).Trim() }
function LandFrom([string]$dir, [string[]]$more) {
  Push-Location $dir
  try { $a = @('land', '-Onto', 'dev', '-TimeoutMin', '5') + $more; AQ @a } finally { Pop-Location }
}
function WithEnv([hashtable]$vars, [scriptblock]$body) {
  $prev = @{}; foreach ($k in $vars.Keys) { $prev[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, "$($vars[$k])") }
  try { & $body } finally { foreach ($k in $vars.Keys) { [Environment]::SetEnvironmentVariable($k, $prev[$k]) } }
}
function GreenFile { Join-Path (Join-Path $env:AGENTQ_HOME 'green') "$repoName.json" }
function GreenMap { $f = GreenFile; if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable -DateKind String } else { @{} } }
function GreenFor([string]$tree) { $m = GreenMap; @($m.Keys | Where-Object { $_ -like "$tree|*" } | ForEach-Object { $m[$_] }) }
function QKeys { $f = Join-Path (Join-Path $env:AGENTQ_HOME 'land') "$repoName.json"; if (Test-Path -LiteralPath $f) { @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable).Keys) } else { @() } }

try {
  # G1. THE INCIDENT: the lander checks out a new branch at origin/dev in its own slot while its pre-gate runs.
  $l1 = Slot 'g1'; Commit $l1 'g1.txt' 'g1' 'g1'
  AdvanceDev 'o1.txt' 'o1'
  $x1 = LandTree $l1; $main1 = DevTree
  $o = WithEnv @{ FAKE_GATE_MOVE_FOR = '^land pregate g1$'; FAKE_GATE_MOVE_TO = 'g1-next@origin/dev' } { LandFrom $l1.path @('-Branch', 'g1', '-Purpose', 'land g1') }
  Check 'G1 the land lands g1' ($code -eq 0 -and (Remote 'g1.txt') -eq 'g1' -and (Remote 'o1.txt') -eq 'o1') $o
  Write-Host "  gates so far: $((Gates '.') -join ' | ')" -ForegroundColor DarkGray
  Check 'G1 (fixture) the pre-gate saw main''s tree, not the land''s - the slot really moved' ((TreeOf '^land pregate g1$') -eq $main1 -and $main1 -ne $x1) "seen=$(TreeOf '^land pregate g1$') main=$main1 land=$x1"
  Check 'G1 the pre-gate PASS is NOT credited to the land''s tree (no land-pregate-ok)' (@(Ev 'land-pregate-ok' 'g1').Count -eq 0) ((Ev 'land-pregate-ok' 'g1') | ConvertTo-Json -Compress)
  $u1 = @(Ev 'land-pregate-untrusted' 'g1')
  Check 'G1 journal land-pregate-untrusted names the land''s tree, the attested tree and the moved slot' ($u1.Count -eq 1 -and "$($u1[0].tree)" -eq $x1 -and "$(@($u1[0].attested) -join ',')" -match $main1 -and "$($u1[0].why)" -match 'moved') ($u1 | ConvertTo-Json -Compress)
  Check 'G1 the gate re-ran in the queue, in the land slot, on the tree that landed' (@(Gates '^land gate g1').Count -eq 1 -and (TreeOf '^land gate g1') -eq (DevTree)) ((Gates '.') -join ' | ')
  Check 'G1 the queue did not skip its gate on the false credit (no land-gate-skipped-green)' (@(Ev 'land-gate-skipped-green').Count -eq 0)
  Check 'G1 no pre-gate green entry for the land''s tree (only the land slot''s own PASS)' (@(GreenFor $x1 | Where-Object { "$($_['where'])" -eq 'pre-gate' }).Count -eq 0 -and @(GreenFor $x1 | Where-Object { "$($_['where'])" -eq 'land' }).Count -eq 1) ((GreenFor $x1) | ConvertTo-Json -Compress)
  Check 'G1 the slot stays where the lander moved it (g1-next) - agentq does not put it back over the lander''s work' ("$(git -C $l1.path symbolic-ref -q --short HEAD)".Trim() -eq 'g1-next') "HEAD=$(git -C $l1.path symbolic-ref -q --short HEAD)"
  Check 'G1 journal land-pregate-slot-moved' (@(Ev 'land-pregate-slot-moved' 'g1').Count -eq 1) ((Journal | Where-Object { "$($_.event)" -like 'land-pregate*' } | ForEach-Object event) -join ',')

  # G2. The cloud run attests ANOTHER tree although nothing moved the slot: not credited either.
  $l2 = Slot 'g2'; Commit $l2 'g2.txt' 'g2' 'g2'
  AdvanceDev 'o2.txt' 'o2'
  $x2 = LandTree $l2; $main2 = DevTree; $head2 = git -C $l2.path rev-parse HEAD
  $o = WithEnv @{ FAKE_GATE_ATTEST_FOR = '^land pregate g2$'; FAKE_GATE_ATTEST_TREE = $main2 } { LandFrom $l2.path @('-Branch', 'g2', '-Purpose', 'land g2') }
  Check 'G2 the land lands g2' ($code -eq 0 -and (Remote 'g2.txt') -eq 'g2') $o
  Check 'G2 (fixture) the pre-gate itself saw the land''s tree' ((TreeOf '^land pregate g2$') -eq $x2) "seen=$(TreeOf '^land pregate g2$') land=$x2"
  $u2 = @(Ev 'land-pregate-untrusted' 'g2')
  Check 'G2 a PASS whose cloud run attested another tree is not credited (untrusted, no land-pregate-ok)' (@(Ev 'land-pregate-ok' 'g2').Count -eq 0 -and $u2.Count -eq 1 -and "$(@($u2[0].attested) -join ',')" -match $main2) ($u2 | ConvertTo-Json -Compress)
  Check 'G2 the gate re-ran in the queue' (@(Gates '^land gate g2').Count -eq 1) ((Gates '.') -join ' | ')
  Check 'G2 the slot is back on its branch and commit (nothing moved it, so agentq restores it)' ("$(git -C $l2.path symbolic-ref -q --short HEAD)".Trim() -eq 'g2' -and "$(git -C $l2.path rev-parse HEAD)".Trim() -eq "$head2".Trim())

  # G3. CONTROL: an honest cloud run on the land's tree, slot untouched -> credited, the queue skips its gate.
  $l3 = Slot 'g3'; Commit $l3 'g3.txt' 'g3' 'g3'
  AdvanceDev 'o3.txt' 'o3'
  $x3 = LandTree $l3
  $nSkip = @(Ev 'land-gate-skipped-green').Count
  $o = LandFrom $l3.path @('-Branch', 'g3', '-Purpose', 'land g3')
  Check 'G3 the land lands g3' ($code -eq 0 -and (Remote 'g3.txt') -eq 'g3') $o
  $ok3 = @(Ev 'land-pregate-ok' 'g3')
  Check 'G3 the honest pre-gate is credited to the land''s tree' ($ok3.Count -eq 1 -and "$($ok3[0].tree)" -eq $x3) ($ok3 | ConvertTo-Json -Compress)
  Check 'G3 the queue skipped its gate on that credit' (@(Gates '^land gate g3').Count -eq 0 -and @(Ev 'land-gate-skipped-green').Count -eq $nSkip + 1)
  Check 'G3 the credit records HOW it was verified (attest)' ($ok3.Count -eq 1 -and "$($ok3[0].PSObject.Properties['verified'].Value)" -eq 'attest') ($ok3 | ConvertTo-Json -Compress)

  # G6. The gate is TOLD which tree agentq means it to judge (AGENTQ_GATE_TREE), so a gate wrapper can refuse another.
  Check 'G6 the pre-gate command got AGENTQ_GATE_TREE = the land''s tree' ((@(Claimed '^land pregate g3$') -join '') -eq $x3) ((Get-Content $env:FAKE_GATE_GATE_TREE_LOG -ErrorAction SilentlyContinue) -join ' | ')
  Check 'G6 the in-lock gate command got AGENTQ_GATE_TREE = the land slot''s tree' ((@(Claimed '^land gate g1') | Select-Object -First 1) -eq $x1) ((Get-Content $env:FAKE_GATE_GATE_TREE_LOG -ErrorAction SilentlyContinue) -join ' | ')

  # G4. The IN-LOCK gate's cloud run attests another tree: fail closed - nothing pushed, nothing quarantined.
  $l4 = Slot 'g4'; Commit $l4 'g4.txt' 'g4' 'g4'
  AdvanceDev 'o4.txt' 'o4'
  $main4 = DevTree; $before4 = Tip
  $o = WithEnv @{ AGENTQ_LAND_NO_PREGATE = '1'; FAKE_GATE_ATTEST_FOR = '^land gate g4'; FAKE_GATE_ATTEST_TREE = $main4 } { LandFrom $l4.path @('-Branch', 'g4', '-Purpose', 'land g4') }
  Check 'G4 an in-lock PASS whose cloud run attested another tree is NOT pushed (exit 6)' ($code -eq 6 -and (Tip) -eq $before4) "exit=$code`n$o"
  $u4 = @(Ev 'land-gate-untrusted')
  Check 'G4 journal land-gate-untrusted names both trees' ($u4.Count -eq 1 -and "$(@($u4[0].attested) -join ',')" -match $main4) ($u4 | ConvertTo-Json -Compress)
  Check 'G4 the topic is not quarantined (the verdict was not about it)' ((QKeys) -notcontains 'g4') ((QKeys) -join ',')
  $o = WithEnv @{ AGENTQ_LAND_NO_PREGATE = '1' } { LandFrom $l4.path @('-Branch', 'g4', '-Purpose', 'land g4 again') }
  Check 'G4 a re-land with an honest gate lands' ($code -eq 0 -and (Remote 'g4.txt') -eq 'g4') $o

  # G5. A pre-gate green entry written by an engine that never checked the attest is not trusted: the pre-gate runs.
  $l5 = Slot 'g5'; Commit $l5 'g5.txt' 'g5' 'g5'
  AdvanceDev 'o5.txt' 'o5'
  $x5 = LandTree $l5
  $h = [BitConverter]::ToString([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes($gateCmd))).Replace('-', '').Substring(0, 12).ToLowerInvariant()
  $gm = GreenMap
  $gm["$x5|$h"] = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('o'); sec = 1; where = 'pre-gate'; by = 'old-engine'; gate = $gateCmd }
  New-Item -ItemType Directory -Force (Split-Path -Parent (GreenFile)) | Out-Null
  [IO.File]::WriteAllText((GreenFile), ($gm | ConvertTo-Json -Depth 5))
  $o = LandFrom $l5.path @('-Branch', 'g5', '-Purpose', 'land g5')
  Check 'G5 an old-engine pre-gate green entry (no verified) is not trusted: the pre-gate runs' (@(Gates '^land pregate g5$').Count -eq 1) "$o`n$((Gates '.') -join ' | ')"
  Check 'G5 lands' ($code -eq 0 -and (Remote 'g5.txt') -eq 'g5') $o

  # G8. A pre-gate FAILURE in a slot the lander moved is not the topic's: no quarantine, the queue gates the real tree.
  git -C $repo fetch -q origin; git -C $repo checkout -q -B badref origin/dev
  Set-Content (Join-Path $repo 'bad.txt') 'x'; git -C $repo add bad.txt; git -C $repo commit -qm 'a branch the lander moves to'
  git -C $repo checkout -q dev
  $l8 = Slot 'g8'; Commit $l8 'g8.txt' 'g8' 'g8'
  AdvanceDev 'o8.txt' 'o8'
  $o = WithEnv @{ FAKE_GATE_MOVE_FOR = '^land pregate g8$'; FAKE_GATE_MOVE_TO = 'g8-next@badref' } { LandFrom $l8.path @('-Branch', 'g8', '-Purpose', 'land g8') }
  Check 'G8 the land lands g8 (the moved slot''s red tree is not the topic''s)' ($code -eq 0 -and (Remote 'g8.txt') -eq 'g8' -and -not (Remote 'bad.txt')) $o
  Check 'G8 not quarantined, no land-pregate-quarantined' ((QKeys) -notcontains 'g8' -and @(Ev 'land-pregate-quarantined' 'g8').Count -eq 0) ((QKeys) -join ',')
  Check 'G8 journal land-pregate-untrusted carries the failing exit' (@(Ev 'land-pregate-untrusted' 'g8' | Where-Object { "$($_.exit)" -eq '1' }).Count -eq 1) ((Ev 'land-pregate-untrusted' 'g8') | ConvertTo-Json -Compress)

  # G9. landExactTree (the coordinator's path rule): a gate that ran NO cloud job - a local run, or the repo's own-tree
  # reuse - is credited only for a land that touches nothing but the listed paths. A code land is not pushed on it.
  WriteCfg ',"landExactTree":{"repo":["docs/**","plan/**","*.md"]}'
  $l9c = Slot 'g9'; Commit $l9c 'g9.txt' 'g9' 'g9'
  $before9 = Tip
  $o = WithEnv @{ FAKE_GATE_ATTEST = '' } { LandFrom $l9c.path @('-Branch', 'g9', '-Purpose', 'land g9') }
  Check 'G9 a code land whose gates ran no cloud job is NOT pushed (exit 6)' ($code -eq 6 -and (Tip) -eq $before9) "exit=$code`n$o"
  $u9 = @(Ev 'land-pregate-untrusted' 'g9')
  Check 'G9 the pre-gate is not credited: an exact-tree verdict is required' ($u9.Count -eq 1 -and "$($u9[0].why)" -match 'exact-tree verdict is required') ($u9 | ConvertTo-Json -Compress)
  Check 'G9 the in-lock gate is not credited either, and nothing is quarantined' (@(Ev 'land-gate-untrusted' | Where-Object { "$($_.why)" -match 'exact-tree verdict is required' }).Count -eq 1 -and (QKeys) -notcontains 'g9') ((Ev 'land-gate-untrusted') | ConvertTo-Json -Compress)
  # G10. docs/** plus a ROOT-level *.md, with no cloud job: credited on the intact slot, and it lands.
  $l10 = Slot 'g10'
  New-Item -ItemType Directory -Force (Join-Path $l10.path 'docs') | Out-Null
  Set-Content (Join-Path $l10.path 'docs\g10.md') 'g10'; Set-Content (Join-Path $l10.path 'NOTES.md') 'notes'
  git -C $l10.path add docs/g10.md NOTES.md; git -C $l10.path commit -qm 'topic g10'; git -C $l10.path push -q origin g10 2>$null
  $o = WithEnv @{ FAKE_GATE_ATTEST = '' } { LandFrom $l10.path @('-Branch', 'g10', '-Purpose', 'land g10') }
  Check 'G10 a docs/ + root *.md land with no cloud job lands' ($code -eq 0 -and (Remote 'docs/g10.md') -eq 'g10' -and (Remote 'NOTES.md') -eq 'notes') $o
  $ok10 = @(Ev 'land-pregate-ok' 'g10')
  Check 'G10 ... credited on the intact slot (verified=slot-intact)' ($ok10.Count -eq 1 -and "$($ok10[0].PSObject.Properties['verified'].Value)" -eq 'slot-intact') ($ok10 | ConvertTo-Json -Compress)
  # G11. A .md BELOW the root is not exempt (it can be bundled or read by a gate): no cloud job, not pushed.
  $l11 = Slot 'g11'
  New-Item -ItemType Directory -Force (Join-Path $l11.path 'pkg') | Out-Null
  Set-Content (Join-Path $l11.path 'pkg\README.md') 'pkg readme'
  git -C $l11.path add pkg/README.md; git -C $l11.path commit -qm 'topic g11'; git -C $l11.path push -q origin g11 2>$null
  $before11 = Tip
  $o = WithEnv @{ FAKE_GATE_ATTEST = '' } { LandFrom $l11.path @('-Branch', 'g11', '-Purpose', 'land g11') }
  Check 'G11 a pkg/README.md land with no cloud job is NOT pushed (a nested .md is not exempt)' ($code -eq 6 -and (Tip) -eq $before11) "exit=$code`n$o"
  WriteCfg

  # H1. A land never pushes past the hooks: HUSKY=0 leaked into `agentq land` (EB3's wave-2 helper did) is removed from
  # the land's own environment and journalled. A plain git pre-push hook records what the push really carried.
  $hookLog = Join-Path $tmp 'pre-push-env.log'
  $hookFile = Join-Path $repo '.git\hooks\pre-push'
  [IO.File]::WriteAllText($hookFile, "#!/bin/sh`necho `"HUSKY=`${HUSKY-unset}`" >> '$($hookLog -replace '\\', '/')'`nexit 0`n")
  $l9 = Slot 'h1'; Commit $l9 'h1.txt' 'h1' 'h1'
  Remove-Item -LiteralPath $hookLog -ErrorAction SilentlyContinue
  $o = WithEnv @{ HUSKY = '0' } { LandFrom $l9.path @('-Branch', 'h1', '-Purpose', 'land h1') }
  Check 'H1 the land lands h1' ($code -eq 0 -and (Remote 'h1.txt') -eq 'h1') $o
  $hl = @(if (Test-Path -LiteralPath $hookLog) { Get-Content -LiteralPath $hookLog })
  Check 'H1 the push ran the hook WITHOUT HUSKY=0 (removed from the land''s environment)' ($hl.Count -ge 1 -and @($hl | Where-Object { $_ -ne 'HUSKY=unset' }).Count -eq 0) ($hl -join ' | ')
  Check 'H1 journal land-env-scrubbed names HUSKY=0, and the land said so' (@(Ev 'land-env-scrubbed' | Where-Object { "$(@($_.vars) -join ',')" -match 'HUSKY=0' }).Count -eq 1 -and "$o" -match 'removed HUSKY=0') $o
  Remove-Item -LiteralPath $hookFile -Force -ErrorAction SilentlyContinue

  # Q1. agentq run INSIDE a PowerShell session (`& agentq.ps1`), not as its own process. A GetNewClosure() block is
  # bound to a module linked to the GLOBAL scope, so it could not see agentq's functions: 2026-12-25 16:29Z
  # 577ce447's land died with "Test-LandSlotAdmitGate is not recognized" the moment it was admitted.
  $lq = Slot 'q1'; Commit $lq 'q1.txt' 'q1' 'q1'
  Push-Location $lq.path
  try {
    $o = @(& pwsh -NoProfile -Command "& '$Aq' land -Onto dev -TimeoutMin 5 -Branch q1 -Purpose 'land q1'; exit `$LASTEXITCODE" 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $qcode = $LASTEXITCODE
  } finally { Pop-Location }
  Check 'Q1 a land run with `& agentq.ps1` inside a session is admitted and lands' ($qcode -eq 0 -and (Remote 'q1.txt') -eq 'q1') "exit=$qcode`n$o"
  Check 'Q1 ... and no agentq function was "not recognized" on the way' ("$o" -notmatch 'is not recognized') $o

  # S2. No GetNewClosure() block calls an agentq function by name: it must capture the function (`${function:...}`).
  $fnNames = @{}
  foreach ($file in @($v2, $Aq)) {
    $fa = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    foreach ($fd in $fa.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $fnNames[$fd.Name] = $true }
  }
  $v2Ast = [System.Management.Automation.Language.Parser]::ParseFile($v2, [ref]$null, [ref]$null)
  $closures = @($v2Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($n.Member.Value)" -eq 'GetNewClosure' }, $true))
  $byName = @(foreach ($cl in $closures) { foreach ($ca in $cl.Expression.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) { $cn = $ca.GetCommandName(); if ($cn -and $fnNames.ContainsKey($cn)) { "$cn @ line $($ca.Extent.StartLineNumber)" } } })
  Check 'S2 no GetNewClosure() block calls an agentq function by name' ($closures.Count -ge 3 -and -not $byName.Count) "closures=$($closures.Count) by-name: $($byName -join '; ')"

  # S1. The exit-64 retry runs BEFORE the slot is put back: run after the restore, it judged the lander's own
  # branch and its PASS was credited to the merge tree the land pushes.
  $src = Get-Content -LiteralPath $v2 -Raw
  $iRetry = $src.IndexOf('(retry after exit 64)')
  $iRestore = $src.IndexOf('checkout -q $branchNow')
  Check 'S1 the exit-64 retry sits before the slot restore (it judges the land''s tree, not the lander''s branch)' ($iRetry -gt 0 -and $iRestore -gt 0 -and $iRetry -lt $iRestore) "retry@$iRetry restore@$iRestore"
} finally {
  foreach ($v in @($fakeVars) + @('AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RUN_BUILD', 'FAKE_GATE_LOG', 'FAKE_GATE_TREE_LOG', 'FAKE_GATE_GATE_TREE_LOG', 'FAKE_GATE_ATTEST', 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_NO_ENV_COPY', 'AGENTQ_NO_PREP', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_FLAKES', 'AGENTQ_NO_POSTLAND', 'AGENTQ_LAND_BATCH', 'AGENTQ_LAND_NO_PREGATE')) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
