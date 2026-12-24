# copilot-worktree-prune (ADR 0001, ADR 0018): expire stale leases (backup first), then prune unleased
# disposable slots and migrate legacy (non-standard) worktrees/orphans. Leased slots are never touched, and
# neither is a Copilot app session's worktree (worktree.ps1 keeps every path under copilot-worktrees /
# CopilotCodingHome).
# The two DESTRUCTIVE steps (prune, migrate) run only when agentq-config.json says `worktreePruneTask: true`.
# false, absent or an unreadable config runs them as a -WhatIf dry run - logged, nothing removed - while the
# housekeeping steps (sweep, jobs prune, store sync) always run. 2026-12-24: this task deleted live app session
# worktrees and was disabled whole, which paused the housekeeping with it.
# Each step is its own process, so one failing step neither stops the others nor hides its -WhatIf lines.
$log = if ($env:WORKTREE_PRUNE_LOG) { $env:WORKTREE_PRUNE_LOG } else { Join-Path $env:USERPROFILE '.codai\worktree-prune.log' }
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $log) -ErrorAction SilentlyContinue | Out-Null
"=== $(Get-Date -Format o)" | Add-Content $log
$cfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
$destructive = $false
$why = "worktreePruneTask is not true in $cfgPath"
try {
  $cfg = Get-Content -LiteralPath $cfgPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
  if ($cfg -is [hashtable] -and $cfg.ContainsKey('worktreePruneTask') -and $cfg['worktreePruneTask'] -is [bool] -and $cfg['worktreePruneTask']) { $destructive = $true }
} catch { $why = "config $cfgPath unreadable ($($_.Exception.Message))" }
$wt = Join-Path $PSScriptRoot 'worktree.ps1'
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'agentq.ps1') sweep *>> $log
if ($destructive) {
  & pwsh -NoProfile -File $wt prune -All *>> $log
  & pwsh -NoProfile -File $wt migrate -All -OlderThanHours 24 *>> $log
} else {
  "DRY RUN only - ${why}: prune and migrate run with -WhatIf, nothing is removed" | Add-Content $log
  & pwsh -NoProfile -File $wt prune -All -WhatIf *>> $log
  & pwsh -NoProfile -File $wt migrate -All -OlderThanHours 24 -WhatIf *>> $log
}
# ADR 0003 W1-6: the job registry grew to 2382 files in 7 days (nothing pruned it).
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'jobs.ps1') prune -Days 7 *>> $log
# ADR 0006: keep the SQLite journal/jobs index current (incremental; never fatal).
try { & node (Join-Path $PSScriptRoot 'agentq-store.mjs') sync 2>&1 | Out-Null } catch { }