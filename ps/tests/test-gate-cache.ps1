# The gate cache (ADR 0019, 2026-12-24): a gate verdict is recorded under a fingerprint of the files its suites
# read, and a later gate of the same content passes from the record without running a suite. Measured before
# it: one land paid its gate three times for one verdict (pre-gate 52 min, a second round 42 min because
# origin/main moved only in the tracker mirror, the in-queue gate 50 min).
#   F  the fingerprint: equal in two clones of one commit; unchanged when only a path OUTSIDE the roots moves
#      (the tracker mirror); changed by one byte under a root; none at all for a dirty tree (modified, staged or
#      untracked under a root), while an IGNORED file under a root (a suite's .copilot-tmp output) is not dirt
#   R  the records: a hit needs EVERY asked suite, a fresh record (gateCacheTtlHours) and no future stamp; a
#      merge keeps the union dated by its OLDEST part; AGENTQ_GATE_NO_CACHE=1 neither reads nor writes
#   G  the real ps/devcloud/gate.ps1 (-LocalOnly) over a stub run-all: a miss runs and records; the same content
#      in ANOTHER clone passes from the record without running; so does a rebase onto a main that moved only
#      outside the roots; a change under a root runs again; a red run records nothing; a dirty tree neither
#      reads nor records; AGENTQ_GATE_NO_CACHE=1 runs; a repo without gateCacheRoots runs as before
param([string]$Bin = (Join-Path $PSScriptRoot '..\bin'))
$ErrorActionPreference = 'Stop'
$Bin = (Resolve-Path $Bin).Path
$psRoot = Split-Path -Parent $Bin
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }
$fx = Join-Path ([IO.Path]::GetTempPath()) ('gcache-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $fx | Out-Null
$saved = @{}; foreach ($v in 'AGENTQ_GATE_CACHE_DIR', 'AGENTQ_GATE_NO_CACHE', 'AGENTQ_TEST_SKIP', 'AGENTQ_CONFIG', 'GC_MARK', 'GC_RUNALL_EXIT') { $saved[$v] = [Environment]::GetEnvironmentVariable($v) }
$env:AGENTQ_GATE_CACHE_DIR = "$fx\cache"; $env:GC_MARK = "$fx\runall-calls.txt"
Remove-Item Env:AGENTQ_GATE_NO_CACHE, Env:AGENTQ_TEST_SKIP, Env:AGENTQ_CONFIG, Env:GC_RUNALL_EXIT -ErrorAction SilentlyContinue
function G { param([string]$Dir) $rest = $args; & git -C $Dir @rest 2>$null }
function Calls { @(Get-Content -LiteralPath $env:GC_MARK -ErrorAction SilentlyContinue).Count }
# The real gate over a stub run-all that only counts its calls and exits GC_RUNALL_EXIT.
function Gate([string]$Clone) {
  $o = @(& pwsh -NoProfile -File (Join-Path $Clone 'ps\devcloud\gate.ps1') -LocalOnly 2>&1 | ForEach-Object { "$_" })
  $script:gateCode = $LASTEXITCODE
  $o -join "`n"
}
try {
  # ---- fixture: a bare remote and two clones of one commit, carrying the REAL gate, cache and selection modules
  $bare = "$fx\remote.git"; $a = "$fx\a"; $b = "$fx\b"
  New-Item -ItemType Directory -Force $bare, "$a\ps\bin", "$a\ps\devcloud", "$a\ps\tests", "$a\tools", "$a\.agentq" | Out-Null
  & git -C $bare init -q --bare -b main 2>$null
  & git -C $a init -q -b main 2>$null; G $a config user.email t@t; G $a config user.name t; G $a config core.autocrlf false
  Copy-Item -LiteralPath (Join-Path $Bin 'agentq-gate-cache.ps1'), (Join-Path $Bin 'agentq-suite-inputs.ps1') -Destination "$a\ps\bin"
  Copy-Item -LiteralPath (Join-Path $psRoot 'devcloud\gate.ps1') -Destination "$a\ps\devcloud"
  $cfg = [ordered]@{ gateSuites = @{ agentq = @('s1', 's2') }; gateCacheRoots = @{ agentq = @('ps', 'tools', '.gitattributes') }; gateCacheTtlHours = 24; landGate = @{ agentq = 'pwsh -NoProfile -File ps/devcloud/gate.ps1 -LocalOnly' } }
  [IO.File]::WriteAllText("$a\ps\bin\agentq-config.json", ($cfg | ConvertTo-Json -Depth 5))
  [IO.File]::WriteAllText("$a\ps\tests\run-all.ps1", "Add-Content -LiteralPath `$env:GC_MARK -Value (`$args -join ' ')`nexit [int]`$(if (`$env:GC_RUNALL_EXIT) { `$env:GC_RUNALL_EXIT } else { 0 })`n")
  [IO.File]::WriteAllText("$a\tools\t.mjs", "export const t = 1;`n")
  [IO.File]::WriteAllText("$a\.gitattributes", "* text=auto eol=lf`n")
  [IO.File]::WriteAllText("$a\.gitignore", ".copilot-tmp/`n*.log`n")
  [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":1}`n")
  [IO.File]::WriteAllText("$a\README.md", "readme`n")
  G $a add -A; G $a commit -qm init; G $a remote add origin $bare; G $a push -q -u origin main
  & git clone -q $bare $b 2>$null; G $b config user.email t@t; G $b config user.name t; G $b config core.autocrlf false
  . (Join-Path $Bin 'agentq-gate-cache.ps1')
  $roots = @('ps', 'tools', '.gitattributes')

  # ---- F: the fingerprint
  $fa = Get-AqGateFingerprint $a $roots; $fb = Get-AqGateFingerprint $b $roots
  Check 'F1 two clones of one commit have the same fingerprint' ($fa -and $fb -and $fa.key -eq $fb.key) "$($fa.key) vs $($fb.key)"
  Check 'F2 it names every root by its git content address' ($fa.roots['ps'] -match '^[0-9a-f]{40}$' -and $fa.roots['tools'] -match '^[0-9a-f]{40}$' -and $fa.roots['.gitattributes'] -match '^[0-9a-f]{40}$') ($fa.text)
  [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":2}`n"); [IO.File]::WriteAllText("$a\README.md", "readme 2`n"); G $a commit -qam 'tracker mirror'
  $fa2 = Get-AqGateFingerprint $a $roots
  Check 'F3 a commit outside the roots (the tracker mirror) keeps the fingerprint' ($fa2 -and $fa2.key -eq $fa.key -and $fa2.head -ne $fa.head) "$($fa2.key)"
  [IO.File]::WriteAllText("$a\tools\t.mjs", "export const t = 2;`n"); G $a commit -qam 'tools change'
  $fa3 = Get-AqGateFingerprint $a $roots
  Check 'F4 one changed byte under a root changes it' ($fa3 -and $fa3.key -ne $fa.key) ''
  [IO.File]::WriteAllText("$a\tools\t.mjs", "export const t = 3;`n")
  Check 'F5 a modified file under a root: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $roots)) ''
  G $a add tools/t.mjs
  Check 'F6 a STAGED change under a root: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $roots)) ''
  G $a reset -q --hard
  [IO.File]::WriteAllText("$a\ps\bin\stray.ps1", "1`n")
  Check 'F7 an untracked file under a root: no fingerprint' ($null -eq (Get-AqGateFingerprint $a $roots)) ''
  Remove-Item -LiteralPath "$a\ps\bin\stray.ps1"
  New-Item -ItemType Directory -Force "$a\ps\.copilot-tmp" | Out-Null; [IO.File]::WriteAllText("$a\ps\.copilot-tmp\out.txt", "x`n"); [IO.File]::WriteAllText("$a\ps\run.log", "x`n")
  $fIgn = Get-AqGateFingerprint $a $roots
  Check 'F8 an IGNORED file under a root (a suite output) is not dirt' ($fIgn -and $fIgn.key -eq $fa3.key) ''
  [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":3}`n")
  Check 'F9 a dirty path OUTSIDE the roots leaves the fingerprint' ($null -ne (Get-AqGateFingerprint $a $roots)) ''
  G $a checkout -q -- .agentq/state.json
  Check 'F10 no roots: no fingerprint' ($null -eq (Get-AqGateFingerprint $a @())) ''

  # ---- R: the records
  $fp = $fa3
  Check 'R1 no record: no hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
  [void](Write-AqGateGreen 'agentq' $fp @('s1', 's2') 'unit' 5 24)
  Check 'R2 a record covers a subset of its suites' ($null -ne (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
  Check 'R3 ...but not a suite it never ran' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1', 's3') 24)) ''
  $rf = Join-Path (Get-AqGateCacheDir 'agentq') "$($fp.key).json"
  $rec = Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json -AsHashtable
  $rec['atUnix'] = [DateTimeOffset]::UtcNow.AddHours(-25).ToUnixTimeSeconds(); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
  Check 'R4 a record older than gateCacheTtlHours is not a hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
  $rec['atUnix'] = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds(); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
  Check 'R5 a record stamped in the future is not a hit' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24)) ''
  $t0 = [DateTimeOffset]::UtcNow.AddHours(-2).ToUnixTimeSeconds()
  $rec['atUnix'] = $t0; $rec['suites'] = @('s1'); [IO.File]::WriteAllText($rf, ($rec | ConvertTo-Json -Depth 5))
  [void](Write-AqGateGreen 'agentq' $fp @('s2') 'unit2' 5 24)
  $m = Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json -AsHashtable
  Check 'R6 a merge keeps the union, dated by its OLDEST part' ((@($m['suites']) -join ',') -eq 's1,s2' -and [long]$m['atUnix'] -eq $t0) "$(@($m['suites']) -join ',') at $($m['atUnix']) want $t0"
  $env:AGENTQ_GATE_NO_CACHE = '1'
  Check 'R7 AGENTQ_GATE_NO_CACHE=1: no hit and no write' ($null -eq (Find-AqGateGreen 'agentq' $fp @('s1') 24) -and -not (Write-AqGateGreen 'agentq' $fp @('s9') 'x' 1 24)) ''
  Remove-Item Env:AGENTQ_GATE_NO_CACHE
  Remove-Item -Recurse -Force "$fx\cache"

  # ---- G: the real gate
  G $a push -q origin main; G $b pull -q --ff-only
  $o = Gate $a
  Check 'G1 a miss runs the suites' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'no green record') $o
  Check 'G2 ...and records the verdict' ($o -match 'gate cache: recorded' -and @(Get-ChildItem "$fx\cache\agentq" -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 1) $o
  $o = Gate $b
  Check 'G3 the same content in ANOTHER clone passes from the record and runs nothing' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'PASS from the gate cache') $o
  [IO.File]::WriteAllText("$a\.agentq\state.json", "{`"v`":9}`n"); G $a commit -qam 'tracker mirror 2'; G $a push -q origin main
  G $b pull -q --ff-only
  $o = Gate $b
  Check 'G4 after main moved only outside the roots it is still a lookup' ($gateCode -eq 0 -and (Calls) -eq 1 -and $o -match 'PASS from the gate cache') $o
  [IO.File]::WriteAllText("$b\ps\bin\agentq-suite-inputs.ps1", ([IO.File]::ReadAllText("$b\ps\bin\agentq-suite-inputs.ps1") + "`n# touched`n")); G $b commit -qam 'touch a root'
  $env:GC_RUNALL_EXIT = '1'
  $o = Gate $b
  Check 'G5 a change under a root runs again' ((Calls) -eq 2) $o
  Check 'G6 a red run fails the gate and records nothing' ($gateCode -ne 0 -and $o -notmatch 'gate cache: recorded' -and @(Get-ChildItem "$fx\cache\agentq" -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 1) $o
  Remove-Item Env:GC_RUNALL_EXIT
  $o = Gate $b
  Check 'G7 ...so the next gate of that content runs, and a green one records' ($gateCode -eq 0 -and (Calls) -eq 3 -and $o -match 'gate cache: recorded') $o
  [IO.File]::WriteAllText("$b\ps\tests\stray.txt", "x`n")
  $o = Gate $b
  Check 'G8 a dirty tree neither reads nor records' ($gateCode -eq 0 -and (Calls) -eq 4 -and $o -match 'gate cache not used' -and $o -notmatch 'gate cache: recorded') $o
  Remove-Item -LiteralPath "$b\ps\tests\stray.txt"
  $env:AGENTQ_GATE_NO_CACHE = '1'
  $o = Gate $b
  Check 'G9 AGENTQ_GATE_NO_CACHE=1 runs despite the record' ($gateCode -eq 0 -and (Calls) -eq 5 -and $o -match 'gate cache off') $o
  Remove-Item Env:AGENTQ_GATE_NO_CACHE
  $o = Gate $b
  Check 'G10 control: the same content is a lookup again' ($gateCode -eq 0 -and (Calls) -eq 5 -and $o -match 'PASS from the gate cache') $o
  $c2 = Get-Content -LiteralPath "$b\ps\bin\agentq-config.json" -Raw | ConvertFrom-Json -AsHashtable; $c2.Remove('gateCacheRoots')
  [IO.File]::WriteAllText("$b\ps\bin\agentq-config.json", ($c2 | ConvertTo-Json -Depth 5)); G $b commit -qam 'no roots'
  $o = Gate $b
  Check 'G11 a repo without gateCacheRoots runs as before (no cache line at all)' ($gateCode -eq 0 -and (Calls) -eq 6 -and $o -notmatch 'gate cache') $o
} finally {
  foreach ($v in $saved.Keys) { if ($null -eq $saved[$v]) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } else { Set-Item "Env:$v" $saved[$v] } }
  cmd /c rmdir /s /q "`"$fx`"" 2>$null
}
if ($fails) { Write-Host "$fails FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
