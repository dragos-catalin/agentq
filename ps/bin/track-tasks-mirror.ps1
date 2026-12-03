# track-tasks-mirror.ps1 - publish the machine-local claimable-task store into the repo, on a timer.
#
# WHY THIS EXISTS (owner decision, 2026-11-29): "both, with a periodic sync". A claimable task lives
# canonically in the agentq state store (`$STATE/tasks/<id>.json`, where STATE = $env:AGENTQ_HOME or
# ~/.codai/coord) because that store is the ONE writer and its claim is atomic (an exclusive
# `open(...,'wx')` lock, see tools/track.mjs). A task ALSO travels with the repo, so a clone carries
# the work; that copy is this driver's job.
#
# DIRECTION IS ONE-WAY, ON PURPOSE. This script only EXPORTS (local -> repo). It never imports.
#   - `node tools/track.mjs import` IS the way back, and it is deliberately conservative: on an
#     owner divergence or when the LOCAL record is newer it keeps the local record and exits 1
#     (tools/track.mjs, cmdImport). So a repo copy can never silently overwrite live state.
#   - A periodic two-way sync would give the same record two writers, which is the failure mode this
#     whole design exists to avoid. A conflict is therefore a HUMAN decision: run `track import`,
#     read what it refuses, then reconcile by hand.
#
# The mirror is `.agentq/state.json` - the DEFAULT path of `track export`, and the path `track import`
# reads when given no -In. Do not invent a second location.
#
# USAGE
#   pwsh -NoProfile -File track-tasks-mirror.ps1              # export, commit iff it changed
#   pwsh -NoProfile -File track-tasks-mirror.ps1 -Check       # report drift only; write nothing
#   pwsh -NoProfile -File track-tasks-mirror.ps1 -NoCommit    # write the file, never commit
#   pwsh -NoProfile -File track-tasks-mirror.ps1 -Register    # install the 15-minute scheduled task
#   pwsh -NoProfile -File track-tasks-mirror.ps1 -Unregister  # remove it
#
# EXIT: 0 nothing to do, or committed; 2 a guard refused (not a checkout, no node, export failed, or the
#       branch has DIVERGED from origin/main); 3 the commit queue was busy (a holder owns `commit:agentq`) -
#       retry on the next tick.
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$NoCommit,
    [switch]$Register,
    [switch]$Unregister,
    [int]$EveryMinutes = 15,
    [string]$AgentqPath = '',
    [string]$Mirror = ''
)

$ErrorActionPreference = 'Stop'
$TaskName = 'codai-track-mirror'

# The script lives in <repo>\ps\bin, exactly like agentq-trackers.ps1, so the repo root is two levels
# up. Captured from this module's own directory (never hardcoded) so it works from a clone, a leased
# slot or an installed copy under <dst>\bin.
$scriptDir = $PSScriptRoot
$repoRoot = Split-Path -Parent (Split-Path -Parent $scriptDir)
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'tools\track.mjs'))) {
    [Console]::Error.WriteLine("track-tasks-mirror: no tools\track.mjs above '$scriptDir' - not an agentq checkout")
    exit 2
}

if (-not $Mirror) { $Mirror = Join-Path $repoRoot '.agentq\state.json' }

if ($Register -or $Unregister) {
    if ($Unregister) {
        try {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
            Write-Output "unregistered $TaskName"
            exit 0
        } catch {
            Write-Output "no scheduled task '$TaskName' ($($_.Exception.Message))"
            exit 0
        }
    }
    $self = $MyInvocation.MyCommand.Path
    # A bare `pwsh.exe` action flashes a console window on EVERY tick: Task Scheduler launches it under
    # the interactive token and the OS opens a visible console (measured 2026-11-30: a Windows Terminal
    # 'Terminal' window plus the pwsh window). Route it through the machine's hidden launcher
    # (WScript.Shell.Run with window style 0) - the same wrapper agentq-sync / git-autosync /
    # shared-clone-janitor use. -WorkingDirectory pins the repo root so `agentq commit` resolves
    # `.agentq/state.json` against THIS checkout, not the task's default CWD (%SystemRoot%\System32).
    $hidden = @((Join-Path $PSScriptRoot 'hidden-run.vbs'), 'E:\gh\vmui\scripts\hidden-run.vbs') | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (Test-Path -LiteralPath $hidden) {
        $action = New-ScheduledTaskAction -Execute 'wscript.exe' `
            -Argument ('"{0}" "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}"' -f $hidden, (Join-Path $PSHOME 'pwsh.exe'), $self) `
            -WorkingDirectory $repoRoot
    } else {
        $action = New-ScheduledTaskAction -Execute 'pwsh.exe' `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $self) `
            -WorkingDirectory $repoRoot
    }
    # -EveryMinutes is a REPEAT INTERVAL, not a count per day: minutes = EveryMinutes * 60. A previous
    # script on this machine inverted this formula and registered a 4-hour cadence for a requested 6.
    $rep = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(2) `
        -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    # -Force makes -Register idempotent: re-running it on this machine must REPLACE the existing
    # registration (the first cut registered a bare pwsh.exe action and re-registering without -Force
    # failed with 'Cannot create a file when that file already exists', leaving the flashing task live).
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $rep -Settings $set -Force `
        -Description 'Mirror the agentq claimable-task store into <repo>\.agentq\state.json (one-way, never imports).' | Out-Null
    Write-Output ("registered {0}: every {1} minute(s) -> {2}" -f $TaskName, $EveryMinutes, $self)
    exit 0
}

if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('track-tasks-mirror: node is required but was not found on PATH')
    exit 2
}

$track = Join-Path $repoRoot 'tools\track.mjs'
$before = if (Test-Path -LiteralPath $Mirror) { (Get-FileHash $Mirror -Algorithm SHA256).Hash } else { $null }

# The tool writes the file itself; nothing is re-serialised here, so the repo copy is exactly what a
# local reader would produce. Its output is streamed unchanged.
& node $track export --out $Mirror
$exportExit = $LASTEXITCODE
if ($exportExit -ne 0) {
    [Console]::Error.WriteLine("track-tasks-mirror: export failed (exit $exportExit) - nothing to publish")
    exit 2
}

$after = (Get-FileHash $Mirror -Algorithm SHA256).Hash
if ($before -eq $after) {
    if ($Check) { Write-Output 'track-tasks-mirror: mirror already current' }
    exit 0
}
Write-Output ("track-tasks-mirror: mirror updated ({0} bytes)" -f (Get-Item $Mirror).Length)

if ($Check) {
    Write-Output 'track-tasks-mirror: -Check: file written, not committed'
    exit 0
}
if ($NoCommit) {
    Write-Output 'track-tasks-mirror: -NoCommit: file written, not committed'
    exit 0
}

# DRIFT GUARD (2026-12-01, measured): the shared clone's branch can DIVERGE from origin/main when another
# agent lands a change that CONFLICTS with a commit this clone already holds - on 2026-11-30 agentq's main
# sat 37 commits ahead and 4 behind, a real conflict on ps/bin/agentq-v2.ps1. `agentq commit` then refuses
# with "resolve by hand", but THIS task would keep ADDING one commit every 15 min, so the divergence grew
# without bound (git-autosync refused the repo for 9h38m and every agentq land gate re-ran against a stale
# tree). Stop contributing while the branch is genuinely diverged, and say so once; the ordinary ahead-only
# case - this clone's own earlier mirror commit, origin unchanged - still commits and pushes.
# Bounded like every other network verb in ps/bin (test-git-net-timeout.ps1 section 4 enumerates them): a
# wedged transport must not hold the mirror tick, so the fetch carries the inline belt-and-braces.
git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 -C $repoRoot fetch -q origin main 2>$null
& git -C $repoRoot merge-base --is-ancestor origin/main HEAD 2>$null; $headHasOrigin = ($LASTEXITCODE -eq 0)
& git -C $repoRoot merge-base --is-ancestor HEAD origin/main 2>$null; $originHasHead = ($LASTEXITCODE -eq 0)
if (-not $headHasOrigin -and -not $originHasHead) {
    [Console]::Error.WriteLine('track-tasks-mirror: REFUSED - this repo''s shared clone has DIVERGED from origin/main (unique commits on BOTH sides): the mirror is written but NOT committed, so the drift stops growing here. Resolve it (git -C <repo> merge origin/main, resolve, push) and the next tick resumes.')
    exit 2
}

if (-not $AgentqPath) {
    $AgentqPath = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1'
    if (-not (Test-Path -LiteralPath $AgentqPath)) { $AgentqPath = Join-Path $scriptDir 'agentq.ps1' }
}
if (-not (Test-Path -LiteralPath $AgentqPath)) {
    [Console]::Error.WriteLine("track-tasks-mirror: no agentq.ps1 to commit through (looked at '$AgentqPath')")
    exit 2
}

# LAND HOLD (2026-12-02, measured): an in-flight `agentq land` RE-GATES every time origin/main moves, and each
# re-gate is a full repo gate (~15-20 min). A mirror tick that pushes a new commit DURING that gate therefore
# restarts it - and because the tick fires every 15 min the land could NEVER converge: five successive gates,
# all green (1131/1144/988/912 s), and origin/main moved under every one ("retry round 3" and counting).
# The mirror is idempotent and carries no deadline, so it simply WAITS: while this repo's cap-1 `land:agentq`
# queue has a HELD ticket, the file is written and the commit is deferred to the next tick after the land.
# Read the queue directly (no agentq spawn - this tick must stay cheap and must not queue behind the land).
$landDir = Join-Path $env:USERPROFILE '.codai\coord\queues\land_agentq'
$landBusy = $false
try {
    foreach ($lf in @(Get-ChildItem -LiteralPath $landDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $rec = Get-Content -LiteralPath $lf.FullName -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($rec -and ($rec.held -eq $true)) { $landBusy = $true; break }
    }
} catch { }
if ($landBusy) {
    Write-Output 'track-tasks-mirror: a land is in flight (land:agentq is held) - the mirror is written but NOT committed this tick, so the land gate can settle'
    exit 3
}

# Pathspec-only commit, so a sibling's uncommitted work in this clone can never ride along. `agentq
# commit` also pushes; a busy queue (exit 3) is expected and is not an error - the next tick retries.
$rel = '.agentq/state.json'
# `agentq commit -Paths` resolves the path against the CURRENT DIRECTORY, so the commit MUST run from
# the repo root. Under Task Scheduler the default CWD is %SystemRoot%\System32, where the pathspec
# matched nothing and every tick failed with result 2 (2026-11-30). Pin the repo root for the call.
Push-Location -LiteralPath $repoRoot
try {
    & pwsh -NoProfile -File $AgentqPath commit -Purpose 'periodic task mirror' `
        -Message 'chore(track): mirror the claimable-task store' -Paths $rel
    $commitExit = $LASTEXITCODE
} finally {
    Pop-Location
}
if ($commitExit -eq 0) { exit 0 }
if ($commitExit -eq 3) {
    Write-Output 'track-tasks-mirror: commit queue busy (exit 3) - the next tick will retry'
    exit 3
}
[Console]::Error.WriteLine("track-tasks-mirror: commit failed (exit $commitExit) - the file is written but unpublished")
exit 2
