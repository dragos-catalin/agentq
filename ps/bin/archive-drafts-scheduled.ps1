<#
.SYNOPSIS
  The scheduled RESOLUTION for stale unowned drafts - the root-cause fix for the pile git-autosync only reports.

.DESCRIPTION
  git-autosync refuses to commit someone else's edit, so a dirty path that never COLLIDES with upstream is
  never parked and never committed: it ages forever, reported only as a WARN ("autosync never commits them;
  commit (agentq commit -Paths) or archive", git-autosync.ps1 Get-StaleDirty). Measured 2026-12-05: 17 repos
  carried drafts 42 h to 1130 h old.

  This wrapper runs the sanctioned `archive` half of that sentence on a schedule, and nothing else:
    * only paths whose file mtime is older than -IdleHours (default 72 h, overridable with
      GIT_AUTOSYNC_ARCHIVE_DIRTY_HOURS) AND which no live agent session owns (who-owns-file.ps1);
    * the exact bytes are committed to refs/heads/drafts/<repo>/<ts>, verified BY CONTENT one path at a
      time before the worktree is returned to HEAD - so a mistaken take costs nothing;
    * the ref is published ONLY to an origin confirmed PRIVATE (a drafts branch carries unpublished work
      and must never appear on a public repo);
    * a tracked-but-MISSING file is never treated as a draft: it is restored from HEAD, which is lossless;
    * fail-closed per repo: any verification or push failure leaves that repo's worktree untouched.

  Every run appends to ~/.codai/logs/archive-drafts.log, including the drafts ref per repo, so any archived
  path is one command away from recovery:
      git -C <repo> show refs/heads/drafts/<repo>/<ts>:<path>

.EXAMPLE
  pwsh -NoProfile -File archive-drafts-scheduled.ps1 -WhatIf          # plan only
  pwsh -NoProfile -File archive-drafts-scheduled.ps1 -Repo E:\gh\codai -IdleHours 24
#>
param([double]$IdleHours = 0, [switch]$WhatIf, [string[]]$Repo)
$ErrorActionPreference = 'Continue'
$hours = if ($IdleHours -gt 0) { $IdleHours }
elseif ($env:GIT_AUTOSYNC_ARCHIVE_DIRTY_HOURS) { [double]$env:GIT_AUTOSYNC_ARCHIVE_DIRTY_HOURS }
else { 72 }
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$sut = Join-Path $here 'git-archive-drafts.ps1'
if (-not (Test-Path $sut)) { Write-Error "missing $sut"; exit 2 }
$logDir = Join-Path $HOME '.codai\logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir 'archive-drafts.log'
$lock = Join-Path $logDir 'archive-drafts.lock'

# Single instance: the scheduled task is IgnoreNew, but this also guards a manual run overlapping a tick.
if (Test-Path $lock) {
  $ageMin = ((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes
  if ($ageMin -lt 30) { "[$(Get-Date -Format s)] another run holds the lock ($([int]$ageMin)m); nothing to do" | Add-Content -LiteralPath $log; exit 0 }
  "[$(Get-Date -Format s)] stale lock ($([int]$ageMin)m) - taking over" | Add-Content -LiteralPath $log
}
Set-Content -LiteralPath $lock -Value "$PID" -NoNewline
try {
  # Build the argument list ONE element at a time. `$a2 = if (...) { @('-All') } else { ... }` silently
  # UNROLLS a one-element array into a string, and the following `+=` then concatenates instead of
  # appending - the tool received "-IdleHours A" and every scheduled run failed (measured 2026-12-05:
  # two runs, exit 1, "Cannot convert value "A" to type System.Double").
  $a2 = @()
  if ($Repo) { $a2 += '-Repo'; $a2 += @($Repo) } else { $a2 += '-All' }
  $a2 += '-Push'
  $a2 += '-IdleHours'
  $a2 += "$hours"
  if ($WhatIf) { $a2 += '-WhatIf' }
  "[$(Get-Date -Format s)] argv: $($a2 -join ' ')" | Add-Content -LiteralPath $log
  "[$(Get-Date -Format s)] archive-drafts start (idleHours=$hours whatIf=$($WhatIf.IsPresent) repo=$($Repo -join ','))" | Add-Content -LiteralPath $log
  & pwsh -NoProfile -File $sut @a2 *>> $log
  $code = $LASTEXITCODE
  "[$(Get-Date -Format s)] exit=$code" | Add-Content -LiteralPath $log
  exit $code
} finally {
  Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
}
