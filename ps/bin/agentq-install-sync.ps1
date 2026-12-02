<#
.SYNOPSIS
  Keep the LIVE installed agentq (~\.copilot) in step with the checkout's `ps\` source, automatically.

.DESCRIPTION
  The recurring failure this removes (owner 2026-12-01): a fix lands in `ps\`, every agent reads the
  CHANGED source, but the tools they actually RUN come from `~\.copilot` - so the fleet behaves like the
  fix was never made ("e reparat dar nu se comportă așa": `prewarm verb` read the installed copy and was
  reported as stale three times in one day).

  `ps\install.ps1` is the one supported way to sync them, `ps\tests\test-install-drift.ps1` is the
  detector, and `agentq doctor -Src` reports the same drift. None of them RUNS BY ITSELF: this script is
  the missing trigger, meant to be run by a scheduled task every few minutes.

  SAFETY - it only ever installs from a CLEAN source tree whose HEAD is on a remote ref:
    * a dirty `ps\` means another agent is mid-edit, so it REPORTS and does nothing (installing a
      half-written file into the common trust surface would be far worse than drift);
    * `-Apply` is required to write anything; without it the run is a dry report (exit 3 on drift);
    * the install is `install.ps1 -SkipTests` - the gate belongs to the land, not to a 15-min task
      (the task would otherwise queue against the fleet's `build:agentq` lane forever).

  Exit codes: 0 = in sync (or installed), 3 = DRIFT and nothing was installed (dirty, or dry run),
  2 = the checkout or the install root is not reachable.

.PARAMETER Apply
  Actually run `install.ps1 -SkipTests` when a clean source tree has drifted. Without it: report only.

.PARAMETER Repo
  The checkout to install FROM. Defaults to the parent of this script's directory.

.PARAMETER Log
  Append a one-line verdict here (default `~\.codai\coord\install-sync.log`).

.EXAMPLE
  pwsh -NoProfile -File ps\bin\agentq-install-sync.ps1              # dry: is live in step?
  pwsh -NoProfile -File ps\bin\agentq-install-sync.ps1 -Apply       # install when clean + drifted
#>
[CmdletBinding(PositionalBinding = $false)]
param([switch]$Apply, [string]$Repo, [string]$Log)

$ErrorActionPreference = 'Continue'
if (-not $Repo) { $Repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$install = Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1'
$drift = Join-Path (Split-Path -Parent $PSScriptRoot) 'tests\test-install-drift.ps1'
if (-not $Log) { $Log = Join-Path $env:USERPROFILE '.codai\coord\install-sync.log' }

function Say([string]$m) { Write-Output $m; try { Add-Content -LiteralPath $Log -Value ("{0} {1}" -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'), $m) -ErrorAction SilentlyContinue } catch { } }

if (-not (Test-Path -LiteralPath $Repo)) { Say "install-sync: checkout not reachable ($Repo)"; exit 2 }
if (-not (Test-Path -LiteralPath $install)) { Say "install-sync: install.ps1 not reachable ($install)"; exit 2 }
if (-not (Test-Path -LiteralPath $drift)) { Say "install-sync: test-install-drift.ps1 not reachable"; exit 2 }

# 1. Is the source tree safe to install from? A dirty ps\ is another agent mid-edit.
$dirty = @(& git -C $Repo status --porcelain -- ps 2>$null | Where-Object { $_ })
$head = ("$(& git -C $Repo rev-parse --short HEAD 2>$null)").Trim()
$onRemote = $false
try { $onRemote = (@(& git -C $Repo branch -r --contains $head 2>$null | Where-Object { $_ }) -join ',') -ne '' } catch { }

# 2. Does the LIVE tree match the source? test-install-drift is the one detector - and it MUST be called with
# `-Strict`: without it the suite is ADVISORY by design (the land pool runs it that way so it can never block
# a land), so it WARNS and exits 0 while drift>0, and a caller that trusted the exit code would read "in sync"
# on a drifted tree (measured 2026-12-02: non-strict said drift=0/exit 0 while -Strict said drift=11/exit 1).
$out = @(& pwsh -NoProfile -File $drift -Strict 2>&1 | ForEach-Object { "$_" })
$code = $LASTEXITCODE
$checked = ''; $nDrift = ''
foreach ($l in $out) {
  if ($l -match '^checked=(\d+)\s+drift=(\d+)') { $checked = $Matches[1]; $nDrift = $Matches[2] }
}
$inSync = ($code -eq 0)
if ($inSync) { Say "install-sync: in sync (checked=$checked drift=0 head=$head)"; exit 0 }

Say "install-sync: DRIFT (checked=$checked drift=$nDrift head=$head onRemote=$onRemote dirtyPs=$($dirty.Count))"
if ($dirty.Count) { Say "install-sync: REFUSED to install - ps\ is dirty ($($dirty.Count) path(s) modified by whoever is working now)"; exit 3 }
if (-not $Apply) { Say "install-sync: dry run - re-run with -Apply to install"; exit 3 }
if (-not $onRemote) { Say "install-sync: REFUSED to install - HEAD $head is not on any remote ref (unpushed work is not what live should run)"; exit 3 }

Say "install-sync: installing (install.ps1 -SkipTests) from $Repo @ $head"
$io = @(& pwsh -NoProfile -File $install -SkipTests 2>&1 | ForEach-Object { "$_" })
$ic = $LASTEXITCODE
if ($ic -ne 0) { Say "install-sync: install FAILED exit=$ic"; $io | Select-Object -Last 5 | ForEach-Object { Say "  $_" }; exit 3 }
$after = @(& pwsh -NoProfile -File $drift 2>&1 | ForEach-Object { "$_" })
$ac = $LASTEXITCODE
if ($ac -eq 0) { Say "install-sync: installed, live now matches $head"; exit 0 }
Say "install-sync: installed but drift REMAINS (exit=$ac)"; exit 3
