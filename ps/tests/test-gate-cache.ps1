# The gate cache (ADR 0019, 2026-12-24, with coordinator ba444d3f's three conditions of 2026-12-25): a FULL
# green run is recorded under a fingerprint of the WHOLE repo at HEAD minus `gateCacheExclude.<repo>`
# (`.agentq/**` for agentq: the tracker mirror that commits every ~15 min), and a later gate of the same
# content passes from the record without running a suite. Every record and every hit is a journal line.
# Measured before it: one land paid its gate three times for one verdict (pre-gate 52 min, a second round
# 42 min because origin/main moved only in the tracker mirror, the in-queue gate 50 min).
#   F  the fingerprint (condition a): equal in two clones of one commit; covers every tracked file outside
#      the exclusions; unchanged by a commit inside them; changed by a commit ANYWHERE else (README, docs,
#      not just ps/ and tools/); none at all for a modified, staged or untracked path outside them (an
#      IGNORED file is not dirt; dirt inside them is not dirt); `.agentq/**` is literal (`agentq/x` is not
#      excluded); a staged rename is judged by both its paths; the exclusion list is part of the key
#   R  the records: a hit needs EVERY asked suite, a fresh record (gateCacheTtlHours) and no future stamp; a
#      merge keeps the union dated by its OLDEST part; AGENTQ_GATE_NO_CACHE=1 neither reads nor writes;
#      every record is journaled (condition c) and a record that cannot be journaled is not written
#   W  the REAL ps/tests/run-all.ps1 is the only recorder (condition b): a narrowed gate list, an -Only
#      subset, a red suite or a dirty tree records nothing; the FULL gate list, green and clean, records
#      exactly what ran under the key gate.ps1 computes, and journals it
#   G  the real ps/devcloud/gate.ps1 (-LocalOnly) over a stub run-all: the gate never records by itself; a
#      record makes the same content in ANOTHER clone pass without running, and the hit is journaled; a main
#      that moved only inside the exclusions is still a lookup, one that moved anywhere else runs again; a
#      dirty tree and AGENTQ_GATE_NO_CACHE=1 run; -DryRun reports the hit without journaling or running; a
#      hit that cannot be journaled is not used; a repo without gateCacheExclude runs as before
param([string]$Bin = (Join-Path $PSScriptRoot '..\bin'))
$ErrorActionPreference = 'Stop'
$Bin = (Resolve-Path $Bin).Path
$psRoot = Split-Path -Parent $Bin
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }
# One section that throws must not hide the verdicts of the others.
function Section([string]$Name, [scriptblock]$Body) {
  try { & $Body } catch { Check "$Name section completed" $false "threw: $($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)" }
}
$fx = Join-Path ([IO.Path]::GetTempPath()) ('gcache-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $fx | Out-Null
$envNames = 'AGENTQ_GATE_CACHE_DIR', 'AGENTQ_GATE_NO_CACHE', 'AGENTQ_TEST_SKIP', 'AGENTQ_CONFIG', 'AGENTQ_HOME', 'AGENTQ_SYSTEM_HOME', 'AGENTQ_SESSION', 'GC_MARK', 'GC_RUNALL_EXIT', 'GC_W_RED'
$saved = @{}; foreach ($v in $envNames) { $saved[$v] = [Environment]::GetEnvironmentVariable($v) }
$env:AGENTQ_GATE_CACHE_DIR = "$fx\cache"; $env:GC_MARK = "$fx\runall-calls.txt"; $env:AGENTQ_HOME = "$fx\home"; $env:AGENTQ_SESSION = 'gcache-suite'
Remove-Item Env:AGENTQ_GATE_NO_CACHE, Env:AGENTQ_TEST_SKIP, Env:AGENTQ_CONFIG, Env:AGENTQ_SYSTEM_HOME, Env:GC_RUNALL_EXIT, Env:GC_W_RED -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $env:AGENTQ_HOME | Out-Null
$journal = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
function G { param([string]$Dir) $rest = $args; & git -C $Dir @rest 2>$null }
function Calls { @(Get-Content -LiteralPath $env:GC_MARK -ErrorAction SilentlyContinue).Count }
function Records { @(Get-ChildItem "$fx\cache\agentq" -Filter '*.json' -ErrorAction SilentlyContinue) }
function Events([string]$Name) {
  @(Get-Content -LiteralPath $journal -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { $_ -and $_.event -eq $Name })
}
# The real gate over a stub run-all that only counts its calls and exits GC_RUNALL_EXIT.
function Gate([string]$Clone, [switch]$DryRun) {
  $extra = @('-LocalOnly'); if ($DryRun) { $extra += '-DryRun' }
  $o = @(& pwsh -NoProfile -File (Join-Path $Clone 'ps\devcloud\gate.ps1') @extra 2>&1 | ForEach-Object { "$_" })
  $script:gateCode = $LASTEXITCODE
  $o -join "`n"
}
function New-Repo([string]$Dir) {
  New-Item -ItemType Directory -Force $Dir | Out-Null
  & git -C $Dir init -q -b main 2>$null; G $Dir config user.email t@t; G $Dir config user.name t; G $Dir config core.autocrlf false; G $Dir config commit.gpgsign false
}
$cfg = [ordered]@{ gateSuites = @{ agentq = @('s1', 's2') }; gateCacheExclude = @{ agentq = @('.agentq/**') }; gateCacheTtlHours = 24; landGate = @{ agentq = 'pwsh -NoProfile -File ps/devcloud/gate.ps1 -LocalOnly' } }
$cfgH = $cfg | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
try {
  # ---- fixture: a bare remote and two clones of one commit, carrying the REAL gate, cache and selection modules
  $bare = "$fx\remote.git"; $a = "$fx\a"; $b = "$fx\b"
  New-Item -ItemType Directory -Force $bare | Out-Null
  & git -C $bare init -q --bare -b main 2>$null
  New-Repo $a
  New-Item -ItemType Directory -Force "$a\ps\bin", "$a\ps\devcloud", "$a\ps\tests", "$a\tools", "$a\.agentq", "$a\docs" | Out-Null
  Copy-Item -LiteralPath (Join-Path $Bin 'agentq-gate-cache.ps1'), (Join-Path $Bin 'agentq-suite-inputs.ps1') -Destination "$a\ps\bin"
  Copy-Item -LiteralPath (Join-Path $psRoot 'devcloud\gate.ps1') -Destination "$a\ps\devcloud"
  [IO.File]::WriteAllText("$a\ps\bin\agentq-config.json", ($cfg | ConvertTo-Json -Depth 5))
  [IO.File]::WriteAllText("$a\ps\tests\run-all.ps1", "Add-Content -LiteralPath `$env:GC_MARK -Value (`$args -join ' ')`nexit [int]`$(if (`$env:GC_RUNALL_EXIT) { `$env:GC_RUNALL_EXIT } else { 0 })`n")
  [IO.File]::WriteAllText("$a\tools\t.mjs", "export const t = 1;`n")
  [IO.File]::WriteAllText("$a\.gitattributes", "* text=auto eol=lf`n")
  [IO.File]::WriteAllText("$a\.gitignore", ".copilot-tmp/`n*.log`n")
  [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":1}`n")
  [IO.File]::WriteAllText("$a\README.md", "readme`n")
  [IO.File]::WriteAllText("$a\docs\x.md", "doc`n")
  G $a add -A; G $a commit -qm init; G $a remote add origin $bare; G $a push -q -u origin main
  & git clone -q $bare $b 2>$null; G $b config user.email t@t; G $b config user.name t; G $b config core.autocrlf false; G $b config commit.gpgsign false
  . (Join-Path $Bin 'agentq-gate-cache.ps1')
  $scope = $null

  Section 'F' {
    # ---- F: the fingerprint
    $script:scope = Get-AqGateCacheScope $cfgH 'agentq'
    $s0 = Get-AqGateCacheScope (@{ gateCacheExclude = @{ agentq = @() } }) 'agentq'
    $sBad = Get-AqGateCacheScope (@{ gateCacheExclude = @{ agentq = @('../x/**', 'C:/x', '/abs/**', '.agentq/**') } }) 'agentq'
    Check 'F0 a configured repo has a scope, an unconfigured one has none, [] is the whole repo, an escaping pattern is dropped' (
      $scope -and (@($scope.exclude) -join ',') -eq '.agentq/**' -and $null -eq (Get-AqGateCacheScope $cfgH 'other') -and $null -eq (Get-AqGateCacheScope @{} 'agentq') -and
      $s0 -and @($s0.exclude).Count -eq 0 -and $sBad -and (@($sBad.exclude) -join ',') -eq '.agentq/**' -and @($sBad.dropped).Count -eq 3) "scope=$(@($scope.exclude) -join ',') bad=$(@($sBad.exclude) -join ',') dropped=$(@($sBad.dropped) -join ',')"
    $fa = Get-AqGateFingerprint $a $scope; $fb = Get-AqGateFingerprint $b $scope
    Check 'F1 two clones of one commit have the same fingerprint' ($fa -and $fb -and $fa.key -eq $fb.key) "$($fa.key) vs $($fb.key)"
    $tracked = @(G $a ls-files).Count; $inEx = @(G $a ls-files -- .agentq).Count
    Check 'F2 it covers every tracked file outside the exclusions' ($fa -and $fa.files -eq ($tracked - $inEx) -and $fa.excluded -eq $inEx -and $inEx -eq 1) "files=$($fa.files) excluded=$($fa.excluded) tracked=$tracked inEx=$inEx"
    [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":2}`n"); G $a commit -qam 'tracker mirror'
    $fa2 = Get-AqGateFingerprint $a $scope
    Check 'F3 a commit only inside the exclusions (the tracker mirror) keeps the fingerprint' ($fa2 -and $fa2.key -eq $fa.key -and $fa2.head -ne $fa.head) "$($fa2.key)"
    [IO.File]::WriteAllText("$a\README.md", "readme 2`n"); G $a commit -qam 'readme'
    $fa3 = Get-AqGateFingerprint $a $scope
    Check 'F4 a commit OUTSIDE ps/ and tools/ (README) changes it: the whole repo is the input' ($fa3 -and $fa3.key -ne $fa2.key) ''
    [IO.File]::WriteAllText("$a\tools\t.mjs", "export const t = 2;`n"); G $a commit -qam 'tools change'
    $fa4 = Get-AqGateFingerprint $a $scope
    Check 'F5 one changed byte under tools/ changes it' ($fa4 -and $fa4.key -ne $fa3.key) ''
    [IO.File]::WriteAllText("$a\docs\x.md", "doc 2`n")
    Check 'F6 a modified tracked file anywhere (docs/): no fingerprint' ($null -eq (Get-AqGateFingerprint $a $scope)) ''
    G $a add docs/x.md
    Check 'F7 a STAGED change: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $scope)) ''
    G $a reset -q --hard
    [IO.File]::WriteAllText("$a\notes.txt", "1`n")
    Check 'F8 an untracked file at the repo root: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $scope)) ''
    Remove-Item -LiteralPath "$a\notes.txt"
    New-Item -ItemType Directory -Force "$a\ps\.copilot-tmp" | Out-Null; [IO.File]::WriteAllText("$a\ps\.copilot-tmp\out.txt", "x`n"); [IO.File]::WriteAllText("$a\ps\run.log", "x`n")
    $fIgn = Get-AqGateFingerprint $a $scope
    Check 'F9 an IGNORED file (a suite output) is not dirt' ($fIgn -and $fIgn.key -eq $fa4.key) ''
    [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":3}`n"); [IO.File]::WriteAllText("$a\.agentq\new.json", "{}`n")
    $fIn = Get-AqGateFingerprint $a $scope
    Check 'F10 modified and untracked paths INSIDE the exclusions leave the fingerprint' ($fIn -and $fIn.key -eq $fa4.key) ''
    G $a checkout -q -- .agentq/state.json; Remove-Item -LiteralPath "$a\.agentq\new.json"
    New-Item -ItemType Directory -Force "$a\agentq" | Out-Null; [IO.File]::WriteAllText("$a\agentq\x.txt", "x`n")
    Check 'F11 `.agentq/**` is literal: an untracked agentq/x.txt (no dot) is dirt' ($null -eq (Get-AqGateFingerprint $a $scope)) ''
    Remove-Item -Recurse -Force -LiteralPath "$a\agentq"
    G $a mv .agentq/state.json moved.json
    $rOut = Get-AqGateFingerprint $a $scope
    G $a reset -q --hard
    G $a mv README.md .agentq/readme.md
    $rIn = Get-AqGateFingerprint $a $scope
    G $a reset -q --hard
    Check 'F12 a staged rename is judged by BOTH its paths: out of the exclusions and into them are both dirt' ($null -eq $rOut -and $null -eq $rIn) "out=$($rOut.key) in=$($rIn.key)"
    $fWhole = Get-AqGateFingerprint $a (Get-AqGateCacheScope (@{ gateCacheExclude = @{ agentq = @() } }) 'agentq')
    Check 'F13 the exclusion list is part of the key' ($fWhole -and $fWhole.key -ne $fa4.key -and $fWhole.excluded -eq 0) ''
    Check 'F14 no scope: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $null)) ''
  }

  Section 'R' {
    # ---- R: the records
    $fp = Get-AqGateFingerprint $a $scope
    Check 'R1 no record: no hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
    [void](Write-AqGateGreen 'agentq' $fp @('s1', 's2') 'unit' 5 24)
    Check 'R2 a record covers a subset of its suites' ($null -ne (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
    Check 'R3 ...but not a suite it never ran' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1', 's3') 24)) ''
    $rec0 = @(Events 'gate-cache-record')
    Check 'R4 every record is journaled: key, head, suites and source' ($rec0.Count -eq 1 -and $rec0[0].key -eq $fp.key -and $rec0[0].head -eq $fp.head -and [int]$rec0[0].suites -eq 2 -and $rec0[0].source -eq 'unit' -and $rec0[0].repo -eq 'agentq' -and $rec0[0].session -eq 'gcache-suite') ($rec0 | ConvertTo-Json -Compress -Depth 4)
    $rf = Join-Path (Get-AqGateCacheDir 'agentq') "$($fp.key).json"
    $rec = Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json -AsHashtable
    $rec['atUnix'] = [DateTimeOffset]::UtcNow.AddHours(-25).ToUnixTimeSeconds(); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
    Check 'R5 a record older than gateCacheTtlHours is not a hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
    $rec['atUnix'] = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds(); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
    Check 'R6 a record stamped in the future is not a hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
    $t0 = [DateTimeOffset]::UtcNow.AddHours(-2).ToUnixTimeSeconds()
    $rec['atUnix'] = $t0; $rec['suites'] = @('s1'); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
    [void](Write-AqGateGreen 'agentq' $fp @('s2') 'unit2' 5 24)
    $m = Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json -AsHashtable
    Check 'R7 a merge keeps the union, dated by its OLDEST part' ((@($m['suites']) -join ',') -eq 's1,s2' -and [long]$m['atUnix'] -eq $t0) "$(@($m['suites']) -join ',') at $($m['atUnix']) want $t0"
    $env:AGENTQ_GATE_NO_CACHE = '1'
    Check 'R8 AGENTQ_GATE_NO_CACHE=1: no hit and no write' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24) -and -not (Write-AqGateGreen 'agentq' $fp @('s9') 'x' 1 24)) ''
    Remove-Item Env:AGENTQ_GATE_NO_CACHE
    Remove-Item -Recurse -Force "$fx\cache"
    # A journal that cannot be appended to (its path is a directory): the record must not exist unjournaled.
    New-Item -ItemType Directory -Force "$fx\badhome\journal.jsonl" | Out-Null
    $env:AGENTQ_HOME = "$fx\badhome"
    $wrote = Write-AqGateGreen 'agentq' $fp @('s1', 's2') 'unjournaled' 5 24
    $env:AGENTQ_HOME = "$fx\home"
    Check 'R9 a record that cannot be journaled is not written' (-not $wrote -and (Records).Count -eq 0) "wrote=$wrote records=$((Records).Count)"
    Remove-Item -LiteralPath $journal -ErrorAction SilentlyContinue
  }

  Section 'W' {
    # ---- W: the REAL run-all.ps1 is the only recorder. The fixture repo is NAMED agentq because run-all
    # derives the repo key from its checkout (the leaf of the git common dir's parent), as in a real slot.
    $runAllSrc = Join-Path $psRoot 'tests\run-all.ps1'
    Check 'W0 the real run-all.ps1 is next to this suite' (Test-Path -LiteralPath $runAllSrc) $runAllSrc
    $w = "$fx\w\agentq"
    New-Repo $w
    New-Item -ItemType Directory -Force "$w\ps\bin", "$w\ps\tests", "$w\.agentq" | Out-Null
    Copy-Item -LiteralPath $runAllSrc -Destination "$w\ps\tests\run-all.ps1"
    Copy-Item -LiteralPath (Join-Path $Bin 'agentq-gate-cache.ps1') -Destination "$w\ps\bin"
    $stub = "param([string]`$Bin)`nif (`$env:GC_W_RED -eq '1') { 'FAIL stub red'; exit 1 }`n'PASS stub'`nexit 0`n"
    foreach ($s in 'test-gate-cache.ps1', 'test-worktree-app-guard.ps1', 'test-agentq.ps1', 'test-agentq-v3.ps1') { [IO.File]::WriteAllText("$w\ps\tests\$s", $stub) }
    $wcfg = [ordered]@{ gateSuites = @{ agentq = @('gate cache', 'worktree app guard') }; gateCacheExclude = @{ agentq = @('.agentq/**') }; gateCacheTtlHours = 24 }
    [IO.File]::WriteAllText("$w\ps\bin\agentq-config.json", ($wcfg | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText("$w\.gitignore", ".copilot-tmp/`n*.log`n")
    [IO.File]::WriteAllText("$w\.agentq\state.json", "{`"v`":1}`n")
    G $w add -A; G $w commit -qm init
    $env:AGENTQ_CONFIG = "$w\ps\bin\agentq-config.json"
    function RunAll { $o = @(& pwsh -NoProfile -File "$w\ps\tests\run-all.ps1" @args 2>&1 | ForEach-Object { "$_" }); $script:raCode = $LASTEXITCODE; $o -join "`n" }
    $env:AGENTQ_TEST_SKIP = 'worktree app guard'
    $o = RunAll -RepoSuites
    Remove-Item Env:AGENTQ_TEST_SKIP
    Check 'W1 a NARROWED gate list (AGENTQ_TEST_SKIP) passes but records nothing' ($raCode -eq 0 -and $o -match 'records no gate verdict - narrowed' -and (Records).Count -eq 0 -and (Events 'gate-cache-record').Count -eq 0) $o
    $o = RunAll -Only 'gate cache'
    Check 'W2 an -Only subset passes but records nothing' ($raCode -eq 0 -and (Records).Count -eq 0 -and (Events 'gate-cache-record').Count -eq 0) $o
    $env:GC_W_RED = '1'
    $o = RunAll -RepoSuites
    Remove-Item Env:GC_W_RED
    Check 'W3 a red gate list records nothing' ($raCode -eq 1 -and (Records).Count -eq 0 -and (Events 'gate-cache-record').Count -eq 0) $o
    [IO.File]::WriteAllText("$w\stray.txt", "x`n")
    $o = RunAll -RepoSuites
    Remove-Item -LiteralPath "$w\stray.txt"
    Check 'W4 a dirty tree records nothing and says why' ($raCode -eq 0 -and $o -match 'records no gate verdict - uncommitted or untracked' -and (Records).Count -eq 0) $o
    $o = RunAll -RepoSuites
    $recs = @(Records)
    $r = if ($recs.Count -eq 1) { Get-Content -LiteralPath $recs[0].FullName -Raw | ConvertFrom-Json -AsHashtable } else { $null }
    Check 'W5 the FULL gate list, green and clean, records exactly what ran' ($raCode -eq 0 -and $o -match 'gate cache: recorded' -and $r -and (@($r['suites']) -join ',') -eq 'gate cache,worktree app guard' -and "$(@($r['sources']) -join ';')" -match 'run-all -RepoSuites') $o
    $wfp = Get-AqGateFingerprint $w (Get-AqGateCacheScope $cfgH 'agentq')
    Check 'W6 ...under the key the gate computes for that content' ($r -and $wfp -and $r['key'] -eq $wfp.key) "$($r['key']) vs $($wfp.key)"
    $ev = @(Events 'gate-cache-record')
    Check 'W7 ...and journals it' ($ev.Count -eq 1 -and $r -and $ev[0].key -eq $r['key'] -and "$($ev[0].source)" -match 'run-all -RepoSuites') ($ev | ConvertTo-Json -Compress -Depth 4)
    Remove-Item Env:AGENTQ_CONFIG
    Remove-Item -Recurse -Force "$fx\cache" -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $journal -ErrorAction SilentlyContinue
  }

  Section 'G' {
    # ---- G: the real gate
    G $a push -q origin main; G $b pull -q --ff-only
    $o = Gate $a
    Check 'G1 a miss runs the suites, and the gate itself records nothing (only a full run-all does)' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'no green record' -and (Records).Count -eq 0 -and (Events 'gate-cache-record').Count -eq 0) $o
    [void](Write-AqGateGreen 'agentq' (Get-AqGateFingerprint $a $scope) @('s1', 's2') 'run-all full (suite)' 1 24)
    $o = Gate $b
    Check 'G2 a record makes the same content in ANOTHER clone pass without running' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'PASS from the gate cache') $o
    $hits = @(Events 'gate-cache-hit')
    Check 'G3 ...and the hit is journaled with the record it used' ($hits.Count -eq 1 -and $hits[0].key -eq (Get-AqGateFingerprint $b $scope).key -and "$($hits[0].recordSources -join ';')" -match 'run-all full' -and $hits[0].repo -eq 'agentq') ($hits | ConvertTo-Json -Compress -Depth 4)
    [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":9}`n"); G $a commit -qam 'tracker mirror 2'; G $a push -q origin main
    G $b pull -q --ff-only
    $o = Gate $b
    Check 'G4 after main moved only inside the exclusions it is still a lookup' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'PASS from the gate cache' -and (Events 'gate-cache-hit').Count -eq 2) $o
    [IO.File]::WriteAllText("$a\README.md", "readme 3`n"); G $a commit -qam 'readme 3'; G $a push -q origin main
    G $b pull -q --ff-only
    $o = Gate $b
    Check 'G5 after main moved OUTSIDE ps/ and tools/ the content is new: the gate runs' ($gateCode -eq 0 -and (Calls) -eq 2 -and $o -match 'no green record') $o
    [void](Write-AqGateGreen 'agentq' (Get-AqGateFingerprint $b $scope) @('s1', 's2') 'run-all full (suite)' 1 24)
    [IO.File]::WriteAllText("$b\stray.txt", "x`n")
    $o = Gate $b
    Check 'G6 a dirty tree (an untracked file at the root) does not read the cache' ($gateCode -eq 0 -and (Calls) -eq 3 -and $o -match 'gate cache not used') $o
    Remove-Item -LiteralPath "$b\stray.txt"
    $env:AGENTQ_GATE_NO_CACHE = '1'
    $o = Gate $b
    Check 'G7 AGENTQ_GATE_NO_CACHE=1 runs despite the record' ($gateCode -eq 0 -and (Calls) -eq 4 -and $o -match 'gate cache off') $o
    Remove-Item Env:AGENTQ_GATE_NO_CACHE
    $h0 = (Events 'gate-cache-hit').Count
    $o = Gate $b -DryRun
    Check 'G8 -DryRun reports the hit, runs nothing and journals nothing' ($gateCode -eq 0 -and (Calls) -eq 4 -and $o -match 'WOULD pass' -and (Events 'gate-cache-hit').Count -eq $h0) $o
    $env:AGENTQ_HOME = "$fx\badhome2"; New-Item -ItemType Directory -Force "$fx\badhome2\journal.jsonl" | Out-Null
    $o = Gate $b
    $env:AGENTQ_HOME = "$fx\home"
    Check 'G9 a hit that cannot be journaled is not used: the gate runs' ($gateCode -eq 0 -and (Calls) -eq 5 -and $o -match 'could not be journaled') $o
    $o = Gate $b
    Check 'G10 control: with a journal the same content is a lookup again' ($gateCode -eq 0 -and (Calls) -eq 5 -and $o -match 'PASS from the gate cache' -and (Events 'gate-cache-hit').Count -eq ($h0 + 1)) $o
    $c2 = Get-Content -LiteralPath "$b\ps\bin\agentq-config.json" -Raw | ConvertFrom-Json -AsHashtable; $c2.Remove('gateCacheExclude')
    [IO.File]::WriteAllText("$b\ps\bin\agentq-config.json", ($c2 | ConvertTo-Json -Depth 5)); G $b commit -qam 'no cache scope'
    $o = Gate $b
    Check 'G11 a repo without gateCacheExclude runs as before (no cache line at all)' ($gateCode -eq 0 -and (Calls) -eq 6 -and $o -notmatch 'gate cache') $o
  }
} finally {
  foreach ($v in $saved.Keys) { if ($null -eq $saved[$v]) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } else { Set-Item "Env:$v" $saved[$v] } }
  cmd /c rmdir /s /q "`"$fx`"" 2>$null
}
if ($fails) { Write-Host "$fails FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
