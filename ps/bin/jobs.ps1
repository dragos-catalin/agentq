<#
jobs — inspect and manage background jobs registered by job-start.ps1.

  jobs.ps1 list [-All] [-Json]   id, label, state, runtime, expected, last-output age, log
                                 (finished jobs older than 24 h hidden unless -All)
  jobs.ps1 show <id> [-Tail 30]  registry json + computed state + log tail
  jobs.ps1 kill <id> [<id>...]   taskkill /T /F each job's process tree; state killed.
                                 an id may be positional, named (-JobId <id> / -Id <id>), several at
                                 once, or one comma/space separated value
  jobs.ps1 prune [-Days 7]       delete finished/dead/killed entries older than -Days
  jobs.ps1 reap [-WhatIf] [-Json]  reconcile the registry: a job still `running`/`starting` whose pid is
                                 dead or was recycled is marked `dead` (+ endedAt, reapedBy). A live job is
                                 never touched. -WhatIf prints the changes without writing; -Json prints them
                                 as JSON. Fixes the `agentq doctor` dead-keeper FAIL rows.
  jobs.ps1 orphans [-Kill]       report pwsh/node/cmd processes running .copilot-tmp scripts or
                                 run-build/agentq whose ancestry has no live VS Code / copilot
                                 process, plus DEAD registry jobs. Reports only; -Kill kills the trees.

States: running | suspect (runtime > 2x expected, or log silent > 5 min) | done | failed | killed |
dead (process gone/recycled without an EXIT marker).
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1')

$Verb = 'list'; $Targets = [Collections.Generic.List[string]]::new(); $All = $false; $Json = $false; $Kill = $false; $WhatIf = $false; $Days = 7; $Tail = 30
# A job id may be given positionally (jobs.ps1 kill <id>), named (-JobId <id> / -Id <id>), several at
# once, or as one comma/space separated value. Every id lands in $Targets; the single-id verb (show)
# requires exactly one, the multi-id verb (kill) iterates them all.
function Add-JobTarget([string]$value) {
  foreach ($t in ("$value" -split '[,\s]+' | Where-Object { $_ -ne '' })) { [void]$script:Targets.Add($t) }
}
$argv = @($args); $i = 0
if ($argv.Count -and "$($argv[0])" -notlike '-*') { $Verb = "$($argv[0])".ToLowerInvariant(); $i = 1 }
while ($i -lt $argv.Count) {
  $a = "$($argv[$i])"
  switch ($a.TrimStart('-').ToLowerInvariant()) {
    'all' { $All = $true }
    'json' { $Json = $true }
    'kill' { $Kill = $true }
    'whatif' { $WhatIf = $true }
    'days' { $i++; if ($i -ge $argv.Count) { throw 'jobs: -Days needs a value' }; $Days = [double]$argv[$i] }
    'tail' { $i++; if ($i -ge $argv.Count) { throw 'jobs: -Tail needs a value' }; $Tail = [int]$argv[$i] }
    'id' { $i++; if ($i -ge $argv.Count) { throw 'jobs: -Id/-JobId needs a value' }; Add-JobTarget "$($argv[$i])" }
    'jobid' { $i++; if ($i -ge $argv.Count) { throw 'jobs: -Id/-JobId needs a value' }; Add-JobTarget "$($argv[$i])" }
    default {
      if ($a -notlike '-*') { Add-JobTarget $a }
      else { throw "jobs: unknown argument '$a' (accepted: -All, -Json, -Kill, -WhatIf, -Days <n>, -Tail <n>, -Id <id>, -JobId <id>)" }
    }
  }
  $i++
}

function Show-List {
  $cut = [DateTime]::UtcNow.AddHours(-24)
  $cloudRepos = @()
  $views = @(foreach ($j in Get-AllJobs) {
      $v = Get-JobView $j
      if ("$($j['repo'])" -and "$($j['placement'])" -like 'cloud:*') { $cloudRepos += "$($j['repo'])" }
      $end = ConvertTo-JobUtc $j['endedAt']; $st = ConvertTo-JobUtc $j['startedAt']
      $ref = if ($end) { $end } else { $st }
      if (-not $All -and $v.state -notin 'running', 'suspect', 'starting', 'dead' -and $ref -and $ref -lt $cut) { continue }
      $v
    })
  if ($Json) { ConvertTo-Json -InputObject @($views) -Depth 4; return }
  if (-not $views.Count) {
    Write-Output ('no jobs' + $(if (-not $All) { ' (finished > 24 h hidden; -All shows them)' }))
    if ($cloudRepos.Count) { Show-JobPrewarmHint (@($cloudRepos | Select-Object -Unique)[0]) }
    return
  }
  $views | ForEach-Object {
    [pscustomobject]@{
      id = $_.id; label = $_.label; state = $_.state.ToUpperInvariant() + $(if ($null -ne $_.exitCode -and $_.state -ne 'running') { "($($_.exitCode))" }) + $(if ($_.state -eq 'dead' -and $_.deadCause) { "[$($_.deadCause)]" })
      runMin = $_.runtimeMin; expMin = $_.expectedMin; quietMin = $_.lastOutputAgeMin; log = $_.log
    }
  } | Format-Table -AutoSize | Out-String -Width 260
  if ($cloudRepos.Count) { Show-JobPrewarmHint (@($cloudRepos | Select-Object -Unique)[0]) }
}

function Show-UnknownId([string]$id) {
  [Console]::Error.WriteLine("jobs: no job '$id' in $(Get-JobDir)")
  $live = @(Get-AllJobs | ForEach-Object { Get-JobView $_ } | Where-Object { $_.state -in 'running', 'suspect', 'starting' })
  if ($live.Count) {
    [Console]::Error.WriteLine('running jobs (kill -JobId <id>):')
    foreach ($v in $live) { [Console]::Error.WriteLine(("  {0}  {1}  ({2})" -f $v.id, $v.label, $v.state)) }
  } else { [Console]::Error.WriteLine('no running jobs; list every registered job with: jobs.ps1 list [-All]') }
}

function Get-Target {
  if (-not $script:Targets.Count) { throw "jobs ${Verb}: job id required" }
  if ($script:Targets.Count -gt 1) { throw "jobs ${Verb}: expected one job id, got $($script:Targets.Count) - use 'jobs kill' for several" }
  $j = Read-Job $script:Targets[0]
  if (-not $j) { Show-UnknownId $script:Targets[0]; exit 2 }
  $j
}

function Get-Targets {
  if (-not $script:Targets.Count) { throw "jobs ${Verb}: job id required" }
  foreach ($id in $script:Targets) {
    $j = Read-Job $id
    if (-not $j) { Show-UnknownId $id; exit 2 }
    $j
  }
}

function Show-Job {
  $j = Get-Target
  $v = Get-JobView $j
  if ($Json) { [ordered]@{ job = $j; view = $v; tail = @(Read-JobTail "$($j['log'])" $Tail) } | ConvertTo-Json -Depth 5; return }
  $j | ConvertTo-Json -Depth 5
  "computed: state=$($v.state) runtime=$($v.runtimeMin)m expected=$($v.expectedMin)m lastOutput=$($v.lastOutputAgeMin)m ago"
  if ($v.state -eq 'dead' -and $v.deadCause) { "cause: $($v.deadCause) - $($v.deadEvidence)$(if (Test-JobHostCause $v.deadCause) { ' - not a verdict on the work: re-run it' })" }
  "--- tail $Tail ($($j['log']))"
  Read-JobTail "$($j['log'])" $Tail | ForEach-Object { "  $_" }
}

function Stop-Tree([int]$procId) {
  $out = & taskkill.exe /T /F /PID $procId 2>&1
  @($out | ForEach-Object { "$_" })
}

# A kill that stops only the LOCAL waiter is not a kill. The devcloud run keeps holding its workspace
# (one runner per VM), so the next land queues behind it behind a job nobody wants - measured 2026-12-15:
# `jobs.ps1 kill` stopped the waiter and the abandoned run held ws-agentq for another 25 min while the
# relaunched land sat in the queue. The pool client prints `queued <id> on ws-<name>` in the job log, so
# the newest such line identifies the remote job; writing `jobs/<id>/cancel` makes the runner retire it
# (still queued) or kill its process tree (already running). Best-effort by design: a job with no cloud
# line is a purely local job, and a cancel that fails must never mask the kill the caller asked for.
function Stop-RemoteCloudJob([string]$LogPath) {
  try {
    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath)) { return }
    $hits = @(Select-String -LiteralPath $LogPath -Pattern 'queued ([0-9]{8}-[0-9]{6}-[0-9a-f]{6}) on ws-([a-z0-9-]+)' -AllMatches -ErrorAction SilentlyContinue)
    if (-not $hits.Count) { return }
    $last = $hits[$hits.Count - 1].Matches[$hits[$hits.Count - 1].Matches.Count - 1]
    $id = $last.Groups[1].Value; $ws = $last.Groups[2].Value
    $bucket = 'dragos-devcloud-devcloud-jobs'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "aq-cancel-$id.json"
    $body = @{ at = ([DateTime]::UtcNow.ToString('o')); by = "$env:COMPUTERNAME"; reason = 'jobs.ps1 kill' } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($tmp, $body)
    $out = & gcloud storage cp $tmp "gs://$bucket/jobs/$id/cancel" --quiet 2>&1
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ($LASTEXITCODE -eq 0) { "cancelled remote cloud job $id (ws-$ws)" }
    else { "remote cancel of $id failed (ws-$ws): $($out -join ' ')" }
  } catch { "remote cancel skipped: $($_.Exception.Message)" }
}

function Invoke-Kill {
  $targets = @(Get-Targets)   # resolve every id first, so a bad id aborts before killing anything
  foreach ($j in $targets) {
    $procId = [int]$j['pid']
    if (Test-JobPidAlive $procId $j['pidStart']) { Stop-Tree $procId | ForEach-Object { "  $_" } }
    else { "pid $procId is not running (or was recycled); marking killed" }
    Update-Job $j['id'] @{ state = 'killed'; endedAt = (Get-JobIso ([DateTime]::UtcNow)) }
    try { [IO.File]::AppendAllText("$($j['log'])", "KILLED by jobs.ps1 kill at $(Get-JobIso ([DateTime]::UtcNow))`n") } catch { }
    Stop-RemoteCloudJob $j['log'] | ForEach-Object { "  $_" }
    "killed $($j['id'])"
  }
}

function Invoke-Prune {
  $cut = [DateTime]::UtcNow.AddDays(-$Days); $n = 0
  foreach ($j in Get-AllJobs) {
    $v = Get-JobView $j
    if ($v.state -in 'running', 'suspect', 'starting') { continue }
    $end = ConvertTo-JobUtc $j['endedAt']; $st = ConvertTo-JobUtc $j['startedAt']
    $ref = if ($end) { $end } else { $st }
    if ($ref -and $ref -lt $cut) { Remove-Item -LiteralPath (Get-JobFile $j['id']) -Force; $n++ }
  }
  "pruned $n job(s) finished before $(Get-JobIso $cut)"
}

function Invoke-Orphans {
  $t = Get-JobProcTable
  $hostRx = '^(Code - Insiders|Code|copilot|copilot-language-server|claude)(\.exe)?$'
  $isTarget = { param($p) "$($p.Name)" -match '^(pwsh|powershell|node|cmd)\.exe$' -and "$($p.CommandLine)" -match '\.copilot-tmp|run-build|agentq|job-run\.ps1' }
  $rows = @()
  $reported = @{}
  # runners of registered jobs are managed (and shown) via the registry rows below
  $jobPids = @{}; foreach ($j in Get-AllJobs) { if ([int]$j['pid'] -gt 0) { $jobPids[[int]$j['pid']] = 1 } }
  foreach ($p in $t.byId.Values) {
    if ($p.ProcessId -eq $PID) { continue }
    if ($jobPids.ContainsKey([int]$p.ProcessId)) { continue }
    if (-not (& $isTarget $p)) { continue }
    # topmost target in its chain only (do not list every child of one orphan)
    $par = $t.byId[[int]$p.ParentProcessId]
    if ($par -and (& $isTarget $par)) { continue }
    $hasHost = $false; $seen = @{}; $cur = $p
    while ($cur -and -not $seen.ContainsKey([int]$cur.ProcessId)) {
      $seen[[int]$cur.ProcessId] = 1
      if ("$($cur.Name)" -match $hostRx) { $hasHost = $true; break }
      # Task Scheduler children (svchost ancestry) are daemons by design, not orphans
      if ("$($cur.Name)" -eq 'svchost.exe') { $hasHost = $true; break }
      $nxt = $t.byId[[int]$cur.ParentProcessId]
      # a recycled parent pid is newer than the child: not the real parent
      if ($nxt -and $nxt.CreationDate -and $cur.CreationDate -and $nxt.CreationDate -gt $cur.CreationDate) { break }
      $cur = $nxt
    }
    if ($hasHost) { continue }
    # scheduled tasks / wscript launchers are legitimately host-less: skip known daemons
    if ("$($p.CommandLine)" -match 'agentq-sync\.ps1|git-autosync|worktree-prune-task') { continue }
    $cl = "$($p.CommandLine)"; if ($cl.Length -gt 160) { $cl = $cl.Substring(0, 160) + '...' }
    $rows += [pscustomobject]@{ kind = 'process'; pid = [int]$p.ProcessId; name = $p.Name; started = "$($p.CreationDate)"; what = $cl }
    $reported[[int]$p.ProcessId] = 1
  }
  foreach ($j in Get-AllJobs) {
    $v = Get-JobView $j
    if ($v.state -eq 'dead') { $rows += [pscustomobject]@{ kind = 'job-dead'; pid = [int]$j['pid']; name = $j['id']; started = "$($j['startedAt'])"; what = "$($j['label']) -> $($j['log'])" } }
    elseif ($v.state -in 'running', 'suspect' -and -not (Test-JobPidAlive ([int]$j['ownerPid']) $null)) {
      $rows += [pscustomobject]@{ kind = 'job-ownerless'; pid = [int]$j['pid']; name = $j['id']; started = "$($j['startedAt'])"; what = "$($j['label']) (owner pid $($j['ownerPid']) gone; still $($v.state))" }
    }
  }
  if ($Json) { ConvertTo-Json -InputObject @($rows) -Depth 3; return }
  if (-not $rows.Count) { 'no orphans'; return }
  $rows | Format-Table -AutoSize | Out-String -Width 260
  if ($Kill) {
    foreach ($r in $rows | Where-Object kind -eq 'process') { "kill $($r.pid):"; Stop-Tree $r.pid | ForEach-Object { "  $_" } }
    foreach ($r in $rows | Where-Object kind -eq 'job-dead') {
      # Only a row still STORED as running/starting is reaped (and journalled once); an already-dead row is left alone.
      $jr = Read-Job $r.name
      if ($jr -and "$($jr['state'])" -in 'running', 'starting') { $null = Set-JobDead $jr 'jobs.ps1 orphans' }
    }
  } else { 'report only; re-run with -Kill to kill the listed process trees (check each first)' }
}

function Invoke-Reap {
  # Reconcile the registry with reality: a job still running/starting whose process is gone (or was
  # recycled - pid alive but a different start time) is dead. A LIVE job is never touched. This is the
  # repair for agentq doctor's dead-keeper FAIL rows.
  $rows = @()
  foreach ($j in Get-AllJobs) {
    $st = "$($j['state'])"
    if ($st -notin 'running', 'starting') { continue }
    if (Test-JobPidAlive ([int]$j['pid']) $j['pidStart']) { continue }
    $stored = if ($WhatIf) { '' } else { Set-JobDead $j 'jobs.ps1 reap' }
    $rows += [pscustomobject]@{ id = "$($j['id'])"; pid = [int]$j['pid']; state = $st; label = "$($j['label'])"; now = $stored }
  }
  if ($Json) { ConvertTo-Json -InputObject @($rows) -Depth 4; return }
  if (-not $rows.Count) { 'no stale jobs to reap'; return }
  foreach ($r in $rows) { "{0,-12} {1,-26} pid {2}  {3}{4}" -f $(if ($WhatIf) { '(would reap)' } else { 'reaped' }), $r.id, $r.pid, $r.label, $(if ($r.now -and $r.now -ne 'dead') { "  -> $($r.now) (its log has the EXIT line)" }) }
  "$(if ($WhatIf) { 'would mark' } else { 'marked' }) $($rows.Count) job(s) dead$(if (@($rows | Where-Object { $_.now -and $_.now -ne 'dead' }).Count) { ' or finished' })"
}

switch ($Verb) {
  'list' { Show-List }
  'show' { Show-Job }
  'kill' { Invoke-Kill }
  'prune' { Invoke-Prune }
  'orphans' { Invoke-Orphans }
  'reap' { Invoke-Reap }
  default { [Console]::Error.WriteLine("jobs: unknown verb '$Verb' (list|show|kill|prune|reap|orphans)"); exit 2 }
}
