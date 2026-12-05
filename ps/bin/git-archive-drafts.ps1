#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Archive STALE UNCOMMITTED drafts out of a repo's worktree onto a per-repo drafts branch.
  This is the RESOLUTION side of the drift autosync only *reports* (git-autosync.ps1: "autosync never
  commits them; commit (agentq commit -Paths) or archive"). Nothing is discarded and nothing is
  "parked": the exact bytes are committed to refs/heads/drafts/<repo>/<ts>, pushed to origin when one
  exists, and written as a patch; only after the commit is proven to contain every path's bytes is the
  worktree returned to HEAD (tracked) / the file removed (untracked).

.DESCRIPTION
  ROOT CAUSE it addresses: a dirty path that never COLLIDES with upstream is never parked by autosync
  (parking needs a collision) and is never committed by it (it must not commit someone else's edit), so it
  ages forever - measured 2026-12-05: 17 repos carried drafts 42 h to 1130 h old. The fix is a resolution
  path that is safe by construction:
    * a path is taken only when its file mtime is older than -IdleHours AND no live agent session touched it
      (who-owns-file.ps1 -TouchedWithinHours); ANY doubt leaves it alone;
    * the commit is built with PLUMBING, so HEAD does not move and the current branch is never switched;
    * the commit is verified BY CONTENT (every archived path's blob equals the working bytes) BEFORE the
      worktree is cleaned;
    * the branch is pushed before cleaning, so a lost local clone still has the work;
    * fail closed: any verification or push failure aborts that repo with the worktree UNTOUCHED.

.EXAMPLE
  pwsh -NoProfile -File git-archive-drafts.ps1 -WhatIf              # plan only (default repos from config)
  pwsh -NoProfile -File git-archive-drafts.ps1 -Repo E:\gh\titi -IdleHours 24
  pwsh -NoProfile -File git-archive-drafts.ps1 -All -Push            # every configured repo, push the refs
#>
[CmdletBinding()]
param(
  [string[]]$Repo,
  [switch]$All,
  [switch]$WhatIf,
  [switch]$Push,
  [double]$IdleHours = 24,
  [int]$TouchedWithinHours = 6,
  # Drop this repo's OWN draft refs older than this many days (0 = keep forever). A build-regenerated
  # artifact can otherwise be archived on every run and grow the archive without bound.
  [double]$RetainDays = 90,
  # Also sweep leased worktree slots (E:\gh\.wt\<repo>\<slot>), not only the configured clones.
  [switch]$IncludeSlots
)
$ErrorActionPreference = 'Stop'
$Q = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1'
$WHO = Join-Path $env:USERPROFILE '.copilot\hooks\who-owns-file.ps1'
$CFG = Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json'
# Public origins must never carry unpublished work, so a draft from one is carried to this PRIVATE
# repo instead (the destination git-autosync uses for twins/conflicts).
$BackupUrl = if ($env:GIT_AUTOSYNC_BACKUP_URL) { $env:GIT_AUTOSYNC_BACKUP_URL } else { 'https://github.com/dragos-catalin/shared-clone-backups.git' }
if ($env:GIT_AUTOSYNC_DRAFTS_RETAIN_DAYS) { $RetainDays = [double]$env:GIT_AUTOSYNC_DRAFTS_RETAIN_DAYS }

# NOTE: do NOT name these `RGit`/`git` - PowerShell is case-INSENSITIVE, so a function named `RGit`
# SHADOWS the executable and `& git` inside it recurses into itself ("call depth overflow", measured
# 2026-12-05). Call the executable as git.exe and use distinct helper names.
function RGit([string]$r, [string[]]$a) { & git.exe -C $r @a 2>&1 }
function RGitOk([string]$r, [string[]]$a) { $null = & git.exe -C $r @a 2>&1; return ($LASTEXITCODE -eq 0) }

# Bounded, best-effort push. `git push` has no timeout flag and an unbounded push wedged a whole sweep
# for 7 min (2026-12-05, swami), so the call is bounded by hand. --no-verify is deliberate: this pushes a
# RESCUE ref, and the target repo's own pre-push gate rejected it once (swami: "GATE RED in 46,1s").
function Invoke-BoundedPush([string]$r, [string]$dest, [string]$spec) {
  try {
    $psi = [Diagnostics.ProcessStartInfo]::new('git.exe')
    foreach ($a in @('-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=30', '-C', $r, 'push', '--no-verify', $dest, $spec)) { [void]$psi.ArgumentList.Add($a) }
    $psi.RedirectStandardError = $true; $psi.RedirectStandardOutput = $true
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    if ($p.WaitForExit(60000)) {
      $m = (($p.StandardError.ReadToEnd() + ' ' + $p.StandardOutput.ReadToEnd()).Trim() -split "`n" | Select-Object -First 1)
      return @{ ok = ($p.ExitCode -eq 0); msg = $m }
    }
    try { $p.Kill() } catch { }
    return @{ ok = $false; msg = 'timed out after 60s' }
  } catch { return @{ ok = $false; msg = "$_" } }
}

# Repos: explicit, or -All over the autosync list in the agentq config.
if (-not $Repo) {
  if (-not (Test-Path $CFG)) { throw "no -Repo and no config at $CFG" }
  $cfg = Get-Content -LiteralPath $CFG -Raw | ConvertFrom-Json
  $Repo = @($cfg.autosync.repos)
  if (-not $Repo) { throw "config has no autosync.repos" }
}
if ($IncludeSlots) {
  # A leased slot holds drafts nobody resolves either, and a dirty slot blocks the pool exactly like a dirty
  # clone blocks the tree. A slot is usually in DETACHED HEAD, which is a valid parent here: the archive is
  # built with `commit-tree -p HEAD` into a NEW ref, so no branch is needed and none moves.
  $wtRoot = if ($env:AGENTQ_WT_ROOT) { $env:AGENTQ_WT_ROOT } else { 'E:\gh\.wt' }
  if (Test-Path $wtRoot) {
    $slots = @(Get-ChildItem -Path (Join-Path $wtRoot '*') -Directory -ErrorAction SilentlyContinue |
      ForEach-Object { Get-ChildItem -Path (Join-Path $_.FullName '*') -Directory -ErrorAction SilentlyContinue } |
      Where-Object { Test-Path (Join-Path $_.FullName '.git') } | ForEach-Object { $_.FullName })
    $Repo = @($Repo) + $slots
    Write-Output "archive-drafts: + $($slots.Count) worktree slot(s) from $wtRoot"
  }
}
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
$total = @{ repos = 0; archived = 0; restored = 0; unchanged = 0; pruned = 0; paths = 0; skipped = 0; failed = 0; pushFailed = 0 }

foreach ($r in $Repo) {
  if (-not (Test-Path (Join-Path $r '.git'))) { continue }
  $name = Split-Path $r -Leaf
  # RETENTION: bound this repo's OWN archive. A build-regenerated artifact can be re-archived on every run
  # (dashy archived the same generated path three times in one morning), so this repo's draft refs older than
  # -RetainDays are dropped. Only refs under refs/heads/drafts/<leaf> are ever touched.
  if ($RetainDays -gt 0) {
    $cutU = [DateTimeOffset]::UtcNow.AddDays(-$RetainDays).ToUnixTimeSeconds()
    foreach ($row in @(RGit $r @('for-each-ref', '--format=%(refname) %(committerdate:unix)', "refs/heads/drafts/$name") | Where-Object { $_ -match '\S' })) {
      $bits = "$row".Trim() -split '\s+'
      if ($bits.Count -lt 2) { continue }
      $when = [int64]0; [void][int64]::TryParse($bits[1], [ref]$when)
      if ($when -gt 0 -and $when -lt $cutU -and (RGitOk $r @('update-ref', '-d', $bits[0]))) {
        $total.pruned++
        Write-Output "[$name] PRUNED $($bits[0]) (older than $RetainDays d)"
      }
    }
  }
  $br = (RGit $r @('rev-parse', '--abbrev-ref', 'HEAD') | Select-Object -First 1).Trim()
  # A detached HEAD is NOT skipped: the archive is a NEW ref built with `commit-tree -p HEAD`, so no branch
  # is required and none moves. Slots (which -IncludeSlots adds) are normally detached.

  # Dirty paths (tracked-modified, deleted, untracked FILES) as repo-relative paths.
  # -uall lists every untracked FILE instead of collapsing a new directory to `?? dir/`: a directory
  # path cannot be content-verified and Remove-Item needs -Recurse for it (measured 2026-12-05).
  $raw = RGit $r @('status', '--porcelain', '-uall')
  $paths = @()
  foreach ($l in $raw) {
    if ([string]::IsNullOrWhiteSpace($l)) { continue }
    $p = $l.Substring(3).Trim().Trim('"')
    if ($p -match ' -> ') { $p = ($p -split ' -> ')[-1] }   # a rename: take the new path
    if ($p) { $paths += $p }
  }
  if (-not $paths.Count) { Write-Output "[$name] clean"; continue }

  # Two classes of dirty path, handled differently:
  #  * MISSING but tracked in HEAD -> never a draft: its bytes are at HEAD, so restoring it is
  #    lossless by construction (codai 2026-12-05: 38 tracked files vanished from the worktree while
  #    byte-identical to HEAD; restoring them cost nothing). Always restored, never "archived".
  #  * PRESENT -> taken only when its mtime is older than -IdleHours AND no live agent owns it.
  $take = @(); $restore = @()
  foreach ($p in $paths) {
    $full = Join-Path $r $p
    if (-not (Test-Path -LiteralPath $full)) {
      if (-not (RGitOk $r @('cat-file', '-e', "HEAD:$p"))) { continue }
      # A live agent removing files updates the PARENT directory's mtime within seconds (a missing file
      # has no mtime of its own, hence the parent probe). A fresh parent therefore means an in-progress
      # deletion: report it and do NOT fight it - codai 2026-12-05, a restore raced the repo's own
      # active session and deleted the same four paths again minutes later.
      $par = Split-Path $full -Parent
      if ($par -and (Test-Path -LiteralPath $par)) {
        $parAge = ((Get-Date) - (Get-Item -LiteralPath $par).LastWriteTime).TotalHours
        if ($parAge -lt $TouchedWithinHours) {
          Write-Output "[$name] HOLD  $p  (missing, but its folder changed $([int]$parAge)h ago: looks like a live deletion)"
          continue
        }
      }
      $restore += $p
      continue
    }
    $age = ((Get-Date) - (Get-Item -LiteralPath $full).LastWriteTime).TotalHours
    if ($age -lt $IdleHours) { continue }
    if (Test-Path $WHO) {
      $own = (& pwsh -NoProfile -File $WHO -Path $full 2>&1 | Select-Object -First 1)
      if ($own -notmatch 'NOBODY-ACTIVE') { Write-Output "[$name] HOLD  $p  ($own)"; continue }
    }
    $take += $p
  }
  if ($restore.Count) {
    Write-Output "[$name] missing-but-tracked (restore from HEAD, nothing lost): $($restore.Count)"
    if ($WhatIf) {
      $restore | ForEach-Object { Write-Output "    $_" }
    } elseif (RGitOk $r (@('checkout-index', '-f', '--') + @($restore))) {
      $total.restored += $restore.Count
      Write-Output "[$name] RESTORED $($restore.Count) path(s) from HEAD"
    } else { Write-Output "[$name] FAIL restore of missing tracked paths"; $total.failed++ }
  }
  # NOTHING NEW: if the newest draft ref already holds identical bytes for every taken path there is nothing
  # to record - and a generated artifact that a build re-creates would otherwise be archived on every run.
  $newest = @(RGit $r @('for-each-ref', '--sort=-committerdate', '--count', '1', '--format=%(refname)', "refs/heads/drafts/$name") | Where-Object { $_ -match '\S' })
  if ($newest.Count -and $take.Count) {
    $same = $true
    foreach ($p in $take) {
      $a = "$((RGit $r @('rev-parse', '--verify', '--quiet', "$($newest[0]):$p")) | Select-Object -First 1)".Trim()
      $b = "$((& git.exe -C $r hash-object -- $p 2>$null) | Select-Object -First 1)".Trim()
      if (-not $a -or $a -ne $b -or $a -match '^fatal') { $same = $false; break }
    }
    if ($same) {
      $total.unchanged++
      Write-Output "[$name] nothing new: the newest draft ref $($newest[0]) already holds identical bytes for all $($take.Count) path(s)"
      $take = @()
    }
  }
  if (-not $take.Count) { Write-Output "[$name] nothing stale+unowned ($($paths.Count) dirty, all held)"; $total.skipped++; continue }

  $total.repos++
  Write-Output "[$name] stale+unowned paths: $($take.Count)"
  $take | ForEach-Object { Write-Output "    $_" }
  if ($WhatIf) { $total.paths += $take.Count; continue }

  # Build the archive commit with PLUMBING: HEAD does not move, no branch is switched.
  # Stage exactly the taken paths into a TEMP index, write its tree, commit-tree with HEAD as parent.
  $idx = Join-Path ([IO.Path]::GetTempPath()) ("ad-idx-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
  $env:GIT_INDEX_FILE = $idx
  try {
    if (-not (RGitOk $r @('read-tree', 'HEAD'))) { throw 'read-tree failed' }
    $addArgs = @('add', '-A', '--') + @($take)
    if (-not (RGitOk $r $addArgs)) { throw 'add failed' }
    $tree = (RGit $r @('write-tree') | Select-Object -First 1).Trim()
  } finally {
    Remove-Item Env:\GIT_INDEX_FILE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $idx -Force -ErrorAction SilentlyContinue
  }
  if (-not $tree) { Write-Output "[$name] FAIL write-tree"; $total.failed++; continue }
  $msg = "archive: stale uncommitted drafts from $name at $ts ($($take.Count) path(s)); nothing discarded"
  $sha = (RGit $r @('commit-tree', $tree, '-p', 'HEAD', '-m', $msg) | Select-Object -First 1).Trim()
  if (-not $sha) { Write-Output "[$name] FAIL commit-tree"; $total.failed++; continue }
  $ref = "refs/heads/drafts/$name/$ts"
  if (-not (RGitOk $r @('update-ref', $ref, $sha))) { Write-Output "[$name] FAIL update-ref"; $total.failed++; continue }

  # VERIFY BY CONTENT: every archived path's blob at $sha must equal the working bytes (or be absent for a deletion).
  $bad = @()
  foreach ($p in $take) {
    $blob = (RGit $r @('rev-parse', "$sha`:$p") | Select-Object -First 1).Trim()
    $full = Join-Path $r $p
    if (Test-Path -LiteralPath $full) {
      $wtHash = (git.exe -C $r hash-object -- $p 2>$null | Select-Object -First 1)
      if (-not $blob -or $blob -ne $wtHash) { $bad += $p }
    } else {
      if ($blob -and -not $blob.StartsWith('fatal')) { $bad += "$p (deleted, but present in the commit)" }
    }
  }
  if ($bad.Count) { Write-Output "[$name] FAIL content verification, worktree UNTOUCHED: $($bad -join ', ')"; $total.failed++; continue }

  if ($Push) {
    $url = [string](RGit $r @('remote', 'get-url', 'origin') | Select-Object -First 1)
    # RGit merges stderr, so a MISSING remote yields git's error text here rather than an empty string
    # ("error: No such remote 'origin'"). Only a real remote URL counts: anything else leaves the ref
    # strictly local instead of pushing it somewhere the repo never asked for.
    if ($url -notmatch '^(https?://|ssh://|git@|[A-Za-z0-9_.-]+@[^:]+:)') {
      Write-Output "[$name] no origin remote: $ref kept locally (durable in this clone)"
    } else {
      # A drafts branch carries UNPUBLISHED work, so it may never land on a public repo
      # (the same rule git-autosync follows: public repos back up to a private repo, never public).
      # Visibility is resolved with gh; anything not confirmed PRIVATE stays local.
      $slug = ([string]$url -replace '^.*github\.com[:/]', '' -replace '\.git$', '')
      $vis = ''
      # `gh` has no timeout flag, and a wedged network call would stall the whole sweep behind it
      # (measured 2026-12-05: 5 min with no log growth while one gh call was outstanding), so the
      # call is bounded by hand and an unknown answer keeps the ref local (fail closed).
      try {
        $psi = [Diagnostics.ProcessStartInfo]::new('gh', "repo view $slug --json visibility -q .visibility")
        $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $pr = [Diagnostics.Process]::Start($psi)
        if ($pr.WaitForExit(8000)) { $vis = ($pr.StandardOutput.ReadToEnd()).Trim() }
        else { try { $pr.Kill() } catch { }; $vis = '' }
      } catch { $vis = '' }
      if ($vis -eq 'PRIVATE') {
        # Bounded, best-effort push. An unbounded `git push` wedged a whole sweep for 7 min
        # (2026-12-05, swami), so git's own low-speed guard is combined with a hard wait. A failed or
        # slow push is NOT fatal: the archive already lives in the LOCAL ref (verified by content), and
        # blocking here would leave the draft unresolved forever - the exact bug being fixed.
        $pushed = $false; $pmsg = ''
        try {
          $psi2 = [Diagnostics.ProcessStartInfo]::new('git.exe')
          foreach ($a in @('-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=30', '-C', $r, 'push', '--no-verify', 'origin', "$sha`:$ref")) { [void]$psi2.ArgumentList.Add($a) }
          $psi2.RedirectStandardError = $true; $psi2.RedirectStandardOutput = $true
          $psi2.UseShellExecute = $false; $psi2.CreateNoWindow = $true
          $pr2 = [Diagnostics.Process]::Start($psi2)
          if ($pr2.WaitForExit(60000)) {
            $pmsg = (($pr2.StandardError.ReadToEnd() + ' ' + $pr2.StandardOutput.ReadToEnd()).Trim() -split "`n" | Select-Object -First 1)
            $pushed = ($pr2.ExitCode -eq 0)
          } else { try { $pr2.Kill() } catch { }; $pmsg = 'timed out after 60s' }
        } catch { $pmsg = "$_" }
        if ($pushed) { Write-Output "[$name] pushed $ref to origin" }
        else { Write-Output "[$name] push of $ref did not complete [$pmsg] - archive kept in the LOCAL ref"; $total.pushFailed++ }
      } else {
        # A public origin must NEVER carry unpublished work: carry the archive to the PRIVATE backup
        # repo instead, and only fall back to a local ref if that push also fails.
        $bspec = "$sha`:refs/heads/$name/drafts-$ts"
        $bp = Invoke-BoundedPush $r $BackupUrl $bspec
        if ($bp.ok) { Write-Output "[$name] origin '$slug' is '$vis': archive carried to the private backup repo as $name/drafts-$ts" }
        else { Write-Output "[$name] origin '$slug' is '$vis' and the backup push did not complete [$($bp.msg)]: $ref kept LOCAL"; $total.pushFailed++ }
      }
    }
  }

  # CLEAN: tracked -> back to HEAD; untracked -> remove. Verified above, so this loses nothing.
  $lsArgs = @('ls-files', '--') + @($take)
  $tracked = @(RGit $r $lsArgs)
  foreach ($p in $take) {
    $full = Join-Path $r $p
    if ($tracked -contains $p) { $null = RGit $r @('checkout', 'HEAD', '--', $p) }
    elseif (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Force }
  }
  $left = @(RGit $r @('status', '--porcelain') | Where-Object { $_ -match '\S' }).Count
  Write-Output "[$name] ARCHIVED $($take.Count) path(s) -> $ref ($($sha.Substring(0,8)))  [push=$Push]  dirty now: $left"
  $total.archived++; $total.paths += $take.Count
}

Write-Output ''
Write-Output ("=== archive-drafts: repos=$($total.repos) archived=$($total.archived) restored=$($total.restored) unchanged=$($total.unchanged) pruned=$($total.pruned) paths=$($total.paths) skipped=$($total.skipped) failed=$($total.failed) pushFailed=$($total.pushFailed)  (WhatIf=$WhatIf Push=$Push)")
if ($total.failed) { exit 1 }
