# ADR 0009 stage 0 (OQ-010): ps/install.ps1 installs every mapped file byte for byte (hook-pre.ps1 and
# its suite included), MERGES agentq-config.json instead of replacing it, records what it installed, and
# reports drift. Runs against a throwaway destination (AGENTQ_INSTALL_DIR); the live folder is never
# written. -SkipTests on every call: this suite tests the installer, not the suites it would gate on.
param([string]$Src = (Join-Path $PSScriptRoot '..'))
$ErrorActionPreference = 'Stop'
$Src = (Resolve-Path $Src).Path
$installer = Join-Path $Src 'install.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$dst = Join-Path $tmp 'dst'
New-Item -ItemType Directory -Force $dst | Out-Null
# Snapshot the checkout and install FROM THE SNAPSHOT: every check here compares the installed bytes to
# the source it copied from, so an external writer touching ps/ mid-suite (another agent, an autosync, a
# hook) made the suite fail with a drift that does not exist (2026-11-20: 3 FAILs in a parallel run,
# green alone). The copy is what the installer reads, so the semantics are unchanged.
$liveSrc = $Src
$Src = Join-Path $tmp 'src'
Copy-Item -LiteralPath $liveSrc -Destination $Src -Recurse -Force
$installer = Join-Path $Src 'install.ps1'
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function Install([string]$from, [string[]]$more) {
  $env:AGENTQ_INSTALL_DIR = $dst
  try { $o = @(& pwsh -NoProfile -File (Join-Path $from 'install.ps1') @more 2>&1 | ForEach-Object { "$_" }) } finally { Remove-Item Env:AGENTQ_INSTALL_DIR -ErrorAction SilentlyContinue }
  $script:code = $LASTEXITCODE
  $o -join "`n"
}
function Sha([string]$p) { (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
# The map, read from the installer text: 'source' = 'destination' pairs inside the $map block.
$text = [IO.File]::ReadAllText($installer)
$block = [regex]::Match($text, '(?s)\$map = \[ordered\]@\{(.*?)\r?\n\}').Groups[1].Value
$map = [ordered]@{}
foreach ($m in [regex]::Matches($block, "'([^']+)'\s*=\s*'([^']+)'")) { $map[$m.Groups[1].Value] = $m.Groups[2].Value }
$cfgKey = 'bin\agentq-config.json'
$live = Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json'
$liveStamp = if (Test-Path -LiteralPath $live) { (Get-Item -LiteralPath $live).LastWriteTimeUtc.Ticks } else { 0 }
try {
  Check '0 the map was read from the installer' ($map.Count -ge 60 -and $map.Contains($cfgKey)) "pairs=$($map.Count)"
  Check '0 hook-pre.ps1 and its suite are in the map (they lived only in the installed folder before)' ($map['hooks\hook-pre.ps1'] -eq 'hooks\hook-pre.ps1' -and $map['tests\test-hook-pre.ps1'] -eq 'hooks\test-hook-pre.ps1')
  $missing = @($map.Keys | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Src $_)) })
  Check '0 every mapped source file exists in this checkout' ($missing.Count -eq 0) ($missing -join ', ')

  # 0b. every .ps1 a RESIDENT member starts from $here must travel with it. The resident family is the one
  # group installed FLAT into a single folder and started out of that folder by name, so a member whose
  # fixture is missing from the map fails only where it matters - on an installed copy. That is exactly how
  # verify-resident.ps1 lost case 5: it launches dummy-silent.ps1 as its silent peer, the fixture was in the
  # checkout but not in the map, so the installed copy started a nonexistent -File, no peer bound the pipe,
  # case 5 measured the "no server" fallback (~1449 ms, under the 1500 ms floor) and printed `deadline=False`
  # while the same revision passed from a source directory (2026-11-28).
  # Scoped deliberately, and same-directory only: a wider form over every mapped script also matched
  # `Join-Path $PSScriptRoot 'fake-land.ps1'` (an env fixture in tests\) and a Copy-Item SOURCE in devcloud\,
  # neither of which is a sibling the installed script starts. Only names present in the checkout are
  # required: hookc.exe/hookc4.exe are build products and server.log is runtime output, so they are absent
  # from both the map and the checkout. Mutation: drop the dummy-silent.ps1 row and this Check goes red.
  $brother = [ordered]@{}
  $brotherRx = 'Join-Path\s+\$(?:here|PSScriptRoot)\s+''([^''\\/]+\.ps1)'''
  foreach ($k in @($map.Keys)) {
    if ($k -notmatch '^hooks\\resident\\[^\\]+\.ps1$') { continue }
    $kp = Join-Path $Src $k
    if (-not (Test-Path -LiteralPath $kp)) { continue }
    foreach ($m in [regex]::Matches([IO.File]::ReadAllText($kp), $brotherRx)) {
      $sib = 'hooks\resident\' + $m.Groups[1].Value
      if ((Test-Path -LiteralPath (Join-Path $Src $sib)) -and -not $map.Contains($sib)) { $brother[$k + ' -> ' + $m.Groups[1].Value] = 1 }
    }
  }
  Check '0b every sibling .ps1 a resident member starts from $here is mapped too' ($brother.Count -eq 0) ((@($brother.Keys)) -join ', ')

  # 1. fresh destination: everything lands, byte for byte
  $o = Install $Src @('-SkipTests')
  Check '1 install into an empty folder exits 0' ($code -eq 0) $o
  $diff = @($map.Keys | Where-Object { -not (Test-Path -LiteralPath (Join-Path $dst $map[$_])) -or (Sha (Join-Path $Src $_)) -ne (Sha (Join-Path $dst $map[$_])) })
  Check '1 every installed copy is byte-equal to the repository copy' ($diff.Count -eq 0) ($diff -join ', ')
  Check '1 hook-pre.ps1 installed byte-equal' ((Sha (Join-Path $Src 'hooks\hook-pre.ps1')) -eq (Sha (Join-Path $dst 'hooks\hook-pre.ps1')))
  $o = Install $Src @('-Check')
  Check '1 -Check right after: in sync, exit 0' ($code -eq 0 -and $o -match 'in sync') $o
  $o = Install $Src @('-SkipTests')
  Check '1 a second install changes nothing (0 files)' ($code -eq 0 -and $o -match 'install: 0 file') $o

  # 2. the record of what was installed
  $mf = Get-Content -LiteralPath (Join-Path $dst 'bin\agentq-install.json') -Raw | ConvertFrom-Json
  $bad = @($mf.files.PSObject.Properties | Where-Object { (Sha (Join-Path $dst $_.Name)) -ne $_.Value })
  Check '2 manifest: source folder, time, and a SHA-256 per installed file that matches the file' ($mf.src -eq $Src -and $mf.at -and @($mf.files.PSObject.Properties).Count -eq ($map.Count - 1) -and $bad.Count -eq 0) "files=$(@($mf.files.PSObject.Properties).Count) bad=$($bad.Count)"
  Check '2 manifest leaves the config out (a local override is not drift)' (-not $mf.files.PSObject.Properties['bin\agentq-config.json'])

  # 3. the config is merged: local values stay, missing keys are added, nothing is dropped
  $cfgDst = Join-Path $dst 'bin\agentq-config.json'
  $c = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $srcCfg = Get-Content -LiteralPath (Join-Path $Src $cfgKey) -Raw | ConvertFrom-Json -AsHashtable
  $dropKey = @($srcCfg.Keys | Where-Object { $_ -ne 'taskSlotsMachine' })[-1]
  $c['taskSlotsMachine'] = 99; $c['localOnly'] = @{ kept = $true }; $c.Remove($dropKey)
  [IO.File]::WriteAllText($cfgDst, ($c | ConvertTo-Json -Depth 8))
  $o = Install $Src @('-Check')
  Check '3 a key missing from the installed config is reported as drift (config only)' ($code -eq 1 -and $o -match 'DRIFT: bin\\agentq-config\.json\s*$') $o
  $o = Install $Src @('-SkipTests')
  $c2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  Check '3 install adds the missing key from the checkout' ($code -eq 0 -and $c2.ContainsKey($dropKey) -and (($c2[$dropKey] | ConvertTo-Json -Depth 8 -Compress) -eq ($srcCfg[$dropKey] | ConvertTo-Json -Depth 8 -Compress)) -and $o -match "merged .*added $([regex]::Escape($dropKey))") $o
  Check '3 a local value is kept (slot caps were silently shrunk by an install twice)' ($c2['taskSlotsMachine'] -eq 99)
  Check '3 a key only the installed copy has is kept' ($c2.ContainsKey('localOnly') -and $c2['localOnly']['kept'] -eq $true)
  $bk = @(Get-ChildItem -LiteralPath (Join-Path $dst '.backup') -Directory | Sort-Object Name)[-1]
  Check '3 the previous config is in the backup folder' ((Test-Path -LiteralPath (Join-Path $bk.FullName 'bin\agentq-config.json')) -and (Get-Content -LiteralPath (Join-Path $bk.FullName 'bin\agentq-config.json') -Raw) -match '"taskSlotsMachine":\s*99')
  $o = Install $Src @('-Check')
  Check '3 a config that only differs in local values is in sync' ($code -eq 0 -and $o -match 'in sync') $o

  # 3b. a NESTED key inside a map the installed config already has - the landGate case (2026-11-21):
  # a top-level-only merge kept the installed `landGate` value and silently dropped a new per-repo entry
  # from the checkout, so the live config never carried codai's gate. Mutation: make Merge-ConfigMap
  # non-recursive and this Check goes red.
  $cg = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $cg['landGate'] = @{ keepme = 'local' }
  [IO.File]::WriteAllText($cfgDst, ($cg | ConvertTo-Json -Depth 8))
  $o = Install $Src @('-SkipTests')
  $cg2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  Check '3b a nested key the installed map lacks is added from the checkout' ($code -eq 0 -and $cg2['landGate']['keepme'] -eq 'local' -and $cg2['landGate'].Count -eq ($srcCfg['landGate'].Count + 1) -and $o -match 'added landGate\.') $o

  # 3d. an EXISTING nested key whose VALUE the checkout CHANGED - the landGate case (2026-11-25). A land
  # gate is a repo policy, not a machine value, so the checkout owns it. Installed-wins made a gate change
  # undeliverable twice over: the value was kept AND, because the merge reported only ADDED keys, the
  # merged text was discarded and the live file was not even rewritten. Mutation: put the generic
  # `$o[$k] = Merge-ConfigMap $path $tv $fv` branch back in front of the landGate one and this Check goes
  # red (measured: it does).
  $cl = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $clRepo = @($srcCfg['landGate'].Keys)[0]
  $clOld = "$($cl['landGate'][$clRepo])"
  $cl['landGate'][$clRepo] = 'a stale gate the checkout disagrees with'
  [IO.File]::WriteAllText($cfgDst, ($cl | ConvertTo-Json -Depth 8))
  # the checkout changes an EXISTING live key, so it is accepted explicitly (3g, ADR 0025)
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', "landGate.$clRepo")
  $cl2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  Check "3d a landGate value the checkout changed replaces the installed one (checkout owns the gate)" ($code -eq 0 -and "$($cl2['landGate'][$clRepo])" -eq "$($srcCfg['landGate'][$clRepo])" -and "$($cl2['landGate'][$clRepo])" -ne 'a stale gate the checkout disagrees with' -and $o -match [regex]::Escape("changed landGate.$clRepo = $($srcCfg['landGate'][$clRepo])")) "${clRepo}: was '$clOld' -> '$($cl2['landGate'][$clRepo])' || $o"
  Check '3d a landGate repo only the installed copy names is still kept' ($cl2['landGate']['keepme'] -eq 'local')
  Check '3d the gate fix is in sync afterwards (a re-install changes nothing)' ((Install $Src @('-Check')) -match 'in sync')

  # 3c. an ARRAY the installed config already has must GROW. Treating a list as a scalar ("the installed
  # copy wins") means a new list item never reaches the live config: 2026-11-23 the checkout's
  # `gateSuites.agentq` went from 17 to 25 names, the merge kept the installed 17, and the gate therefore
  # ran without the six land suites - a land-engine change could land behind a gate that never exercised
  # the land engine. Mutation: drop the array branch in Merge-ConfigMap and this Check goes red.
  $ca = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $ga = @($srcCfg['gateSuites']['agentq'])
  $ca['gateSuites']['agentq'] = @(@($ga)[0], @($ga)[1]) + @('suite only the local copy has')
  [IO.File]::WriteAllText($cfgDst, ($ca | ConvertTo-Json -Depth 8))
  # the growth changes an EXISTING live key, so it is accepted explicitly (3g, ADR 0025)
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', 'gateSuites.agentq')
  $ca2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $got = @($ca2['gateSuites']['agentq'])
  Check '3c an installed array gains the checkout items, keeping its own and its order' ($code -eq 0 -and $got.Count -eq ($ga.Count + 1) -and $got[0] -eq $ga[0] -and $got[1] -eq $ga[1] -and ($got -contains 'suite only the local copy has') -and $got[-1] -eq $ga[-1] -and $o -match 'gateSuites\.agentq \+=') "count=$($got.Count) got=$($got -join ', ') || $o"
  Check '3c the union is in sync afterwards (a re-install changes nothing)' ((Install $Src @('-Check')) -match 'in sync')

  # 3e. a SCALAR the checkout turned into an ARRAY (2026-12-11): `cloudWorkspaces.vitals` went from
  # "vitals-win" (string) to ["vitals-win","vitals-win-2"] so vitals' rust and android lanes run on two
  # VMs instead of serialising. The generic installed-wins branch kept the STRING, and the placement
  # short-circuits for a string (`Resolve-WorkspaceForLane` returns it verbatim), so the lane pin was
  # silently ignored and the array never reached the live config. Mutation: drop the shape branch in
  # Merge-ConfigMap and this Check goes red (the installed value stays a string).
  $cs = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $cs['cloudWorkspaces']['vitals'] = "$(@($srcCfg['cloudWorkspaces']['vitals'])[0])"
  [IO.File]::WriteAllText($cfgDst, ($cs | ConvertTo-Json -Depth 8))
  # the shape change rewrites an EXISTING live key, so it is accepted explicitly (3g, ADR 0025)
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', 'cloudWorkspaces.vitals')
  $cs2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $sv = @($srcCfg['cloudWorkspaces']['vitals']); $gv = @($cs2['cloudWorkspaces']['vitals'])
  Check '3e a scalar the checkout made an array takes the checkout value (shape change propagates)' ($code -eq 0 -and ($gv -join ',') -eq ($sv -join ',') -and $o -match 'changed cloudWorkspaces\.vitals') "got=$($gv -join ',') || $o"
  Check '3e the shape change is in sync afterwards (a re-install changes nothing)' ((Install $Src @('-Check')) -match 'in sync')

  # 3f. an array of OBJECTS (2026-12-24): `cloudAutoscale.burstTargets` = [{project, zone, ...}] was the
  # first one, and the union compared its items by reference - a parsed map is a new instance on every read,
  # so every install re-appended all of them (3 -> 6 -> 9) and the config was never in sync. Items compare
  # by value now: an installed list that already holds the checkout's objects gains nothing, and a new
  # object from the checkout is still added once. Mutation: compare with `$tv -notcontains $_` again.
  # $Src is this suite's own snapshot, so its config is edited for this case and restored after it.
  $srcCfgPath = Join-Path $Src $cfgKey
  $srcCfgText = [IO.File]::ReadAllText($srcCfgPath)
  try {
    $so = $srcCfgText | ConvertFrom-Json -AsHashtable
    $so['objList'] = @([ordered]@{ project = 'p'; zone = 'z-a' }, [ordered]@{ project = 'p'; zone = 'z-b' })
    [IO.File]::WriteAllText($srcCfgPath, ($so | ConvertTo-Json -Depth 8))
    $co = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
    $co['objList'] = @([ordered]@{ project = 'p'; zone = 'z-a' })
    [IO.File]::WriteAllText($cfgDst, ($co | ConvertTo-Json -Depth 8))
    # the growth changes an EXISTING live key, so it is accepted explicitly (3g, ADR 0025)
    $o = Install $Src @('-SkipTests', '-AcceptConfigChange', 'objList')
    $co2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
    $zones = @($co2['objList'] | ForEach-Object { $_['zone'] })
    Check '3f an object list gains only the new object (no duplicate of an equal one)' ($code -eq 0 -and ($zones -join ',') -eq 'z-a,z-b') "zones=$($zones -join ',') || $o"
    Check '3f the object union is in sync afterwards (a re-install changes nothing)' ((Install $Src @('-Check')) -match 'in sync')
  } finally { [IO.File]::WriteAllText($srcCfgPath, $srcCfgText) }
  $co3 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $co3.Remove('objList'); [IO.File]::WriteAllText($cfgDst, ($co3 | ConvertTo-Json -Depth 8))

  # 3g. (g) the CONFIG-UNION GUARD (2026-12-25, coordinator ba444d3f; ADR 0025). The merge rules above CHANGE keys the
  # live copy already has (3c growth, 3d landGate, 3e shape, 3f objects), and the live copy is where deliberate
  # mitigations live: at the P1 install `landHookToolchainPaths.codai` was emptied to [] by hand, and the next install's
  # union would have put apps/**, packages/** straight back with one `added ... +=` line. An install whose merge would
  # drop or change an EXISTING key is refused - exit 4, nothing written, nothing gated - unless the key is named in
  # -AcceptConfigChange (exact dotted path). -Check flags the same. A new key alone and a kept local value (3) are
  # never refused. Mutation: drop the refusal in install.ps1 and 3g-a goes red (the union quietly re-adds the items).
  $gRepo = @($srcCfg['landHookToolchainPaths'].Keys | Where-Object { @($srcCfg['landHookToolchainPaths'][$_]).Count -gt 0 })[0]
  Check '3g the fixture: the checkout names a non-empty landHookToolchainPaths list' ([bool]$gRepo) "keys=$(@($srcCfg['landHookToolchainPaths'].Keys) -join ',')"
  $gPath = "landHookToolchainPaths.$gRepo"
  $cgk = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $cgk['landHookToolchainPaths'][$gRepo] = @()
  [IO.File]::WriteAllText($cfgDst, ($cgk | ConvertTo-Json -Depth 8))
  $gVictim = Join-Path $dst 'bin\agentq-msgs.ps1'
  Add-Content -LiteralPath $gVictim -Value '# a hand edit the refused install must leave alone'
  $gCfgSha = Sha $cfgDst; $gVictimSha = Sha $gVictim
  $gBackups = @(Get-ChildItem -LiteralPath (Join-Path $dst '.backup') -Directory -ErrorAction SilentlyContinue).Count
  Start-Sleep -Milliseconds 1100   # backup folders are named to the second: a write here would show as a new one
  $o = Install $Src @('-SkipTests')
  Check '3g-a an install that would change an EXISTING key is REFUSED (exit 4) and names the accept it needs' ($code -eq 4 -and $o -match 'REFUSED' -and $o -match "-AcceptConfigChange $([regex]::Escape($gPath))") "exit=$code || $o"
  Check '3g-a ... and nothing was written: the live config, a drifted file and the backups are untouched' ((Sha $cfgDst) -eq $gCfgSha -and (Sha $gVictim) -eq $gVictimSha -and @(Get-ChildItem -LiteralPath (Join-Path $dst '.backup') -Directory -ErrorAction SilentlyContinue).Count -eq $gBackups)
  $o = Install $Src @('-Check')
  Check '3g-b -Check flags the change with the exact accept it needs, and still reports DRIFT' ($code -eq 1 -and $o -match "CONFIG: .*$([regex]::Escape($gPath))" -and $o -match "-AcceptConfigChange $([regex]::Escape($gPath))" -and $o -match 'DRIFT: ') $o
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', 'gateSuites.agentq')
  Check '3g-c accepting ANOTHER key does not cover it (refused; the stray accept is reported)' ($code -eq 4 -and $o -match 'matches no change' -and (Sha $cfgDst) -eq $gCfgSha) "exit=$code || $o"
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', 'landHookToolchainPaths')
  Check '3g-c a PARENT path does not accept its children (exact paths only)' ($code -eq 4 -and (Sha $cfgDst) -eq $gCfgSha) "exit=$code || $o"
  $o = Install $Src @('-SkipTests', '-AcceptConfigChange', $gPath)
  $cgk2 = Get-Content -LiteralPath $cfgDst -Raw | ConvertFrom-Json -AsHashtable
  $gGot = @($cgk2['landHookToolchainPaths'][$gRepo]); $gWant = @($srcCfg['landHookToolchainPaths'][$gRepo])
  Check '3g-d the exact accept installs, and the merge result is what it always was' ($code -eq 0 -and ($gGot -join ',') -eq ($gWant -join ',') -and (Sha $gVictim) -eq (Sha (Join-Path $Src 'bin\agentq-msgs.ps1'))) "exit=$code got=$($gGot -join ',') || $o"
  Check '3g-d the accepted change is printed with its live and merged value' ($o -match "config: ACCEPTED .*$([regex]::Escape($gPath))") $o
  $gmf = Get-Content -LiteralPath (Join-Path $dst 'bin\agentq-install.json') -Raw | ConvertFrom-Json
  Check '3g-d ... and recorded in the manifest (configAccepted)' (@($gmf.configAccepted | Where-Object { "$_" -like "${gPath}:*" }).Count -eq 1) "configAccepted=$(@($gmf.configAccepted) -join ' | ')"
  Check '3g-e in sync afterwards: a re-install needs no accept' ((Install $Src @('-Check')) -match 'in sync')
  # pinned by text (the suite installs with -SkipTests): the refusal sits BEFORE the test gate, so a refused install
  # costs seconds and gates nothing
  $gRefIdx = $text.IndexOf('if ($cfgUnaccepted.Count) {'); $gGateIdx = $text.IndexOf('if (-not $SkipTests) {')
  Check '3g-f the refusal runs BEFORE the test gate' ($gRefIdx -gt 0 -and $gGateIdx -gt 0 -and $gRefIdx -lt $gGateIdx) "refusal=$gRefIdx gate=$gGateIdx"
  # the pure diff (the region install.ps1 marks): a grown list and a dropped key are findings; an equal value, a kept
  # local value and a NEW key are not
  $cgBlock = [regex]::Match($text, '(?s)# --- config guard \(begin\).*?# --- config guard \(end\) ---').Value
  Check '3g-g the config guard region is present' ([bool]$cgBlock)
  if ($cgBlock) {
    Invoke-Expression $cgBlock
    $gLive = [ordered]@{ a = 1; m = [ordered]@{ x = @('p'); y = 'keep' }; gone = 'v' }
    $gMrg = [ordered]@{ a = 1; m = [ordered]@{ x = @('p', 'q'); y = 'keep'; z = 'new' }; added = 2 }
    $gF = (@(Get-ConfigKeyChanges '' $gLive $gMrg) | ForEach-Object { "$($_.path)=$($_.kind)" }) -join ','
    Check '3g-g the diff names a grown list and a dropped key, and nothing else' ($gF -eq 'm.x=changed,gone=dropped') $gF
  }

  # 4. a hand-edited installed file: reported, restored, the edit kept in the backup
  Start-Sleep -Milliseconds 1100   # backup folders are named to the second
  $victim = Join-Path $dst 'hooks\hook-pre.ps1'
  Add-Content -LiteralPath $victim -Value '# edited by hand'
  $o = Install $Src @('-Check')
  Check '4 a hand edit of an installed file is reported as drift' ($code -eq 1 -and $o -match 'hooks\\hook-pre\.ps1') $o
  $o = Install $Src @('-SkipTests')
  Check '4 install restores it byte-equal' ($code -eq 0 -and (Sha $victim) -eq (Sha (Join-Path $Src 'hooks\hook-pre.ps1')) -and $o -match 'installed hooks\\hook-pre\.ps1') $o
  $bk = @(Get-ChildItem -LiteralPath (Join-Path $dst '.backup') -Directory | Sort-Object Name)[-1]
  Check '4 the edited copy is in the backup folder' ((Test-Path -LiteralPath (Join-Path $bk.FullName 'hooks\hook-pre.ps1')) -and (Get-Content -LiteralPath (Join-Path $bk.FullName 'hooks\hook-pre.ps1') -Raw) -match 'edited by hand')
  Check '4 no half-written file is left behind' (@(Get-ChildItem -LiteralPath $dst -Recurse -File -Filter '*.new').Count -eq 0)

  # 4a. a SOURCE file that carries a Zone.Identifier ("downloaded from the Internet") must not leave the
  # installed copy un-runnable: Copy-Item preserves alternate data streams, so without an Unblock-File the
  # live copy fails with "cannot be loaded ... is not digitally signed" under RemoteSigned and the daemon
  # silently never starts (2026-11-20, live git-autosync.ps1). Mutation: drop the Unblock-File in
  # install.ps1 and the second Check below goes red.
  Start-Sleep -Milliseconds 1100
  $motwSrc = Join-Path $Src 'hooks\hook-pre.ps1'
  [IO.File]::WriteAllText("$motwSrc`:Zone.Identifier", "[ZoneTransfer]`r`nZoneId=3`r`n")
  Add-Content -LiteralPath $victim -Value '# edited again'
  $o = Install $Src @('-SkipTests')
  Check '4a the MOTW source is installed (drift seen)' ($code -eq 0 -and $o -match 'installed hooks\\hook-pre\.ps1') $o
  $unblocked = -not (Get-Item -LiteralPath $victim -Stream Zone.Identifier -ErrorAction SilentlyContinue)
  Check '4a the installed copy has NO Zone.Identifier (it must be runnable)' $unblocked

  # 4b. upgrade order: a file the destination lacks is copied before any existing file is replaced
  Start-Sleep -Milliseconds 1100
  Remove-Item -LiteralPath (Join-Path $dst 'bin\agentq-probe.ps1')
  Add-Content -LiteralPath (Join-Path $dst 'bin\agentq.ps1') -Value '# older copy'
  $o = Install $Src @('-SkipTests')
  $iNew = $o.IndexOf('installed bin\agentq-probe.ps1'); $iOld = $o.IndexOf('installed bin\agentq.ps1')
  Check '4b a missing companion file is installed before agentq.ps1 is replaced' ($code -eq 0 -and $iNew -ge 0 -and $iOld -gt $iNew) $o

  # 5. a checkout that lacks a mapped file refuses before copying anything
  $copy = Join-Path $tmp 'ps'
  Copy-Item -LiteralPath $Src -Destination $copy -Recurse
  Remove-Item -LiteralPath (Join-Path $copy 'bin\wait-job.ps1')
  $dst2 = Join-Path $tmp 'dst2'; New-Item -ItemType Directory -Force $dst2 | Out-Null
  $keep = $dst; $dst = $dst2
  $o = Install $copy @('-SkipTests')
  $dst = $keep
  Check '5 a mapped file missing from the checkout stops the install' ($code -ne 0 -and $o -match 'is in the map but not in this checkout') $o
  Check '5 ... and nothing was copied' (@(Get-ChildItem -LiteralPath $dst2 -Recurse -File).Count -eq 0)

  # 7. the green-record freshness read (the "install: tests SKIPPED" path). A full green run of the
  # same ps/ content must not be paid for twice: 45 suites are ~36 min, the skip is ~2 s. `at` is an
  # ISO-8601 string in the file and a [datetime] after ConvertFrom-Json, and stringifying a [datetime]
  # uses the MACHINE's culture: with `Get-Date "$($g.at)"` the skip silently never fired outside
  # en-US (2026-11-21: 36 min for a byte-identical tree). The helper is read from the installer text,
  # like the map above, so this fails if it is removed or made culture-dependent again.
  $gblock = [regex]::Match($text, '(?s)# --- green record freshness \(begin\).*?# --- green record freshness \(end\) ---').Value
  Check '7 the freshness helper is in the installer' ($gblock -match 'function Test-GreenRecordFresh')
  if ($gblock) { Invoke-Expression $gblock }
  $gf = Join-Path $tmp 'last-green.json'
  $keepCulture = [Threading.Thread]::CurrentThread.CurrentCulture
  try {
    [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('ro-RO')
    [IO.File]::WriteAllText($gf, ('{"hash":"sha256:x","at":"' + (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') + '","suites":45,"sec":10}'))
    Check '7a a record from seconds ago is fresh under a non-US culture (ro-RO)' ((Test-GreenRecordFresh $gf 24) -eq $true)
    [IO.File]::WriteAllText($gf, ('{"hash":"sha256:x","at":"' + (Get-Date).AddHours(-30).ToString('yyyy-MM-ddTHH:mm:ss') + '"}'))
    Check '7b a record older than MaxHours is stale' ((Test-GreenRecordFresh $gf 24) -eq $false)
    [IO.File]::WriteAllText($gf, '{"hash":"sha256:x","at":"not-a-date"}')
    Check '7c an unreadable time is not fresh (fail closed)' ((Test-GreenRecordFresh $gf 24) -eq $false)
  } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $keepCulture }
  Check '7d a missing record is not fresh' ((Test-GreenRecordFresh (Join-Path $tmp 'nope.json') 24) -eq $false)
  Check '7e the installer calls the helper instead of parsing $g.at inline' ($text -match 'Test-GreenRecordFresh \$gf')

  # 6. the live folder was never the destination
  $now = if (Test-Path -LiteralPath $live) { (Get-Item -LiteralPath $live).LastWriteTimeUtc.Ticks } else { 0 }
  Check '6 the live config was not written by this suite' ($now -eq $liveStamp)

  # 8. the install gate ANNOUNCES itself (2026-11-28). Three concurrent installs once waited 17 min,
  #    1,9 h and 2,5 h on `Global\agentq-install-gate` and printed nothing at all: the single line about
  #    the gate came after the wait, so a wedged holder looked exactly like a wedged install. This is a
  #    protocol, not cosmetics - a line BEFORE the wait, a cap in minutes, the holder marker, and the
  #    marker removed on the way out. The suite installs with -SkipTests, so the block is pinned by text
  #    (the same shape as 7e).
  $waitIdx = $text.IndexOf('$gotGate = $gate.WaitOne(')
  $sayIdx = $text.IndexOf('Format-InstallGateWait -WaitMin')
  Check '8a the waiter says it is waiting BEFORE it waits' (($waitIdx -gt 0) -and ($sayIdx -gt 0) -and ($sayIdx -lt $waitIdx))
  Check '8b the wait is capped in minutes, not 45 of them' (($text -match 'Get-InstallGateWaitMin') -and (-not ($text -match '\$gate\.WaitOne\(45 \* 60 \* 1000\)')))
  $capFn = [regex]::Match($text, '(?s)function Get-InstallGateWaitMin \{.*?\n\}').Value
  Check '8c the cap is 12 min and can never drop under 3 (pure helper)' (($capFn -match '\$CapMin = 12') -and ($capFn -match 'if \(\$CapMin -lt 3\) \{ return 3 \}'))
  Check '8d the waiter names the holder from the published marker' ($text.Contains('agentq-install-gate.holder.json') -and $text.Contains('Format-InstallGateWait -WaitMin $waitMin -Holder $holder'))
  Check '8e the holder publishes the marker and removes it on release' ($text.Contains('[IO.File]::WriteAllText("$gateMarker.new"') -and $text.Contains('Remove-Item -LiteralPath $gateMarker'))
  Check '8f the wait is reported with its real duration' ($text.Contains('install gate acquired after $waitedSec s of waiting'))
  Check '8g a dead holder is treated as acquired, not as an error' ($text.Contains('catch [System.Threading.AbandonedMutexException]') -and $text.Contains('the previous holder died without releasing it'))

  # 9. ANTI-REGRESSION (2026-12-01): every install COPIES the source over the live ~/.copilot, and the source
  #    is whatever tree the caller stands in. On 2026-11-30 the live copy was installed from the `land` slot
  #    at e7ea4dc4, a commit BEHIND main, and silently regressed agentq-perf.ps1 (549 lines, no perf CLI)
  #    UNDER a newer live. The guard refuses a source commit that is a STRICT ANCESTOR of the installed one.
  #    Git-backed on purpose: the suite installs from a NON-git snapshot elsewhere (so the guard is inert
  #    there), and this check proves it fires on a real checkout - refusing the regression, installing ahead
  #    or equal, and honouring -Force. The fabricated manifest's sha is a commit PARENTED ON the live HEAD,
  #    so the live source is provably a strict ancestor of it (the exact regression shape).
  $srcHead9 = "$(& git -C $liveSrc rev-parse HEAD 2>$null)".Trim()
  if ($srcHead9) {
    # -c identity ON THE COMMAND LINE: `commit-tree` needs an author and a committer, and a bare CI box
    # or the devcloud pool VM has NO global git identity, so there it exits 128 with NO output -> $desc9
    # came back EMPTY, the fabricated manifest named no commit, the guard could not fire, and this arm
    # read as an INSTALLER failure instead of a refusal (measured 2026-12-02, ws-agentq: exit=1, want 2).
    $desc9 = "$(& git -C $liveSrc -c user.name=agentq-test -c user.email=agentq-test@example.invalid commit-tree "$srcHead9^{tree}" -p $srcHead9 -m tmp-descendant 2>$null)".Trim()
    Check '9 the fixture names a descendant commit (git identity pinned)' ([bool]$desc9) 'commit-tree produced nothing'
    [IO.File]::WriteAllText((Join-Path $dst 'bin\agentq-install.json'), (@{ src = $liveSrc; sha = $desc9; dirty = $false; at = '2026-12-01T00:00:00Z'; files = @{} } | ConvertTo-Json -Depth 4))
    $o9 = Install $liveSrc @('-SkipTests')
    Check '9 a source BEHIND the installed copy is refused (no regression)' ($script:code -eq 2 -and $o9 -match 'REFUSED.*BEHIND') "exit=$($script:code) :: $o9"
    $o9b = Install $liveSrc @('-SkipTests', '-Force')
    Check '9 ... and -Force installs the rollback on purpose' ($script:code -eq 0) "exit=$($script:code) :: $o9b"
  } else {
    Check '9 (skipped: the source is not a git checkout)' $true
  }
} finally {
  Remove-Item Env:AGENTQ_INSTALL_DIR -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
