# Test: suite host (ADR 0016, wave 1). Proves the host's four contracts on fixtures, with the
# real orchestrator (ps/bin/suite-host.ps1) invoked as a CHILD process (that is how run-all will
# call it in wave 2; the child also keeps this test's own env clean):
#   1. it SURVIVES every suite shape (throw, timeout, refusal, parse error) and reports a record
#      for each one - proven by the LATER suites still producing records;
#   2. env + cwd are restored between suites - proven in-process by a CHECKER fixture that runs
#      right AFTER the fixture that mutates both (a leak makes the checker throw);
#   3. verdicts: pass / fail (throw) / timeout / refused-top-exit / parse-error;
#   4. output capture: Write-Host and pipe output both land in the per-suite file.
# Non-vacuity: the test re-runs the host against a MUTATED copy without the restore step and
# REQUIRES the env/cwd checker to fail there (if it passes, the checker proves nothing).
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Ok([string]$n) { $script:pass++; Write-Output "PASS $n" }
function Bad([string]$n, [string]$w) { $script:fail++; Write-Output "FAIL $n - $w" }

$bin = (Resolve-Path (Join-Path $PSScriptRoot '..\bin')).Path
$hostScript = Join-Path $bin 'suite-host.ps1'
if (-not (Test-Path $hostScript)) { Write-Output "FAIL suite-host.ps1 missing at $hostScript"; exit 1 }
if (-not (Select-String -LiteralPath $hostScript -Pattern 'persistent suite host' -SimpleMatch -Quiet)) { Write-Output 'FAIL suite-host.ps1 does not look like the expected file (header marker missing)'; exit 1 }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqsuitehost-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$fix = Join-Path $tmp 'fixtures'
$out = Join-Path $tmp 'out'
New-Item -ItemType Directory -Force -Path $fix, $out | Out-Null

# --- fixtures ---------------------------------------------------------------------------------
[IO.File]::WriteAllText((Join-Path $fix 'fixture-pass.ps1'), "Write-Output 'fx: pipe line'`r`nWrite-Host 'fx: host line'`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-env.ps1'), "`$env:SUITEHOST_FIXTURE='leaked'; Set-Location ([IO.Path]::GetTempPath()); Write-Output 'fx-env done'`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-envcheck.ps1'), "`$bad = @(); if (`$env:SUITEHOST_FIXTURE) { `$bad += 'env-leaked' }; if ((Get-Location).Path -ne `$env:SUITEHOST_EXPECT_CWD) { `$bad += ('cwd=' + (Get-Location).Path) }; if (`$bad.Count) { throw ('state leaked: ' + (`$bad -join ';')) }; Write-Output 'ENV-CLEAN'`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-throw.ps1'), "Write-Output 'before-throw'`r`nthrow 'fx boom'`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-topexit.ps1'), "Write-Output 'x'`r`nexit 0`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-timeout.ps1'), "Start-Sleep 30`r`n", [Text.Encoding]::ASCII)
[IO.File]::WriteAllText((Join-Path $fix 'fixture-parse.ps1'), "if (`r`n", [Text.Encoding]::ASCII)

# --- 1. probe ---------------------------------------------------------------------------------
$probeRaw = & pwsh -NoProfile -ExecutionPolicy Bypass -File $hostScript -Probe -Dir $fix -Json 2>$null
$probeExit = $LASTEXITCODE
$probe = $null
try { $probe = ($probeRaw -join "`n") | ConvertFrom-Json } catch { }
if ($probeExit -eq 0 -and $probe -and $probe.suites -eq 7) { Ok ('probe: 7 suites classified (hostable=' + $probe.hostable + ' refused=' + $probe.refused + ')') }
else { Bad 'probe' ("exit=$probeExit suites=$(if ($probe) { $probe.suites } else { 'unparsed' }) raw=[$($probeRaw -join ' / ')]") }
if ($probe) {
    $byName = @{}; foreach ($r in $probe.rows) { $byName[$r.suite] = $r }
    $expHostable = @('fixture-pass.ps1', 'fixture-env.ps1', 'fixture-envcheck.ps1', 'fixture-throw.ps1', 'fixture-timeout.ps1')
    $expRefused = @('fixture-topexit.ps1', 'fixture-parse.ps1')
    $hostOK = $true; foreach ($n in $expHostable) { if (-not $byName[$n].hostable) { $hostOK = $false; Bad ('probe hostable ' + $n) 'expected hostable=true' } }
    $refOK = $true; foreach ($n in $expRefused) { if ($byName[$n].hostable) { $refOK = $false; Bad ('probe refused ' + $n) 'expected hostable=false' } }
    if ($hostOK) { Ok 'probe: every exit-free suite is hostable' }
    if ($refOK) { Ok 'probe: top-level exit + parse error are refused' }
    if ($byName['fixture-topexit.ps1'].firstExitLine -ge 1) { Ok 'probe: refused suite reports the exit line' } else { Bad 'probe exit line' 'firstExitLine missing' }
}

# --- 2. run -----------------------------------------------------------------------------------
$env:SUITEHOST_EXPECT_CWD = (Get-Location).Path
$listFile = Join-Path $tmp 'suites.txt'
@(
    (Join-Path $fix 'fixture-pass.ps1')
    (Join-Path $fix 'fixture-env.ps1')
    (Join-Path $fix 'fixture-envcheck.ps1')
    (Join-Path $fix 'fixture-throw.ps1')
    (Join-Path $fix 'fixture-timeout.ps1')
    (Join-Path $fix 'fixture-topexit.ps1')
    (Join-Path $fix 'fixture-parse.ps1')
) | Set-Content -LiteralPath $listFile -Encoding UTF8
$runRaw = & pwsh -NoProfile -ExecutionPolicy Bypass -File $hostScript -List $listFile -TimeoutSec 2 -OutDir $out -Json 2>$null
$runExit = $LASTEXITCODE
$run = $null
try { $run = ($runRaw -join "`n") | ConvertFrom-Json } catch { }
if ($run) {
    if ($run.pass -eq 3) { Ok 'run: 3 suites pass (plain, env mutator, env/cwd checker)' } else { Bad 'run pass count' ("pass=$($run.pass) expected 3; raw=[$($runRaw -join ' / ')]") }
    if ($run.fail -eq 2) { Ok 'run: 2 suites fail (throw + parse error)' } else { Bad 'run fail count' ("fail=$($run.fail) expected 2") }
    if ($run.timeout -eq 1) { Ok 'run: the sleeping suite times out at the 2 s bound' } else { Bad 'run timeout count' ("timeout=$($run.timeout) expected 1") }
    if ($run.refused -eq 1) { Ok 'run: the top-level exit suite is refused, not guessed' } else { Bad 'run refused count' ("refused=$($run.refused) expected 1") }
    if ($run.suites -eq 7 -and @($run.results).Count -eq 7) { Ok 'run: the host survived every shape and reported all 7 records' } else { Bad 'host survival' ("suites=$($run.suites) records=$(@($run.results).Count) - a crash would lose later records") }
    $envCheck = $run.results | Where-Object suite -eq 'fixture-envcheck'
    if ($envCheck -and $envCheck.verdict -eq 'pass') { Ok 'state: env + cwd restored between suites (checker passed in-process)' } else { Bad 'state restore' ("checker verdict=$(if ($envCheck) { $envCheck.verdict } else { 'missing' })") }
    $throwRec = $run.results | Where-Object suite -eq 'fixture-throw'
    if ($throwRec -and $throwRec.verdict -eq 'fail' -and $throwRec.threw -match 'fx boom') { Ok 'verdict: a thrown suite records the error text' } else { Bad 'throw verdict' ("verdict=$(if ($throwRec) { $throwRec.verdict } else { 'missing' }) threw=$(if ($throwRec) { $throwRec.threw } else { '' })") }
    if ($runExit -eq 1) { Ok 'exit: the host exits 1 when a suite failed or timed out' } else { Bad 'host exit code' "exit=$runExit expected 1" }
}
else { Bad 'run parse' ("exit=$runExit raw=[$($runRaw -join ' / ')]") }

$passOut = Join-Path $out 'fixture-pass.out.txt'
if (Test-Path $passOut) {
    $text = Get-Content $passOut -Raw
    if ($text -match 'fx: host line' -and $text -match 'fx: pipe line') { Ok 'capture: Write-Host AND pipe output both land in the per-suite file' }
    else { Bad 'capture' ("file missing one of the markers: [$($text -replace "`n", ' / ')]") }
}
else { Bad 'capture' "no output file at $passOut" }

# --- 3. non-vacuity: the same run against a host WITHOUT the restore step must fail the checker -
$mut = Join-Path $tmp 'suite-host-norestore.ps1'
$src = Get-Content $hostScript -Raw
$mutSrc = $src.Replace('foreach ($k in ([Environment]::GetEnvironmentVariables().Keys)) {', 'foreach ($k in @()) {')
$mutSrc = $mutSrc.Replace('foreach ($k in $envBefore.Keys) {', 'foreach ($k in @()) {')
$mutSrc = $mutSrc.Replace('if ((Get-Location).Path -ne $cwdBefore) { Set-Location -LiteralPath $cwdBefore }', '# cwd restore removed for the mutation run')
if ($mutSrc -eq $src) { Bad 'mutation setup' 'the mutation did not change the host source' }
else {
    [IO.File]::WriteAllText($mut, $mutSrc, [Text.Encoding]::ASCII)
    $outMut = Join-Path $tmp 'out-mut'
    New-Item -ItemType Directory -Force -Path $outMut | Out-Null
    $mutList = Join-Path $tmp 'suites-mut.txt'
    @((Join-Path $fix 'fixture-env.ps1'), (Join-Path $fix 'fixture-envcheck.ps1')) | Set-Content -LiteralPath $mutList -Encoding UTF8
    $mutRaw = & pwsh -NoProfile -ExecutionPolicy Bypass -File $mut -List $mutList -TimeoutSec 5 -OutDir $outMut -Json 2>$null
    $mutJson = $null
    try { $mutJson = ($mutRaw -join "`n") | ConvertFrom-Json } catch { }
    if ($mutJson) {
        $mutCheck = $mutJson.results | Where-Object suite -eq 'fixture-envcheck'
        if ($mutCheck -and $mutCheck.verdict -eq 'fail') { Ok 'mutation: without the restore step the env/cwd checker FAILS (the check is not vacuous)' }
        else { Bad 'mutation' ("checker verdict=$(if ($mutCheck) { $mutCheck.verdict } else { 'missing' }) - the restore assertion proves nothing") }
    }
    else { Bad 'mutation run' ("exit=$LASTEXITCODE raw=[$($mutRaw -join ' / ')]") }
}

Remove-Item Env:\SUITEHOST_EXPECT_CWD -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue

Write-Output "suite-host: pass=$pass fail=$fail"
if ($fail -gt 0) { Write-Output 'SOME FAILED'; exit 1 }
Write-Output 'ALL PASS'
exit 0
