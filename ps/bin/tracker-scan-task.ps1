<#
.SYNOPSIS
  Refresh the merged cross-repo tracker index, and report the repos that are behind.

.WHY THIS EXISTS
  `$AGENTQ_HOME|~/.codai/coord/trackers/index.json` is a REBUILDABLE VIEW, and a view nobody rebuilds
  goes stale silently: `agentq trackers` and the Vitals Tracking page read that file, so an index last
  written by hand tells every reader about yesterday's fleet. This is the scheduled half - the same
  relationship `install-stray-reaper-task.ps1` has with the reaper.

  It runs `track scan --health`: the scan rebuilds the index from `spec/machine-roots.json`, and
  `--health` additionally names the repos whose registry is committed on origin/main while their working
  tree has none (they are invisible to the scan itself, because a root with no local registry is not
  adopted). That list is the point of running it unattended.

.NOTES
  The exit code is the tool's own (0 clean, N = N findings, 2 = bad use), so Task Scheduler's
  LastTaskResult is a real verdict rather than "the process started".
#>
[CmdletBinding()]
param(
  [string]$LogDir = (Join-Path $env:USERPROFILE '.codai\coord\trackers')
)

$ErrorActionPreference = 'Stop'

# The installed layout puts track.mjs BESIDE this script (<dst>\bin); a checkout keeps it at
# <repo>\tools\. Same two shapes, same order, as ps\bin\agentq-trackers.ps1 - an installed runner must
# never depend on a checkout, and a checkout must not be shadowed by an installed copy.
$cli = Join-Path $PSScriptRoot 'track.mjs'
if (-not (Test-Path -LiteralPath $cli)) {
  $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
  $cli = Join-Path (Join-Path $repoRoot 'tools') 'track.mjs'
}
if (-not (Test-Path -LiteralPath $cli)) { throw "track.mjs not found (looked beside $PSScriptRoot, then in <repo>\tools)" }

$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) {
  $node = 'C:\Program Files\nodejs\node.exe'
}
if (-not (Test-Path -LiteralPath $node)) { throw 'node not found on PATH and not at the default install path' }

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$log = Join-Path $LogDir ('scan-' + (Get-Date).ToString('yyyyMMdd') + '.log')

# APPEND, not truncate: a task that runs twice a day must not erase the morning's evidence, and the
# `--health` worklist is meant to be read after the fact.
"=== $(Get-Date -Format o) track scan --health ===" | Add-Content -LiteralPath $log
& $node $cli scan --health *>> $log
$code = $LASTEXITCODE

# One rolling line, so "did it run, and was it clean?" is answerable without opening the dated log.
"$(Get-Date -Format o) exit=$code log=$log" | Add-Content -LiteralPath (Join-Path $LogDir 'scan-last.txt')
exit $code
