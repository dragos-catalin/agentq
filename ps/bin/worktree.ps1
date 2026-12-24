<#
.SYNOPSIS
  The ONE way agents create, list and remove git worktrees on this machine.

.DESCRIPTION
  Every worktree lives under  E:\gh\.wt\<repo>\<name>  (override: $env:CODAI_WT_ROOT).
  <repo> is derived from the COMMON git dir, so a worktree created from inside
  another worktree still lands under the real repo name (brivio, codai) instead
  of spawning "brivio-launch-p3-wt-deploy-wt"-style chains (root cause of 45
  sibling worktrees in E:\gh on 2026-09-27).

    worktree.ps1 new   -Name <n> [-Ref <sha|branch>] [-Branch <new-branch>] [-Purpose <text>] [-Install] [-NoEnvCopy]
    worktree.ps1 list  [-All]
    worktree.ps1 prune [-OlderThanHours 12] [-ParkedIdleDays 3] [-WhatIf] [-All]
    worktree.ps1 remove -Path <dir> [-Force]
    worktree.ps1 relocate [-All] [-OlderThanHours 3] [-WhatIf]

  relocate: worktrees that live OUTSIDE the managed root (legacy E:\gh\<repo>-x-wt) and are not
  removable (dirty / unpushed) are MOVED into <root>\<repo>\<name> once idle for -OlderThanHours
  and not referenced by any process. Before moving: diff -> <root>\_backup\<repo>-<name>-<ts>.patch,
  HEAD -> refs/backup/wt/<name>. `git worktree move` fails with "Permission denied" while any
  process (VS Code watcher, tsserver) has a handle inside; that worktree is simply retried next run.

  prune/remove delete ONLY worktrees that are provably disposable:
    - no tracked modifications and no untracked non-ignored files,
    - HEAD reachable from a remote ref (nothing unpushed would be lost),
    - no activity (git HEAD/index/logs mtime) within -OlderThanHours,
    - no deploy-clean slot lock currently held,
    - never the main working tree, never a locked worktree (`git worktree lock`).
  Deletion uses `cmd /c rmdir /s /q`, which removes junctions as LINKS. It never
  uses `git worktree remove --force`, which follows junctions and once emptied
  another clone's node_modules (memory: git-worktree-remove-follows-junctions).

  After removing a worktree, its local branch is deleted too when that branch is
  fully integrated (tip reachable from a remote ref); otherwise it is kept and
  reported. -KeepBranch disables this.

  APP-MANAGED WORKTREES (ADR 0018): a worktree whose path lies under the Copilot
  app's home (`\CopilotCodingHome\`) or in a `\copilot-worktrees\` folder (any
  case) is a Copilot app session's checkout. prune, migrate, relocate and remove
  never delete, move, migrate or park it, whatever its git state - the app removes
  it when it archives the session - and `git worktree prune` is skipped while one
  of them is missing on disk, so its registration survives too. 2026-12-24: prune
  judged WS10's and WS3's live checkouts "clean, pushed, idle" (a session that
  works in leased slots never touches its own checkout, and its cwd is on no
  command line) and deleted them mid-task. `copilot-meta.json` is NOT a sign of
  an app worktree: `new` writes it into OUR worktrees.

  Orphan dirs = directories under <root>\<repo>\ that are NOT registered worktrees
  (left behind by a crashed remove or a raw rm). `list` reports them; `prune`
  deletes one only when every non-node_modules file in it is byte-identical to a
  blob on the repo's upstream (or it has none), it is idle >= -OlderThanHours and
  no process references it. `.cargo-target-*` build caches count as orphans with
  no source files. Anything else is kept and listed with the reason.

  PARKED SLOTS (prune -ParkedIdleDays, default 3): an UNLEASED standard slot that
  still holds unsaved work (tracked modifications or untracked non-ignored files)
  is otherwise kept forever, and the NEXT lease of that slot may reset it - silent
  loss. Once such a slot has been idle >= -ParkedIdleDays and no live process
  references it, prune backs the WHOLE state (tracked + untracked) up on an
  isolated temp index to refs/backup/wt/<repo>/<slot>/<ts>, VERIFIES the ref path
  by path (rev-parse ref:<path> == hash-object <file>), also writes a thin bundle
  under ~/.codai/parked/<repo>/<slot>/bundles/<ts>.bundle, and only then removes
  the worktree. A leased/locked/main slot, a slot with a live process, a slot
  younger than the bound and a slot whose backup could not be proven are all left
  untouched (and the reason is printed).

  Run from inside the repo, or pass -Repo. -All = every repo under E:\gh that
  has worktrees (used by the scheduled task).

    v2 (ADR 0001, E:\gh\agentq\docs\adr\0001-*.md): only STANDARD SLOTS exist - task-1..N,
    release[-2..], land, and pinned names from agentq-config.json. Agents get one with
      worktree.ps1 lease [-Slot task-2] -Purpose '<why>' [-Branch b] [-Ref r] [-Wait [-MaxMin n]]
          (= agentq lease; -Wait polls for a free slot, bounded to n min, default 5:
           exit 0 leased, 7 bound expired, 3 frozen/blocked)
      worktree.ps1 unlease -Path <slot dir> -LeaseId <id>
    A LEASED slot is never removed/pruned/migrated, whatever its git state. `migrate` backs up
    every non-standard (legacy) worktree and orphan dir to refs/backup/wt/... on origin, then
    removes it; unleased standard slots are kept for reuse (task/pinned removed after 7 days idle).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Position = 0, Mandatory = $true)][ValidateSet('new', 'list', 'prune', 'remove', 'relocate', 'lease', 'unlease', 'migrate')][string]$Action,
  [string]$Repo,
  [string]$Name,
    [string]$Slot,
    [string]$LeaseId,
    [string]$Reason,
  [string]$Ref = 'HEAD',
  [string]$Branch,
  [string]$Purpose = '',
  [string]$Path,
  [double]$OlderThanHours = 12,
  [double]$ParkedIdleDays = 3,
  [switch]$Install,
  [switch]$NoEnvCopy,
  [switch]$All,
  [switch]$Force,
  [switch]$KeepBranch,
  [switch]$Wait,
  [double]$MaxMin
)
$ErrorActionPreference = 'Stop'
$WtRoot = if ($env:CODAI_WT_ROOT) { $env:CODAI_WT_ROOT } else { 'E:\gh\.wt' }
  $AgentQ = Join-Path $PSScriptRoot 'agentq.ps1'
  $CoordRoot = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
  # Leased slot dirs (lower-case, trailing \). Read directly (no agentq process per worktree).
  # Fail closed: an unreadable lease file still protects the slot named by its file.
  $script:Leased = $null
  function Get-LeasedDirs {
    if ($null -ne $script:Leased) { return $script:Leased }
    $out = @{}
    foreach ($f in Get-ChildItem (Join-Path $CoordRoot 'leases') -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue) {
      $p = $null; $who = '?'
      try { $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json; $p = $j.path; $who = "$($j.session) ($($j.leaseId)) '$($j.purpose)'" } catch { }
      if (-not $p) { $p = Join-Path (Join-Path $WtRoot $f.Directory.Name) $f.BaseName; $who = 'unreadable lease file' }
      $out[([IO.Path]::GetFullPath($p).TrimEnd('\') + '\').ToLowerInvariant()] = $who
    }
    $script:Leased = $out
    $out
  }
  function Get-LeaseHolder([string]$p) {
    $n = ([IO.Path]::GetFullPath($p).TrimEnd('\') + '\').ToLowerInvariant()
    foreach ($k in (Get-LeasedDirs).Keys) { if ($n.StartsWith($k) -or $k.StartsWith($n)) { return (Get-LeasedDirs)[$k] } }
    $null
  }
  $script:CfgCache = $null
  function Get-SlotRoleLocal([string]$repoName, [string]$slot) {
    if ($null -eq $script:CfgCache) {
      $c = @{ taskSlotsPerRepo = 3; releaseSlots = @{}; pinned = @{}; unleasedRemoveIdleHours = 168 }
      $f = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
      if (Test-Path -LiteralPath $f) { $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable; foreach ($k in $j.Keys) { $c[$k] = $j[$k] } }
      $script:CfgCache = $c
    }
    $c = $script:CfgCache
    $rn = $repoName.ToLowerInvariant()
    if ($slot -match '^task-(\d+)$' -and [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le $c.taskSlotsPerRepo) { return 'task' }
    if ($slot -eq 'release' -or $slot -eq 'land') { return $slot }
    $rs = if ($c.releaseSlots.ContainsKey($rn)) { [int]$c.releaseSlots[$rn] } else { 1 }
    if ($slot -match '^release-(\d+)$' -and [int]$Matches[1] -ge 2 -and [int]$Matches[1] -le $rs) { return 'release' }
    if ($c.pinned.ContainsKey($rn) -and @($c.pinned[$rn]) -contains $slot) { return 'pinned' }
    $null
  }
$script:ProcLines = $null
$script:ProcListError = $null
function Get-ProcLineMap {
  # Exclude this process: its own command line carries `-Path <wt>` and would always match.
  if ($null -ne $script:ProcLines) { return $script:ProcLines }
  try {
    $script:ProcLines = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.ProcessId -ne $PID } | ForEach-Object { "$($_.CommandLine)$($_.ExecutablePath)" } | Where-Object { $_ })
    # An empty result without an exception is the same lie as a swallowed one: it is read as "no process
    # references this slot". A real machine always has processes, so zero rows means the query degraded.
    if ($script:ProcLines.Count -eq 0) { $script:ProcListError = 'Get-CimInstance Win32_Process returned no rows' }
  } catch {
    # FAIL CLOSED. Deleting a slot on a guess loses work that only a ref makes recoverable; keeping one
    # costs disk. This read used to be -ErrorAction SilentlyContinue, so a failed CIM query (busy runner,
    # WMI hiccup) produced an EMPTY list - "no process references this slot" for every slot - and a slot
    # whose process was very much alive got parked (GitHub runner 2026-11-27, suite "worktree v2":
    # 'park: slot with a live process is never removed'). An unreadable process table now means IN USE.
    $script:ProcListError = $_.Exception.Message
    $script:ProcLines = @()
  }
  return $script:ProcLines
}
function Test-InUseByProcess([string]$p) {
  $lines = @(Get-ProcLineMap)
  if ($script:ProcListError) { return $true }
  $needles = @($p, $p.Replace('\', '/')) + @(Get-SlotPathTail $p)
  foreach ($l in $lines) { foreach ($n in $needles) { if ($l.IndexOf($n, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } } }
  return $false
}

# The last two components of a slot path, with their separator (`\repo\task-6`).
#
# WHY a second, shorter needle: a process records the path it was STARTED with, and that is not always
# the spelling the slot is enumerated as. On a GitHub runner `%TEMP%` expands to
# `C:\Users\RUNNER~1\AppData\Local\Temp\...` (8.3 short names) while git reports the same directory as
# `C:\Users\runneradmin\AppData\Local\Temp\...`, so the substring test on the full path answered "no
# process references this slot" and prune PARKED a slot with a live process inside it - the suite
# "worktree v2" case `park: slot with a live process is never removed` went red on the runner for exactly
# this reason (2026-11-28) while passing on every machine whose temp path has no short alias, which is
# why the earlier fixes (fail-closed CIM read, sleeper readiness marker) did not catch it: the read
# succeeded, it simply compared two spellings of one path. Matching the tail makes the test indifferent
# to HOW the prefix is spelled (8.3, a subst drive, a mapped share), while still naming this repo and
# this slot. A false keep costs disk; the opposite mistake deletes a slot a build is running in.
function Get-SlotPathTail([string]$p) {
  $leaf = Split-Path -Leaf $p
  $parent = Split-Path -Leaf (Split-Path -Parent $p)
  if ([string]::IsNullOrEmpty($leaf) -or [string]::IsNullOrEmpty($parent)) { return @() }
  return @("\$parent\$leaf", "/$parent/$leaf")
}
# One wording for the one situation, so a report never claims to have seen a process it could not look for.
function InUseReason([string]$base) { if ($script:ProcListError) { "the process table could not be read ($($script:ProcListError)) - treated as in use" } else { $base } }

function Get-MainRoot([string]$dir) {
  $common = git -C $dir rev-parse --path-format=absolute --git-common-dir 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $common) { throw "worktree: $dir is not inside a git repository." }
  # <main>\.git  ->  <main>
  return (Split-Path -Parent ($common.Replace('/', '\'))).TrimEnd('\')
}

function Get-Worktrees([string]$main) {
  $list = @(); $cur = $null
  foreach ($l in (git -C $main worktree list --porcelain)) {
    if ($l -like 'worktree *') { $cur = [ordered]@{ Path = $l.Substring(9).Replace('/', '\'); Head = ''; Branch = ''; Locked = $false; Main = ($list.Count -eq 0) }; $list += [pscustomobject]$cur; $cur = $list[-1] }
    elseif ($l -like 'HEAD *') { $cur.Head = $l.Substring(5) }
    elseif ($l -like 'branch *') { $cur.Branch = $l.Substring(7).Replace('refs/heads/', '') }
    elseif ($l -like 'locked*') { $cur.Locked = $true }
  }
  return $list
}

# Idle hours of a worktree: the LAST real use, from the reflog entry's own timestamp + the HEAD and
# copilot-meta.json mtimes. Explicitly NOT the index (any `git status` rewrites it) and NOT file
# mtimes under logs/ (gc and reflog-expire rewrite them). $null when the git dir cannot be resolved.
function Get-WtIdleHours([string]$wtPath) {
  $gitdir = (git -C $wtPath rev-parse --path-format=absolute --git-dir 2>$null)
  if (-not $gitdir) { return $null }
  $gitdir = $gitdir.Replace('/', '\')
  $stamps = @()
  $ct = git -C $wtPath log -g -1 --format=%ct 2>$null
  if ($ct) { $stamps += [DateTimeOffset]::FromUnixTimeSeconds([long]$ct).LocalDateTime }
  foreach ($f in 'HEAD', 'copilot-meta.json') { $p = Join-Path $gitdir $f; if (Test-Path -LiteralPath $p) { $stamps += (Get-Item -LiteralPath $p).LastWriteTime } }
  if (-not $stamps.Count) { $stamps = @((Get-Item -LiteralPath $gitdir).LastWriteTime) }
  $last = ($stamps | Sort-Object -Descending | Select-Object -First 1)
  return [Math]::Round(((Get-Date) - $last).TotalHours, 1)
}

# A Copilot app session's checkout lives at ...\CopilotCodingHome\<id>\copilot-worktrees\<repo>\<name> and is a
# registered worktree of the E:\gh clone. Every disposability test below passes for a LIVE one: the session works
# through leased slots, so its own checkout stays clean and pushed, its idle clock never moves, and a shell's cwd is
# on no command line (2026-12-24: the hourly prune deleted WS10's and WS3's checkouts mid-task). The app removes it
# when it archives the session; nothing here ever does (ADR 0018). The rule is the PATH alone - no liveness probe to
# get wrong - and `copilot-meta.json` is deliberately not part of it: `new` writes that file into OUR worktrees.
# Returns the reason to keep it, or $null for a worktree that is not the app's.
function Get-AppWorktreeReason([string]$wtPath) {
  if ([string]::IsNullOrWhiteSpace($wtPath)) { return $null }
  $p = $wtPath.Replace('/', '\')
  if ($p -match '(?i)\\copilot-worktrees\\') { return 'app-managed: a Copilot app session worktree (copilot-worktrees) - never removed here; the app removes it when it archives the session' }
  if ($p -match '(?i)\\CopilotCodingHome\\') { return 'app-managed: under the Copilot app home (CopilotCodingHome) - never removed here; the app removes it when it archives the session' }
  return $null
}

# `git worktree prune` drops the registration of every worktree whose `.git` git cannot see - an app-managed one
# included, and that is the app's to decide (ADR 0018). While any app-managed worktree of this clone is missing on
# disk the prune is SKIPPED: a legacy entry it would have cleared stays until a later run (a stale line, nothing
# lost). A dry run (-WhatIf) prunes nothing at all.
$script:PruneSkipNoted = @{}
function Invoke-GitWorktreePrune([string]$main) {
  if ($WhatIfPreference) { return }
  # A clone always lists its main tree: an empty listing is a failed read, and a failed read prunes nothing.
  $all = @(Get-Worktrees $main)
  if ($all.Count -eq 0) { return }
  $missing = @($all | Where-Object { -not $_.Main -and (Get-AppWorktreeReason $_.Path) -and -not (Test-Path -LiteralPath (Join-Path $_.Path '.git')) } | ForEach-Object { $_.Path })
  if ($missing.Count -gt 0) {
    if (-not $script:PruneSkipNoted.ContainsKey($main)) {
      $script:PruneSkipNoted[$main] = $true
      Write-Host ("note    git worktree prune skipped for {0}: app-managed worktree(s) missing on disk keep their registration: {1}" -f $main, ($missing -join ', '))
    }
    return
  }
  & git -C $main worktree prune 2>$null
}

function Get-Assessment($wt, [string]$main) {
  $r = [ordered]@{ Path = $wt.Path; Branch = $(if ($wt.Branch) { $wt.Branch } else { '(detached)' }); Head = $wt.Head.Substring(0, [Math]::Min(9, $wt.Head.Length)); IdleHours = $null; Removable = $false; Reason = ''; App = $false }
  if ($wt.Main) { $r.Reason = 'main working tree'; return [pscustomobject]$r }
  # Before every other test - "missing on disk" included: an app worktree is never ours to judge (ADR 0018).
  $app = Get-AppWorktreeReason $wt.Path
  if ($app) { $r.App = $true; $r.Reason = $app; return [pscustomobject]$r }
  $holder = Get-LeaseHolder $wt.Path
  if ($holder) { $r.Reason = "LEASED by $holder"; return [pscustomobject]$r }
  if ($wt.Locked) { $r.Reason = 'locked (git worktree lock)'; return [pscustomobject]$r }
  if (-not (Test-Path -LiteralPath $wt.Path)) { $r.Removable = $true; $r.Reason = 'missing on disk (stale registration)'; return [pscustomobject]$r }
  $r.IdleHours = Get-WtIdleHours $wt.Path
  $tracked = @(git --no-optional-locks -C $wt.Path status --porcelain --untracked-files=no 2>$null | Where-Object { $_ })
  if ($tracked.Count) { $r.Reason = "$($tracked.Count) tracked change(s)"; return [pscustomobject]$r }
  $untracked = @(git --no-optional-locks -C $wt.Path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ -like '??*' })
  if ($untracked.Count) { $r.Reason = "$($untracked.Count) untracked non-ignored path(s)"; return [pscustomobject]$r }
  $onRemote = @(git -C $main for-each-ref --count=1 --contains $wt.Head --format='%(refname)' refs/remotes 2>$null | Where-Object { $_ })
  if (-not $onRemote.Count) { $r.Reason = 'HEAD not on any remote ref (unpushed commits)'; return [pscustomobject]$r }
  $lockFile = "$($wt.Path).lock"
  if (Test-Path -LiteralPath $lockFile) {
    try { $s = [System.IO.File]::Open($lockFile, 'Open', 'ReadWrite', 'None'); $s.Dispose() }
    catch [System.IO.IOException] { $r.Reason = 'deploy slot lock held (deploy running)'; return [pscustomobject]$r }
  }
  if ($null -ne $r.IdleHours -and $r.IdleHours -lt $OlderThanHours) { $r.Reason = "active $($r.IdleHours)h ago (< $OlderThanHours h)"; return [pscustomobject]$r }
  if (Test-InUseByProcess $wt.Path) { $r.Reason = (InUseReason 'a running process references this path'); return [pscustomobject]$r }
  # Standard slots are reused, not deleted: release/land always kept; task/pinned after 7 days idle.
  $leaf = Split-Path -Leaf $wt.Path
  $role = Get-SlotRoleLocal (Split-Path -Leaf $main) $leaf
  if ($role -in 'release', 'land') { $r.Reason = "standard $role slot (kept for reuse)"; return [pscustomobject]$r }
  if ($role -and $null -ne $r.IdleHours -and $r.IdleHours -lt $script:CfgCache.unleasedRemoveIdleHours) { $r.Reason = "standard $role slot, idle $($r.IdleHours)h (< $($script:CfgCache.unleasedRemoveIdleHours) h)"; return [pscustomobject]$r }
  $r.Removable = $true; $r.Reason = 'clean, pushed, idle'
  return [pscustomobject]$r
}

# Prune deletes only provably disposable worktrees; an UNLEASED standard slot that still holds unsaved
# work (tracked modifications or untracked non-ignored files) is otherwise kept forever, and the NEXT
# lease of that slot may reset it -> silent work loss. Such a slot is PARKED once idle >= -ParkedIdleDays
# and no live process references it. Returns @{ Park; Reason; IdleHours }. Never matches a leased slot,
# the main tree, a locked worktree, a slot with a live process, a non-standard slot or a slot younger
# than the bound.
function Get-ParkDecision($wt, [string]$main, [double]$IdleDays) {
  $d = [ordered]@{ Park = $false; Reason = ''; IdleHours = $null }
  if (-not (Get-SlotRoleLocal (Split-Path -Leaf $main) (Split-Path -Leaf $wt.Path))) { $d.Reason = 'not a standard slot'; return [pscustomobject]$d }
  if (Get-LeaseHolder $wt.Path) { $d.Reason = 'LEASED'; return [pscustomobject]$d }
  if ($wt.Locked) { $d.Reason = 'locked'; return [pscustomobject]$d }
  if (-not (Test-Path -LiteralPath $wt.Path)) { $d.Reason = 'missing on disk'; return [pscustomobject]$d }
  $tracked = @(git --no-optional-locks -C $wt.Path status --porcelain --untracked-files=no 2>$null | Where-Object { $_ })
  $untracked = @(git --no-optional-locks -C $wt.Path status --porcelain --untracked-files=normal 2>$null | Where-Object { $_ -like '??*' })
  if (-not $tracked.Count -and -not $untracked.Count) { $d.Reason = 'no unsaved work'; return [pscustomobject]$d }
  $d.IdleHours = Get-WtIdleHours $wt.Path
  if ($null -eq $d.IdleHours) { $d.Reason = 'idle unknown'; return [pscustomobject]$d }
  if ($d.IdleHours -lt ($IdleDays * 24)) { $d.Reason = "idle $($d.IdleHours) h (< $([math]::Round($IdleDays * 24, 1)) h)"; return [pscustomobject]$d }
  if (Test-InUseByProcess $wt.Path) {
    $d.Reason = (InUseReason 'a running process references this path')
    return [pscustomobject]$d
  }
  $d.Park = $true
  $d.Reason = "$($tracked.Count) tracked / $($untracked.Count) untracked change(s), idle $($d.IdleHours) h"
  return [pscustomobject]$d
}

# Back up the WHOLE slot state (tracked edits + untracked non-ignored files) into one commit via an
# ISOLATED temp index - never the slot's own index or HEAD - and publish it as
# refs/backup/wt/<repo>/<slot>/<ts>, then PROVE it: every changed/untracked path must hash to exactly
# the worktree file's content. A thin local bundle (origin's objects excluded) is written under
# ~/.codai/parked. Returns @{ Ok; Ref; Bundle; Why }. When the proof cannot be made the caller KEEPS the
# slot - a lossy removal is never allowed.
function Save-ParkedSlot([string]$wtPath, [string]$repoName, [string]$slot) {
  $res = [ordered]@{ Ok = $false; Ref = ''; Bundle = ''; Why = '' }
  $head = & git -C $wtPath rev-parse --verify -q HEAD 2>$null
  if ($LASTEXITCODE -or -not $head) { $res.Why = 'no valid HEAD (broken worktree)'; return [pscustomobject]$res }
  $head = "$head".Trim()
  $tracked = @(git --no-optional-locks -C $wtPath diff --name-only HEAD 2>$null | Where-Object { $_ })
  $untracked = @(git --no-optional-locks -C $wtPath ls-files --others --exclude-standard 2>$null | Where-Object { $_ })
  $paths = @(@($tracked + $untracked) | Where-Object { $_ } | Select-Object -Unique)
  $gitDir = ((& git -C $wtPath rev-parse --path-format=absolute --git-dir 2>$null) -replace '/', '\')
  if (-not $gitDir) { $res.Why = 'cannot resolve git dir'; return [pscustomobject]$res }
  $tmpIdx = Join-Path ([IO.Path]::GetTempPath()) ('wt-park-idx-' + [guid]::NewGuid().ToString('N'))
  $realIdx = Join-Path $gitDir 'index'
  if (Test-Path -LiteralPath $realIdx) { Copy-Item -LiteralPath $realIdx $tmpIdx -Force }
  $prevIdx = $env:GIT_INDEX_FILE
  $tree = ''
  try {
    $env:GIT_INDEX_FILE = $tmpIdx
    if (-not (Test-Path -LiteralPath $tmpIdx)) { & git -C $wtPath read-tree HEAD 2>$null | Out-Null }
    & git -C $wtPath add -A 2>$null | Out-Null
    if ($LASTEXITCODE) { $res.Why = 'git add -A on a temp index failed'; return [pscustomobject]$res }
    # GitHub refuses blobs > 100 MB: leave huge added files out of the commit. Their path then fails
    # the verify below, so an incomplete backup is REFUSED rather than accepted.
    $big = @(& git -C $wtPath diff --cached --name-only --diff-filter=A HEAD 2>$null | Where-Object { $_ } | Where-Object { $f = Join-Path $wtPath $_; (Test-Path -LiteralPath $f -PathType Leaf) -and (Get-Item -LiteralPath $f).Length -gt 50MB })
    foreach ($b in $big) { & git -C $wtPath rm -q --cached -- $b 2>$null | Out-Null }
    $tree = & git -C $wtPath write-tree 2>$null
    $treeCode = $LASTEXITCODE
    $tree = "$tree".Trim()
    if ($treeCode -or -not $tree) { $res.Why = 'write-tree failed'; return [pscustomobject]$res }
  } finally {
    if ($prevIdx) { $env:GIT_INDEX_FILE = $prevIdx } else { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $tmpIdx -Force -ErrorAction SilentlyContinue
  }
  $ts = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
  $msgFile = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($msgFile, "worktree prune park ${repoName}/${slot}: unleased standard slot with unsaved work backed up before removal`n`nhead: $head`n", [Text.UTF8Encoding]::new($false))
  $commit = & git -C $wtPath -c user.name=agentq -c user.email=agentq@localhost commit-tree $tree -p $head -F $msgFile 2>$null
  $commitCode = $LASTEXITCODE
  $commit = "$commit".Trim()
  Remove-Item $msgFile -Force -ErrorAction SilentlyContinue
  if ($commitCode -or -not $commit) { $res.Why = 'commit-tree failed'; return [pscustomobject]$res }
  $ref = "refs/backup/wt/$repoName/$slot/$ts"
  & git -C $wtPath show-ref --verify -q $ref 2>$null
  if ($LASTEXITCODE -eq 0) { $ref = "$ref-" + ([guid]::NewGuid().ToString('N').Substring(0, 4)) }
  & git -C $wtPath update-ref $ref $commit 2>$null
  if ($LASTEXITCODE) { $res.Why = "update-ref $ref failed"; return [pscustomobject]$res }
  $res.Ref = $ref
  # Prove the ref: every changed/untracked path must hold EXACTLY the worktree bytes (--path applies
  # the same clean filters `git add` did, so a CRLF worktree file matches its stored LF blob).
  foreach ($p in $paths) {
    $f = Join-Path $wtPath $p
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
    $want = & git -C $wtPath hash-object "--path=$p" -- $f 2>$null
    $want = "$want".Trim()
    $got = & git -C $wtPath rev-parse --verify -q "${ref}:$p" 2>$null
    $got = "$got".Trim()
    if (-not $want -or $got -ne $want) { $res.Why = "verify failed for $p"; return [pscustomobject]$res }
  }
  $parkRoot = if ($env:AGENTQ_PARK_ROOT) { $env:AGENTQ_PARK_ROOT } else { Join-Path $HOME '.codai\parked' }
  $bdir = Join-Path (Join-Path (Join-Path $parkRoot $repoName) $slot) 'bundles'
  New-Item -ItemType Directory -Force -Path $bdir | Out-Null
  $bundle = Join-Path $bdir "$ts.bundle"
  $bargs = @('bundle', 'create', '-q', $bundle, $ref)
  if (@(git -C $wtPath remote 2>$null) -contains 'origin') { $bargs += @('--not', '--remotes=origin') }
  & git -C $wtPath @bargs 2>$null | Out-Null
  if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $bundle)) { $res.Why = 'bundle create failed'; return [pscustomobject]$res }
  & git -C $wtPath bundle verify -q $bundle 2>$null | Out-Null
  if ($LASTEXITCODE) { $res.Why = 'bundle verify failed'; return [pscustomobject]$res }
  $res.Bundle = $bundle
  $res.Ok = $true
  return [pscustomobject]$res
}

function Remove-WorktreeSafe([string]$wtPath, [string]$main) {
  # Never an app-managed worktree, whichever caller asked (ADR 0018).
  $app = Get-AppWorktreeReason $wtPath
  if ($app) { Write-Warning "refusing to delete $wtPath - $app"; return $false }
  # Last line of defence: re-read leases right before deleting (a lease may have been taken since).
  $script:Leased = $null
  $holder = Get-LeaseHolder $wtPath
  if ($holder) { Write-Warning "refusing to delete $wtPath - LEASED by $holder"; return $false }
  if (Test-Path -LiteralPath $wtPath) {
    # rmdir /s removes junctions/symlinks as links and does not recurse into their targets.
    cmd /c rmdir /s /q "`"$wtPath`"" 2>$null
    if (Test-Path -LiteralPath $wtPath) { cmd /c rmdir /s /q "`"$wtPath`"" 2>$null }
    if (Test-Path -LiteralPath $wtPath) { Write-Warning "could not fully delete $wtPath (file in use?)"; return $false }
  }
  $lockFile = "$wtPath.lock"
  if (Test-Path -LiteralPath $lockFile) { Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue }
  Invoke-GitWorktreePrune $main
  return $true
}

function Remove-BranchIfIntegrated([string]$branch, [string]$main) {
  if ($KeepBranch -or -not $branch -or $branch -eq '(detached)') { return }
  $tip = git -C $main rev-parse --verify -q "refs/heads/$branch" 2>$null
  if (-not $tip) { return }
  if (Get-Worktrees $main | Where-Object { $_.Branch -eq $branch }) { Write-Host "branch  $branch kept (checked out elsewhere)"; return }
  $onRemote = @(git -C $main for-each-ref --count=1 --contains $tip --format='%(refname)' refs/remotes 2>$null | Where-Object { $_ })
  if (-not $onRemote.Count) { Write-Host "branch  $branch kept (tip $($tip.Substring(0,9)) not on any remote ref)"; return }
  git -C $main update-ref -d "refs/heads/$branch" $tip 2>$null
  if ($LASTEXITCODE -eq 0) { Write-Host "branch  $branch deleted (integrated: $($onRemote[0]))" }
}

function Get-OrphanDirs([string]$main) {
  $repoDir = Join-Path $WtRoot (Split-Path -Leaf $main)
  if (-not (Test-Path -LiteralPath $repoDir)) { return @() }
  $registered = @(Get-Worktrees $main | ForEach-Object { $_.Path.TrimEnd('\').ToLowerInvariant() })
  $upstream = git -C $main rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null
  if (-not $upstream) { $upstream = 'HEAD' }
  $blobs = $null
  $out = @()
  foreach ($d in Get-ChildItem -LiteralPath $repoDir -Directory -Force -ErrorAction SilentlyContinue) {
    if ($d.Name -like '_*') { continue }
    if ($registered -contains $d.FullName.TrimEnd('\').ToLowerInvariant()) { continue }
    $holder = Get-LeaseHolder $d.FullName
    if ($holder) { $out += [pscustomobject]@{ Path = $d.FullName; IdleHours = $null; Removable = $false; Reason = "orphan, LEASED by $holder" }; continue }
    $lock = "$($d.FullName).lock"
    if (Test-Path -LiteralPath $lock) {
      $held = $false
      try { $fs = [IO.File]::Open($lock, 'Open', 'ReadWrite', 'None'); $fs.Dispose() } catch [IO.IOException] { $held = $true }
      if ($held) { $out += [pscustomobject]@{ Path = $d.FullName; IdleHours = $null; Removable = $false; Reason = 'orphan, deploy slot lock held' }; continue }
    }
    $idle = [Math]::Round(((Get-Date) - $d.LastWriteTime).TotalHours, 1)
    $isCache = $d.Name -like '.cargo-target-*'
    $unique = @(); $nFiles = 0
    if (-not $isCache) {
      if ($null -eq $blobs) { $blobs = @{}; git -C $main ls-tree -r $upstream --format='%(objectname) %(path)' 2>$null | ForEach-Object { $i = $_.IndexOf(' '); $blobs[$_.Substring($i + 1)] = $_.Substring(0, $i) } }
      $stack = New-Object System.Collections.Stack; $stack.Push($d.FullName)
      while ($stack.Count -and $unique.Count -lt 5) {
        $cur = $stack.Pop()
        foreach ($sub in [IO.Directory]::GetDirectories($cur)) {
          if ((Split-Path -Leaf $sub) -in 'node_modules', '.next', '.turbo', 'dist', 'target', '.copilot-tmp') { continue }
          if ((Get-Item -LiteralPath $sub -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
          $stack.Push($sub)
        }
        foreach ($f in [IO.Directory]::GetFiles($cur)) {
          $nFiles++
          $rel = $f.Substring($d.FullName.Length + 1).Replace('\', '/')
          $h = git -C $main hash-object --path=$rel -- $f 2>$null
          if (-not $blobs.ContainsKey($rel) -or $blobs[$rel] -ne $h) { $unique += $rel; if ($unique.Count -ge 5) { break } }
        }
      }
    }
    $note = if ($isCache) { 'build cache' } else { "$nFiles source file(s)" }
    $o = [ordered]@{ Path = $d.FullName; IdleHours = $idle; Removable = $false; Reason = '' }
    if ($unique.Count) { $o.Reason = "orphan, $($unique.Count)+ file(s) not on $upstream (e.g. $($unique[0]))" }
    elseif ($idle -lt $OlderThanHours) { $o.Reason = "orphan, active $idle h ago (< $OlderThanHours h)" }
    elseif (Test-InUseByProcess $d.FullName) { $o.Reason = (InUseReason 'orphan, a running process references this path') }
    else { $o.Removable = $true; $o.Reason = "orphan ($note, all on $upstream), idle" }
    $out += [pscustomobject]$o
  }
  return $out
}

function Get-TargetRepos {
  if ($All) {
    # repos with registered worktrees OR with any dir under <wtroot>\<repo> (orphans left by a raw rm)
    $withDirs = @(Get-ChildItem -LiteralPath $WtRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '_*' } | ForEach-Object { $_.Name.ToLowerInvariant() })
    return @(Get-ChildItem 'E:\gh' -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '.git') -PathType Container } |
      Where-Object { ($withDirs -contains $_.Name.ToLowerInvariant()) -or (Get-ChildItem -LiteralPath (Join-Path $_.FullName '.git\worktrees') -Directory -ErrorAction SilentlyContinue | Select-Object -First 1) }).FullName
  }
  $start = if ($Repo) { $Repo } else { (Get-Location).Path }
  return @(Get-MainRoot $start)
}

switch ($Action) {
  'lease' {
    $a = @('-NoProfile', '-File', $AgentQ, 'lease', '-Purpose', $(if ($Purpose) { $Purpose } else { throw 'worktree lease: -Purpose is required' }))
    if ($Repo) { $a += @('-Repo', $Repo) }
    if ($Slot -or $Name) { $a += @('-Slot', $(if ($Slot) { $Slot } else { $Name })) }
    if ($Branch) { $a += @('-Branch', $Branch) }
    if ($PSBoundParameters.ContainsKey('Ref')) { $a += @('-Ref', $Ref) }
    if ($Wait) { $a += '-Wait'; if ($PSBoundParameters.ContainsKey('MaxMin')) { $a += @('-MaxMin', "$MaxMin") } }
    & pwsh @a
    exit $LASTEXITCODE
  }
  'unlease' {
    if (-not $Path) { throw 'worktree unlease: -Path <slot dir> -LeaseId <id> [-Reason ...]' }
    $a = @('-NoProfile', '-File', $AgentQ, 'unlease', '-Repo', $Path)
    if ($LeaseId) { $a += @('-LeaseId', $LeaseId) }
    if ($Reason) { $a += @('-Reason', $Reason) }
    & pwsh @a
    exit $LASTEXITCODE
  }
  'migrate' {
    # Collapse a repo to standard slots: every NON-standard worktree and every orphan dir is backed
    # up (agentq backup -> refs/backup/wt/<repo>/<name>/<ts> on origin, verified) and removed.
    # Skipped: leased, in use by a process, active < -OlderThanHours, locked, main tree.
    $removed = 0; $kept = 0
    foreach ($main in Get-TargetRepos) {
      $repoName = Split-Path -Leaf $main
      Invoke-GitWorktreePrune $main
      foreach ($wt in Get-Worktrees $main) {
        if ($wt.Main) { continue }
        $app = Get-AppWorktreeReason $wt.Path
        if ($app) { $kept++; Write-Host ("keep    {0,-55} {1}" -f $wt.Path, $app); continue }
        $leaf = Split-Path -Leaf $wt.Path
        $inRoot = ([IO.Path]::GetFullPath($wt.Path).ToLowerInvariant()).StartsWith(([IO.Path]::GetFullPath((Join-Path $WtRoot $repoName)).TrimEnd('\') + '\').ToLowerInvariant())
        if ($inRoot -and (Get-SlotRoleLocal $repoName $leaf)) { continue }   # standard slot: prune's job
        $holder = Get-LeaseHolder $wt.Path
        $why = if ($holder) { "LEASED by $holder" } elseif ($wt.Locked) { 'locked' } elseif (-not (Test-Path -LiteralPath $wt.Path)) { '' } elseif (Test-InUseByProcess $wt.Path) { (InUseReason 'a running process references it') } else { $null }
        if ($null -eq $why) {
          $ct = git -C $wt.Path log -g -1 --format=%ct 2>$null
          $idle = if ($ct) { ((Get-Date) - [DateTimeOffset]::FromUnixTimeSeconds([long]$ct).LocalDateTime).TotalHours } else { 999 }
          if ($idle -lt $OlderThanHours) { $why = "active $([math]::Round($idle,1))h ago (< $OlderThanHours h)" }
        }
        if ($why) { $kept++; Write-Host ("keep    {0,-55} {1}" -f $wt.Path, $why); continue }
        if (-not $PSCmdlet.ShouldProcess($wt.Path, 'back up + remove legacy worktree')) { continue }
        $ref = ''
        if (Test-Path -LiteralPath $wt.Path) {
          $ref = (& pwsh -NoProfile -File $AgentQ backup -Path $wt.Path -Slot ("legacy-" + ($leaf -replace '[^A-Za-z0-9._-]', '_')) -Reason 'worktree migrate (ADR 0001)' 2>&1 | Select-Object -Last 1)
          if ($LASTEXITCODE) { $kept++; Write-Host ("KEEP    {0,-55} backup FAILED: {1}" -f $wt.Path, $ref); continue }
        }
        if (Remove-WorktreeSafe $wt.Path $main) { $removed++; Write-Host ("removed {0,-55} backup={1}" -f $wt.Path, $(if ($ref) { $ref } else { 'none needed' })); Remove-BranchIfIntegrated $wt.Branch $main } else { $kept++ }
      }
      foreach ($o in Get-OrphanDirs $main) {
        if ($o.Reason -match 'LEASED|lock held|running process|active') { $kept++; Write-Host ("keep    {0,-55} {1}" -f $o.Path, $o.Reason); continue }
        if ($o.Removable) {
          if ($PSCmdlet.ShouldProcess($o.Path, 'remove orphan dir')) { if (Remove-WorktreeSafe $o.Path $main) { $removed++; Write-Host ("removed {0,-55} {1}" -f $o.Path, $o.Reason) } else { $kept++ } }
          continue
        }
        # Orphan with unique files: copy them into a commit (temp repo index over the orphan dir) - no
        # git metadata there, so archive them as a zip next to the bundles instead; never delete blind.
        $zipDir = Join-Path $WtRoot '_bundles'; New-Item -ItemType Directory -Force $zipDir | Out-Null
        $zip = Join-Path $zipDir ("$repoName-orphan-$(Split-Path -Leaf $o.Path)-$((Get-Date).ToString('yyyyMMdd-HHmmss')).zip")
        if (-not $PSCmdlet.ShouldProcess($o.Path, "archive unique files to $zip + remove")) { continue }
        $files = @(Get-ChildItem -LiteralPath $o.Path -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '\\(node_modules|\.next|\.turbo|dist|target|\.git)\\' -and $_.Length -lt 50MB })
        if ($files.Count) { Compress-Archive -LiteralPath ($files.FullName) -DestinationPath $zip -CompressionLevel Fastest }
        if ($files.Count -and -not (Test-Path -LiteralPath $zip)) { $kept++; Write-Host ("KEEP    {0,-55} archive failed" -f $o.Path); continue }
        if (Remove-WorktreeSafe $o.Path $main) { $removed++; Write-Host ("removed {0,-55} archived {1} file(s) -> {2}" -f $o.Path, $files.Count, $zip) } else { $kept++ }
      }
    }
    Write-Host "worktree migrate: removed=$removed kept=$kept"
  }
  'new' {
    if (-not $Name -or $Name -notmatch '^[a-z0-9][a-z0-9._-]{0,40}$') { throw 'worktree new: -Name is required (lowercase, [a-z0-9._-], <= 41 chars).' }
    $main = Get-MainRoot $(if ($Repo) { $Repo } else { (Get-Location).Path })
    $repoName = Split-Path -Leaf $main
    # v2: names are standard slots, leased through agentq (ADR 0001). Ad-hoc names are refused.
    if (-not $env:WORKTREE_ALLOW_ADHOC) {
      if (-not (Get-SlotRoleLocal $repoName $Name)) { throw "worktree new: '$Name' is not a standard slot (task-1..N, release, land, pinned). Use: worktree.ps1 lease -Purpose '<why>' [-Branch b]  (ADR 0001)" }
      $a = @('-NoProfile', '-File', $AgentQ, 'lease', '-Repo', $main, '-Slot', $Name, '-Purpose', $(if ($Purpose) { $Purpose } else { "worktree new $Name" }))
      if ($Branch) { $a += @('-Branch', $Branch) }
      if ($PSBoundParameters.ContainsKey('Ref')) { $a += @('-Ref', $Ref) }
      & pwsh @a
      exit $LASTEXITCODE
    }
    $dest = Join-Path (Join-Path $WtRoot $repoName) $Name
    if (Test-Path -LiteralPath $dest) { throw "worktree new: $dest already exists. Pick another -Name or reuse it." }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
    if ($Branch) { git -C $main worktree add -b $Branch $dest $Ref } else { git -C $main worktree add --detach $dest $Ref }
    if ($LASTEXITCODE -ne 0) { throw 'worktree new: git worktree add failed.' }
    $gitdir = (git -C $dest rev-parse --path-format=absolute --git-dir).Replace('/', '\')
    @{ created = (Get-Date).ToString('o'); purpose = $Purpose; ref = $Ref; creator = 'worktree.ps1' } | ConvertTo-Json | Set-Content (Join-Path $gitdir 'copilot-meta.json')
    if (-not $NoEnvCopy) {
      $n = 0
      $cands = @(Get-ChildItem -LiteralPath $main -File -Force -Filter '.env*' -ErrorAction SilentlyContinue)
      foreach ($d in 'apps', 'packages') { $b = Join-Path $main $d; if (Test-Path $b) { $cands += Get-ChildItem -LiteralPath $b -Directory | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Force -Filter '.env*' -ErrorAction SilentlyContinue } } }
      foreach ($f in $cands) { if ($f.Name -like '*.example') { continue }; $rel = $f.FullName.Substring($main.Length).TrimStart('\'); $t = Join-Path $dest $rel; New-Item -ItemType Directory -Force -Path (Split-Path -Parent $t) | Out-Null; Copy-Item -LiteralPath $f.FullName -Destination $t -Force; $n++ }
      Write-Host "worktree: copied $n env file(s)"
    }
    if ($Install -and (Test-Path (Join-Path $dest 'pnpm-lock.yaml'))) { Push-Location $dest; try { pnpm install --frozen-lockfile --prefer-offline } finally { Pop-Location } }
    Write-Host "worktree: created $dest @ $(git -C $dest rev-parse --short HEAD)"
    Write-Host "worktree: when done ->  pwsh -NoProfile -File `"$PSCommandPath`" remove -Path `"$dest`""
    $dest
  }
  'list' {
    foreach ($main in Get-TargetRepos) {
      Write-Host "== $main"
      Get-Worktrees $main | ForEach-Object { Get-Assessment $_ $main } | Format-Table Path, Branch, Head, IdleHours, Removable, Reason -AutoSize | Out-String -Width 220 | Write-Host
      $orph = @(Get-OrphanDirs $main)
      if ($orph.Count) { Write-Host '-- orphan dirs (not registered worktrees)'; $orph | Format-Table Path, IdleHours, Removable, Reason -AutoSize | Out-String -Width 220 | Write-Host }
    }
  }
  'prune' {
    $removed = 0; $kept = 0; $parked = 0
    foreach ($main in Get-TargetRepos) {
      Invoke-GitWorktreePrune $main
      foreach ($wt in Get-Worktrees $main) {
        $a = Get-Assessment $wt $main
        if ($wt.Main) { continue }
        if ($a.App) { $kept++; Write-Host ("keep    {0,-60} {1}" -f $a.Path, $a.Reason); continue }
        if ($a.Removable) {
          if ($PSCmdlet.ShouldProcess($a.Path, 'remove worktree')) {
            if (Remove-WorktreeSafe $a.Path $main) { $removed++; Write-Host ("removed {0,-60} {1}" -f $a.Path, $a.Reason); Remove-BranchIfIntegrated $wt.Branch $main } else { $kept++ }
          }
          continue
        }
        # An UNLEASED standard slot still holding unsaved work is not provably disposable, but leaving
        # it forever lets the next lease reset it silently: back it up in full, then remove it once it
        # has been idle >= -ParkedIdleDays and no process references it.
        $p = Get-ParkDecision $wt $main $ParkedIdleDays
        if ($p.Park) {
          if ($PSCmdlet.ShouldProcess($a.Path, "park: $($p.Reason)")) {
            $b = Save-ParkedSlot $a.Path (Split-Path -Leaf $main) (Split-Path -Leaf $a.Path)
            if ($b.Ok -and (Remove-WorktreeSafe $a.Path $main)) {
              $removed++; $parked++
              Write-Host ("parked  {0,-60} backup={1} bundle={2}" -f $a.Path, $b.Ref, $b.Bundle)
              Remove-BranchIfIntegrated $wt.Branch $main
            } elseif ($b.Ok) {
              $kept++; Write-Host ("keep    {0,-60} backed up {1} but remove failed" -f $a.Path, $b.Ref)
            } else {
              $kept++; Write-Host ("keep    {0,-60} backup not proven: {1}" -f $a.Path, $b.Why)
            }
          }
          continue
        }
        $kept++; Write-Host ("keep    {0,-60} {1}" -f $a.Path, $a.Reason); continue
      }
      foreach ($o in Get-OrphanDirs $main) {
        if (-not $o.Removable) { $kept++; Write-Host ("keep    {0,-60} {1}" -f $o.Path, $o.Reason); continue }
        if ($PSCmdlet.ShouldProcess($o.Path, 'remove orphan dir')) {
          if (Remove-WorktreeSafe $o.Path $main) { $removed++; Write-Host ("removed {0,-60} {1}" -f $o.Path, $o.Reason) } else { $kept++ }
        }
      }
    }
    Write-Host "worktree prune: removed=$removed kept=$kept$(if ($parked) { " parked=$parked" })"
  }
  'relocate' {
    $moved = 0; $waiting = 0
    $rootNorm = [IO.Path]::GetFullPath($WtRoot).TrimEnd('\') + '\'
    $bkDir = Join-Path $WtRoot '_backup'
    foreach ($main in Get-TargetRepos) {
      $repoName = Split-Path -Leaf $main
      foreach ($wt in Get-Worktrees $main) {
        if ($wt.Main -or $wt.Locked -or -not (Test-Path -LiteralPath $wt.Path)) { continue }
        if (([IO.Path]::GetFullPath($wt.Path) + '\').StartsWith($rootNorm, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $app = Get-AppWorktreeReason $wt.Path
        if ($app) { Write-Host ("keep    {0,-55} {1}" -f $wt.Path, $app); continue }
        $a = Get-Assessment $wt $main
        if ($a.Removable) { continue }   # prune handles clean+pushed+idle ones
        $blocking = $a.Reason -match '^(active|deploy slot lock|a running process)'
        if (-not $blocking -and (Test-InUseByProcess $wt.Path)) { $blocking = $true; $a.Reason = (InUseReason 'a running process references this path') }
        if ($blocking) { $waiting++; Write-Host ("wait    {0,-55} {1}" -f $wt.Path, $a.Reason); continue }
        $name = ((Split-Path -Leaf $wt.Path).TrimStart('.') -replace "^$([regex]::Escape($repoName))-", '' -replace '-wt$', '')
        if (-not $name) { $name = 'wt' }
        $dest = Join-Path (Join-Path $WtRoot $repoName) $name
        $n = 2; while (Test-Path -LiteralPath $dest) { $dest = Join-Path (Join-Path $WtRoot $repoName) "$name-$n"; $n++ }
        if (-not $PSCmdlet.ShouldProcess("$($wt.Path) -> $dest", 'relocate worktree')) { continue }
        New-Item -ItemType Directory -Force -Path $bkDir, (Split-Path -Parent $dest) | Out-Null
        $ts = Get-Date -Format 'yyyyMMdd-HHmm'
        git -C $wt.Path diff HEAD --binary 2>$null | Set-Content -LiteralPath (Join-Path $bkDir "$repoName-$name-$ts.patch")
        git -C $wt.Path ls-files --others --exclude-standard 2>$null | Set-Content -LiteralPath (Join-Path $bkDir "$repoName-$name-$ts.untracked.txt")
        git -C $main update-ref "refs/backup/wt/$name" $wt.Head 2>$null
        $out = git -C $main worktree move $wt.Path $dest 2>&1 | Where-Object { $_ -notmatch 'LF will be' }
        if (Test-Path -LiteralPath $wt.Path) { $waiting++; Write-Host ("wait    {0,-55} move failed (handle open?): {1}" -f $wt.Path, "$out") }
        else { $moved++; Remove-Item -LiteralPath "$($wt.Path).lock" -ErrorAction SilentlyContinue; Write-Host ("moved   {0,-55} -> {1} ({2})" -f $wt.Path, $dest, $a.Reason) }
      }
    }
    Write-Host "worktree relocate: moved=$moved waiting=$waiting"
  }
  'remove' {
    if (-not $Path) { throw 'worktree remove: -Path is required.' }
    $full = (Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue)?.Path ?? $Path
    $main = Get-MainRoot $(if ($Repo) { $Repo } elseif (Test-Path -LiteralPath $full) { $full } else { (Get-Location).Path })
    $wt = Get-Worktrees $main | Where-Object { $_.Path -ieq $full.TrimEnd('\') }
    if (-not $wt) { throw "worktree remove: $full is not a registered worktree of $main." }
    $a = Get-Assessment $wt $main
    if ($a.App) { throw "worktree remove: refusing $($a.Path) - $($a.Reason). -Force does not override this (ADR 0018)." }
    $overridable = $a.Reason -like 'active*'
    if (-not $a.Removable -and -not ($Force -and $overridable)) { throw "worktree remove: refusing ($($a.Reason)). Commit+push or discard your own changes first; -Force only overrides the idle check." }
    if (Remove-WorktreeSafe $a.Path $main) { Write-Host "worktree: removed $($a.Path)"; Remove-BranchIfIntegrated $wt.Branch $main }
  }
}
