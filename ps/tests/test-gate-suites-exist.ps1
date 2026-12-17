<#
.SYNOPSIS
  Every suite NAMED in the land gate list (bin/agentq-config.json -> gateSuites.agentq) must resolve,
  through the $suites table in tests/run-all.ps1, to a file that exists on disk. A name with no entry -
  or an entry whose script is gone - is a DEAD GATE: the land gate believes it checks something it
  cannot run (2026-11-28: `test-git-net-timeout.ps1` sat in the table while the pool list drifted; the
  reverse drift, a list name with no file behind it, had no check at all before this suite).

  Since 2026-12-17 it also guards the OTHER way the gate can lie about what it checked: the report. For a
  `-RepoSuites` run the gate log is the only durable evidence (the per-suite logs live in a stage dir the
  runner deletes), and a `FAIL <name> <detail>` whose detail itself contains newlines lost everything but
  its first line - measured in a land gate: `FAIL 5 blob == what git add would store <sha> ... (1 file(s))`
  was reported while the ` blob=... expect=...` tail that NAMES the mismatch was dropped, unrecoverably.
  The section below drives the REAL Report-Suite (extracted from run-all.ps1 by text, fail-closed) on a
  fixture, with a mutation arm that neutralises the glue and must LOSE the values - so the assertion
  cannot be vacuous.

    test-gate-suites-exist.ps1                      # exit 1 on any dead name
    test-gate-suites-exist.ps1 -Config <path> -RunAll <path>

  The table is read by EVALUATING its text in a child scope with $PSScriptRoot/$stage/$bin/$hooks/$root
  and $trackerLint defined exactly as run-all.ps1 defines them, so a name resolves to the SAME file the
  runner would run (a -File argument, or the script inside a -Command). A MUTATION proof rides along: a
  TEMP copy of the config with one bogus name appended must report EXACTLY one finding.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
  [string]$Config,
  [string]$RunAll
)
$ErrorActionPreference = 'Continue'
$fail = 0
function Check($name, $ok, $detail) {
  if ($ok) { Write-Host "PASS $name" } else { $script:fail++; Write-Host "FAIL $name - $detail" -ForegroundColor Red }
}
function Resolve-Subject([string[]]$Candidates) { foreach ($c in $Candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } } $null }

if (-not $RunAll) {
  $RunAll = Resolve-Subject @(
    (Join-Path $PSScriptRoot 'run-all.ps1'),
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'tests\run-all.ps1'))
}
if (-not $Config) {
  if ($env:AGENTQ_CONFIG) { $Config = $env:AGENTQ_CONFIG }
  else {
    $Config = Resolve-Subject @(
      (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\agentq-config.json'),
      (Join-Path $PSScriptRoot 'agentq-config.json'))
  }
}
if (-not $RunAll -or -not $Config) {
  Write-Host "SKIP the suite table or the config is not reachable (RunAll='$RunAll' Config='$Config')"
  Write-Host 'fail=0'
  exit 0
}

# --- the $suites table, resolved the way run-all.ps1 resolves it ----------------------------------
function Get-SuiteTable([string]$RunAllPath) {
  $text = Get-Content -LiteralPath $RunAllPath -Raw
  $m = [regex]::Match($text, '(?ms)\$suites\s*=\s*\[ordered\]@\{.*?^\$names')
  if (-not $m.Success) { throw "cannot locate the `$suites table in $RunAllPath" }
  $tests = Split-Path -Parent $RunAllPath
  $ps = Split-Path -Parent $tests
  # Comment lines are dropped first: the table's comments name scripts too, and a comment must never
  # satisfy (or break) the resolution.
  $block = @($m.Value -split "`r?`n" | Where-Object { "$_".Trim() -notmatch '^#' }) -join "`n"
  # $stage holds a COPY of tests\ (run-all copies test-agentq*.ps1 next to bin\ at run time), so its
  # SOURCE is tests\ - the same prefix table test-install-wiring.ps1 uses. $trackerLint is resolved by
  # run-all BEFORE the table (tests\tracker-lint.test.mjs, else <repo>\tools\tracker-lint.test.mjs).
  $pre = @(
    "`$PSScriptRoot = '$tests'"
    "`$stage = '$tests'"
    "`$bin = '$ps\bin'"
    "`$hooks = '$ps\hooks'"
    "`$root = '$ps'"
    "`$trackerLint = Join-Path '$tests' 'tracker-lint.test.mjs'"
    "if (-not (Test-Path -LiteralPath `$trackerLint)) { `$trackerLint = Join-Path (Split-Path -Parent `$root) 'tools\tracker-lint.test.mjs' }"
    "`$trackerSchema = Join-Path '$tests' 'validate-registry.test.mjs'"
    "if (-not (Test-Path -LiteralPath `$trackerSchema)) { `$trackerSchema = Join-Path (Split-Path -Parent `$root) 'tools\validate-registry.test.mjs' }"
  ) -join "`n"
  $res = & ([scriptblock]::Create($pre + "`n" + $block + "`n[pscustomobject]@{ Table = `$suites }"))
  $res.Table
}

# The script a suite entry runs: its -File argument, else the first script path inside a -Command.
function Get-SuiteScript($argv) {
  $a = @($argv)
  for ($i = 0; $i -lt $a.Count - 1; $i++) { if ("$($a[$i])" -eq '-File') { return "$($a[$i + 1])" } }
  for ($i = 0; $i -lt $a.Count - 1; $i++) {
    if ("$($a[$i])" -eq '-Command') {
      $mm = [regex]::Match("$($a[$i + 1])", '[A-Za-z]:\\[^''";\s]+\.(?:ps1|mjs)')
      if ($mm.Success) { return $mm.Value }
    }
  }
  $null
}

# Pure: one result per name in gateSuites.agentq (Name, Ok, Detail). Never throws.
function Get-GateSuiteResults([string]$ConfigPath, $Table) {
  $results = New-Object System.Collections.Generic.List[object]
  if (-not (Test-Path -LiteralPath $ConfigPath)) {
    $results.Add([pscustomobject]@{ Name = '(config)'; Ok = $false; Detail = "config not found: $ConfigPath" }); return $results
  }
  $cfg = $null
  try { $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable }
  catch { $results.Add([pscustomobject]@{ Name = '(config)'; Ok = $false; Detail = "cannot parse ${ConfigPath}: $($_.Exception.Message)" }); return $results }
  $gs = if ($cfg -is [Collections.IDictionary] -and $cfg.ContainsKey('gateSuites')) { $cfg['gateSuites'] } else { $null }
  $names = @()
  if ($gs -is [Collections.IDictionary] -and $gs.ContainsKey('agentq')) { $names = @($gs['agentq'] | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) }
  if (-not $names.Count) { $results.Add([pscustomobject]@{ Name = '(list)'; Ok = $false; Detail = "gateSuites.agentq is missing or empty in $ConfigPath" }); return $results }
  $keys = @{}; foreach ($k in $Table.Keys) { $keys[$k.ToLowerInvariant()] = $k }
  foreach ($n in $names) {
    $key = $keys[$n.ToLowerInvariant()]
    if (-not $key) { $results.Add([pscustomobject]@{ Name = $n; Ok = $false; Detail = 'no entry in the run-all $suites table' }); continue }
    $file = Get-SuiteScript $Table[$key]
    if (-not $file) { $results.Add([pscustomobject]@{ Name = $n; Ok = $false; Detail = 'entry names no script (no -File, no path in -Command)' }); continue }
    if (-not (Test-Path -LiteralPath $file)) { $results.Add([pscustomobject]@{ Name = $n; Ok = $false; Detail = "file not found: $file" }); continue }
    $results.Add([pscustomobject]@{ Name = $n; Ok = $true; Detail = (Split-Path -Leaf $file) })
  }
  $results
}

$table = $null
try { $table = Get-SuiteTable $RunAll }
catch { Write-Host "FAIL suite table - $($_.Exception.Message)" -ForegroundColor Red; Write-Host 'fail=1'; exit 1 }
Check 'the $suites table is readable' ($table -and $table.Keys.Count -gt 0) "keys=$(if ($table) { $table.Keys.Count } else { 0 })"

$results = Get-GateSuiteResults $Config $table
foreach ($r in @($results)) { Check $r.Name $r.Ok $r.Detail }

# --- MUTATION: a bogus name on a TEMP copy of the config must be the ONLY finding -----------------
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("gate-suites-fx-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
try {
  $cfg = Get-Content -LiteralPath $Config -Raw | ConvertFrom-Json -AsHashtable
  $cfg['gateSuites']['agentq'] = @($cfg['gateSuites']['agentq']) + '__bogus_dead_gate__'
  [IO.File]::WriteAllText($tmp, ($cfg | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))
  $mut = @(Get-GateSuiteResults $tmp $table)
  $mutDead = @($mut | Where-Object { -not $_.Ok })
  Check 'MUTATION: one bogus name in the list is DETECTED (exactly one finding)' ($mutDead.Count -eq 1 -and "$($mutDead[0].Name)" -eq '__bogus_dead_gate__') "findings=$($mutDead.Count): $(@($mutDead | ForEach-Object { $_.Name }) -join ', ')"
} finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }

# --- the REPORT keeps a multi-line FAIL detail on ONE line (2026-12-17) ------------------------------
# The runner's own report is evidence only if the VALUES survive it. A suite's `Check` prints
# `FAIL <name> <detail>` with the detail built from a command's output (`"$o blob=$b expect=$e"`), so the
# detail continues on the following lines; the old line filter kept the first line and dropped the rest,
# and the stage-dir logs are deleted at the end of the run - so the two hashes a failing check compares
# could not be recovered from anywhere. This drives the REAL Report-Suite (text-extracted, fail-closed)
# and a mutation arm proves the assertion bites.
function Get-ReportSuiteText([string]$RunAllPath) {
  $text = Get-Content -LiteralPath $RunAllPath -Raw
  $m = [regex]::Match($text, '(?ms)^function Report-Suite\(.*?(?=^function Read-LogLines)')
  if (-not $m.Success) { return $null }
  $m.Value
}
function Invoke-ReportFn([string]$FnText, [string[]]$Lines) {
  # The extracted function reads a handful of runner globals; Write-Host goes to the information stream,
  # so 6>&1 is what makes the report capturable.
  $pre = @'
$script:initFailSig = @{}
$usePool = $false
$useProc = $false
$LogDir = $null
$TimeoutMin = 0
'@
  $sb = [scriptblock]::Create($pre + "`n" + $FnText + "`nReport-Suite 'publish' 1 `$false 12 `$Lines '<log>' 't0' 't1'")
  @(& $sb 6>&1 | ForEach-Object { "$_" })
}
$fnText = Get-ReportSuiteText $RunAll
Check 'the Report-Suite function is extractable from run-all.ps1' ([bool]$fnText) 'function Report-Suite ... not found'
if ($fnText) {
  $fx = @(
    'PASS 4 keep.txt gone in commit',
    'FAIL 5 blob == what git add would store publish: fba4c505a7e0 on origin/main @ 7547a6e5d158 (1 file(s))',
    ' blob=3c1f9e2a expect=9ab77c01',
    'PASS 6 landed'
  )
  $out = Invoke-ReportFn $fnText $fx
  $failLine = @($out | Where-Object { $_ -match '^\s*FAIL 5\b' })
  $summary = @($out | Where-Object { $_ -match '^publish\s+exit=' })
  Check 'the report prints exactly ONE line for the FAIL' ($failLine.Count -eq 1) "lines=$($failLine.Count)"
  Check '...and that line carries the detail VALUES (blob= / expect=) from the continuation' ($failLine.Count -eq 1 -and $failLine[0] -match 'blob=3c1f9e2a' -and $failLine[0] -match 'expect=9ab77c01') "$($failLine -join ' // ')"
  Check '...while the fail COUNT stays the number of FAIL lines (1), not of glued lines' ($summary.Count -eq 1 -and $summary[0] -match 'fail=1\b') "$($summary -join ' // ')"
  # MUTATION: drop the glue (keep the loop) - the values must then be LOST, i.e. the checks above would
  # go red. Fail closed if the glue line cannot be found, so a refactor forces this probe to be updated.
  $needle = @'
$block += ' | ' + "$($Lines[$j])".Trim()
'@.Trim()
  $mutText = $fnText.Replace($needle, '$null = "$($Lines[$j])"')
  $applied = $mutText -cne $fnText
  Check 'the glue line under mutation is present in the delivered Report-Suite' $applied 'glue not found - update this probe to the new shape'
  if ($applied) {
    $mout = Invoke-ReportFn $mutText $fx
    $mfail = @($mout | Where-Object { $_ -match '^\s*FAIL 5\b' })
    Check 'MUTATION: without the glue the values are GONE (so the check above is not vacuous)' ($mfail.Count -eq 1 -and $mfail[0] -notmatch 'blob=3c1f9e2a') "$($mfail -join ' // ')"
  }
  # A suite's own TALLY line is not a check result (2026-12-17, second round): `fail=7` below is what a
  # fixture prints as its last line, and the check-result match used to be case-INSENSITIVE, so the tally
  # was counted - a green suite reported `fail=1` and the report displayed a bogus `   fail=0` line, which
  # the glue above then extended with whatever followed. The fix matches check results case-SENSITIVELY
  # (`PASS`/`FAIL` uppercase). One fixture pins the exact counts (2 PASS, 1 FAIL) and the exclusion; the
  # mutation drops the `c` flags and BOTH counts must inflate.
  $fx2 = @('PASS 1 x', 'PASS 2 z', 'FAIL 3 y - detail', 'fail=7', 'pass=9', 'note: tail')
  $out2 = Invoke-ReportFn $fnText $fx2
  $sum2 = @($out2 | Where-Object { $_ -match '^publish\s+exit=' })
  $fl2 = @($out2 | Where-Object { $_ -match '^\s*FAIL' })
  Check 'a tally line is NOT counted: the summary reads pass=2 fail=1' ($sum2.Count -eq 1 -and $sum2[0] -match 'pass=2\b' -and $sum2[0] -match 'fail=1\b') "$($sum2 -join ' // ')"
  Check '...and no FAIL line is displayed for it (only the real one)' ($fl2.Count -eq 1 -and $fl2[0] -match '^\s*FAIL 3 y') "$($fl2 -join ' // ')"
  $mutText2 = $fnText.Replace('-cnotmatch', '-notmatch').Replace('-cmatch', '-match')
  $applied2 = $mutText2 -cne $fnText
  Check 'the case-sensitive match under mutation is present in the delivered Report-Suite' $applied2 'case flags (-cnotmatch/-cmatch) not found - update this probe'
  if ($applied2) {
    $mout2 = Invoke-ReportFn $mutText2 $fx2
    $msum2 = @($mout2 | Where-Object { $_ -match '^publish\s+exit=' })
    $mfl2 = @($mout2 | Where-Object { $_ -match '^\s*FAIL' })
    Check 'MUTATION: without the case flags the tally inflates BOTH counts (fail=2, pass=3, a second FAIL line)' ($msum2.Count -eq 1 -and $msum2[0] -match 'fail=2\b' -and $msum2[0] -match 'pass=3\b' -and $mfl2.Count -eq 2) "$($msum2 -join ' // ') :: $($mfl2 -join ' // ')"
  }
}

Write-Host "fail=$fail"
if ($fail) { exit 1 }
Write-Host "the land gate list resolves to real suites: $(@($results).Count) name(s), 0 dead" -ForegroundColor Green
exit 0
