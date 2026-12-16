#requires -Version 5.1
<#
.SYNOPSIS
  Turn the recorded agentq land-gate timings into a table, ordered slowest-first (by the LAST run).

.DESCRIPTION
  Nobody can see which gate suite costs what. This module reads the sources that actually exist
  (verified on this machine, 2026-11-26 - the field names below were read, not assumed) and prints one
  row per suite: last wall time, median of the last N runs, run count, exit code of the last run and
  the total time.

  WHERE THE NUMBERS COME FROM

  1. THE BUILD LOGS - the ONLY source that carries PER-SUITE times.
       <slot>\.copilot-tmp\build-logs\<yyyyMMdd-HHmmss>-<cmd>.log
     run-build.ps1 writes the trailer (ps/hooks/run-build.ps1):
       === exit 0 after 572.6s
     The suite lines are written by run-all.ps1 Report-Suite:
       "{0,-15} exit={1} pass={2} fail={3} sec={4}"
         guard           exit=0 pass=20 fail=0 sec=10
         land default gate exit=0 pass=12 fail=0 sec=20
     (A name longer than 15 chars overflows the pad, so the separator is exactly ONE space - the name
     itself never contains ' exit=', which is what the parser keys on.)  The trailer's TOTAL line is
     'TOTAL sec=542 suites=27 failed=0 skipped=0'; it is recognised and ignored (it is not a suite).
     A gate log that ran through codai's own gate-run driver uses a second, recognised shape:
         gate-run:      0.17s  gate:distill-objective   pass
     'gate-run: slowest member: ..', 'gate-run: total wall ..' and 'gate-run: OK' are noise and are
     NOT rows - only '<sec>s <name> <verdict>' is.
     A log that ran through brivio's land-gate driver (scripts/land-gate.mjs) uses a THIRD shape:
         ── output <name> (<sec>s, exit <code>)      e.g.  ── output Site token coverage (0.0s, exit 0)
     The '──' prefix is a box-drawing glyph that a redirected console write may mangle to '??', so the
     matcher keys on the word 'output' and the '(<sec>s, exit <n>)' tail - never on the glyphs. Only
     that tail shape is a row: the captured program stdout that follows it is not.

     WHICH LOG DIRECTORIES ARE READ
     The CURRENT repo's own <root>\.copilot-tmp\build-logs AND every leased worktree slot of that repo
     (<parent of the repo>\.wt\<repo leaf>\<slot>\.copilot-tmp\{build-logs,<name>-gate}\*.log). A land
     or release writes its gate output into the SLOT it leased (ADR 0001), so a repo whose shared clone
     carries no gate log still has its newest timings in a slot: reading only the shared clone answered
     'nothing recorded' exactly when there WAS something to profile (measured 2026-12-05 on brivio -
     the 125-member gate log sat in E:\gh\.wt\brivio\land). -NoSlots restores the old shared-clone-only
    fast path; -LogDir overrides the whole set. A reused slot accumulates hundreds of gate logs
    (measured 2026-12-05: 1135 files / 786 MB across brivio's 8 slots, minutes to read in full), so a
    slot directory is read NEWEST-FIRST up to -MaxLogsPerDir files (default 15); an explicit -LogDir is
    never capped. A log reachable through two scan paths (or the SAME run recorded in both build-logs
    and a <name>-gate dir) is counted once.

  2. <root>\.copilot-tmp\last-green.json - written by run-all.ps1 on a fully green run:
       {"hash":"..","at":"2026-11-26T18:34:22","suites":74,"sec":1924,"psver":"7.6.10","machine":"DRAGOS"}
     AGGREGATE ONLY: a suite COUNT and a total, no per-suite time. It is printed as context and can
     never produce a row.

  3. ~/.codai/coord/journal.jsonl - JSON lines. Gate work is event "gate-script" with
     durSec/exit/cmd/purpose/resource/ts; a failure adds event "land-gate-failed" with `members` -
     the NAMES of the failing gate members, e.g. ["gate:ci-crosscheck"] - and NO durations.
     So the journal knows WHO failed and how long the WHOLE gate took, never what one suite cost.

  SEMANTICS
    LastSec    the seconds of that suite's most recent run (the ordering key, descending)
    MedianSec  the median of the LAST N runs' seconds (N = -Last, default 5): the window is taken by
               run order, sorted ascending, then the middle value (the mean of the two middle values
               when the window has an even size). It is computed FROM THE VALUES - never from the
               run count.
    Runs       how many runs of that suite were recorded
    BadRuns    how many of them did not exit 0
    LastExit   the exit code of the most recent run
    TotalSec   the SUM of every recorded run's seconds (all runs, not just the window)
    LastAt     the start timestamp of the most recent run, ISO sortable; '' when the file name carries
               no timestamp and the file has none
    Shape      'suite' (run-all.ps1), 'gate-run' (codai's driver) or 'output' (brivio's land-gate
               driver: '── output <name> (<sec>s, exit <n>)') - which line shape matched
    Source     the log file leaf name of the most recent run

  BASELINE (2026-12-16)  the same rows can be frozen and compared, so a suite that quietly doubles is
  MEASURED instead of felt (the defect this closes: the tool computed a live median and stored nothing):
    -RefreshBaseline   write the current per-suite MEDIAN as the baseline, in a JSON file (default
                       <user store>\timings\baseline.json; the user store is ~/.codai/coord, or
                       $env:AGENTQ_HOME). Suites already frozen that THIS run did not observe are
                       KEPT, so two repos can share one baseline file. -BaselinePath overrides it.
    -FailOnRegression  exit 4 when a suite's current median is worse than the baseline by BOTH
                       > -RegressionMult x the baseline (default 2.0) AND > -RegressionAbsSec seconds
                       (default 5 - a few seconds is noise; a real multiple is a regression). A suite
                       that did NOT run is never a regression, and neither is one the baseline has
                       never seen.
    With NO baseline on disk the report prints exactly `baseline: none yet (run -RefreshBaseline)` and
    exits 0 - a missing baseline is NEVER a failed gate. Without either flag nothing changes.

  ORDER  LastSec descending, then Suite ascending (ordinal). A tie is broken by NAME, never by
  whatever order the filesystem returned.

  DEGRADING  With nothing to read it prints `agentq-timings: no timings recorded (...)` and exits 3.
  It never throws and never prints an empty table as if it were healthy - an empty table is exactly
  the failure this tool exists to make visible.

    A RESULT LINE WITH NO `sec=` (an older run-all.ps1 printed 'agentq v1  exit=0 pass=30 fail=0'; 5 of
    them exist in the 2026-10-06 land log) is REPORTED on stderr and SKIPPED, never counted as a run: a
    run with no duration would enter the median as a zero and make a slow suite look fast. Same for the
    naming of a suite the line does not carry. Reporting it is what keeps the skip visible.

  Examples:
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -LogDir 'E:\gh\.wt\agentq\task-2\.copilot-tmp\build-logs'
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -AllSlots -WorktreeRoot 'E:\gh\.wt\agentq' -Top 10
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -Json -Last 3
        pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -RefreshBaseline          # freeze today's medians
        pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -FailOnRegression        # exit 4 on a real slowdown

    Exit: 0 a table (or JSON) was produced, 4 a suite regressed (-FailOnRegression), 3 nothing was
    recorded, 2 bad arguments.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    # Build-log directories to read. Default: <root>\.copilot-tmp\build-logs. A single comma-joined
    # value is tolerated ONLY when the raw value is not itself an existing path (pwsh -File binds a
    # comma list as ONE string - see the repo's own note about that trap).
    [string[]]$LogDir,
    # Repository root used for the default log directory and for last-green.json.
    [string]$Root,
    # Size of the median window (the LAST N runs). 1 = the last run only.
    [int]$Last = 5,
    # Print only the first N rows (0 = all).
    [int]$Top = 0,
    # Emit a clean JSON array of row objects instead of the table.
    [switch]$Json,
    # Kept for compatibility. Slot scanning is now the DEFAULT: the shared clone AND every leased slot
    # of the repo are read, because a land/release writes its gate log into its slot. This flag is
    # accepted (a no-op) so an existing `-AllSlots` invocation keeps working.
    [switch]$AllSlots,
    # Parent of the worktree slots (default E:\gh\.wt\<repo leaf> when it exists).
    [string]$WorktreeRoot,
    # Read ONLY the shared clone's build-logs - do not scan the leased slots. The opt-out from the
    # (now default) slot scan; use it for a fast, bounded read on a repo with very many gate logs.
    [switch]$NoSlots,
    # Per-slot-directory cap on the newest log files read (0 = read every log in every slot - minutes on
    # brivio, whose 8 slots hold 1135 logs / 786 MB). An explicit -LogDir is never capped.
    [int]$MaxLogsPerDir = 15,
    # Count only runs whose suite exited 0. A failed or aborted run attributes the whole remaining wall
    # clock to whichever member was in flight when it died (measured: gate:knip 1045.98s, gate:docs
    # 336.58s in runs that aborted), so a suite that takes 11s green reads as a 68s MEDIAN once a
    # handful of such runs fall inside the window. Green-only is the window that answers "what does
    # this suite cost", which is the question the report exists for.
    [switch]$GreenOnly,
    # Skip the last-green.json context line.
    [switch]$NoLastGreen,
    # 2026-12-16: freeze the per-suite medians as a baseline (-RefreshBaseline) and fail the run
    # (-FailOnRegression) when a suite is worse than that baseline by a real multiple. With neither flag
    # the report is byte-identical to before: the baseline is a separate tool, never an extra row.
    [switch]$RefreshBaseline,
    [switch]$FailOnRegression,
    # Where the frozen baseline lives. Default: <user store>\timings\baseline.json (the user store is
    # ~/.codai/coord, or $env:AGENTQ_HOME) - beside the perf/profile baselines and OUTSIDE any repo, so
    # it survives a worktree slot reset and is never committed.
    [string]$BaselinePath,
    # Tolerance. A suite regresses only when its median is worse by BOTH > -RegressionMult x the baseline
    # AND > -RegressionAbsSec seconds: a few seconds is noise, a real multiple is a regression.
    [double]$RegressionMult = 2.0,
    [double]$RegressionAbsSec = 5.0,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'
# A native command's stderr is not an error here; keep it from becoming one under Stop defaults.
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }

$script:Inv = [Globalization.CultureInfo]::InvariantCulture
# Every number printed by this module is formatted with the INVARIANT culture: a report read by an
# agent must not say '68,45' on a ro-RO machine.
# NB [string]::Format(provider, '0.0', $v) is WRONG here: '0.0' is a composite format with NO {0}
# placeholder, so it returns the literal '0.0' for every value. The standard numeric format '0.0' is
# for Double.ToString(format, provider) - that is the one that substitutes.
function Format-AgentqTimingNum([double]$v, [string]$fmt = '0.0') {
    try { $v.ToString($fmt, $script:Inv) } catch { "$v" }
}

# One log, read with a SHARED handle: a suite the previous run left behind may still hold the file open
# (same reason run-all.ps1's Read-LogLines does it).
function Read-AgentqLogText([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $sr = New-Object IO.StreamReader($fs)
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $fs.Dispose() }
}

# --- the two recognised line shapes -----------------------------------------------------------------
# run-all.ps1: "{0,-15} exit={1} pass={2} fail={3} sec={4}"  ->  name exit exit=N pass=N fail=N sec=N
# 2026-12-16: run-all appends a pool NOTE after `sec=` under -Parallel (`(pooled: wall-clock under
# contention; ...)`) and, since the same date, a `t0=HH:mm:ss t1=HH:mm:ss` window. The old anchor
# (`...\s*$`) matched NEITHER, so every suite line of a `-Parallel` run was silently dropped from the
# profiler - the exact runs an agent wants a profile of. Both suffixes are now optional and the window is
# captured, so a parallel run yields rows AND the overlap that explains them.
$script:SuiteRx = [regex]::new('^\s*(?<name>.+?)\s+exit=(?<exit>-?\d+)\s+pass=(?<pass>\d+)\s+fail=(?<fail>\d+)\s+sec=(?<sec>\d+(?:[.,]\d+)?)(?:\s+t0=(?<t0>\d{2}:\d{2}:\d{2})\s+t1=(?<t1>\d{2}:\d{2}:\d{2}))?\s*(?:\((?<note>[^)]*)\))?\s*$')
# codai's gate-run driver: 'gate-run:      0.17s  gate:distill-objective   pass'
$script:GateRunRx = [regex]::new('^gate-run:\s+(?<sec>\d+(?:[.,]\d+)?)s\s+(?<name>\S+)\s+(?<verdict>\S+)\s*$')
# brivio's land-gate driver (scripts/land-gate.mjs): '── output <name> (<sec>s, exit <code>)'.
# The '──' box-drawing prefix may be mangled to '??' by a redirected console write, so this is NOT
# anchored at the start; it keys on 'output' + the '(<sec>s, exit <n>)' tail (the name may itself carry
# parentheses, e.g. 'Security activity labels (RO + EN)', so the name group is non-greedy and the tail
# is what pins the split). A captured program stdout line of the same shape would be a false row, which
# is accepted: the tail is specific enough that this has not been observed.
$script:OutputRx = [regex]::new('output\s+(?<name>.+?)\s+\((?<sec>\d+(?:[.,]\d+)?)s,\s*exit\s+(?<exit>-?\d+)\)\s*$')
# run-build.ps1's trailer: '=== exit 0 after 572.6s'
$script:TrailerRx = [regex]::new('^===\s+exit\s+(?<exit>-?\d+)\s+after\s+(?<sec>\d+(?:[.,]\d+)?)s\s*$')

function ConvertTo-AgentqSec([string]$s) {
    if (-not $s) { return 0.0 }
    try { [double]::Parse(($s -replace ',', '.'), $script:Inv) } catch { 0.0 }
}

# The start timestamp of a run, from the log FILE NAME ('20261126-011540-...') - never from the
# filesystem clock, which a later touch rewrites.
function Get-AgentqLogStamp([string]$FileName, [datetime]$Fallback) {
    $m = [regex]::Match($FileName, '^(?<d>\d{8})-(?<t>\d{6})-')
    if ($m.Success) {
        $dt = [datetime]::MinValue
        if ([datetime]::TryParseExact("$($m.Groups['d'].Value)-$($m.Groups['t'].Value)", 'yyyyMMdd-HHmmss', $script:Inv, [Globalization.DateTimeStyles]::None, [ref]$dt)) { return $dt }
    }
    $Fallback
}

# The run-level exit code / wall time of ONE log, from its trailer. Used only to make the degraded
# message honest ('the newest log says === exit 64 after 14s and carries no suite line').
function Get-AgentqLogRunInfo([string[]]$Lines) {
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        $m = $script:TrailerRx.Match("$($Lines[$i])")
        if ($m.Success) {
            return [pscustomobject]@{ Exit = [int]$m.Groups['exit'].Value; Sec = (ConvertTo-AgentqSec $m.Groups['sec'].Value); Raw = "$($Lines[$i])".Trim() }
        }
    }
    $null
}

# --- parsing ----------------------------------------------------------------------------------------
# Returns every (suite, sec, exit, at, shape) observation in ONE log. Malformed lines are COUNTED and
# skipped, never thrown on: a log the runner mid-wrote must not take the whole report down with it.
function Read-AgentqLogObservations([string]$Path) {
    $obs = @(); $bad = 0; $name = Split-Path -Leaf $Path; $lines = @()
    try { $lines = @(($raw = Read-AgentqLogText $Path) -split "`r?`n") } catch { return [pscustomobject]@{ Observations = @(); Bad = 0; Run = $null; Error = "$($_.Exception.Message)" } }
    $at = Get-AgentqLogStamp $name ([datetime](Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue).LastWriteTime)
    foreach ($line in $lines) {
        if (-not $line) { continue }
        $t = "$line".Trim()
        if (-not $t) { continue }
        $m = $script:SuiteRx.Match($t)
        if ($m.Success) {
            $obs += [pscustomobject]@{
                Suite = $m.Groups['name'].Value.Trim(); Sec = (ConvertTo-AgentqSec $m.Groups['sec'].Value)
                Exit = [int]$m.Groups['exit'].Value; At = $at; Shape = 'suite'; Source = $name
            }
            continue
        }
        $g = $script:GateRunRx.Match($t)
        if ($g.Success) {
            $obs += [pscustomobject]@{
                Suite = $g.Groups['name'].Value; Sec = (ConvertTo-AgentqSec $g.Groups['sec'].Value)
                Exit = $(if ("$($g.Groups['verdict'].Value)" -eq 'pass') { 0 } else { 1 }); At = $at; Shape = 'gate-run'; Source = $name
            }
            continue
        }
        $o = $script:OutputRx.Match($t)
        if ($o.Success) {
            $obs += [pscustomobject]@{
                Suite = $o.Groups['name'].Value.Trim(); Sec = (ConvertTo-AgentqSec $o.Groups['sec'].Value)
                Exit = [int]$o.Groups['exit'].Value; At = $at; Shape = 'output'; Source = $name
            }
            continue
        }
        # A line that LOOKS like a suite result but could not be parsed (a truncated write, a name with
        # a stray character) is worth reporting. `[agentq-cloud] <id> exit=0 total 551,2s ...` carries
        # an exit= too but is a log line, not a result: the `pass=` is what tells them apart.
        if ($t -match '\bexit=-?\d+' -and $t -match '\bpass=\d+') { $bad++ }
    }
    [pscustomobject]@{ Observations = @($obs); Bad = $bad; Run = (Get-AgentqLogRunInfo $lines); Error = '' }
}

# The median of a set of values, computed FROM THE VALUES. Integer-sized windows average the two middle
# values. Empty input is 0.0 (there is nothing to be the median of).
function Get-AgentqMedian([double[]]$Values) {
    $a = @($Values | Sort-Object)
    $n = $a.Count
    if ($n -eq 0) { return 0.0 }
    $h = [int][math]::Floor($n / 2)
    if ($n % 2 -eq 1) { return [double]$a[$h] }
    ([double]$a[$h - 1] + [double]$a[$h]) / 2.0
}

# A fingerprint of ONE run's observations. A land writes its gate output BOTH into
# <slot>\.copilot-tmp\build-logs\*.log (run-build.ps1's capture) and into <slot>\.copilot-tmp\<name>-gate\*.log
# (the driver's own log), so folding both would count every member twice. Two files with the SAME
# fingerprint are the SAME run and only one is kept. Names are compared with non-ASCII stripped: the
# box-drawing characters in a member's name are mangled differently across the two writes ('·' vs a
# replacement char), and a run is still one run when a glyph differs. A genuine second run has different
# per-member seconds, so its fingerprint differs (for a many-member gate the collision is a non-issue).
function Get-AgentqObservationSignature($Observations) {
    $parts = @($Observations | ForEach-Object {
        $nm = ("$($_.Suite)" -replace '[^\x20-\x7E]', '').Trim()
        "$nm|$([math]::Round([double]$_.Sec, 2))|$($_.Exit)"
    } | Sort-Object)
    ($parts -join "`n")
}

# --- the table --------------------------------------------------------------------------------------
function Get-AgentqSuiteTimings {
    [CmdletBinding()]
    param(
        [string[]]$LogDir,
        # Auto-discovered slot directories. A land/release reuses its slot, so a slot accumulates
        # hundreds of gate logs (measured 2026-12-05 on brivio: 1135 files, 786 MB across the 8 slots).
        # Reading all of them takes minutes, so the newest -SlotCap files of each slot directory are read
        # and the rest skipped. An explicit -LogDir is always read in full (the caller asked for it).
        [string[]]$SlotDir,
        [int]$SlotCap = 15,
        [int]$Last = 5,
        [bool]$GreenOnly = $false
    )
    $result = [pscustomobject]@{ Rows = @(); Logs = @(); BadLines = @(); NewestRun = $null; Errors = @() }
    $dirs = @(@($LogDir | Where-Object { $_ }) | ForEach-Object { [pscustomobject]@{ Path = $_; Cap = 0 } })
    $dirs += @(@($SlotDir | Where-Object { $_ }) | ForEach-Object { [pscustomobject]@{ Path = $_; Cap = $(if ($SlotCap -gt 0) { $SlotCap } else { 0 }) } })
    $files = @()
    $seenDir = @{}
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d.Path)) { $result.Errors += "no such directory: $($d.Path)"; continue }
        $dk = $null; try { $dk = (Resolve-Path -LiteralPath $d.Path -ErrorAction Stop).Path } catch { $dk = "$($d.Path)" }
        if ($seenDir.ContainsKey($dk)) { continue }
        $seenDir[$dk] = $true
        $df = @(Get-ChildItem -LiteralPath $d.Path -File -Filter '*.log' -ErrorAction SilentlyContinue)
        # newest-first, then keep at most Cap (0 = no cap): a reused slot accumulates hundreds of runs and
        # the newest ones are what answer "what does this suite cost now".
        if ($d.Cap -gt 0 -and $df.Count -gt $d.Cap) { $df = @($df | Sort-Object LastWriteTime, Name -Descending | Select-Object -First $d.Cap) }
        $files += $df
    }
    # The same physical log reachable through two scan paths (a slot glob plus -LogDir, or a linked slot)
    # is ONE file: key on the resolved full path.
    $seenFile = @{}
    $files = @($files | Where-Object {
        $fk = $null; try { $fk = (Resolve-Path -LiteralPath $_.FullName -ErrorAction Stop).Path } catch { $fk = $_.FullName }
        if ($seenFile.ContainsKey($fk)) { return $false }
        $seenFile[$fk] = $true; return $true
    })
    $result.Logs = @($files)
    if (-not $files.Count) { return $result }

    $all = @()
    $seenRun = @{}
    foreach ($f in ($files | Sort-Object LastWriteTime, Name)) {
        $r = Read-AgentqLogObservations $f.FullName
        if ($r.Error) { $result.Errors += "$($f.Name): $($r.Error)"; continue }
        if ($r.Bad -gt 0) { $result.BadLines += "$($f.Name): $($r.Bad)" }
        if (-not @($r.Observations).Count) {
            if ($r.Run) { $result.NewestRun = [pscustomobject]@{ Source = $f.Name; Exit = $r.Run.Exit; Sec = $r.Run.Sec; Raw = $r.Run.Raw; At = $f.LastWriteTime } }
            continue
        }
        # The SAME run recorded in two files (a land writes its gate into build-logs AND <name>-gate) is
        # one run: keep the first by timestamp and skip its twin.
        $sig = Get-AgentqObservationSignature $r.Observations
        if ($seenRun.ContainsKey($sig)) { continue }
        $seenRun[$sig] = $true
        $all += $r.Observations
        if ($r.Run) { $result.NewestRun = [pscustomobject]@{ Source = $f.Name; Exit = $r.Run.Exit; Sec = $r.Run.Sec; Raw = $r.Run.Raw; At = $f.LastWriteTime } }
    }
    if (-not $all.Count) { return $result }
    if ($GreenOnly) { $all = @($all | Where-Object { $_.Exit -eq 0 }); if (-not $all.Count) { return $result } }

    $window = $(if ($Last -lt 1) { 1 } else { $Last })
    $byName = @{}
    foreach ($o in $all) {
        if (-not $byName.ContainsKey($o.Suite)) { $byName[$o.Suite] = New-Object System.Collections.ArrayList }
        [void]$byName[$o.Suite].Add($o)
    }

    $rows = @()
    foreach ($k in ($byName.Keys | Sort-Object)) {
        $runs = @($byName[$k] | Sort-Object At, Source)
        # NOT `$last`: PowerShell variable names are CASE-INSENSITIVE, so `$last` would BE the typed
        # parameter `[int]$Last` (the median window) and the assignment would throw
        # 'Cannot convert the "..." value of type "PSCustomObject" to type "System.Int32"'.
        $newest = $runs[$runs.Count - 1]
        $secs = @($runs | ForEach-Object { [double]$_.Sec })
        $tail = @($secs)
        if ($tail.Count -gt $window) { $tail = @($secs[($tail.Count - $window)..($tail.Count - 1)]) }
        $med = Get-AgentqMedian -Values $tail
        $rows += [pscustomobject]@{
            Suite     = $k
            LastSec   = [double]$newest.Sec
            MedianSec = [double]$med
            Runs      = $runs.Count
            BadRuns   = @($runs | Where-Object { $_.Exit -ne 0 }).Count
            LastExit  = [int]$newest.Exit
            TotalSec  = [double](($secs | Measure-Object -Sum).Sum)
            LastAt    = $newest.At.ToString('s')
            Shape     = $newest.Shape
            Source    = $newest.Source
        }
    }
    # ORDER: slowest LAST time first; a tie is broken by NAME. (mutation anchor: LastSec Descending)
    $rows = @($rows | Sort-Object -Property @{ Expression = { $_.LastSec }; Descending = $true }, @{ Expression = { $_.Suite } })
    $result.Rows = @($rows)
    $result
}

# last-green.json is AGGREGATE ONLY - context, never a row.
function Read-AgentqLastGreen([string]$Root) {
    if (-not $Root) { return $null }
    $p = Join-Path $Root '.copilot-tmp\last-green.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { $o = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json; if ($o) { $o | Add-Member -NotePropertyName file -NotePropertyValue $p -Force }; $o } catch { $null }
}

function Format-AgentqTimingsTable($Rows) {
    $rows = @($Rows)
    $w = 15
    foreach ($r in $rows) { if ("$($r.Suite)".Length -gt $w) { $w = "$($r.Suite)".Length } }
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add(('{0}  {1}  {2}  {3}  {4}  {5}  {6}' -f 'Suite'.PadRight($w), 'Last'.PadLeft(8), 'Median'.PadLeft(8), 'Runs'.PadLeft(4), 'Bad'.PadLeft(4), 'Exit'.PadLeft(4), 'Total'.PadLeft(8)))
    [void]$out.Add(('{0}  {1}  {2}  {3}  {4}  {5}  {6}' -f ('-' * $w), ('-' * 8), ('-' * 8), ('-' * 4), ('-' * 4), ('-' * 4), ('-' * 8)))
    foreach ($r in $rows) {
        [void]$out.Add(('{0}  {1}  {2}  {3}  {4}  {5}  {6}  {7}' -f
            "$($r.Suite)".PadRight($w),
            (Format-AgentqTimingNum $r.LastSec).PadLeft(8),
            (Format-AgentqTimingNum $r.MedianSec).PadLeft(8),
            "$($r.Runs)".PadLeft(4),
            "$($r.BadRuns)".PadLeft(4),
            "$($r.LastExit)".PadLeft(4),
            (Format-AgentqTimingNum $r.TotalSec).PadLeft(8),
            $r.LastAt))
    }
    @($out)
}

# Split one comma-joined argument ONLY when the raw value is not itself an existing path: `pwsh -File`
# binds `-LogDir a,b` as ONE string, and silently reading nothing is the failure mode to avoid.
function Resolve-AgentqLogDir([string[]]$Dirs) {
    $res = @()
    foreach ($d in @($Dirs | Where-Object { $_ })) {
        if (Test-Path -LiteralPath $d) { $res += $d; continue }
        foreach ($part in ("$d" -split ',' | Where-Object { $_.Trim() })) { $res += $part.Trim() }
    }
    @($res | Select-Object -Unique)
}

# The log directories that belong to ONE working copy: its .copilot-tmp\build-logs (run-build.ps1's
# per-suite lines) and any .copilot-tmp\<name>-gate dir beside it (a land-gate driver's per-member lines,
# e.g. brivio's brivio-cloud-gate).
function Get-AgentqBaseLogDirs([string]$Base) {
    $dirs = @()
    if (-not $Base -or -not (Test-Path -LiteralPath $Base)) { return $dirs }
    $tmp = Join-Path $Base '.copilot-tmp'
    $bl = Join-Path $tmp 'build-logs'
    if (Test-Path -LiteralPath $bl) { $dirs += $bl }
    if (Test-Path -LiteralPath $tmp) {
        foreach ($gd in (Get-ChildItem -LiteralPath $tmp -Directory -Filter '*-gate' -Force -ErrorAction SilentlyContinue)) { $dirs += $gd.FullName }
    }
    @($dirs)
}

# The leased worktree slots of a repo. They live NEXT TO the repo: <parent of the repo>\.wt\<repo leaf>
# (E:\gh\brivio -> E:\gh\.wt\brivio). No '..' - that pointed at E:\.wt\<repo>, which does not exist.
function Get-AgentqSlotRoots([string]$RepoRoot, [string]$WorktreeRoot) {
    $dirs = @()
    if (-not $RepoRoot) { return $dirs }
    $wt = $WorktreeRoot
    if (-not $wt) { $wt = Join-Path (Split-Path -Parent $RepoRoot) ('.wt\' + (Split-Path -Leaf $RepoRoot)) }
    if ($wt -and (Test-Path -LiteralPath $wt)) {
        foreach ($slot in (Get-ChildItem -LiteralPath $wt -Directory -Force -ErrorAction SilentlyContinue)) { $dirs += $slot.FullName }
    }
    @($dirs)
}

# --- baseline (2026-12-16): freeze the per-suite medians, then compare against them -------------------
# The user store mirrors agentq.ps1's: $env:AGENTQ_HOME, else <home>\.codai\coord. Kept IDENTICAL to the
# one agentq.ps1 derives, so the baseline lands beside the perf/profile baselines and OUTSIDE any repo.
function Get-AgentqStoreRoot {
    if ($env:AGENTQ_HOME) { return $env:AGENTQ_HOME }
    # NB the local is NOT `$home`: variable names are case-insensitive, so `$home = $HOME` would try to
    # overwrite the read-only automatic `$HOME` and throw (found live 2026-12-16, first run of this code).
    $base = "$HOME"
    if (-not $base) { $base = "$env:USERPROFILE" }
    if (-not $base) { $base = [Environment]::GetFolderPath('UserProfile') }
    Join-Path (Join-Path $base '.codai') 'coord'
}
# ONE file for every suite ever frozen; -RefreshBaseline MERGES, so two repos can share it (a suite this
# run did not observe is kept, never dropped). -BaselinePath overrides the location entirely.
function Get-AgentqTimingsBaselinePath([string]$Override) {
    if ($Override) { return $Override }
    Join-Path (Get-AgentqStoreRoot) 'timings\baseline.json'
}
function Read-AgentqTimingsBaseline([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}
# name -> [pscustomobject]@{ sec; at; runs; src }, from a parsed baseline.json (or @{} when empty). Read
# via PSObject.Properties - the suite names are arbitrary, so a fixed property list cannot be used.
function ConvertTo-AgentqBaselineMap($BaselineObject) {
    $map = @{}
    if (-not $BaselineObject) { return $map }
    $suites = $BaselineObject.suites
    if (-not $suites) { return $map }
    foreach ($p in @($suites.PSObject.Properties)) {
        $v = $p.Value
        if ($null -eq $v) { continue }
        $sec = 0.0
        try { $sec = [double]$v.sec } catch { $sec = 0.0 }
        $map["$($p.Name)"] = [pscustomobject]@{ sec = $sec; at = "$($v.at)"; runs = [int]$v.runs; src = "$($v.src)" }
    }
    $map
}
# The baseline is written from the MEDIAN of each suite's window (the stable number, not one flaky last
# run). MERGE semantics: an observed suite is overwritten, an unobserved one is KEPT from the old file.
function Write-AgentqTimingsBaseline {
    param([string]$Path, $Rows, [string]$Src, [double]$Mult, [double]$Abs)
    $observed = @($Rows)
    $map = [ordered]@{}
    foreach ($r in $observed) { $map["$($r.Suite)"] = [ordered]@{ sec = [double]$r.MedianSec; at = "$($r.LastAt)"; runs = [int]$r.Runs; src = $Src } }
    $prev = ConvertTo-AgentqBaselineMap (Read-AgentqTimingsBaseline $Path)
    $kept = 0
    foreach ($k in @($prev.Keys)) {
        if (-not $map.Contains($k)) { $map[$k] = [ordered]@{ sec = $prev[$k].sec; at = $prev[$k].at; runs = $prev[$k].runs; src = $prev[$k].src }; $kept++ }
    }
    $obj = [ordered]@{ v = 1; at = ([DateTime]::UtcNow.ToString('o')); mult = $Mult; absSec = $Abs; src = $Src; suites = $map }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $tmp = "$Path.$PID.tmp"
    [IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp, $Path, $true)
    [pscustomobject]@{ Written = $observed.Count; Kept = $kept; Path = $Path }
}
# A regression is a suite BOTH in the baseline and in THIS run whose median is worse by > -Mult x the
# baseline AND by more than -Abs seconds. A suite that did NOT run is never a regression; neither is one
# the baseline has never seen - so a suite that simply did not execute cannot be reported as one.
function Compare-AgentqTimingsBaseline {
    param($Baseline, $Rows, [double]$Mult, [double]$Abs)
    $map = ConvertTo-AgentqBaselineMap $Baseline
    $regs = New-Object System.Collections.ArrayList
    $compared = 0
    foreach ($r in @($Rows)) {
        $name = "$($r.Suite)"
        if (-not $map.ContainsKey($name)) { continue }
        $b = [double]$map[$name].sec
        if ($b -le 0) { continue }
        $m = [double]$r.MedianSec
        $compared++
        if ($m -gt ($b * $Mult) -and ($m - $b) -gt $Abs) {
            [void]$regs.Add([pscustomobject]@{ Suite = $name; Median = $m; Base = $b; Ratio = ($m / $b); Delta = ($m - $b) })
        }
    }
    [pscustomobject]@{ Regressions = @($regs); Compared = $compared }
}

function Invoke-AgentqTimingsMain {
    param($LogDir, $Root, [int]$Last, [int]$Top, [bool]$Json, [bool]$AllSlots, $WorktreeRoot, [bool]$NoSlots, [int]$MaxLogsPerDir, [bool]$NoLastGreen, [bool]$GreenOnly,
          [bool]$RefreshBaseline, [bool]$FailOnRegression, [string]$BaselinePath, [double]$RegressionMult, [double]$RegressionAbsSec)

    # Default root = the repo the CALLER is working in, not the directory this installed script happens
    # to live in. The old derivation (<bin>\..\.. = $HOME) made a bare `agentq timings` read
    # $HOME\.copilot-tmp\build-logs - a directory that does not exist - so it answered "nothing recorded
    # (scanned 0 log file(s))" while the repo's own gate logs sat in <repo>\.copilot-tmp\build-logs.
    # A caller outside any repo keeps the old behaviour, which is the correct fallback there.
    $repoRoot = $Root
    if (-not $repoRoot) {
        $gitTop = $null
        try { $gitTop = (& git -C $PWD.Path rev-parse --show-toplevel 2>$null) } catch { $gitTop = $null }
        if ($gitTop) { $gitTop = ("$gitTop").Trim() }
        if (-not $gitTop -or -not (Test-Path -LiteralPath "$gitTop")) {
            $gitTop = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        }
        $repoRoot = "$gitTop"
    }
    $ownDirs = @(); $slotDirs = @()
    if ($LogDir) { $ownDirs = Resolve-AgentqLogDir $LogDir }
    else {
        # The repo the caller is working in, PLUS every leased slot of it. A land/release writes its gate
        # output into the SLOT it leased (ADR 0001: <parent>\.wt\<repo leaf>\<slot>), so a repo whose
        # shared clone carries no gate log still has its newest timings in a slot - reading only the
        # shared clone answered "nothing recorded" exactly when there WAS something to profile
        # (measured 2026-12-05 on brivio: the 125-member gate log sat in E:\gh\.wt\brivio\land).
        $ownDirs = @(Get-AgentqBaseLogDirs -Base $repoRoot)
        if (-not $NoSlots) {
            foreach ($sr in (Get-AgentqSlotRoots -RepoRoot $repoRoot -WorktreeRoot $WorktreeRoot)) { $slotDirs += (Get-AgentqBaseLogDirs -Base $sr) }
        }
        $ownDirs = @($ownDirs | Select-Object -Unique)
        $slotDirs = @($slotDirs | Select-Object -Unique)
    }
    $dirs = @($ownDirs + $slotDirs)

    $out = New-Object System.Collections.ArrayList
    $t = Get-AgentqSuiteTimings -LogDir $ownDirs -SlotDir $slotDirs -SlotCap $MaxLogsPerDir -Last $Last -GreenOnly $GreenOnly
    $allRows = @($t.Rows)
    $rows = @($t.Rows)
    foreach ($b in @($t.BadLines)) { [Console]::Error.WriteLine("agentq-timings: skipped unparsable result line(s) - $b") }
    foreach ($e in @($t.Errors)) { [Console]::Error.WriteLine("agentq-timings: $e") }

    if ($Top -gt 0 -and $rows.Count -gt $Top) { $rows = @($rows[0..($Top - 1)]) }

    # --- baseline (2026-12-16): freeze and compare, so a suite that quietly doubles is measured ------
    # These lines go to stdout in table mode and to STDERR in -Json mode, so a JSON consumer still reads
    # a clean array off stdout. A MISSING baseline is never a failure: it prints `baseline: none yet
    # (run -RefreshBaseline)` and the run exits 0.
    $baselineFile = Get-AgentqTimingsBaselinePath $BaselinePath
    $emit = { param($line) if ($Json) { [Console]::Error.WriteLine($line) } else { [void]$out.Add($line) } }

    if ($RefreshBaseline) {
        if (-not $allRows.Count) {
            & $emit 'agentq-timings: -RefreshBaseline: nothing recorded to freeze (run a gate first)'
            return [pscustomobject]@{ Code = 3; Output = @($out) }
        }
        $w = Write-AgentqTimingsBaseline -Path $baselineFile -Rows $allRows -Src $repoRoot -Mult $RegressionMult -Abs $RegressionAbsSec
        & $emit ("baseline refreshed -> $baselineFile  ($($w.Written) suite(s) written, $($w.Kept) kept from earlier runs)")
    }

    # NOTHING RECORDED is a distinct, named outcome - never an empty table that reads as healthy.
    if (-not $allRows.Count) {
        # ... EXCEPT when the only thing asked for is the regression gate and NO baseline exists yet:
        # then the right answer is `none yet` + exit 0, never a red gate over a file never frozen.
        if ($FailOnRegression -and -not (Test-Path -LiteralPath $baselineFile)) {
            & $emit 'baseline: none yet (run -RefreshBaseline)'
            return [pscustomobject]@{ Code = 0; Output = @($out) }
        }
        $wit = @($dirs) -join '; '
        $run = $t.NewestRun
        $why = $(if ($run) { "; the newest log says '$($run.Raw)' and carries no suite result line" } else { '' })
        if ($GreenOnly) { $why += ' (note: -GreenOnly was set, so every run that failed was excluded)' }
        $msg = "agentq-timings: no timings recorded (scanned $(@($t.Logs).Count) log file(s) under: $wit$why). Run a gate (run-all.ps1 / ps/devcloud/gate.ps1) or pass -LogDir."
        if ($Json) {
            [Console]::Error.WriteLine($msg)
            [void]$out.Add('[]')
        } else { [void]$out.Add($msg) }
        # Everything the caller should see travels in Output; the exit code travels alone in Code. A
        # function that also WRITES its lines would return them glued to the code and `exit` would fail.
        return [pscustomobject]@{ Code = 3; Output = @($out) }
    }

    if ($Json) {
        # -InputObject, not a pipe: a pipeline of ONE object serialises as an object, not as an array.
        [void]$out.Add((ConvertTo-Json -InputObject @($rows) -Depth 4))
    } else {
        foreach ($line in (Format-AgentqTimingsTable $rows)) { [void]$out.Add($line) }
        $s = $(if (@($rows).Count -eq 1) { '' } else { 's' })
        [void]$out.Add('')
        [void]$out.Add("agentq-timings: $($rows.Count) suite$s from $(@($t.Logs).Count) log file(s), ordered slowest last-run first. Median window: last $Last run(s).")
        if ($dirs.Count -le 4) { foreach ($d in $dirs) { [void]$out.Add("  read: $d") } }
        if (-not $NoLastGreen) {
            $lg = Read-AgentqLastGreen $repoRoot
            if ($lg) { [void]$out.Add(("  last green full run: {0}  {1} suites  {2} s  psver {3}  machine {4}  (aggregate only - no per-suite times)" -f $lg.at, $lg.suites, $lg.sec, $lg.psver, $lg.machine)) }
        }
    }

    # --- the regression gate: only with -FailOnRegression, and NEVER a failure on a MISSING baseline ---
    if ($FailOnRegression) {
        if (-not (Test-Path -LiteralPath $baselineFile)) {
            & $emit 'baseline: none yet (run -RefreshBaseline)'
            return [pscustomobject]@{ Code = 0; Output = @($out) }
        }
        $bl = Read-AgentqTimingsBaseline $baselineFile
        if (-not $bl) {
            & $emit "baseline: unreadable at $baselineFile - treating as none yet (run -RefreshBaseline)"
            return [pscustomobject]@{ Code = 0; Output = @($out) }
        }
        $cmp = Compare-AgentqTimingsBaseline -Baseline $bl -Rows $allRows -Mult $RegressionMult -Abs $RegressionAbsSec
        & $emit ''
        & $emit ("baseline $($bl.at) - $($cmp.Compared) suite(s) compared against $baselineFile")
        if ($cmp.Regressions.Count) {
            & $emit ("== REGRESSIONS (median > $RegressionMult x baseline AND > +$RegressionAbsSec s): $($cmp.Regressions.Count)")
            foreach ($r in @($cmp.Regressions | Sort-Object { -$_.Delta })) {
                & $emit ("   {0}  median {1}s vs baseline {2}s ({3}x, +{4}s)" -f $r.Suite, (Format-AgentqTimingNum $r.Median), (Format-AgentqTimingNum $r.Base), (Format-AgentqTimingNum $r.Ratio '0.00'), (Format-AgentqTimingNum $r.Delta))
            }
            return [pscustomobject]@{ Code = 4; Output = @($out) }
        }
        & $emit ("== regressions (median > $RegressionMult x baseline AND > +$RegressionAbsSec s): none")
    }
    [pscustomobject]@{ Code = 0; Output = @($out) }
}

if ($Help) {
    @'
ps/bin/agentq-timings.ps1 - which gate suite costs what (read from the build logs)

  pwsh -NoProfile -File ps/bin/agentq-timings.ps1
  pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -Json -Last 3
  pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -LogDir '<dir>' [-Top 10]
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -NoSlots          # shared clone only (fast)
    pwsh -NoProfile -File ps/bin/agentq-timings.ps1 -WorktreeRoot '<parent of the slots>'

    -LogDir      build-log directories to read; overrides the whole default set; repeatable
    -Root        repository root used for the default dirs and for last-green.json
  -Last n      median window: the LAST n runs (default 5); 1 = the last run only
  -Top n       print only the first n rows (0 = all)
  -Json        emit a clean JSON array of rows instead of the table
    -NoSlots     read ONLY the shared clone's build-logs (skip the leased slots)
    -AllSlots    accepted for compatibility (slot scanning is now the default; a no-op)
    -WorktreeRoot  parent of the worktree slots (default <parent of repo>\.wt\<repo leaf>)
    -MaxLogsPerDir n  newest log files read per SLOT directory (default 15; 0 = all - slow)
    -GreenOnly   count only runs whose suite exited 0 (a failed/aborted run attributes the remaining wall
                             clock to the member in flight, so it must not sit in the median of a green suite)
  -NoLastGreen skip the last-green.json context line
        -RefreshBaseline  freeze today's per-suite medians as the baseline (a JSON file at
                                            <user store>\timings\baseline.json, or -BaselinePath); merges, so suites this run
                                            did not observe are kept
        -FailOnRegression exit 4 when a suite's median is worse than the baseline by BOTH > -RegressionMult x
                                            it AND > -RegressionAbsSec s (a missing baseline prints 'none yet' and exits 0)
        -BaselinePath p   where the baseline lives (default <user store>\timings\baseline.json)
        -RegressionMult n a real multiple to flag (default 2.0)
        -RegressionAbsSec n  a few seconds is noise (default 5)

    Exit 0 = a table/JSON was produced, 4 = a suite regressed (-FailOnRegression), 3 = nothing was
    recorded, 2 = bad arguments.
    Sources: by default the CURRENT repo's <root>\.copilot-tmp\build-logs AND every leased slot
    (<parent>\.wt\<repo leaf>\<slot>\.copilot-tmp\{build-logs,<name>-gate})\*.log - per-suite lines, the
    '── output <name> (<sec>s, exit <n>)' lines and the '=== exit N after Ss' trailer; plus
    <root>\.copilot-tmp\last-green.json (aggregate), ~/.codai/coord/journal.jsonl (whole-gate only).
'@
    exit 0
}

# Dot-sourcing defines the functions and runs nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

if ($Last -lt 1) { Write-Output 'agentq-timings: -Last must be 1 or more (it is the median window, in runs)'; exit 2 }
if ($Top -lt 0) { Write-Output 'agentq-timings: -Top must be 0 (all) or more'; exit 2 }

try {
    $res = Invoke-AgentqTimingsMain -LogDir $LogDir -Root $Root -Last $Last -Top $Top -Json:$Json -AllSlots:$AllSlots -WorktreeRoot $WorktreeRoot -NoSlots:$NoSlots -MaxLogsPerDir $MaxLogsPerDir -NoLastGreen:$NoLastGreen -GreenOnly:$GreenOnly -RefreshBaseline:$RefreshBaseline -FailOnRegression:$FailOnRegression -BaselinePath $BaselinePath -RegressionMult $RegressionMult -RegressionAbsSec $RegressionAbsSec
} catch {
    # Never throw out of a reporting tool.
    Write-Output "agentq-timings: failed to read the recorded timings: $($_.Exception.Message)"
    exit 1
}
foreach ($line in @($res.Output)) { Write-Output $line }
exit ([int]$res.Code)
