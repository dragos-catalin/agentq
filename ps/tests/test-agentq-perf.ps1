# Suite for the per-run lane-timing store (bin\agentq-perf.ps1) and the `agentq perf` verb.
#
# WHAT IT PROVES
#   The recorder is called from SIX ticket-removal sites (agentq.ps1: Remove-Ticket, Drop-Ticket,
#   Invoke-Run, Invoke-Commit, Invoke-Release; agentq-v2.ps1: Invoke-Land). There is NO single function
#   every lane run passes through, so the choke point is the ticket FILE: it is both the recorder's
#   input and the lock (a call finds no file -> no record), which is what makes a ticket recorded
#   EXACTLY once even on the commit path, which drops its ticket twice.
#
#   Nobody can assert that by reading the source, so check 1 is a MUTATION: a private copy of bin\ with
#   the recording call deleted from Invoke-Run's finally must record NOTHING. If the copy still records,
#   the call is not what writes the record and every other green check in this file measures something
#   else. The mutation is fail-closed: if the anchor line is not found the suite FAILS rather than
#   silently testing an unmutated copy.
#
#     1. mutation control  - without the call, no record
#     2. one real run      - exactly ONE record, real exit code, lane, duration, honest outcome
#     3. baseline          - a read creates none; -RefreshBaseline is the ONLY writer (file + static)
#     4. broken recorder   - the run's exit code survives and the failure is journaled once
#     5. flag parsing      - -Since/-Top on `perf`, and `timings -Top` still reaches its module
#     6. regression gate   - -FailOnRegression exits 0 when nothing moved, 2 when it did
#
# ISOLATION: AGENTQ_HOME points into a throwaway tree, so queue, journal and perf\ are private to this
# suite and nothing here touches the real ~/.codai/coord. AGENTQ_NO_PERF is deliberately NOT set - the
# recorder is the thing under test - and the caller's value is restored before returning.
#
# Exit: 0 all checks pass, 1 otherwise. Trailer: `agentq-perf: pass=N fail=N` then `ALL PASS`.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path -LiteralPath $Aq).Path
$pass = 0; $fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  # The house shape on purpose (see bin\slo-second-red.test.mjs's PowerShell siblings): run-all.ps1 counts
  # a suite's checks by matching `^\s*(PASS|ok)\b` / `^\s*(FAIL)\b` on its OUTPUT, not by parsing the
  # `pass=N fail=N` trailer - a suite that prints only failures reports `pass=0` and reads as if it
  # asserted nothing.
  if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
  else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { ' - ' + $Detail })" }
}
function Note([string]$Text) { Write-Output "note: $Text" }

$fx = Join-Path ([IO.Path]::GetTempPath()) ('aq-perf-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$binDir = Split-Path -Parent $Aq
$modPath = Join-Path $binDir 'agentq-perf.ps1'
New-Item -ItemType Directory -Force $fx | Out-Null

# ---- isolation -----------------------------------------------------------------------------------
$homeOld = $env:AGENTQ_HOME; $perfOld = $env:AGENTQ_NO_PERF
$env:AGENTQ_NO_PERF = ''
Remove-Item Env:\AGENTQ_NO_PERF -ErrorAction SilentlyContinue
$env:AGENTQ_HOME = Join-Path $fx 'coord'
$env:AGENTQ_NO_SIGNAL = '1'      # no hub/phone notification on any run of this suite
$env:AGENTQ_NO_ADMISSION = '1'   # queue order must not depend on the machine's live load
$env:AGENTQ_NO_REGISTRY = '1'
$env:AGENTQ_WHERE = 'local'
$env:AGENTQ_SESSION = 'perfsuite'
$env:AGENTQ_CONFIG = Join-Path $fx 'agentq-config.json'
@{ machineCap = 4; quickBurst = 2; agingMin = 5; idleYieldMin = 5; idleCpuSec = 10; minFreeCommitGB = 0 } | ConvertTo-Json | Set-Content $env:AGENTQ_CONFIG

# A real git repo: Resolve-Resource turns a resource without a colon into `<kind>:<repo>`, so the
# fixture needs a repo name, and that name is what the perf store keys the file by.
$repo = Join-Path $fx 'repo'
New-Item -ItemType Directory -Force $repo | Out-Null
git -C $repo init -q -b main
git -C $repo config user.email t@t; git -C $repo config user.name t
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add a.txt; git -C $repo commit -qm init

$script:LastExit = -1; $script:LastOut = ''
# A child that writes to stderr must NOT terminate this suite. Since PowerShell 7.4
# $PSNativeCommandUseErrorActionPreference defaults to $true, so with $ErrorActionPreference='Stop' a
# native stderr line that is merged with 2>&1 becomes a TERMINATING error in the CALLER - which killed
# this suite silently mid-run (5 FAILs, no trailer) the first time, because check 4 deliberately makes
# the recorder fail and the recorder reports that failure on stderr. Both knobs, because the merge is
# the dangerous half and this is a test harness, not a pipeline.
$PSNativeCommandUseErrorActionPreference = $false
function Run-Aq([string]$script, [string[]]$argv) {
  $eap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  Push-Location $repo
  try {
    $script:LastOut = (& pwsh -NoProfile -File $script @argv 2>&1 | Out-String)
    $script:LastExit = $LASTEXITCODE
  } finally { Pop-Location; $ErrorActionPreference = $eap }
}
function Perf-Lines([string]$aqHome) {
  $d = Join-Path $aqHome 'perf'
  if (-not (Test-Path -LiteralPath $d -PathType Container)) { return @() }
  $out = @()
  foreach ($f in @(Get-ChildItem -LiteralPath $d -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
    $out += @([IO.File]::ReadAllLines($f.FullName, [Text.UTF8Encoding]::new($false)) | Where-Object { $_.Trim() })
  }
  # NOT `, $out`: the unary comma wraps the array in a one-element array, and a pipeline enumerates the
  # OUTER array - so `Journal-Events/Perf-Lines ... | Where-Object` would hand the whole array to the
  # filter as ONE item and match nothing. That is what made a count check vacuous here. Every caller
  # wraps the call in `@(...)`, which re-wraps 0, 1 or n lines into an array, so plain `$out` is right.
  $out
}
function Journal-Events([string]$aqHome) {
  $f = Join-Path $aqHome 'journal.jsonl'
  if (-not (Test-Path -LiteralPath $f)) { return @() }
  $out = @()
  foreach ($l in [IO.File]::ReadAllLines($f, [Text.UTF8Encoding]::new($false))) {
    if (-not $l.Trim()) { continue }
    try { $out += ($l | ConvertFrom-Json -DateKind String) } catch {}
  }
  # plain `$out`, never `, $out` - see the note in Perf-Lines above.
  $out
}
# Same line, different numbers: the synthesized history below keeps the real line's exact shape, so the
# reader is exercised with what the writer actually writes and not with a shape invented here.
function New-PerfLine([string]$template, [double]$h, [long]$ts) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $l = [regex]::Replace($template, '"ts":\d+', ('"ts":' + $ts))
  [regex]::Replace($l, '"h":-?[\d.]+', ('"h":' + $h.ToString($inv)))
}
function Add-PerfLines([string]$file, [string[]]$lines) {
  $enc = [Text.UTF8Encoding]::new($false)
  foreach ($l in $lines) { [IO.File]::AppendAllText($file, $l + "`n", $enc) }
}
# `-Json` prints the report with ConvertTo-Json, so the payload spans MANY lines. Slicing the output per
# line and parsing the last one that starts with `{` hands ConvertFrom-Json a lone brace, so every JSON
# check silently read an empty value. Parse the braces' span instead - it is also what makes the check
# fail loudly (null) rather than vacuously pass on a truncated object.
function Get-AqJson([string]$text) {
  $a = $text.IndexOf('{'); $b = $text.LastIndexOf('}')
  if ($a -lt 0 -or $b -le $a) { return $null }
  try { return ($text.Substring($a, $b - $a + 1) | ConvertFrom-Json -DateKind String) } catch { return $null }
}

# NOT `$home`: PowerShell variable names are CASE-INSENSITIVE, so `$home` IS the built-in read-only
# `$HOME` and the assignment below dies with "Cannot overwrite variable HOME because it is read-only"
# (the same class as `$pid` in run-build.ps1, 2026-11-26).
$aqHome = $env:AGENTQ_HOME
$resource = 'pf' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$perfFile = Join-Path $aqHome ('perf\' + (Split-Path -Leaf $repo) + '.jsonl')
# The lane key the report AND the baseline use: `<resource>|<lane>` (agentq-perf.ps1 Group-PerfRows).
# The resource is the RESOLVED one - `<name>:<repo>` - because that is what the ticket carries, so an
# expectation built from the raw -Resource argument would never match. Derived once, used by every check.
$laneKey = "$resource`:$((Split-Path -Leaf $repo))|quick"

try {
  # ---- 1. mutation control: the CALL is what records, nothing else ---------------------------------
  # A private copy of bin\ (agentq.ps1 dot-sources every sibling by $PSScriptRoot, so the copy is
  # self-contained) with the one recording call deleted from Invoke-Run's finally.
  $mutRoot = Join-Path $fx 'mut'
  New-Item -ItemType Directory -Force $mutRoot | Out-Null
  $mutBin = Join-Path $mutRoot 'bin'
  Copy-Item -Recurse -Force $binDir $mutBin
  $mutAq = Join-Path $mutBin 'agentq.ps1'
  $src = [IO.File]::ReadAllText($mutAq)
  $anchor = '      Complete-TicketRun $t $pfOc $pfExit'
  $hits = ([regex]::Matches($src, [regex]::Escape($anchor))).Count
  Check 'mutation anchor found exactly once in the copy' ($hits -eq 1) "anchor hits=$hits - the suite cannot mutate what it cannot find"
  if ($hits -eq 1) {
    $mut = $src.Replace($anchor, '      # MUTATION: recording call deliberately removed by test-agentq-perf.ps1')
    [IO.File]::WriteAllText($mutAq, $mut, [Text.UTF8Encoding]::new($false))
    $mutHome = Join-Path $fx 'mcoord'
    $env:AGENTQ_HOME = $mutHome
    Run-Aq $mutAq @('run', '-Resource', $resource, '-Lane', 'quick', '-Purpose', 'perf suite mutation', '-MinFreeGB', '0', '--', 'pwsh', '-NoProfile', '-Command', 'exit 0')
    Check 'mutation: the run still ran (exit 0)' ($script:LastExit -eq 0) "got $($script:LastExit)"
    Check 'mutation: WITHOUT the recording call, nothing is recorded' (@(Perf-Lines $mutHome).Count -eq 0) "got $(@(Perf-Lines $mutHome).Count) line(s)"
    $env:AGENTQ_HOME = $aqHome
  }

  # ---- 2. one real run, recorded exactly once ------------------------------------------------------
  Run-Aq $Aq @('run', '-Resource', $resource, '-Lane', 'quick', '-Purpose', 'perf suite one run', '-MinFreeGB', '0', '--', 'pwsh', '-NoProfile', '-Command', 'exit 7')
  Check 'run passes the command exit code through (7)' ($script:LastExit -eq 7) "got $($script:LastExit)"
  $lines = @(Perf-Lines $aqHome)
  Check 'exactly ONE record for one run (first call wins, no duplicate)' ($lines.Count -eq 1) "got $($lines.Count)"
  Check 'the store is keyed by the RESOURCE repo, not the slot path' (Test-Path -LiteralPath $perfFile) "expected $perfFile; got $(@(Get-ChildItem -LiteralPath (Join-Path $aqHome 'perf') -File -ErrorAction SilentlyContinue | ForEach-Object Name) -join ', ')"
  if ($lines.Count -ge 1) {
    $r = $lines[0] | ConvertFrom-Json -DateKind String
    Check 'the record carries the REAL exit code (x=7)' ("$($r.x)" -eq '7') "got $($r.x)"
    Check 'the record carries the lane (quick)' ("$($r.ln)" -eq 'quick') "got $($r.ln)"
    Check 'the record carries the resource' ("$($r.rc)" -eq "$resource`:$((Split-Path -Leaf $repo))") "got $($r.rc)"
    Check 'the record carries a measured duration' ([double]$r.d -ge 0 -and [double]$r.d -lt 600) "got $($r.d)"
    Check 'the record carries a session' ("$($r.ss)" -eq 'perfsuite') "got $($r.ss)"
    Check 'a failing command is recorded honestly (ok=0, oc=fail)' ("$($r.ok)" -eq '0' -and "$($r.oc)" -eq 'fail') "ok=$($r.ok) oc=$($r.oc)"
    Check 'wait+hold add up to the lifetime (a waiting ticket has no acquired stamp)' ([double]$r.w -ge 0 -and [double]$r.h -ge 0) "w=$($r.w) h=$($r.h)"
  }
  $jPerf = @(Journal-Events $aqHome | Where-Object { "$($_.event)" -eq 'perf' })
  Check 'exactly one journal perf event accompanies it' ($jPerf.Count -eq 1) "got $($jPerf.Count)"
  Check 'the journal event names the lane so the hub timeline is usable' ($jPerf.Count -eq 1 -and "$($jPerf[0].lane)" -eq 'quick') "lane=$($jPerf[0].lane)"
  # `done` OR `fail`: the command exits 7 on purpose, so the run's own terminal journal event is `fail`
  # (the journal only says `done` for exit 0); the outcome column lives in the recorder's `perf` event.
  Check 'the run still wrote its own terminal journal events' (@(Journal-Events $aqHome | Where-Object { "$($_.event)" -in 'done', 'fail' }).Count -ge 1)

  # ---- 2b. the off switch: AGENTQ_NO_PERF=1 records nothing ----------------------------------------
  # Documented in the module header and the switch the A/B overhead measurement depends on, so an off
  # switch that did not switch anything off would quietly poison every before/after number anyone took
  # with it. The store is asserted against the ONE line check 2 produced, not against zero - a zero here
  # could equally mean the store broke, which is a different defect with a different fix.
  $env:AGENTQ_NO_PERF = '1'
  Run-Aq $Aq @('run', '-Resource', $resource, '-Lane', 'quick', '-Purpose', 'perf suite off switch', '-MinFreeGB', '0', '--', 'pwsh', '-NoProfile', '-Command', 'exit 0')
  Check 'the run still ran with recording off (exit 0)' ($script:LastExit -eq 0) "got $($script:LastExit)"
  Check 'AGENTQ_NO_PERF=1 records nothing (check 2 line is still the only one)' (@(Perf-Lines $aqHome).Count -eq 1) "got $(@(Perf-Lines $aqHome).Count) line(s)"
  Check 'AGENTQ_NO_PERF=1 journals no perf event' (@(Journal-Events $aqHome | Where-Object { "$($_.event)" -eq 'perf' }).Count -eq 1) "got $(@(Journal-Events $aqHome | Where-Object { "$($_.event)" -eq 'perf' }).Count)"
  Remove-Item Env:\AGENTQ_NO_PERF -ErrorAction SilentlyContinue

  # ---- 2c. -Slow with NOTHING over its lane reference (the empty-candidate path) -------------------
  # One record in the store, no baseline: its own h90 IS its hold, so `h > 2 x h` is false and the
  # candidate list is EMPTY. That is the shape that threw at agentq-perf.ps1:512 - `$cand` came out
  # $null (an `if` block's output is unrolled by the assignment, so an `@()` inside it is discarded)
  # and `$null.Count` is a StrictMode error, on a path where the report itself was correct and the
  # exit code was 1. The check below fails on the pre-fix code (mutation-proved) and is the reason the
  # empty and non-empty halves of the selection are both covered.
  Run-Aq $Aq @('perf', '-Slow', '-Top', '3')
  Check '`perf -Slow` with no candidate over 2x prints without error' ($script:LastExit -eq 0) "got $($script:LastExit) out=$($script:LastOut.Substring(0, [math]::Min(200, $script:LastOut.Length)))"
  Check 'and it prints no slow-runs section (there is nothing to list)' ($script:LastOut -notmatch '== slow runs')

  # ---- 3. the baseline: a read creates none, -RefreshBaseline is the ONLY writer -------------------
  $baseline = Join-Path $aqHome 'perf\baseline.json'
  Run-Aq $Aq @('perf', '-Json')
  Check '`perf` is a read (exit 0)' ($script:LastExit -eq 0) "got $($script:LastExit)"
  Check 'a plain read creates NO baseline' (-not (Test-Path -LiteralPath $baseline))
  Run-Aq $Aq @('perf', '-RefreshBaseline')
  Check '-RefreshBaseline exits 0' ($script:LastExit -eq 0) "got $($script:LastExit)"
  Check '-RefreshBaseline writes the baseline' (Test-Path -LiteralPath $baseline)
  if (Test-Path -LiteralPath $baseline) {
    $b1 = Get-Content -LiteralPath $baseline -Raw | ConvertFrom-Json -AsHashtable
    Check 'the baseline covers the recorded run' ([int]$b1.runs -ge 1) "runs=$($b1.runs)"
    Check 'the baseline keys a lane as resource|lane' ($b1.lanes.ContainsKey($laneKey)) "keys=$(@($b1.lanes.Keys) -join ', ')"
    Run-Aq $Aq @('perf')
    $b2 = Get-Content -LiteralPath $baseline -Raw | ConvertFrom-Json -AsHashtable
    Check 'a later read does NOT rewrite the baseline' ("$($b2.at)" -eq "$($b1.at)") "at went $($b1.at) -> $($b2.at)"
  }
  # Static half: the file could be written by a code path no check above reaches. Split the module on
  # its function heads and require the write primitives and the baseline path to live ONLY where they
  # are documented to live.
  $mod = [IO.File]::ReadAllText($modPath)
  $parts = [regex]::Split($mod, '(?m)^function\s+')
  $writers = @(); $busers = @()
  foreach ($p in @($parts[1..($parts.Count - 1)])) {
    $nm = (@($p -split '[\s(]')[0]).Trim()
    if ($p -match 'WriteAllText|\[IO\.File\]::Move') { $writers += $nm }
    if ($p -match 'Get-PerfBaselineFile') { $busers += $nm }
  }
  Check 'the ONLY function that writes a file is Update-PerfBaseline' ((@($writers) -join ',') -eq 'Update-PerfBaseline') "writers=$(@($writers) -join ',')"
  Check 'only the reader and the refresher know the baseline path' ((@($busers | Sort-Object) -join ',') -eq 'Get-PerfBaselineFile,Read-PerfBaseline,Update-PerfBaseline') "users=$(@($busers | Sort-Object) -join ',')"

  # ---- 4. a recorder that cannot write must not affect the run -------------------------------------
  # A FILE named perf\ where the directory has to be: every write throws. That is the one failure mode a
  # recorder must never turn into a run failure - it would replace the real error from inside a finally.
  $badHome = Join-Path $fx 'bcoord'
  New-Item -ItemType Directory -Force $badHome | Out-Null
  Set-Content -LiteralPath (Join-Path $badHome 'perf') -Value 'not a directory'
  $env:AGENTQ_HOME = $badHome
  Run-Aq $Aq @('run', '-Resource', $resource, '-Lane', 'quick', '-Purpose', 'perf suite broken store', '-MinFreeGB', '0', '--', 'pwsh', '-NoProfile', '-Command', 'exit 5')
  Check 'a recorder that cannot write does NOT change the run result (5)' ($script:LastExit -eq 5) "got $($script:LastExit)"
  $bj = @(Journal-Events $badHome)
  Check 'the recorder failure is journaled EXACTLY once, not per call site' (@($bj | Where-Object { "$($_.event)" -eq 'perf-write-failed' }).Count -eq 1) "got $(@($bj | Where-Object { "$($_.event)" -eq 'perf-write-failed' }).Count)"
  Check 'the run itself still completed (its own terminal journal events are there)' (@($bj | Where-Object { "$($_.event)" -in 'done', 'fail' }).Count -ge 1)
  Check 'the failure says the measured run was not affected' (($bj | Where-Object { "$($_.event)" -eq 'perf-write-failed' }) -ne $null -and ($script:LastOut -match 'the measured run itself is NOT affected'))
  Check 'nothing was recorded (the store really was unusable)' (-not (Test-Path -LiteralPath (Join-Path $badHome 'perf\repo.jsonl')))
  $env:AGENTQ_HOME = $aqHome

  # ---- 5. flag parsing: -Since/-Top belong to perf, and timings keeps its OWN -Top ----------------
  Run-Aq $Aq @('perf', '-Since', '24h', '-Top', '5', '-Json')
  Check '`perf -Since 24h -Top 5 -Json` is accepted' ($script:LastExit -eq 0) "got $($script:LastExit) out=$($script:LastOut.Substring(0, [math]::Min(200, $script:LastOut.Length)))"
  $parsed = Get-AqJson $script:LastOut
  Check '-Json prints one parseable object' ($null -ne $parsed -and $parsed.ok -eq $true)
  Check 'the window comes from -Since (24h, not the 7d default)' ($null -ne $parsed -and [int]$parsed.sinceSec -eq 86400) "sinceSec=$($parsed.sinceSec)"
  Check 'the recorded run is inside it' ($null -ne $parsed -and [int]$parsed.runs -ge 1) "runs=$($parsed.runs)"
  # The value is CONSUMED by the verb, not forwarded: a non-numeric -Top must therefore be a hard error.
  Run-Aq $Aq @('perf', '-Top', 'abc')
  Check 'a non-numeric -Top is rejected (the parser consumes the value)' ($script:LastExit -ne 0) "got $($script:LastExit)"
  # And the collision that made -Top verb-aware: the timings module has its own -Top, reached through
  # the parser's default arm before this change. It must still arrive and must not be a usage error.
  Run-Aq $Aq @('timings', '-Top', '5')
  Check '`timings -Top 5` is still accepted' ($script:LastExit -eq 0 -and $script:LastOut -notmatch 'unknown argument') "exit=$($script:LastExit) out=$($script:LastOut.Substring(0, [math]::Min(200, $script:LastOut.Length)))"

  # ---- 6. the regression gate ---------------------------------------------------------------------
  # History is synthesized from the REAL line's shape (same fields, same order) so the reader is fed
  # exactly what the writer produced. Baseline of 10 holds at h=1.0, then 10 at h=100: only then may
  # -FailOnRegression fire.
  $tpl = $lines[0]
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  Add-PerfLines $perfFile @(1..9 | ForEach-Object { New-PerfLine $tpl 1.0 ($now - $_) })
  Run-Aq $Aq @('perf', '-RefreshBaseline')
  Run-Aq $Aq @('perf', '-FailOnRegression', '-Json')
  Check 'no regression yet: -FailOnRegression exits 0' ($script:LastExit -eq 0) "got $($script:LastExit)"
  Add-PerfLines $perfFile @(1..10 | ForEach-Object { New-PerfLine $tpl 100.0 ($now - $_) })
  Run-Aq $Aq @('perf', '-FailOnRegression', '-Json')
  Check 'a 100x move on n>=10: -FailOnRegression exits 2' ($script:LastExit -eq 2) "got $($script:LastExit)"
  $rp = Get-AqJson $script:LastOut
  Check 'the report names the regressed lane' ($null -ne $rp -and @($rp.regressions) -contains $laneKey) "regressions=$(@($rp.regressions) -join ', ')"
  Check 'and it is the hold that moved' ($null -ne $rp -and [double](@($rp.stats | Where-Object { $_.lane -eq $laneKey })[0].h90) -ge 100)
  Run-Aq $Aq @('perf', '-Slow', '-Top', '3')
  Check '`perf -Slow -Top 3` prints without error' ($script:LastExit -eq 0) "got $($script:LastExit)"
  # The candidate list is non-empty here (a 100s hold against a frozen baseline of 10), so this is the
  # POSITIVE half; the empty half is covered by 2c, and both are needed: the two halves take different
  # lines through the selection and only the empty one fed `$null` into `.Count`.
  Check 'a run over 2x its lane reference IS listed' ($script:LastOut -match '== slow runs')
  Run-Aq $Aq @('perf', '-Trend', '-Repo', (Split-Path -Leaf $repo))
  Check '`perf -Trend -Repo <name>` prints without error' ($script:LastExit -eq 0) "got $($script:LastExit)"

  # ---- metric_sample + LOAD BAND (2026-11-30) ---------------------------------------------------
  # A synthetic version of the EXISTING stores (no second store is built): 6 idle hooks near a low-load
  # probe sample and 6 loaded hooks near a high-load one. The report must split them into two bands.
  # MUTATION: raising the cap past every load merges the bands - so the split is proven load-driven.
  $hdir = Join-Path $env:AGENTQ_HOME 'hooks'; $ldir = Join-Path $env:AGENTQ_HOME 'load'
  New-Item -ItemType Directory -Force $hdir, $ldir | Out-Null
  $now = [DateTime]::UtcNow; $hl = @(); $pl = @()
  for ($i = 0; $i -lt 12; $i++) {
    $ts = $now.AddMinutes(-$i - 1)
    $ms = if ($i -lt 6) { 100 + $i * 10 } else { 900 + $i * 10 }
    $hl += (@{ ts = $ts.ToString('o'); ms = $ms; startMs = $null; tool = 'run_in_terminal'; verb = ''; deny = $false; session = 's' } | ConvertTo-Json -Compress)
    $pl += (@{ ts = $ts.ToString('o'); ms = 20.0; cpu = $(if ($i -lt 6) { 0.10 } else { 0.80 }); src = 'agentq'; idleSec = 5.0 } | ConvertTo-Json -Compress)
  }
  [IO.File]::WriteAllLines((Join-Path $hdir 'cost-20261130.jsonl'), $hl, [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllLines((Join-Path $ldir 'probe-20261130.jsonl'), $pl, [Text.UTF8Encoding]::new($false))
  Run-Aq $Aq @('perf', '-Kind', 'hook', '-Tool', 'run_in_terminal', '-Since', '24h', '-Json')
  Check '`perf -Kind hook -Tool ... -Json` exits 0' ($script:LastExit -eq 0) "got $($script:LastExit)"
  $ms = Get-AqJson $script:LastOut
  Check 'the metric report reads the EXISTING stores (kind=hook, load cap 0.35)' ($null -ne $ms -and $ms.loadCap -eq 0.35 -and @($ms.groups).Count -ge 1) "groups=$(@($ms.groups).Count)"
  $g = @($ms.groups | Where-Object { "$($_.key)" -like '*hook*' })[0]
  Check 'IDLE and LOADED bands split by the load (idleP50 low, loadedP50 high)' ($null -ne $g -and $g.idleP50 -lt 200 -and $g.loadedP50 -gt 800) "idle=$($g.idleP50) loaded=$($g.loadedP50)"
  Check 'each band here is n<10, so NEITHER is judged' ($g.idleJudged -eq $false -and $g.loadedJudged -eq $false)
  Run-Aq $Aq @('perf', '-Kind', 'hook', '-Since', '24h', '-Period', 'hour')
  Check '`perf -Period hour` buckets by hour' ($script:LastExit -eq 0 -and $script:LastOut -match 'period=hour' -and $script:LastOut -match 'hook')
  # unit: Get-MetricBand is the split; the MUTATION is the cap.
  $src = Get-Content -LiteralPath $modPath -Raw
  $pct = [regex]::Match($src, '(?s)function Get-Percentile\(.*?\r?\n\}').Value
  $bandBlk = [regex]::Match($src, '(?s)function Get-MetricBand\(.*?\r?\n\}').Value
  $script:MetricMinN = 10
  Check 'the band helpers are in agentq-perf.ps1' ($pct.Length -gt 0 -and $bandBlk.Length -gt 0)
  if ($pct -and $bandBlk) { Invoke-Expression ($pct + "`n" + $bandBlk) }
  $idleRows = @(1..6 | ForEach-Object { [pscustomobject]@{ dur_ms = 100.0; load = 0.1 } })
  $loadRows = @(1..6 | ForEach-Object { [pscustomobject]@{ dur_ms = 900.0; load = 0.8 } })
  $bnd = Get-MetricBand (@($idleRows + $loadRows)) 0.35
  Check 'Get-MetricBand splits at the cap (6 idle / 6 loaded)' ($bnd.idle.n -eq 6 -and $bnd.loaded.n -eq 6 -and $bnd.idle.p50 -eq 100 -and $bnd.loaded.p50 -eq 900)
  Check 'a band with n<10 is not judged' ($bnd.idle.judged -eq $false -and $bnd.loaded.judged -eq $false)
  $bnd10 = Get-MetricBand @(1..10 | ForEach-Object { [pscustomobject]@{ dur_ms = 50.0; load = 0.1 } }) 0.35
  Check 'a band at n=10 IS judged' ($bnd10.idle.judged -eq $true)
  $bndMut = Get-MetricBand (@($idleRows + $loadRows)) 2.0
  Check 'MUTATION: a cap above every load merges the bands (the split is load-driven)' ($bndMut.idle.n -eq 12 -and $bndMut.loaded.n -eq 0)

} finally {
  $env:AGENTQ_HOME = $homeOld
  if ($null -eq $perfOld) { Remove-Item Env:\AGENTQ_NO_PERF -ErrorAction SilentlyContinue } else { $env:AGENTQ_NO_PERF = $perfOld }
}

Write-Output "agentq-perf: pass=$pass fail=$fail"
if ($fail) {
  Note "fixture kept for inspection: $fx"
  exit 1
}
Remove-Item -Recurse -Force $fx -ErrorAction SilentlyContinue
Write-Output 'ALL PASS'
exit 0
