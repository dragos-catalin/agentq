# After every cloud run the evidence belongs in the TARGET repo, not only in the job bucket and a terminal
# buffer: runs\<jobid>.log plus ONE row in the repo's own run journal (docs\RUNS.md or RUNS.md). Three
# things this suite proves, because each of them fails silently:
#   * the row follows the repo's EXISTING table columns (arc-prize-2027 and hadamard-next both use
#     `| date | job id | region | expected cost | actual | state | purpose |`);
#   * the row still carries the job id, the exit code, the total seconds and the log path under a header
#     that names none of them, and the row is actually inside the first table (never at end-of-file, where
#     a repo's prose or a second table lives);
#   * a second invocation for the same job id changes NOTHING (a re-run must not grow the journal), and a
#     repo without a journal is never handed a new file (.gitignore is never edited either).
#
# The helpers live in bin\agentq-cloud.ps1 - so the installed tree needs no new file to carry - and are
# extracted from it by AST: the suite drives the PRODUCTION definitions (a rename or a reference to the
# caller's script scope fails here), not a copy of them.
param([string]$Source = (Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-cloud.ps1'))
$ErrorActionPreference = 'Stop'
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name - $Detail"; $script:fail++ }
}

# ---- the helpers, straight out of the production file ---------------------------------------------
$tok = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$tok, [ref]$errs)
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -match '(?i)CloudEvidence|RunJournal' }, $true))
Check 'the evidence helpers are defined in agentq-cloud.ps1' ($fns.Count -ge 4) "found $($fns.Count) in $Source"
if ($fns.Count) { . ([scriptblock]::Create((($fns | ForEach-Object { $_.Extent.Text }) -join "`n"))) }
if (-not (Get-Command Save-CloudEvidence -ErrorAction SilentlyContinue)) {
  Write-Host "$([math]::Max($fail, 1)) FAILED (Save-CloudEvidence is not in $Source - nothing to drive)"
  exit 1
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-evidence-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$enc = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
function New-FakeRepo([string]$Name, [string]$JournalRel, [string[]]$Header) {
  $r = Join-Path $tmp $Name
  New-Item -ItemType Directory -Force $r | Out-Null
  if ($JournalRel) {
    $j = Join-Path $r $JournalRel
    New-Item -ItemType Directory -Force (Split-Path $j -Parent) | Out-Null
    $lines = @('# Compute runs', '', ('| ' + ($Header -join ' | ') + ' |'), ('|' + (@($Header | ForEach-Object { '---' }) -join '|') + '|'),
      '| 2026-11-24 | local | workstation | 0 EUR | 0 EUR | DONE | the row before mine |', '', 'Prose below the table that must survive.', '')
    [IO.File]::WriteAllText($j, ($lines -join "`n"), $enc)
  }
  $r
}
function Get-JournalLines([string]$Path) { @([IO.File]::ReadAllText($Path) -split "`r?`n") }
function Get-RowIndex([string[]]$Lines, [string]$JobId) {
  for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i].Contains($JobId)) { return $i } }
  -1
}
function Get-RowCells([string]$Row) { @((($Row -replace '\\\|', '') -split '\|').Count - 2) }

# ---- A: the real column set, in docs\RUNS.md, with runs/ already gitignored -----------------------
$repoA = New-FakeRepo 'repo-a' 'docs\RUNS.md' @('date', 'job id', 'region', 'expected cost', 'actual', 'state', 'purpose')
& git -C $repoA init -q -b main 2>$null | Out-Null
Set-Content -LiteralPath (Join-Path $repoA '.gitignore') -Value '/runs/' -NoNewline -Encoding ascii
$job = '20261125-070828-26acaa'
$log = @('+ bash scripts/cloud-gate.sh', 'ruff check . -> All checks passed!', 'pytest -q -> 65 passed in 8.00 s') -join "`n"
$r1 = Save-CloudEvidence -RepoDir $repoA -JobId $job -Log $log -ExitCode 0 -TotalSec 1713.24 -Purpose 'stage-2 cloud gate' -Lane 'gate' -Region 'ws-frontiers, codai-training europe-west4-a' -Command 'bash scripts/cloud-gate.sh'
$logPath = Join-Path $repoA ('runs\' + $job + '.log')
Check '(a) the full log landed at runs\<jobid>.log, byte for byte' ((Test-Path -LiteralPath $logPath) -and ([IO.File]::ReadAllText($logPath) -ceq $log)) $logPath
Check '(a) the result names the repo-relative log path' ($r1.logRelative -eq "runs/$job.log") $r1.logRelative
Check 'a gitignored runs/ is REPORTED, not fixed' ($r1.runsIgnored -eq $true) "runsIgnored=$($r1.runsIgnored)"
Check 'the repo .gitignore was not touched' ((Get-Content -LiteralPath (Join-Path $repoA '.gitignore') -Raw).Trim() -eq '/runs/') 'edited'

$journalA = Join-Path $repoA 'docs\RUNS.md'
$lines = Get-JournalLines $journalA
$idx = Get-RowIndex $lines $job
$row = if ($idx -ge 0) { $lines[$idx] } else { '' }
Check '(c) one row was appended inside the first table (after its last row, before the prose)' ($r1.journalAdded -and $idx -gt 0 -and $lines[$idx - 1] -match '^\| 2026-11-24 \|' -and $lines[$idx + 1] -eq '') "added=$($r1.journalAdded) idx=$idx"
Check '(c) the row follows the table columns exactly (7 cells, header order kept)' ((Get-RowCells $row) -eq 7 -and $lines[2] -match '^\| date \| job id \|') "cells=$(Get-RowCells $row)"
Check '(c) the row carries date, purpose, job id, exit code, total seconds and the log path' ($row -match '^\| 2026-\d\d-\d\d \| ' -and $row.Contains($job) -and $row.Contains('exit 0') -and $row.Contains('total 1713.2 s') -and $row.Contains("runs/$job.log") -and $row.Contains('stage-2 cloud gate')) $row
Check '(c) the row says how it ran (lane + command, pipe-safe cells)' ($row.Contains('(lane gate)') -and $row.Contains('`bash scripts/cloud-gate.sh`')) $row
Check 'the prose below the table survived' ((Get-JournalLines $journalA) -contains 'Prose below the table that must survive.') ''

# ---- D: a re-run of the SAME job id must change nothing -------------------------------------------
$r2 = Save-CloudEvidence -RepoDir $repoA -JobId $job -Log $log -ExitCode 0 -TotalSec 1713.24 -Purpose 'stage-2 cloud gate' -Lane 'gate' -Region 'ws-frontiers, codai-training europe-west4-a' -Command 'bash scripts/cloud-gate.sh'
$lines2 = Get-JournalLines $journalA
$dupes = @($lines2 | Where-Object { $_.Contains($job) })
Check '(d) the second invocation does NOT duplicate the row' ((-not $r2.journalAdded) -and $dupes.Count -eq 1 -and $lines2.Count -eq $lines.Count) "rows=$($dupes.Count) lines=$($lines2.Count)/$($lines.Count)"
Check '(d) the skip is explained, not silent' ("$($r2.journalSkipped)" -match 'already rowed') $r2.journalSkipped

# ---- B: RUNS.md at the repo root, and a FAILING run --------------------------------------------------
$repoB = New-FakeRepo 'repo-b' 'RUNS.md' @('date', 'job id', 'region', 'expected cost', 'actual', 'state', 'purpose')
$jobB = '20261125-064602-502026'
$rB = Save-CloudEvidence -RepoDir $repoB -JobId $jobB -Log 'gate failed' -ExitCode 1 -TotalSec 350.75 -Purpose 'census smoke' -Lane 'gate' -Region 'ws-frontiers' -Command 'bash scripts/cloud-gate.sh census'
Check 'RUNS.md at the repo root is used when docs\RUNS.md is absent' ($rB.journalPath -eq (Join-Path $repoB 'RUNS.md') -and $rB.journalAdded) "$($rB.journalPath)"
$rowB = @(Get-JournalLines (Join-Path $repoB 'RUNS.md') | Where-Object { $_.Contains($jobB) })[0]
Check 'a failing run is stated as FAILED with its exit code and duration' ($rowB -match '\| FAILED, exit 1, total 350\.8 s \|') $rowB

# ---- C: no journal file at all -> the log only, and no file invented ---------------------------------
$repoC = New-FakeRepo 'repo-c' '' @()
$jobC = '20261125-053948-88fa9c'
$rC = Save-CloudEvidence -RepoDir $repoC -JobId $jobC -Log 'only the log' -ExitCode 0 -TotalSec 12.5 -Purpose 'no journal in this repo'
Check 'no journal file -> nothing is created and the skip is announced' ((-not $rC.journalAdded) -and "$($rC.journalSkipped)" -match 'no docs' -and -not (Test-Path -LiteralPath (Join-Path $repoC 'docs\RUNS.md')) -and -not (Test-Path -LiteralPath (Join-Path $repoC 'RUNS.md'))) "$($rC.journalSkipped)"
Check 'the log still lands without a journal' (Test-Path -LiteralPath (Join-Path $repoC "runs\$jobC.log")) ''
Check 'the skip is not fatal: the caller still gets the result object' ($rC.job -eq $jobC -and $rC.logWritten) ''

# ---- E: a header that names none of the required facts ------------------------------------------------
$repoD = New-FakeRepo 'repo-d' 'docs\RUNS.md' @('when', 'what')
$jobD = '20261125-064918-07f7cf'
$rD = Save-CloudEvidence -RepoDir $repoD -JobId $jobD -Log 'y' -ExitCode 2 -TotalSec 60.04 -Purpose 'unfamiliar header'
$linesD = Get-JournalLines (Join-Path $repoD 'docs\RUNS.md')
$idxD = Get-RowIndex $linesD $jobD
$rowD = if ($idxD -ge 0) { $linesD[$idxD] } else { '' }
Check 'an unfamiliar header still yields a row carrying the job id, exit code, total and the log path' ($rowD.Contains($jobD) -and $rowD.Contains('exit 2') -and $rowD.Contains('total 60.0 s') -and $rowD.Contains("runs/$jobD.log")) $rowD
Check 'its cell count is the table''s (2 cells), not a fixed shape' ((Get-RowCells $rowD) -eq 2) $rowD
Check 'it is still inside that table (after the old last row), before the prose' ($idxD -gt 0 -and $linesD[$idxD - 1] -match '^\| 2026-11-24 \|' -and $linesD[$idxD + 1] -eq '' -and $linesD[$linesD.Count - 2] -eq 'Prose below the table that must survive.') "idx=$idxD"
Check 'a value containing a pipe cannot split the row open' ($(Save-CloudEvidence -RepoDir $repoD -JobId '20261125-000000-pipe' -Log 'z' -ExitCode 0 -TotalSec 1 -Purpose 'left | right').journalRow.Contains('left \| right')) 'pipe not escaped'

# ---- F: a SECOND journal target (the land pre-gate runs the gate in a slot it rents, and the land
#         publishes exactly the tree the gate judged, so the gate's own row would strand there) --------
$repoE = New-FakeRepo 'repo-e' 'docs\RUNS.md' @('date', 'job id', 'region', 'expected cost', 'actual', 'state', 'purpose')
$repoF = New-FakeRepo 'repo-f' 'docs\RUNS.md' @('date', 'job id', 'region', 'expected cost', 'actual', 'state', 'purpose')
$jobF = '20261203-112227-b2fa34'
$rF = Save-CloudEvidence -RepoDir $repoE -JobId $jobF -Log 'gate ok' -ExitCode 0 -TotalSec 142.7 -Purpose 'land pre-gate' -Lane 'gate' -Region 'ws-frontiers' -AlsoDir $repoF
$jE = Join-Path $repoE 'docs\RUNS.md'; $jF = Join-Path $repoF 'docs\RUNS.md'
$linesF = Get-JournalLines $jF
$idxF = Get-RowIndex $linesF $jobF
$rowE = @(Get-JournalLines $jE | Where-Object { $_.Contains($jobF) })[0]
$rowF = if ($idxF -ge 0) { $linesF[$idxF] } else { '' }
Check '(f) the second journal target receives the row too' ($rF.journalAdded -and $rF.journalAlsoAdded -and $idxF -gt 0) "added=$($rF.journalAdded) also=$($rF.journalAlsoAdded) idx=$idxF skip=$($rF.journalAlsoSkipped)"
Check '(f) it lands at the second repo''s own table, before its prose' ($idxF -gt 0 -and $linesF[$idxF - 1] -match '^\| 2026-11-24 \|' -and $linesF[$idxF + 1] -eq '') "idx=$idxF"
Check '(f) both journals carry the SAME row text - one job, one row' ($rowE -and $rowF -and ($rowE -ceq $rowF)) "$rowE / $rowF"
Check '(f) a second target that IS the first file is not written twice' ($(Save-CloudEvidence -RepoDir $repoE -JobId '20261203-000000-abcdef' -Log 'x' -ExitCode 0 -TotalSec 1 -Purpose 'p' -AlsoDir $repoE).journalAlsoSkipped -match 'already written') ''
Check '(f) a second target with no journal is announced, never fatal' ($(Save-CloudEvidence -RepoDir $repoE -JobId '20261203-000001-abcdef' -Log 'x' -ExitCode 0 -TotalSec 1 -Purpose 'p' -AlsoDir (Join-Path $tmp 'repo-absent')).journalAlsoSkipped -match 'no docs') ''
Check '(f) with no second target nothing is claimed' ($(Save-CloudEvidence -RepoDir $repoE -JobId '20261203-000002-abcdef' -Log 'x' -ExitCode 0 -TotalSec 1 -Purpose 'p').journalAlsoPath -eq '') ''

# ---- G: F1 (2026-12-25) - an exit 0 is a verdict only when the log proves it ------------------------
# Run 20261225-101415-437f97 (EB1, ws-codai-b2): result.json said exit 0 while the log the bucket kept stopped INSIDE
# the build-perf step - the runner's log uploads are unserialized and an older, shorter one landed last (25 of 1711
# exit-0 runs in 7 days). The runner's own last line, `[devcloud] exit <n>`, is the proof; this is that tail, verbatim.
$incident = @(
  '[agentq-cloud] queued 20261225-101415-437f97 on ws-codai-b2 (dragos-devcloud/europe-west1-b) in 2.3s: env GATE_LAND_BASE=a75ce430165b3579adfede1869a6ede2c2a5a5a7 pnpm gate:land',
  '[devcloud] attest sha ca20f461989dc66a5ef512922418a20b55b75acf delta e3b0c44298fc tree 8e5387e31d3d6dc0572a3c81729eab1cf909e151 (0.2s)',
  '  Tasks:    25 successful, 25 total',
  ' Cached:    25 cached, 25 total',
  '   Time:    293ms >>> FULL TURBO',
  'Summary:    /work/codai/.turbo/runs/3NxfsFe7DlC5ZEsPpDmvXGjsoiZ.json',
  '',
  'apps/auth/dist                               306.6 kB     3.4 %') -join "`n"
$complete = $incident + "`n" + (@('apps/web/.next/static/chunks                  1.53 MB     0.4 %', '', 'build-perf: artifact sizes of this push within budget', 'gate:land passed', '', '[devcloud] exit 0', '') -join "`n")
$haveG = [bool](Get-Command Test-CloudEvidenceComplete -ErrorAction SilentlyContinue) -and [bool](Get-Command Wait-CloudEvidenceComplete -ErrorAction SilentlyContinue)
Check '(g) the evidence-completeness helpers are defined in agentq-cloud.ps1' $haveG 'Test-CloudEvidenceComplete / Wait-CloudEvidenceComplete'
if ($haveG) {
  $g = Test-CloudEvidenceComplete -Log $incident -Exit 0
  Check '(g) the 437f97 tail (result exit 0, log cut inside build-perf) is NOT complete' (-not $g.ok -and "$($g.why)" -match "no '\[devcloud\] exit' trailer") "$($g | ConvertTo-Json -Compress)"
  Check '(g) the same run with its trailer is complete' ((Test-CloudEvidenceComplete -Log $complete -Exit 0).ok) ''
  Check '(g) a trailer that disagrees with result.json is not proof' (-not (Test-CloudEvidenceComplete -Log ($complete -replace 'exit 0', 'exit 1') -Exit 0).ok) ''
  Check '(g) the LAST trailer decides (an earlier one echoed by a test is not the runner''s)' (-not (Test-CloudEvidenceComplete -Log ("[devcloud] exit 0`n" + $incident) -Exit 0).ok) ''
  Check '(g) a trailer must be its own line' (-not (Test-CloudEvidenceComplete -Log ($incident + "`necho '[devcloud] exit 0'") -Exit 0).ok) ''
  Check '(g) the runner''s cancelled trailer still names its exit, CRLF too' ((Test-CloudEvidenceComplete -Log "x`r`n[devcloud] exit 125 (cancelled by the client)`r`n" -Exit 125).ok) ''
  Check '(g) an empty log is not proof' (-not (Test-CloudEvidenceComplete -Log '' -Exit 0).ok) ''
  # The wait: a late upload that lands on the second re-read completes the evidence; one that never lands does not,
  # after exactly the bounded number of re-reads, and nothing is slept in the test (DelaySec 0).
  $script:reads = 0
  $w = Wait-CloudEvidenceComplete -Log $incident -Exit 0 -Reread { $script:reads++; if ($script:reads -ge 2) { $complete } else { $incident } } -Tries 3 -DelaySec 0
  Check '(g) a late final upload that lands on a re-read completes the evidence' ($w.ok -and $w.log -ceq $complete -and $w.rereads -eq 2) "$($w | Select-Object ok, why, rereads | ConvertTo-Json -Compress)"
  $script:reads = 0
  $w = Wait-CloudEvidenceComplete -Log $incident -Exit 0 -Reread { $script:reads++; $incident } -Tries 3 -DelaySec 0
  Check '(g) a final upload that never lands stays incomplete after the bounded re-reads' (-not $w.ok -and $w.rereads -eq 3 -and $script:reads -eq 3 -and $w.log -ceq $incident) "$($w | Select-Object ok, why, rereads | ConvertTo-Json -Compress)"
  $script:reads = 0
  $w = Wait-CloudEvidenceComplete -Log $incident -Exit 0 -Reread { $script:reads++; throw 'GCS GET jobs/x/log -> 503' } -Tries 3 -DelaySec 0
  Check '(g) a re-read that fails is no evidence, never an error' (-not $w.ok -and $w.rereads -eq 3) "$($w | Select-Object ok, why, rereads | ConvertTo-Json -Compress)"
  $script:reads = 0
  $w = Wait-CloudEvidenceComplete -Log $complete -Exit 0 -Reread { $script:reads++; $complete } -Tries 3 -DelaySec 0
  Check '(g) complete evidence costs no re-read' ($w.ok -and $script:reads -eq 0) "reads=$script:reads"
  # The wiring, pinned on the production text: an exit 0 counts only after the wait, and incomplete evidence is 66,
  # journaled, with its own reason on the cloud-fail row.
  $srcText = [IO.File]::ReadAllText($Source)
  Check '(g) the result path waits for complete evidence before an exit 0 counts' ($srcText -match 'Wait-CloudEvidenceComplete -Log \$logTxt -Exit 0 -Reread \{ Read-Gcs "\$Bucket/jobs/\$id/log" \}' -and $srcText -match '\$exitCode = 66') ''
  Check '(g) ... journals cloud-evidence-incomplete and names it on the cloud-fail row' ($srcText -match "event = 'cloud-evidence-incomplete'" -and $srcText -match 'if \(\$evidenceWhy\) \{ \$j\.reason = "evidence incomplete') ''
}

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL OK'; exit 0 }
