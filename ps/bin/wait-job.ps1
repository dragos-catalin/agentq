<#
wait-job — BOUNDED wait on a background job, with stall detection. Never blocks longer than -MaxMin
(hard cap 30). Use it only when every remaining task depends on the job; otherwise keep working.

WAITING IS THE LAST RESORT (2026-12-17): call it only when nothing else is left to do AND the verdict
blocks the next step. While independent work remains, do not wait - `jobs.ps1 list` is instant and
read-only, and `agentq status` / `agentq since` print the jobs that FINISHED since your last check.
A short bound (-MaxMin 2) is a CHECK; exit 3 on a healthy job means "still running - go work on
something else", never "call it again now".

  wait-job.ps1 -JobId <id>                                  job registered by job-start.ps1 (completion =
                                                            registry state / runner exit, not log text)
  wait-job.ps1                                              NO id: auto-binds the CURRENT job (the
                                                            newest running job whose cwd is this shell's,
                                                            or the single running one) and says which
  wait-job.ps1 -JobIds a,b [-All]                           a fan-out: returns when the FIRST of them
                                                            finishes, or when EVERY one has with -All
  wait-job.ps1 -Log <path> -Done 'RB_EXIT=|DONE|EXIT=' [-Fail 'Traceback|BUILD FAILED'] [-Pid <n>]
  wait-job.ps1 -Pid <n>                                     done when the process exits
  common: [-MaxMin 30] [-StallMin 5] [-EveryS 15] [-Placement <local|cloud:<ws>>]

Placement: where the run actually happens. `cloud:<ws>` (a land/build step dispatched to a workspace)
means the real work is on a VM and the LOCAL log is silent by construction, so silence is NOT a stall:
wait-job says so explicitly and waits to the bound instead of exiting 2. Defaults to the job record's
own `placement` when -JobId is given, and to local otherwise.

-Done / -Fail are pipe-separated LITERAL substrings (ordinal, case-sensitive): '^RB_EXIT' matches the
text "^RB_EXIT", never a regex anchor. A line `EXIT=<n>` / `RB_EXIT=<n>` with n != 0 counts as FAILED.
Prints one timestamped line per change (not per tick), throttled to at most one per `-EveryS` tick.

The wait is EVENT-DRIVEN (2026-12-16): it returns within ~0.25 s of the job ending -- the runner
process exiting, its registry row being rewritten, or the log growing -- instead of on the next
`-EveryS` tick, so the remaining bound is never burned after the work is over. `-EveryS` stays the
fallback cadence and the floor for the progress line.

Every verdict also appends one line to `<coord>/jobs/wake.jsonl` ({ts,id,verdict,waitedMs,boundMs,
wokeAfterMs}): `wokeAfterMs` is how long after the job's own end the verdict landed, which is the
number `sat-report.ps1` aggregates so a regression cannot come back unnoticed.

EXIT CODES
  0 DONE     done marker seen, or the pid exited with code 0 (or an unknown code)
  1 FAILED   fail marker, EXIT=<nonzero>, pid exit code != 0, or a registry job's process vanished
             without an EXIT marker (DEAD)
  2 STALLED  log size unchanged for -StallMin AND the process tree burned no CPU over the window while
             the pid is alive (or there is no pid). A silent-but-working tree -- a child that buffers
             its stdout (its own file), a detached watcher, a node/pwsh child that prints nothing for
             minutes -- is NOT a stall: wait-job prints one "quiet but working" line and keeps waiting.
             Prints diagnostics (log tail, process tree with CPU/working set, 'Terminate batch job'
             detection, agentq holders)
  3 TIMEOUT  -MaxMin reached while the job is still progressing: keep working or investigate
#>
param(
  [string]$Log, [string]$Done, [string]$Fail, [Alias('Pid')][int]$ProcId = 0, [string]$JobId,
  # A fan-out: one wait for a whole set. Default: return when the FIRST of them reaches a terminal
  # state; -All: when every one has. No per-job stall/CPU probing in this mode (documented). A member
  # whose runner process is gone is terminal, judged like the single-job path (its final registry state,
  # else the EXIT line in its log, else DEAD).
  [string[]]$JobIds, [switch]$All,
  # Placement of the run: `cloud:<ws>` (the work is on a VM, so a silent LOCAL log is EXPECTED, not a
  # stall), `local`, or '' (unknown). For -JobId it defaults to the job record's own `placement`.
  [string]$Placement,
  [double]$MaxMin = 10, [double]$StallMin = 5, [double]$EveryS = 15,
  # test-only fine-grained overrides (seconds); MaxSec is still capped at the 30 min hard cap
  [double]$MaxSec = 0, [double]$StallSec = 0
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1')

function Say([string]$m) { Write-Output ('[{0}] {1}' -f (Get-Date).ToString('HH:mm:ss'), $m) }

if (-not (Test-Path variable:script:RegistryMode)) { $script:RegistryMode = $false }

# Metric: one line per verdict into <coord>/jobs/wake.jsonl (see the header). Best-effort, never fatal.
function Add-WakeRecord([string]$id, [string]$verdict, [double]$waitedS, [double]$boundS, $endedAtUtc) {
  try {
    $lat = $null
    if ($endedAtUtc) { $lat = [int][math]::Round(([DateTime]::UtcNow - [DateTime]$endedAtUtc).TotalMilliseconds) }
    $row = [ordered]@{
      ts = (Get-JobIso ([DateTime]::UtcNow)); id = $id; verdict = $verdict
      waitedMs = [int][math]::Round($waitedS * 1000); boundMs = [int][math]::Round($boundS * 1000)
      wokeAfterMs = $lat; everyS = $EveryS
    } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText((Join-Path (Get-JobDir) 'wake.jsonl'), $row + "`n", [Text.UTF8Encoding]::new($false))
  } catch { }
}
function Get-WaitEndedUtc {
  if ($script:RegistryMode -and $JobId) { $j = Read-Job $JobId; if ($j) { $t = ConvertTo-JobUtc $j['endedAt']; if ($t) { return $t } } }
  if ($Log -and (Test-Path -LiteralPath $Log)) { try { return (Get-Item -LiteralPath $Log).LastWriteTimeUtc } catch { } }
  $null
}

# --- fan-out mode: -JobIds a,b [-All] ---------------------------------------------------------------
# One wait for a set of jobs. Wake is the same idea as the single-job path (any of their own signals),
# minus the stall/CPU probe: a fan-out verdict is about THE FIRST (or ALL) finishing, and a stall of
# one sibling must not abort the wait for the others.
if ($JobIds -and @($JobIds).Count -gt 0) {
  $ids = @($JobIds | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($ids.Count -eq 0) { [Console]::Error.WriteLine('wait-job: -JobIds needs at least one id'); exit 2 }
  # The same bound as the single-job path. Taking -MaxMin alone made a -MaxSec 40 fan-out wait 600.6 s
  # (release full run #1, 2026-12-25).
  $maxS = if ($MaxSec -gt 0) { [math]::Min($MaxSec, 1800) } else { [math]::Min([math]::Max($MaxMin, 0), 30) * 60 }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  Say "waiting on $($ids.Count) jobs (max $([math]::Round($maxS / 60, 2)) min, until $(if ($All) { 'ALL' } else { 'the FIRST' })): $($ids -join ', ')"
  $wakeFiles = @(foreach ($id in $ids) {
      $f = Get-JobFile $id; $j = Read-Job $id
      if (-not $j) { [Console]::Error.WriteLine("wait-job: no job '$id' in $(Get-JobDir)"); exit 2 }
      # A handle on a live runner lets the wait wake the moment it exits, like the single-job path.
      $p = $null; $pidN = 0; try { $pidN = [int]$j['pid'] } catch { }
      if ($pidN -gt 0 -and (Test-JobPidAlive $pidN $j['pidStart'])) { try { $p = Get-Process -Id $pidN -ErrorAction Stop; $null = $p.Handle } catch { $p = $null } }
      @{ id = $id; file = $f; log = "$($j['log'])"; proc = $p }
    })
  function Get-MultiStamp {
    @(foreach ($w in $wakeFiles) {
        $s = ''
        try { $fi = [IO.FileInfo]::new($w.file); if ($fi.Exists) { $s = "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)" } else { $s = 'gone' } } catch { }
        if ($w.log) { $s += '/' + (Get-JobLogSize $w.log) }
        if ($w.proc) { $s += '/' + $(try { "$($w.proc.HasExited)" } catch { '?' }) }
        $s
      }) -join '|'
  }
  # A member's state, with its runner's liveness read the way the single-job path reads it: a member still
  # 'running' whose runner pid is gone gets one 300 ms grace for the runner's last registry write, then the
  # EXIT line in its log decides, else it is DEAD. Reading the registry alone kept a member whose runner
  # had died 'running' until the bound. A pid of 0 (not recorded yet) is no evidence either way.
  $runnerGone = @{}
  function Get-FanMember([string]$id) {
    $j = Read-Job $id
    $st = "$($j['state'])"; $ex = $j['exitCode']
    if ($st -notin 'done', 'failed', 'killed') {
      $pidN = 0; try { $pidN = [int]$j['pid'] } catch { }
      if ($pidN -gt 0 -and ($runnerGone.ContainsKey($id) -or -not (Test-JobPidAlive $pidN $j['pidStart']))) {
        if (-not $runnerGone.ContainsKey($id)) {
          $runnerGone[$id] = $true
          Start-Sleep -Milliseconds 300
          $j = Read-Job $id; $st = "$($j['state'])"; $ex = $j['exitCode']
        }
        if ($st -notin 'done', 'failed', 'killed') {
          $le = Get-JobLogExit "$($j['log'])"
          if ($null -ne $le) { $ex = $le; $st = $(if ($le -eq 0) { 'done' } else { 'failed' }) } else { $st = 'dead' }
        }
      }
    }
    [pscustomobject]@{ id = $id; label = "$($j['label'])"; state = $st; exit = $ex; endedAt = (ConvertTo-JobUtc $j['endedAt']) }
  }
  while ($true) {
    $rows = @(foreach ($id in $ids) { Get-FanMember $id })
    $terminal = @($rows | Where-Object { $_.state -in 'done', 'failed', 'killed', 'dead' })
    $ready = if ($All) { $terminal.Count -eq $rows.Count } else { $terminal.Count -gt 0 }
    if ($ready) {
      foreach ($r in $rows) { Say ("  {0} {1}{2} ({3})" -f $r.id, $r.state, $(if ($null -ne $r.exit) { "($($r.exit))" } else { '' }), $r.label) }
      # Only a TERMINAL non-clean member fails the fan-out. In the default (first-to-finish) mode the
      # still-running siblings are the EXPECTED state, not a fault (they print as `running` above).
      $bad = @($rows | Where-Object { $_.state -in 'failed', 'killed', 'dead' -or ($_.state -eq 'done' -and $null -ne $_.exit -and [int]$_.exit -ne 0) })
      Add-WakeRecord ($ids -join ',') $(if ($bad.Count) { 'multi-failed' } else { 'multi-done' }) $sw.Elapsed.TotalSeconds $maxS $null
      if ($bad.Count) { Say "FAILED: $($bad.Count) of $($rows.Count) job(s) not clean"; exit 1 }
      if ($All) { Say "DONE: all $($rows.Count) job(s) finished clean"; exit 0 }
      $fin = @($rows | Where-Object { $_.state -eq 'done' })
      Say "DONE: $($fin.Count) of $($rows.Count) finished clean (first-to-finish mode; the rest may still run)"
      exit 0
    }
    $el = $sw.Elapsed.TotalSeconds
    if ($el -ge $maxS) {
      foreach ($r in $rows) { Say ("  {0} {1} ({2})" -f $r.id, $r.state, $r.label) }
      Say "TIMEOUT after $([math]::Round($el / 60, 1)) min: not all finished, keep working or investigate"
      exit 3
    }
    $waitMs = [int]([math]::Min($EveryS, [math]::Max(0.05, $maxS - $el)) * 1000)
    $stamp0 = Get-MultiStamp
    $left = $waitMs
    while ($left -gt 0) {
      Start-Sleep -Milliseconds ([int][math]::Min($left, 250))
      $left -= 250
      if ((Get-MultiStamp) -ne $stamp0) { break }
    }
  }
}

# --- auto-bind: no id/log/pid -> the CURRENT job ----------------------------------------------------
# The job the caller most plausibly means: the newest running one whose `cwd` is this shell's directory
# (job-start records its -Cwd), and when that matches nothing but exactly ONE job is running, that one
# (unambiguous). Several candidates with no cwd match is NOT a guess: the caller gets the list.
if (-not $JobId -and -not $Log -and -not $ProcId) {
  $here = (Get-Location).Path.TrimEnd('\', '/')
  $liveAll = @(foreach ($j in Get-AllJobs) {
      $state = "$($j['state'])"
      if ($state -notin 'running', 'starting', 'suspect') { continue }
      [pscustomobject]@{ id = "$($j['id'])"; label = "$($j['label'])"; cwd = "$($j['cwd'])".TrimEnd('\', '/'); started = (ConvertTo-JobUtc $j['startedAt']) }
    })
  $live = @($liveAll | Sort-Object started -Descending)
  $pick = @($live | Where-Object { $_.cwd -and $_.cwd -eq $here }) | Select-Object -First 1
  if (-not $pick -and $live.Count -eq 1) { $pick = $live[0] }
  if (-not $pick) {
    [Console]::Error.WriteLine("wait-job: no id given and no CURRENT job is unambiguous (cwd '$here'). Running jobs:")
    if ($live.Count) { foreach ($r in $live) { [Console]::Error.WriteLine(("  {0}  {1}  cwd={2}" -f $r.id, $r.label, $r.cwd)) } }
    else { [Console]::Error.WriteLine('  (none running; jobs.ps1 list -All shows the finished ones)') }
    [Console]::Error.WriteLine('pass -JobId <id> (or -JobIds a,b for a fan-out)')
    exit 2
  }
  $JobId = $pick.id
  Write-Output ("[auto] bound to job {0} ({1}) - newest running with this cwd" -f $pick.id, $pick.label)
}

# With the id resolved (given or auto-bound), the registry fields decide the single-job mode.
$pidStart = $null
$job = $null
if ($JobId) {
  $job = Read-Job $JobId
  if (-not $job) { [Console]::Error.WriteLine("wait-job: no job '$JobId' in $(Get-JobDir)"); exit 2 }
  if (-not $Log) { $Log = "$($job['log'])" }
  if (-not $ProcId) { $ProcId = [int]$job['pid']; $pidStart = $job['pidStart'] }
  # Registry jobs: completion comes from the runner (registry state / runner pid exit), NOT a substring
  # the job itself might print (a test suite echoing "EXIT=0" ended the wait mid-run).
  $script:RegistryMode = -not $Done
}

if (-not $Log -and -not $ProcId) { [Console]::Error.WriteLine('wait-job: -Log <path>, -Pid <n> or -JobId <id> is required'); exit 2 }
# Where this run is placed (devcloud DC-037): an explicit -Placement wins, else the job record's own
# `placement`. A `cloud:<ws>` run does its real work on a VM and emits NO local output while it waits,
# so a flat local log is EXPECTED, not a stall (measured 2026-11-28: a land pre-push step dispatched to
# a workspace by `agentq run -Resource build -Where cloud` left the local log silent and wait-job
# printed a FALSE STALLED). $job is set only when -JobId is given; `-and` short-circuits on a bare run.
$placement = if ($Placement) { $Placement } elseif ($JobId -and $job) { "$($job['placement'])" } else { '' }
$cloudWs = if ($placement -like 'cloud:*') { $placement.Substring(6) } else { $null }
if ($Log -and -not $Done -and -not $ProcId) { $Done = 'RB_EXIT=|DONE|EXIT=' }

$doneMarks = @("$Done" -split '\|' | Where-Object { $_ -ne '' })
$failMarks = @("$Fail" -split '\|' | Where-Object { $_ -ne '' })
$maxS = if ($MaxSec -gt 0) { [math]::Min($MaxSec, 1800) } else { [math]::Min([math]::Max($MaxMin, 0), 30) * 60 }
$stallS = if ($StallSec -gt 0) { $StallSec } else { [math]::Max($StallMin, 0.05) * 60 }
$tick = [math]::Max(0.05, $EveryS)
$overlap = [math]::Max(8, (@($doneMarks + $failMarks | ForEach-Object { $_.Length }) | Measure-Object -Maximum).Maximum)

# A handle opened now lets us read the exit code after the process ends (when we may open it).
$proc = $null
if ($ProcId) {
  if (Test-JobPidAlive $ProcId $pidStart) { try { $proc = Get-Process -Id $ProcId -ErrorAction Stop; $null = $proc.Handle } catch { } }
}
function Test-PidAlive { if (-not $ProcId) { return $false }; if ($proc) { try { return -not $proc.HasExited } catch { } }; Test-JobPidAlive $ProcId $pidStart }
function Get-PidExit { if ($proc) { try { if ($proc.HasExited) { return $proc.ExitCode } } catch { } }; $null }

function Find-Literal([string]$text, [string[]]$marks) {
  foreach ($m in $marks) { if ($text.IndexOf($m, [StringComparison]::Ordinal) -ge 0) { return $m } }
  $null
}
function Get-ExitLine([string]$text) {
  $hit = $null
  foreach ($line in ($text -split "`r?`n")) { if ($line -match '^\s*(RB_)?EXIT=(-?\d+)\s*$') { $hit = [int]$Matches[2] } }
  $hit
}

# Early wake (2026-12-16). Measured on the real MCP path: a job that ended at 21:57:21.8Z got its
# verdict 14.2 s later (23:57:36 local) because the registry was only re-read on the next -EveryS
# tick (15 s) -- and the log-growth branch prints without re-checking the registry in that same
# iteration. The loop's conditions are unchanged; only the sleep between checks is replaced by a
# cheap wait that returns the moment one of the JOB's own signals moves: its runner process exits,
# its registry row is rewritten (atomic rename -> mtime/length change), or the log grows. It always
# waits one 250 ms slice first, so the loop stays capped at ~4 Hz whatever the log's write rate.
$script:WakeRegistry = if ($JobId) { Get-JobFile $JobId } else { $null }
function Get-JobWakeStamp {
  $s = ''
  if ($script:WakeRegistry) {
    try { $fi = [IO.FileInfo]::new($script:WakeRegistry); $s += $(if ($fi.Exists) { "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)" } else { 'gone' }) } catch { }
  }
  if ($Log) { $s += '|' + (Get-JobLogSize $Log) }
  $s
}
function Wait-JobTick([int]$ms, [string]$stamp0) {
  if ($ms -le 0) { return }
  $left = $ms
  while ($left -gt 0) {
    $slice = [int][math]::Min($left, 250)
    if ($proc -and $proc.HasExited) { return }
    if ($proc) { try { $null = $proc.WaitForExit($slice) } catch { Start-Sleep -Milliseconds $slice } }
    else { Start-Sleep -Milliseconds $slice }
    $left -= $slice
    if ($proc -and $proc.HasExited) { return }
    if ((Get-JobWakeStamp) -ne $stamp0) { return }
  }
}
# Cloud-state consult for a cloud-placed run (ADR 0050 read-only surface). `agentq-cloud.ps1 -Status
# -Json` reports every workspace's heartbeat `state` ('busy' while the VM works); we pick our ws's row.
# Bounded and best-effort: a slow or offline consult returns 'unavailable'/'unknown' and NEVER blocks
# the wait. WAITJOB_CLOUD_STATE lets a test supply the state with no network at all.
function Get-CloudHeartbeatState([string]$Ws) {
  if ($env:WAITJOB_CLOUD_STATE) { return "$($env:WAITJOB_CLOUD_STATE)".Trim() }
  $cloud = Join-Path $PSScriptRoot 'agentq-cloud.ps1'
  if (-not (Test-Path -LiteralPath $cloud)) { return 'unknown' }
  try {
    $jb = Start-Job -ScriptBlock { param($c, $w) @(& pwsh -NoProfile -File $c -Status -Ws $w -Json 2>&1) -join "`n" } -ArgumentList $cloud, $Ws
    if (-not (Wait-Job $jb -Timeout 25)) { Stop-Job $jb; Remove-Job $jb -Force; return 'unavailable' }
    $raw = @(Receive-Job $jb) -join "`n"; Remove-Job $jb -Force
    $doc = $raw | ConvertFrom-Json
    $row = @($doc.workspaces | Where-Object { "$($_.ws)" -eq $Ws }) | Select-Object -First 1
    if ($row -and "$($row.state)") { return "$($row.state)" }
    return 'unknown'
  } catch { return 'unknown' }
}

function Show-Diagnostics {
  Write-Output '--- last 30 log lines'
  $tail = @(Read-JobTail $Log 30)
  $tail | ForEach-Object { Write-Output "  $_" }
  if (@($tail | Where-Object { $_ -match 'Terminate batch job \(Y/N\)' }).Count) {
    Write-Output '!!! log tail shows "Terminate batch job (Y/N)?": a cmd.exe got Ctrl+C (often a foreign one in a shared console) and waits for an answer that never comes. Kill its tree and relaunch hidden (job-start.ps1 / run-build with stdin from NUL).'
  }
  if ($ProcId) {
    Write-Output "--- process tree of pid $ProcId (cpu seconds, working set)"
    Format-JobTree $ProcId | ForEach-Object { Write-Output $_ }
  }
  if (@($tail | Where-Object { $_ -match 'agentq|run-build|waiting for|queued' }).Count) {
    $aq = Join-Path $PSScriptRoot 'agentq.ps1'
    if (-not (Test-Path $aq)) { $aq = Join-Path $HOME '.copilot\bin\agentq.ps1' }
    if (Test-Path $aq) {
      Write-Output '--- agentq status -All (the log mentions a queue)'
      & pwsh -NoProfile -File $aq status -All 2>&1 | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" }
    }
  }
}

$sw = [Diagnostics.Stopwatch]::StartNew()
$pos = 0L; $carry = ''; $lastGrowth = 0.0; $lastSize = -2L; $wasAlive = Test-PidAlive; $cloudNoted = $false; $lastProgressAt = -1.0
# Progress lines keep the old cadence (<= one per tick, and never more than one per 15 s) now that
# the loop wakes on every change; a chatty job would otherwise print thousands of lines.
$progressEvery = [math]::Min($tick, 15)
# CPU-liveness probe (2026-11-29): a flat log is not proof of a stall -- a child that buffers stdout or
# a detached watcher prints nothing for minutes while it burns CPU (false STALLED in ~23 % of sessions).
# Mirror run-build.ps1's probe: sample the process TREE's .CPU (Get-Process only -- CIM's
# KernelModeTime/UserModeTime are FROZEN here) and, at each stall check, compare the sample against the
# previous one. The baseline is taken BEFORE the loop so the FIRST stall check already has a window.
$cpuBase = $null
if ($ProcId) { $cpuBase = Get-JobTreeCpuSeconds $ProcId }
$cpuBaseAt = 0.0        # stopwatch seconds at which $cpuBase was sampled
$lastCpuCheck = 0.0     # only evaluate the probe once per stall window (one sweep, not one per tick)
$quietNoted = $false    # the "quiet but working" notice prints at most once per quiet episode
$label = if ($JobId) { "job $JobId" } elseif ($Log) { $Log } else { "pid $ProcId" }
Say "waiting on $label (max $([math]::Round($maxS / 60, 2)) min, stall $([math]::Round($stallS / 60, 2)) min, done='$Done'$(if ($Fail) { " fail='$Fail'" })$(if ($ProcId) { " pid=$ProcId" })$(if ($cloudWs) { " placement=cloud:$cloudWs" }))"
if ($maxS -gt 300) { Say 'note: waiting is the last resort - if independent work remains, stop this wait and do it; jobs.ps1 list checks progress instantly.' }
# The wait is the moment an agent next submits cloud work: if this job's workspace has gone back to
# sleep, say so now rather than 41 s into the next queue wait (same hint as `agentq since`).
if ($JobId -and $job) { Show-JobPrewarmHint "$($job['repo'])" }

while ($true) {
  $el = $sw.Elapsed.TotalSeconds
  # Stamp taken BEFORE the reads below: a change landing between here and the reads is seen by the
  # reads; a change landing after them is caught by Wait-JobTick against this same stamp.
  $stamp0 = Get-JobWakeStamp
  if ($script:RegistryMode) {
    $j = Read-Job $JobId
    $st = if ($j) { "$($j['state'])" } else { '' }
    if ($st -in 'done', 'failed', 'killed') {
      $code = $j['exitCode']
      if ($st -eq 'done') { Say "DONE: job $JobId finished (exit $code)"; Add-WakeRecord $JobId 'done' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 5 | ForEach-Object { Write-Output "  $_" }; exit 0 }
      Say "FAILED: job $JobId $st$(if ($null -ne $code) { " (exit $code)" })"; Add-WakeRecord $JobId 'failed' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1
    }
  }
  if ($Log) {
    $size = Get-JobLogSize $Log
    if ($size -ne $lastSize) {
      if ($size -ge 0) {
        $chunk = Read-JobLogFrom $Log $pos
        $pos = $chunk.end
        $text = $carry + $chunk.text
        $f = Find-Literal $text $failMarks
        if ($f) { Say "FAILED: fail marker '$f' in log"; Add-WakeRecord $JobId 'failed' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1 }
        $d = Find-Literal $text $doneMarks
        if ($d) {
          $code = Get-ExitLine $text
          if ($null -ne $code -and $code -ne 0) { Say "FAILED: done marker '$d' with EXIT=$code"; Add-WakeRecord $JobId 'failed' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1 }
          Say "DONE: marker '$d' seen$(if ($null -ne $code) { " (EXIT=$code)" })"
          Add-WakeRecord $JobId 'done' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc)
          Read-JobTail $Log 5 | ForEach-Object { Write-Output "  $_" }
          exit 0
        }
        $carry = if ($text.Length -gt $overlap) { $text.Substring($text.Length - $overlap) } else { $text }
        if ($lastSize -ge -1 -and ($lastProgressAt -lt 0 -or ($el - $lastProgressAt) -ge $progressEvery)) {
          $lastProgressAt = $el
          $last = @(Read-JobTail $Log 1 | Where-Object { $_.Trim() }) | Select-Object -Last 1
          if ($null -eq $last) { $last = '' } elseif ($last.Length -gt 120) { $last = $last.Substring(0, 120) + '...' }
          Say "log $size bytes (+$([math]::Max(0, $size - [math]::Max(0, $lastSize)))): $last"
        }
      } elseif ($lastSize -ne -1) { Say "log not there yet: $Log" }
      $lastSize = $size; $lastGrowth = $sw.Elapsed.TotalSeconds
      $cloudNoted = $false; $quietNoted = $false
    }
  }
  if ($ProcId) {
    $alive = Test-PidAlive
    if ($wasAlive -and -not $alive) { Say "pid $ProcId exited" }
    if (-not $alive) {
      if ($script:RegistryMode) {
        Start-Sleep -Milliseconds 300
        $j = Read-Job $JobId; $st = if ($j) { "$($j['state'])" } else { '' }
        if ($st -eq 'done') { Say "DONE: job $JobId finished (exit $($j['exitCode']))"; Add-WakeRecord $JobId 'done' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); exit 0 }
        if ($st -in 'failed', 'killed') { Say "FAILED: job $JobId $st (exit $($j['exitCode']))"; Add-WakeRecord $JobId 'failed' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1 }
        $le = Get-JobLogExit $Log
        if ($null -ne $le) { if ($le -eq 0) { Say "DONE: EXIT=0 in log"; exit 0 }; Say "FAILED: EXIT=$le in log"; exit 1 }
        Say "FAILED: job process is gone without an EXIT marker (DEAD)"
        # ADR 0026: name why (the reaper's stored cause, else judged now from what job-start recorded)
        $dc = if ($j -and "$($j['state'])" -eq 'dead' -and $j['deadCause']) { @{ cause = "$($j['deadCause'])"; evidence = "$($j['deadEvidence'])" } }
        elseif ($j) { Get-JobDeathCause $j $(if ($Log -and (Test-Path -LiteralPath $Log)) { (Get-Item -LiteralPath $Log).LastWriteTimeUtc } else { $null }) } else { $null }
        if ($dc) { Say "cause: $($dc.cause) - $($dc.evidence)$(if (Test-JobHostCause $dc.cause) { ' - not a verdict on the work: re-run it' })" }
        Add-WakeRecord $JobId 'dead' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1
      }
      if ($Log) {
        # final read: the marker may have landed between the size check and the exit
        $chunk = Read-JobLogFrom $Log $pos; $text = $carry + $chunk.text
        if (Find-Literal $text $failMarks) { Say 'FAILED: fail marker in log'; exit 1 }
        $d = Find-Literal $text $doneMarks
        if ($d) { $code = Get-ExitLine $text; if ($null -ne $code -and $code -ne 0) { Say "FAILED: EXIT=$code"; exit 1 }; Say "DONE: marker '$d' seen"; exit 0 }
        if ($JobId) { Say "FAILED: job process is gone without an EXIT marker (DEAD)"; Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" }; exit 1 }
      }
      $code = Get-PidExit
      if ($null -ne $code -and $code -ne 0) { Say "FAILED: pid $ProcId exit code $code"; Add-WakeRecord $JobId 'failed' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc); exit 1 }
      Say "DONE: pid $ProcId exited$(if ($null -ne $code) { " (exit $code)" })"
      Add-WakeRecord $JobId 'done' $sw.Elapsed.TotalSeconds $maxS (Get-WaitEndedUtc)
      exit 0
    }
    $wasAlive = $alive
  }
  if ($Log -and ($el - $lastGrowth) -ge $stallS) {
    if ($cloudWs) {
      # A cloud-placed run's real work is on a VM; its LOCAL log is silent by construction, so silence
      # is NOT a stall. Consult the cloud state, say so explicitly, and keep waiting to the bound.
      if (-not $cloudNoted) {
        $cloudNoted = $true
        $st = Get-CloudHeartbeatState $cloudWs
        Say "cloud — NOT local: placement 'cloud:$cloudWs' with a silent local log for $([math]::Round(($el - $lastGrowth) / 60, 1)) min is not a stall (cloud heartbeat state '$st'); waiting to the bound."
      }
    } else {
      # Non-cloud stall: a flat log is NOT a verdict on its own. A child that buffers its stdout (its
      # own file), a detached watcher, or a node/pwsh child that prints nothing for minutes keeps the log
      # flat while burning CPU -- a FALSE STALLED (measured ~23 % of sessions). So before declaring it,
      # compare the process tree's .CPU with the previous sample and treat a burning tree as alive.
      # Evaluate the probe at most ONCE PER STALL WINDOW: a full Get-Process sweep on every 0.2 s tick
      # would stretch the loop and starve the very signal being measured.
      if (($el - $lastCpuCheck) -ge $stallS) {
        $lastCpuCheck = $el
        $working = $false; $deltaSec = 0.0
        if ($ProcId -and (Test-PidAlive)) {
          $cpuNow = Get-JobTreeCpuSeconds $ProcId
          if ($null -ne $cpuNow) {
            if ($null -ne $cpuBase) {
              $winSec = $el - $cpuBaseAt
              $deltaSec = $cpuNow - $cpuBase
              # >= 0.25 of one core over the window (run-build's ratio idea; the 0.2 s floor keeps a very
              # short window from flagging ordinary timer noise). A single-core spin reports ~0.5-1.0.
              if ($winSec -ge 0.05 -and $deltaSec -ge [math]::Max(0.2, 0.25 * $winSec)) { $working = $true }
            }
            # Track the latest sample so the NEXT check measures a fresh window.
            $cpuBase = $cpuNow; $cpuBaseAt = $el
          }
        }
        if ($working) {
          # Do NOT reset $lastGrowth: the log is still flat, we simply know the tree is alive. The notice
          # prints at most once per quiet episode (reset when the log next grows), so it is never spammed.
          if (-not $quietNoted) {
            $quietNoted = $true
            Say ("quiet but working: log flat for {0} min but the process tree burned {1}s CPU (>= 0.25 core) - waiting" -f [math]::Round(($el - $lastGrowth) / 60, 1), [math]::Round($deltaSec, 1))
          }
        } else {
          Say "STALLED: log unchanged for $([math]::Round(($el - $lastGrowth) / 60, 1)) min ($Log, $([math]::Max(0, $lastSize)) bytes)$(if ($ProcId) { "; pid $ProcId alive" })"
          Add-WakeRecord $JobId 'stalled' $el $maxS (Get-WaitEndedUtc)
          Show-Diagnostics
          exit 2
        }
      }
    }
  }
  if ($el -ge $maxS) {
    Say "TIMEOUT after $([math]::Round($el / 60, 1)) min: still running, keep working or investigate - on a healthy job this IS the answer; jobs.ps1 list checks progress instantly"
    Add-WakeRecord $JobId 'timeout' $el $maxS (Get-WaitEndedUtc)
    if ($Log) { Read-JobTail $Log 15 | ForEach-Object { Write-Output "  $_" } }
    if ($JobId) { Write-Output "  re-check later: pwsh -NoProfile -File `"$PSCommandPath`" -JobId $JobId" }
    exit 3
  }
  Wait-JobTick -Ms ([int]([math]::Min($tick, [math]::Max(0.05, $maxS - $el)) * 1000)) -Stamp0 $stamp0
}
