# Shared helpers for the background-job registry (job-start / job-run / jobs / wait-job / agentq-sync).
# Dot-source it. Registry = <coord>/jobs/<id>.json, <coord> = $env:AGENTQ_HOME or ~/.codai/coord, so the
# agentq-sync daemon mirrors it next to tickets/leases. Every write is mutex-guarded and atomic.
# Function names are prefixed (Job*) so dot-sourcing never shadows a caller's own helpers.

function Get-JobCoordRoot { if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path (Join-Path $HOME '.codai') 'coord' } }
function Get-JobDir {
  $d = Join-Path (Get-JobCoordRoot) 'jobs'
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  $d
}
function Get-JobFile([string]$id) { Join-Path (Get-JobDir) ("$id.json") }
function Get-JobIso([datetime]$d) { $d.ToUniversalTime().ToString('o') }
function ConvertTo-JobUtc($s) {
  if ($null -eq $s -or "$s" -eq '') { return $null }
  if ($s -is [datetime]) { return $s.ToUniversalTime() }
  if ($s -is [datetimeoffset]) { return $s.UtcDateTime }
  # TOLERANT (2026-12-01): a malformed timestamp in the registry - a stash stamp `20261123-045110`, a
  # truncated time - used to abort the whole READ verb with "String '...' was not recognized as a valid
  # DateTime" at the Parse below (`jobs list`/`show`, the `jobs reap`/`orphans` reconcile, and the
  # agentq-sync mirror). A read verb must survive one bad row, so an unparseable value reads as UNKNOWN
  # ($null): the job is still LISTED, it is simply not aged against a cut. Never fatal.
  try { [DateTimeOffset]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { $null }
}
function New-JobId { '{0}-{1}' -f [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 4) }

function Invoke-JobLocked([string]$id, [scriptblock]$body) {
  $m = [Threading.Mutex]::new($false, "Global\agentq-job-$($id -replace '[^A-Za-z0-9_-]', '_')$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  $got = $false
  try {
    try { $got = $m.WaitOne(10000) } catch [Threading.AbandonedMutexException] { $got = $true }
    & $body
  } finally { if ($got) { try { $m.ReleaseMutex() } catch {} }; $m.Dispose() }
}
function Read-Job([string]$id) {
  $f = Get-JobFile $id
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  for ($i = 0; $i -lt 5; $i++) {
    try { return (Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String) } catch { Start-Sleep -Milliseconds 60 }
  }
  $null
}
function Write-JobRaw([hashtable]$job) {
  # The label is display-only and the hub schema caps it at 200 (`agentqJobSchema.label`). A 220-char
  # label from a `run-all -Only <long list>` job rejected the WHOLE hub push with HTTP 400 and, because
  # the journal offset only advances on a successful push, the same row kept re-sending itself and froze
  # the mirror for hours (2026-11-22 16:57Z -> 22:33Z). Clamp at the one place every record passes through.
  if ($job['label'] -is [string] -and $job['label'].Length -gt 200) { $job['label'] = $job['label'].Substring(0, 200) }
  # expectedMin is a nullable INT in the hub schema (nullableInt(0, 100_000)): a fractional value from
  # 'job-start -ExpectedMin 0.1' 400s the whole push. Keep the record integral (a sub-minute estimate -> 1).
  $em = $job['expectedMin']
  if ($em -is [double] -or $em -is [decimal] -or $em -is [single]) { $job['expectedMin'] = [int][Math]::Ceiling([double]$em) }
  $f = Get-JobFile $job.id
  [IO.File]::WriteAllText("$f.tmp", ($job | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move("$f.tmp", $f, $true)
}
function Save-Job([hashtable]$job) { Invoke-JobLocked $job.id { Write-JobRaw $job } }
# Read-modify-write under the job mutex (job-start writes pid while job-run may already be finishing).
function Update-Job([string]$id, [hashtable]$set) {
  Invoke-JobLocked $id {
    $j = Read-Job $id
    if (-not $j) { $j = @{ id = $id } }
    foreach ($k in $set.Keys) { $j[$k] = $set[$k] }
    Write-JobRaw $j
  }
}
# Parsed jobs are cached per file (mtime ticks + length) for the life of the dot-sourcing process: the
# resident agentq-sync loop re-read and re-parsed all ~600 registry files twice per 15 s tick (reap +
# mirror), ~8 s CPU per tick = 0.6 of a core forever (2026-11-20). Writes are atomic renames, so a changed
# job always changes the stamp. Callers get a shallow clone, so mutating a returned job never poisons the cache.
$script:JobParseCache = @{}
$script:JobRowCache = @{}
function Get-AllJobs {
  $files = @([IO.DirectoryInfo]::new((Get-JobDir)).GetFiles('*.json') | Sort-Object Name)
  $seen = [Collections.Generic.HashSet[string]]::new()
  $out = [Collections.Generic.List[object]]::new()
  foreach ($f in $files) {
    # A dot-leading name in this directory is never a job row: Win32 globbing matches it against
    # `*.json` (the first cursor version, `.seen-<session>.json`, would have parsed as a job whose only
    # field is `seenAt` and leaked into `jobs list` and the hub mirror), and neither editor swap files
    # nor future bookmarks may show up as jobs.
    if ($f.Name.StartsWith('.')) { continue }
    $k = $f.FullName; [void]$seen.Add($k)
    $stamp = "$($f.LastWriteTimeUtc.Ticks):$($f.Length)"
    $c = $script:JobParseCache[$k]
    if (-not $c -or $c.stamp -ne $stamp) {
      $j = Read-Job $f.BaseName
      if (-not $j) { $script:JobParseCache.Remove($k); continue }
      $c = @{ stamp = $stamp; job = $j }
      $script:JobParseCache[$k] = $c
    }
    $out.Add($c.job.Clone())
  }
  foreach ($k in @($script:JobParseCache.Keys)) { if (-not $seen.Contains($k)) { $script:JobParseCache.Remove($k) } }
  @($out)
}

# Same process as recorded? pidStart = StartTime UTC ticks; PIDs are recycled.
function Test-JobPidAlive([int]$procId, $startTicks) {
  if ($procId -le 0) { return $false }
  try { $p = Get-Process -Id $procId -ErrorAction Stop } catch { return $false }
  if ($startTicks) {
    try { return ([math]::Abs($p.StartTime.ToUniversalTime().Ticks - [long]$startTicks) -lt 30000000) } catch { return $true }
  }
  $true
}

# ---- why a job died (2026-12-26, ADR 0026) ---------------------------------------------------------
# `dead` = the runner pid is gone and its log has no EXIT line. That used to lump together a job killed WITH ITS
# AGENT HOST, a machine reboot, a crash or OOM and a manual Stop-Process. Measured 2026-12-26: every tool-call
# shell of the Copilot app runs in its OWN kill-on-close Windows job object, held by the session's copilot.exe
# (breakaway not allowed), and a job-start runner stays in it - so an app restart, or the app shutting down ONE
# session, kills every job that session started. Two KI-36 jobs died that way at the 05:58Z restart and read as
# plain `dead`. job-start now records the host (pid + start), the job-object scope and the boot time, and the
# cause is named from that evidence. The STATE stays `dead`: the hub accepts exactly six states.
# Keep this list equal to $script:AgentHostNames in agentq.ps1 (test-jobs.ps1 pins the parity).
$script:JobHostNamesDefault = @('copilot', 'claude', 'codex', 'Code', 'Code - Insiders', 'cursor', 'windsurf', 'copilotapphost')
function Get-JobHostNames {
  if ($env:AGENTQ_JOB_HOST_NAMES) { return @("$env:AGENTQ_JOB_HOST_NAMES" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
  $script:JobHostNamesDefault
}
# The machine's boot time (UTC). AGENTQ_JOB_BOOT_AT (ISO-8601) overrides it for the suites.
function Get-JobBootUtc {
  if ($env:AGENTQ_JOB_BOOT_AT) { $b = ConvertTo-JobUtc $env:AGENTQ_JOB_BOOT_AT; if ($b) { return $b } }
  [DateTime]::UtcNow.AddMilliseconds(-[double][Environment]::TickCount64)
}
# This process's Windows job-object scope: 'kill-on-close' (whoever holds the job kills it on close), 'job' (in a
# job without that limit), 'none', or 'unknown' when the query is unavailable. Read-only.
function Get-JobObjectScope {
  try {
    if (-not ('AqJobObjectQuery' -as [type])) {
      Add-Type -ErrorAction Stop -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class AqJobObjectQuery {
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int length, IntPtr returnLength);
  public static string Scope() {
    bool inJob;
    if (!IsProcessInJob(GetCurrentProcess(), IntPtr.Zero, out inJob)) return "unknown";
    if (!inJob) return "none";
    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION (class 9): 144 bytes on x64, 112 on x86; LimitFlags is the DWORD at 16.
    int size = IntPtr.Size == 8 ? 144 : 112;
    IntPtr buf = Marshal.AllocHGlobal(size);
    try {
      if (!QueryInformationJobObject(IntPtr.Zero, 9, buf, size, IntPtr.Zero)) return "job";
      uint flags = (uint)Marshal.ReadInt32(buf, 16);
      return (flags & 0x2000) != 0 ? "kill-on-close" : "job";
    } finally { Marshal.FreeHGlobal(buf); }
  }
}
'@
    }
    [AqJobObjectQuery]::Scope()
  } catch { 'unknown' }
}
# What job-start records about the agent host: the nearest ANCESTOR (never the caller itself) whose image is an
# agent host, its start time, the job-object scope and the boot time. hostPid 0 = no host in the ancestry.
function Get-JobHostInfo([int]$FromPid = $PID) {
  $names = @(Get-JobHostNames)
  $info = [ordered]@{ hostPid = 0; hostStart = $null; hostName = $null; jobScope = (Get-JobObjectScope); bootAt = (Get-JobIso (Get-JobBootUtc)) }
  try {
    $p = (Get-Process -Id $FromPid -ErrorAction Stop).Parent
    for ($i = 0; $i -lt 16 -and $p; $i++) {
      if ($names -contains $p.ProcessName) {
        $info.hostPid = $p.Id; $info.hostName = $p.ProcessName
        try { $info.hostStart = $p.StartTime.ToUniversalTime().Ticks } catch { }
        break
      }
      $p = $p.Parent
    }
  } catch { }
  $info
}
# Live processes with one of the host image names, with their start time (UTC).
function Get-JobLiveHosts([string[]]$Names) {
  @(foreach ($p in @(Get-Process -Name $Names -ErrorAction SilentlyContinue)) {
      $st = $null; try { $st = $p.StartTime.ToUniversalTime() } catch { }
      if ($st) { [pscustomobject]@{ id = $p.Id; name = $p.ProcessName; start = $st } }
    })
}
# Why a job whose runner is gone WITHOUT an EXIT line died. Returns @{ cause; evidence }:
#   host-reboot         the machine booted after the job started
#   host-exit           its recorded agent host (pid + start time) is gone: it was killed with its host
#   host-exit-inferred  an older record with no host fields, and every live agent host started after the job's
#                       last output: it most likely died with the host that owned it
#   unknown             anything else (a crash, OOM or a manual kill)
function Get-JobDeathCause([hashtable]$j, $lastOut = $null) {
  $started = ConvertTo-JobUtc $j['startedAt']
  $boot = Get-JobBootUtc
  if ($started -and $boot -gt $started.AddMinutes(1)) {
    return [ordered]@{ cause = 'host-reboot'; evidence = "the machine booted at $($boot.ToString('yyyy-MM-ddTHH:mm:ss'))Z, after the job started at $($started.ToString('yyyy-MM-ddTHH:mm:ss'))Z" }
  }
  $quiet = if ($lastOut) { ([datetime]$lastOut).ToUniversalTime() } elseif ($started) { $started } else { $null }
  $hp = 0; try { $hp = [int]$j['hostPid'] } catch { }
  if ($hp -gt 0) {
    $hn = "$($j['hostName'])"
    if (Test-JobPidAlive $hp $j['hostStart']) {
      return [ordered]@{ cause = 'unknown'; evidence = "the runner is gone without an EXIT line while its agent host $hn $hp is still alive (a crash, OOM or a manual kill)" }
    }
    $ev = "its agent host $hn $hp exited, and the job died with it"
    if ($hn -and $quiet) {
      $newer = @(Get-JobLiveHosts @($hn) | Where-Object { $_.start -gt $quiet } | Sort-Object start | Select-Object -First 1)
      if ($newer.Count) { $ev += "; a new $hn started at $($newer[0].start.ToString('HH:mm:ss'))Z (the app or the session restarted)" }
    }
    if ("$($j['jobScope'])" -eq 'kill-on-close') { $ev += "; the job ran inside its host's kill-on-close job object" }
    return [ordered]@{ cause = 'host-exit'; evidence = $ev }
  }
  if ($quiet) {
    $live = @(Get-JobLiveHosts @(Get-JobHostNames))
    if ($live.Count -and -not @($live | Where-Object { $_.start -le $quiet }).Count) {
      $first = @($live | Sort-Object start)[0]
      return [ordered]@{ cause = 'host-exit-inferred'; evidence = "no host was recorded (an older job); every live agent host started after the job's last output at $($quiet.ToString('HH:mm:ss'))Z (the oldest, $($first.name) $($first.id), at $($first.start.ToString('HH:mm:ss'))Z), so it most likely died with the host that owned it" }
    }
  }
  [ordered]@{ cause = 'unknown'; evidence = 'the runner is gone without an EXIT line (a crash, OOM, a manual kill, or a host this record cannot name)' }
}
# A host death is not a verdict on the work: the agent should re-run it.
function Test-JobHostCause([string]$cause) { $cause -in 'host-reboot', 'host-exit', 'host-exit-inferred' }
# One journal line, with agentq's journal protocol (the mutex name and retries of Write-Journal in agentq.ps1;
# `ts` is ISO-8601 UTC, always). $true only when the line is on disk.
function Write-JobJournalEvent([hashtable]$Event) {
  try {
    $e = [ordered]@{}
    foreach ($k in $Event.Keys) { $e[$k] = $Event[$k] }
    $e['ts'] = [DateTime]::UtcNow.ToString('o')
    if (-not $e.Contains('session')) { $e['session'] = if ($env:AGENTQ_SESSION) { "$env:AGENTQ_SESSION" } else { 'jobs' } }
    $e['pid'] = $PID
    $line = ($e | ConvertTo-Json -Compress -Depth 6)
    $root = Get-JobCoordRoot
    $sys = if ($env:AGENTQ_SYSTEM_HOME) { $env:AGENTQ_SYSTEM_HOME } elseif (-not $IsWindows -and -not $env:AGENTQ_HOME -and (Test-Path -LiteralPath '/var/lib/agentq/system.json')) { '/var/lib/agentq' } else { $root }
    if (-not (Test-Path -LiteralPath $sys)) { New-Item -ItemType Directory -Force -Path $sys | Out-Null }
    $path = Join-Path $sys 'journal.jsonl'
    $m = $null; $got = $false
    try { $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })") } catch { $m = $null }
    if ($m) { try { $got = $m.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $got = $true } catch { $got = $false } }
    try {
      $enc = [Text.UTF8Encoding]::new($false)
      for ($i = 1; $i -le 25; $i++) {
        try { [IO.File]::AppendAllText($path, $line + "`n", $enc); return $true } catch { Start-Sleep -Milliseconds ([Math]::Min(25 * $i, 200)) }
      }
      return $false
    } finally { if ($m) { if ($got) { try { $m.ReleaseMutex() } catch { } }; $m.Dispose() } }
  } catch { return $false }
}
# The reapers' one write (agentq-sync, `jobs reap`, `jobs orphans -Kill`) for a running/starting job whose runner is
# gone: the EXIT line in its log still decides done/failed (the job finished; only its last registry write was
# lost), otherwise it is `dead` with its cause, and ONE `job-dead` journal line names that cause. The reapers only
# act on a running/starting row, so a job is journalled once. Returns the stored state.
function Set-JobDead([hashtable]$j, [string]$by) {
  $log = "$($j['log'])"
  $now = Get-JobIso ([DateTime]::UtcNow)
  $le = if ($log) { Get-JobLogExit $log } else { $null }
  if ($null -ne $le) {
    $st = if ($le -eq 0) { 'done' } else { 'failed' }
    Update-Job $j['id'] @{ state = $st; exitCode = $le; endedAt = $now; reapedBy = $by }
    return $st
  }
  $lastOut = if ($log -and (Test-Path -LiteralPath $log)) { (Get-Item -LiteralPath $log).LastWriteTimeUtc } else { $null }
  $dc = Get-JobDeathCause $j $lastOut
  Update-Job $j['id'] @{ state = 'dead'; endedAt = $now; reapedBy = $by; deadCause = $dc.cause; deadEvidence = $dc.evidence }
  $null = Write-JobJournalEvent ([ordered]@{
      event = 'job-dead'; resource = "job:$($j['id'])"; job = "$($j['id'])"; label = "$($j['label'])"; repo = "$($j['repo'])"
      cause = $dc.cause; evidence = $dc.evidence; startedAt = "$($j['startedAt'])"
      lastOutputAt = $(if ($lastOut) { Get-JobIso $lastOut } else { $null }); by = $by
    })
  'dead'
}

function Open-JobShared([string]$path) {
  [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
}
function Get-JobLogSize([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return -1L }
  try { $fs = Open-JobShared $path; try { $fs.Length } finally { $fs.Dispose() } } catch { (Get-Item -LiteralPath $path).Length }
}
# Bytes [from, end) decoded as UTF-8 (a locked log is still readable: FileShare.ReadWrite).
function Read-JobLogFrom([string]$path, [long]$from) {
  if (-not (Test-Path -LiteralPath $path)) { return @{ text = ''; end = $from } }
  $fs = Open-JobShared $path
  try {
    if ($from -gt $fs.Length) { $from = 0 }
    $fs.Position = $from
    $n = [int][math]::Min($fs.Length - $from, 64MB)
    $buf = [byte[]]::new($n); $read = 0
    while ($read -lt $n) { $r = $fs.Read($buf, $read, $n - $read); if ($r -le 0) { break }; $read += $r }
    @{ text = [Text.Encoding]::UTF8.GetString($buf, 0, $read); end = $from + $read }
  } finally { $fs.Dispose() }
}
function Read-JobTail([string]$path, [int]$lines = 30) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return @() }
  $size = Get-JobLogSize $path
  $from = [math]::Max(0L, $size - 65536)
  $t = (Read-JobLogFrom $path $from).text
  $all = @($t -split "`r?`n")
  if ($all.Count -and $all[-1] -eq '') { $all = @($all | Select-Object -First ($all.Count - 1)) }
  @($all | Select-Object -Last $lines)
}
function Get-JobLogExit([string]$path) {
  $tail = Read-JobTail $path 20
  $hit = @($tail | Where-Object { $_ -match '^EXIT=(-?\d+)\s*$' } | Select-Object -Last 1)
  if ($hit.Count -and $hit[0] -match '^EXIT=(-?\d+)') { return [int]$Matches[1] }
  $null
}

# Computed view: state running|suspect|done|failed|killed|dead + runtime/lastOutput.
function Get-JobView([hashtable]$j, [double]$stallMin = 5) {
  $now = [DateTime]::UtcNow
  $started = ConvertTo-JobUtc $j['startedAt']
  $ended = ConvertTo-JobUtc $j['endedAt']
  $log = "$($j['log'])"
  $lastOut = $null
  if ($log -and (Test-Path -LiteralPath $log)) { $lastOut = (Get-Item -LiteralPath $log).LastWriteTimeUtc }
  $state = "$($j['state'])"
  $exit = $j['exitCode']
  $deadCause = $null; $deadEvidence = $null
  if ($state -in 'running', 'starting') {
    $alive = Test-JobPidAlive ([int]$j['pid']) $j['pidStart']
    if (-not $alive) {
      $le = Get-JobLogExit $log
      if ($null -ne $le) { $exit = $le; $state = $(if ($le -eq 0) { 'done' } else { 'failed' }) }
      elseif ($state -eq 'starting' -and $started -and ($now - $started).TotalSeconds -lt 30) { $state = 'starting' }
      else {
        $state = 'dead'
        # ADR 0026: name the cause from the evidence job-start recorded (computed only for a job that just died;
        # a STORED dead row carries the cause its reaper wrote, so old rows are never re-judged on every read).
        $dc = Get-JobDeathCause $j $lastOut; $deadCause = $dc.cause; $deadEvidence = $dc.evidence
      }
    } else {
      $exp = [double]$j['expectedMin']
      $runMin = if ($started) { ($now - $started).TotalMinutes } else { 0 }
      $quietMin = if ($lastOut) { ($now - $lastOut).TotalMinutes } elseif ($started) { $runMin } else { 0 }
      $state = if (($exp -gt 0 -and $runMin -gt 2 * $exp) -or $quietMin -gt $stallMin) { 'suspect' } else { 'running' }
    }
  } elseif ($state -eq 'dead') { $deadCause = $j['deadCause']; $deadEvidence = $j['deadEvidence'] }
  # A stored state outside this vocabulary - a hand-written 'stopped' in jobs/*.json, an older tool's
  # name - used to flow out verbatim. agentq-sync pushes jobs[].state into the gateway's
  # agentqPushSchema, which accepts exactly these six and rejects the WHOLE push with HTTP 400; the
  # sync offset only advances on success, so those rows re-sent forever and the hub mirror stayed dead
  # for 24 h on 2026-11-24/25 over five 'stopped' rows (gateway body: jobs[].state "Invalid option:
  # expected one of running|done|failed|killed|suspect|dead"). Normalise from the evidence already in
  # the row: 'starting' is a live job (the gateway's name for it is 'running'); a recorded, real exit
  # code decides done/failed; anything else never produced an outcome, and 'killed' still shows up as
  # needing attention in the hub, where a wrong 'done' would hide it.
  if ($state -eq 'starting') { $state = 'running' }
  elseif ($state -notin 'running', 'suspect', 'done', 'failed', 'killed', 'dead') {
    $state = if ($null -ne $exit -and [int]$exit -ge 0) { if ([int]$exit -eq 0) { 'done' } else { 'failed' } } else { 'killed' }
  }
  $endFor = if ($ended) { $ended } elseif ($state -in 'running', 'suspect', 'starting') { $now } elseif ($lastOut) { $lastOut } else { $now }
  [ordered]@{
    id = "$($j['id'])"; label = "$($j['label'])"; state = $state; exitCode = $exit
    runtimeMin = $(if ($started) { [math]::Round(($endFor - $started).TotalMinutes, 1) } else { $null })
    expectedMin = $j['expectedMin']; lastOutputAt = $(if ($lastOut) { Get-JobIso $lastOut } else { $null })
    lastOutputAgeMin = $(if ($lastOut) { [math]::Round(($now - $lastOut).TotalMinutes, 1) } else { $null })
    log = $log; pid = $j['pid']; startedAt = $j['startedAt']; endedAt = $j['endedAt']
    deadCause = $deadCause; deadEvidence = $deadEvidence
  }
}

# Process table once (pid -> object) + children map; used for trees and ancestry walks.
function Get-JobProcTable {
  $all = @(if ($IsWindows) { Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, CommandLine, KernelModeTime, UserModeTime, WorkingSetSize, CreationDate -ErrorAction SilentlyContinue }
  else {
    # same field names as Win32_Process (times in 100 ns units) so every reader stays OS-agnostic
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
        $pp = try { [int]$_.Parent.Id } catch { 0 }
        $k = try { [double]$_.PrivilegedProcessorTime.Ticks } catch { 0 }; $u = try { [double]$_.UserProcessorTime.Ticks } catch { 0 }
        [pscustomobject]@{ ProcessId = $_.Id; ParentProcessId = $pp; Name = $_.ProcessName; CommandLine = $_.CommandLine; KernelModeTime = $k; UserModeTime = $u; WorkingSetSize = $_.WorkingSet64; CreationDate = $(try { $_.StartTime } catch { $null }) }
      }
  })
  $byId = @{}; $kids = @{}
  foreach ($p in $all) {
    $byId[[int]$p.ProcessId] = $p
    $pp = [int]$p.ParentProcessId
    if (-not $kids.ContainsKey($pp)) { $kids[$pp] = [Collections.Generic.List[object]]::new() }
    $kids[$pp].Add($p)
  }
  @{ byId = $byId; kids = $kids }
}
function Get-JobDescendants([int]$root, $table) {
  $out = [Collections.Generic.List[object]]::new()
  $stack = [Collections.Generic.Stack[object]]::new(); $stack.Push(@($root, 0)); $seen = @{}
  while ($stack.Count) {
    $e = $stack.Pop(); $id = [int]$e[0]; $depth = [int]$e[1]
    if ($seen.ContainsKey($id)) { continue }; $seen[$id] = 1
    $p = $table.byId[$id]
    if ($p) { $out.Add([pscustomobject]@{ depth = $depth; proc = $p }) }
    if ($table.kids.ContainsKey($id)) { foreach ($c in $table.kids[$id]) { if ([int]$c.ProcessId -ne $id) { $stack.Push(@([int]$c.ProcessId, ($depth + 1))) } } }
  }
  $out
}
function Format-JobTree([int]$root) {
  $t = Get-JobProcTable
  if (-not $t.byId.ContainsKey($root)) { return @("  (pid $root is not running)") }
  @(Get-JobDescendants $root $t | ForEach-Object {
      $p = $_.proc
      $cpu = [math]::Round(([double]$p.KernelModeTime + [double]$p.UserModeTime) / 1e7, 1)
      $ws = [math]::Round([double]$p.WorkingSetSize / 1MB)
      $cl = "$($p.CommandLine)"; if ($cl.Length -gt 140) { $cl = $cl.Substring(0, 140) + '...' }
      [string]::Format([Globalization.CultureInfo]::InvariantCulture, '  {0}{1} {2} cpu={3}s ws={4}MB  {5}', ('  ' * $_.depth), $p.ProcessId, $p.Name, $cpu, $ws, $cl)
    })
}

# Liveness probe for a background job: the SUM of `.CPU` (seconds) over the process and its
# descendants, from `Get-Process` ONLY. Used by wait-job to tell a silent-but-working job (a child that
# buffers its stdout, a detached watcher, a node/pwsh child that prints nothing for minutes) from a
# genuinely wedged one -- a flat log is not proof of a stall (measured false STALLED in ~23 % of
# sessions). Deliberately NOT CIM/WMI: `Win32_Process` KernelModeTime/UserModeTime are FROZEN on this
# machine (run-build.ps1's CPU probe documents the trap), and `.Parent` is present on `Get-Process`
# objects, so the parent map needs no CIM at all. Returns the sum (a [double], >= 0) or $null when the
# root pid is already gone, so a caller can tell "no process" from "0 cpu" and never treats a missing
# pid as a reading. One full `Get-Process` sweep per call -- call it at most once per stall window, not
# per tick.
function Get-JobTreeCpuSeconds([int]$ProcId) {
  if ($ProcId -le 0) { return $null }
  $all = @(Get-Process -ErrorAction SilentlyContinue)
  if (-not $all) { return $null }
  $byId = @{}; $kids = @{}
  foreach ($x in $all) {
    $xid = [int]$x.Id
    $byId[$xid] = $x
    try { $par = $x.Parent; if ($par) { $parId = [int]$par.Id; if (-not $kids.ContainsKey($parId)) { $kids[$parId] = [Collections.Generic.List[int]]::new() }; $kids[$parId].Add($xid) } } catch { }
  }
  if (-not $byId.ContainsKey($ProcId)) { return $null }
  $sum = 0.0; $seen = @{}; $frontier = @($ProcId)
  for ($d = 0; $d -lt 6 -and $frontier.Count -gt 0; $d++) {
    $next = @()
    foreach ($id in $frontier) {
      if ($seen.ContainsKey($id)) { continue }
      $seen[$id] = $true
      if ($byId.ContainsKey($id)) {
        try { $sum += [double]$byId[$id].CPU } catch { }
        if ($kids.ContainsKey($id)) { $next += $kids[$id] }
      }
    }
    $frontier = $next
  }
  return $sum
}

# Shape mirrored to the hub (contract: id,label,command,cwd,repo,host,placement,pid,state,exitCode,
# expectedMin,startedAt,endedAt,lastOutputAt,log). command <= 500 chars; never env values.
# placement = `cloud:<ws>` | `local` | `` and is written by the job that ran, never inferred: an empty
# value means unknown, so it must NOT be read as local, or a job that ran on a cloud workspace becomes
# indistinguishable from one that ran here (which is what /ops/agentq could not tell apart).
# The mirror is a WINDOW, not an archive: a 7-day backlog reached ~3000 rows on this machine and the
# gateway's schema rejected the WHOLE push (400 jobs>500) for a full day (2026-11-13), so the hub
# mirrored nothing. Keep every non-terminal job (the ones the hub can act on) and the newest
# terminal ones up to -max.
function Get-JobsForSync([int]$days = 7, [int]$max = 500) {
  $cut = [DateTime]::UtcNow.AddDays(-$days)
  $rows = [Collections.Generic.List[object]]::new()
  $keep = @{}
  foreach ($j in Get-AllJobs) {
    $st = ConvertTo-JobUtc $j['startedAt']
    if ($st -and $st -lt $cut) { continue }
    # A terminal job's view is fixed (no pid probe, log no longer written), so reuse it.
    $terminal = "$($j['state'])" -notin 'running', 'starting'
    $ck = "$($j['id'])|$($j['state'])|$($j['endedAt'])|$($j['exitCode'])|$($j['log'])"
    if ($terminal -and $script:JobRowCache.ContainsKey($ck)) { $rows.Add($script:JobRowCache[$ck]); $keep[$ck] = $script:JobRowCache[$ck]; continue }
    $v = Get-JobView $j
    $cmd = "$($j['command'])"; if ($cmd.Length -gt 500) { $cmd = $cmd.Substring(0, 500) }
    $entry = [pscustomobject]@{
      active  = ($v.state -in 'running', 'suspect', 'starting')
      started = $(if ($st) { $st } else { [DateTime]::MinValue })
      row     = [ordered]@{
        id = "$($j['id'])"; label = "$($j['label'])"; command = $cmd; cwd = "$($j['cwd'])"; repo = "$($j['repo'])"; host = "$($j['host'])"
        placement = "$($j['placement'])"; pid = [int]$j['pid']; state = $v.state; exitCode = $v.exitCode; expectedMin = $j['expectedMin']
        startedAt = $j['startedAt']; endedAt = $j['endedAt']; lastOutputAt = $v.lastOutputAt; log = "$($j['log'])"
      }
    }
    $rows.Add($entry)
    if ($terminal) { $keep[$ck] = $entry }
  }
  $script:JobRowCache = $keep
  $ordered = @($rows | Sort-Object -Property @{ Expression = 'active'; Descending = $true }, @{ Expression = 'started'; Descending = $true })
  if ($max -gt 0 -and $ordered.Count -gt $max) { $ordered = @($ordered[0..($max - 1)]) }
  @($ordered | ForEach-Object { $_.row })
}

# ---- prewarm hint (2026-11-25) ---------------------------------------------------------------------
# A cloud job submitted while its workspace is suspended pays the ~41 s `gcloud resume` at the worst
# moment: while an agent is already blocked on the queue, and with no warning anywhere in the job list.
# `jobs list` and `wait-job` are where an agent looks at cloud work just before submitting, so both print
# one line about it. Silent while the workspace is RUNNING - a hint that fires when everything is healthy
# is a hint agents learn to skip, and that silence is what makes the SUSPENDED case readable.
# One `gcloud describe` per workspace per 5 minutes, cached in the file the prewarm tool itself writes, so
# the two never hold different opinions about the same machine. No config or no gcloud on PATH = silent.
function Get-JobPrewarmConfig {
  $path = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
  $map = @{}; $reg = @{}
  try {
    if (Test-Path -LiteralPath $path) {
      $c = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
      if ($c.PSObject.Properties['cloudWorkspaces']) {
        foreach ($p in $c.cloudWorkspaces.PSObject.Properties) { $map["$($p.Name)"] = "$($p.Value)" }
      }
      if ($c.PSObject.Properties['cloudRegistry']) {
        foreach ($p in $c.cloudRegistry.PSObject.Properties) {
          $pv = $p.Value
          $reg["$($p.Name)"] = @{ project = "$($pv.project)"; zone = "$($pv.zone)" }
        }
      }
    }
  } catch { }
  @{ workspaces = $map; registry = $reg }
}
function Get-JobPrewarmVmStatus([string]$ws) {
  if (-not $ws) { return $null }
  $f = Join-Path (Join-Path (Get-JobCoordRoot) 'prewarm') "vmstate-$ws.json"
  $nowSec = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  # CACHE ONLY - see Get-PrewarmVmStatus in agentq.ps1 for the measurement behind this: a live
  # `gcloud instances describe` on this path made one suite run take 6 minutes instead of 52 seconds
  # (2026-11-25). prewarm-cloud.ps1 rewrites the file for every workspace on each tick; anything older
  # than 30 minutes is unknown, and unknown prints nothing.
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try {
    $c = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
    $pa = $c.PSObject.Properties['atSec']; $ps = $c.PSObject.Properties['status']
    # StrictMode 3 makes a missing property an error, hence the property bag rather than $c.atSec.
    if ($pa -and $ps -and "$($ps.Value)" -and ($nowSec - [int64]$pa.Value) -lt 1800) { return "$($ps.Value)" }
  } catch { }
  $null
}
function Show-JobPrewarmHint([string]$repoName) {
  if (-not $repoName) { return }
  $ws = "$((Get-JobPrewarmConfig).workspaces[$repoName])"
  if (-not $ws) { return }
  if ((Get-JobPrewarmVmStatus $ws) -ne 'SUSPENDED') { return }
  Write-Output ''
  Write-Output "note: ws-$ws (where $repoName runs in the cloud) is SUSPENDED - the next cloud job pays ~41 s"
  Write-Output "      to resume it. Warm it now: agentq prewarm -Ws $ws"
}

# "Jobs finished recently" notice support (2026-12-17). READ-ONLY BY DESIGN: `agentq status`/`log`/
# `metrics`/`since` are pinned read-only by test-status-readonly.ps1 (ADR 0009, OQ-007) - a "since your
# last check" cursor would have been a WRITE on a read verb, and on 2026-12-17 its first version
# failed exactly that gate. A stateless WINDOW replaces it: terminal jobs whose endedAt lies in the
# last -MaxAgeMin minutes are reported on every read until they age out (bounded, idempotent nagging),
# and this function writes NOTHING - not even a bookmark.
function Get-JobsFinishedRecently([int]$maxAgeMin = 45, [int]$max = 5) {
  # CODAI_JOBS_NOTICE_MIN tunes the window without a code change; a bad value is ignored.
  if ($env:CODAI_JOBS_NOTICE_MIN) { $v = 0; if ([int]::TryParse("$($env:CODAI_JOBS_NOTICE_MIN)", [ref]$v)) { $maxAgeMin = $v } }
  $maxAgeMin = [math]::Max(1, [math]::Min($maxAgeMin, 1440))
  # READ-ONLY, folder included: Get-JobDir CREATES the jobs directory, and the read-only gate diffs
  # the whole coord root down to "every folder" - so on a coord with no jobs dir yet (a fresh machine,
  # the gate's own fixture) this reader must return empty WITHOUT calling it. Measured 2026-12-17: the
  # gate failed on exactly `D \jobs` (present in the after-snapshot only) before this guard.
  $dir = Join-Path (Get-JobCoordRoot) 'jobs'
  if (-not (Test-Path -LiteralPath $dir)) { return @() }
  $cut = [DateTime]::UtcNow.AddMinutes(-$maxAgeMin)
  $out = [Collections.Generic.List[object]]::new()
  # STORED terminal states only (done|failed|killed|dead): the computed view is the job tools' business,
  # never a "finished" fact for a notice. `dead` joined 2026-12-26 (ADR 0026) with the cause its reaper
  # stored: a job killed with its agent host must reach the agent that started it, or it waits on nothing.
  foreach ($j in Get-AllJobs) {
    $st = "$($j['state'])"
    if ($st -notin 'done', 'failed', 'killed', 'dead') { continue }
    $end = ConvertTo-JobUtc $j['endedAt']
    if (-not $end -or $end -lt $cut) { continue }
    $started = ConvertTo-JobUtc $j['startedAt']
    $out.Add([pscustomobject]@{
        id         = "$($j['id'])"
        label      = "$($j['label'])"
        state      = $st
        exitCode   = $j['exitCode']
        endedAt    = Get-JobIso $end
        runtimeMin = $(if ($started) { [math]::Round(($end - $started).TotalMinutes, 1) } else { $null })
        cause      = $(if ($st -eq 'dead') { "$($j['deadCause'])" } else { '' })
        evidence   = $(if ($st -eq 'dead') { "$($j['deadEvidence'])" } else { '' })
      })
  }
  # endedAt is always Get-JobIso ('o' UTC), so a lexicographic sort IS the chronological one.
  # $max is clamped to >= 1 so a bad caller value cannot silently disable the notice.
  @($out | Sort-Object endedAt -Descending | Select-Object -First ([math]::Max(1, $max)))
}

# "jobs finished recently": a job that ended while the agent was not looking is reported at the next
# read the agent makes anyway (`agentq status`, and `since` through its Show-Status tail). Print-only:
# never throws, never fails the caller, and writes nothing to disk.
function Write-JobsFinishedNotice([int]$maxAgeMin = 45, [int]$max = 5) {
  $rows = @(Get-JobsFinishedRecently $maxAgeMin $max)
  if (-not $rows.Count) { return }
  # The effective window (after the env override) is what the header must name.
  if ($env:CODAI_JOBS_NOTICE_MIN) { $v = 0; if ([int]::TryParse("$($env:CODAI_JOBS_NOTICE_MIN)", [ref]$v)) { $maxAgeMin = $v } }
  $maxAgeMin = [math]::Max(1, [math]::Min($maxAgeMin, 1440))
  Write-Output ("jobs: {0} finished in the last {1} min (job_wait {2} for the verdict)" -f $rows.Count, $maxAgeMin, $rows[0].id)
  foreach ($r in $rows) {
    $ex = if ($null -ne $r.exitCode) { "$($r.exitCode)" } else { '-' }
    $rt = if ($null -ne $r.runtimeMin) { "$($r.runtimeMin)m" } else { '?' }
    $why = ''
    if ($r.state -eq 'dead' -and $r.cause) {
      $why = "  [$($r.cause)] $($r.evidence)$(if (Test-JobHostCause $r.cause) { ' - not a verdict on the work: re-run it' })"
    }
    Write-Output ("  {0} {1}({2}) '{3}' {4}{5}" -f $r.id, $r.state, $ex, $r.label, $rt, $why)
  }
}
