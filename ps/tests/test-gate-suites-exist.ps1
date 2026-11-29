<#
.SYNOPSIS
  Every suite NAMED in the land gate list (bin/agentq-config.json -> gateSuites.agentq) must resolve,
  through the $suites table in tests/run-all.ps1, to a file that exists on disk. A name with no entry -
  or an entry whose script is gone - is a DEAD GATE: the land gate believes it checks something it
  cannot run (2026-11-28: `test-git-net-timeout.ps1` sat in the table while the pool list drifted; the
  reverse drift, a list name with no file behind it, had no check at all before this suite).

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

Write-Host "fail=$fail"
if ($fail) { exit 1 }
Write-Host "the land gate list resolves to real suites: $(@($results).Count) name(s), 0 dead" -ForegroundColor Green
exit 0
