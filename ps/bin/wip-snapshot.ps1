#requires -version 7
<#
  wip-snapshot.ps1 - periodic working-state snapshotter for shared clones.

  WHY (codai 2026-11-25): a newly written UNTRACKED file was gone within ~30 min of being written, in the
  same window the scheduled task git-autosync fast-forwarded that clone. Nothing in git held it: no backup
  ref, nothing under ~/.codai/parked. git-autosync only captures the dirty state when a COLLIDING path
  forces it, so a brand-new untracked file that upstream never touches is captured nowhere.

  WHAT IT DOES: for every active shared clone with ANY uncommitted state - staged, unstaged or
  untracked-not-ignored - it builds a commit in a TEMPORARY index (GIT_INDEX_FILE under ~/.codai) and
  stores it at

      refs/backup/snapshot/<repo>/<yyyyMMdd-HHmmss>

  The REAL index and the WORKING TREE are never touched: `read-tree HEAD` + `add -A` run against the
  throwaway index, and only refs and objects are written into the clone. The ref pins those objects, so
  `git gc --prune=now` cannot collect them.

  RESTORE (one command, in any clone that holds the ref):
      git -C <repo> show <ref>:<path>                  # print the exact captured content
      git -C <repo> restore --source=<ref> -- <path>   # put it back (in a worktree, one path at a time)

  The ref and the restore command are printed at the end of every run and appended to the log; one JSON
  line per repo plus one run-summary line is appended to ~/.codai/coord/snapshots.jsonl.

  USAGE
      wip-snapshot.ps1 -Repo E:\gh\codai                # one clone
      wip-snapshot.ps1 -All                             # every autosync repo (what the task runs)
      wip-snapshot.ps1 -All -IncludeSlots               # ... plus its leased worktree slots
      wip-snapshot.ps1 -All -Push                       # ... and mirror the newest snapshot off-clone

  SCHEDULING: task `codai-shared-clone-snapshot`, every 5 min, hidden, via wscript + hidden-run.vbs
  (the same proven shape as codai-dead-lease-reaper). Exit 0 = a pass completed (a clean repo is not an
  error), 2 = no target given, 3 = lock held / budget out.
#>
[CmdletBinding()]
param(
  [string[]]$Repo = @(),
  [switch]$All,
  [switch]$IncludeSlots,
  [switch]$Push,
  [switch]$Quiet,
  [switch]$NoLock,
  [string]$BackupUrl = '',
  [string]$WtRoot = 'E:\gh\.wt',
  [int]$Keep = 288,
  [int]$MaxSeconds = 240,
  [string]$IndexRoot = '',
  [string]$Jsonl = '',
  [string]$ConfigPath = '',
  [string]$LogPath = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

if (-not $IndexRoot) { $IndexRoot = Join-Path $HOME '.codai\snapshot-index' }
if (-not $Jsonl) { $Jsonl = Join-Path $HOME '.codai\coord\snapshots.jsonl' }
if (-not $LogPath) { $LogPath = Join-Path $HOME '.codai\logs\wip-snapshot.log' }
if (-not $ConfigPath) { $ConfigPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $HOME '.copilot\bin\agentq-config.json' } }
if (-not $BackupUrl) {
  $BackupUrl = if ($env:CODAI_SNAPSHOT_BACKUP_URL) { $env:CODAI_SNAPSHOT_BACKUP_URL } else { 'https://github.com/dragos-catalin/shared-clone-backups.git' }
}
$quietMode = [bool]$Quiet
if ($LogPath) { New-Item -ItemType Directory -Force -Path (Split-Path $LogPath) -ErrorAction SilentlyContinue | Out-Null }
# Every line goes to the run log first: a scheduled task launched through wscript has no console, so the
# log file is the only surviving evidence of what a tick did.
function Say([string]$s) {
  if ($LogPath) { try { Add-Content -LiteralPath $LogPath -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $s) } catch { } }
  if (-not $quietMode) { Write-Output $s }
}

# One writer at a time: the scheduled tick and a manual run must not interleave (they would fight over the
# temp index). IgnoreNew covers the task; this covers the rest. A lock older than 10 min is taken over, so
# a killed run cannot wedge the snapshotter for ever.
$lockPath = Join-Path $HOME '.codai\wip-snapshot.lock'
if (-not $NoLock) {
  try {
    New-Item -ItemType Directory -Force -Path (Split-Path $lockPath) | Out-Null
    if ((Test-Path -LiteralPath $lockPath) -and ((Get-Date) - (Get-Item -LiteralPath $lockPath).LastWriteTime).TotalMinutes -lt 10) {
      Say 'wip-snapshot: another run holds the lock; nothing to do'
      exit 3
    }
    [IO.File]::WriteAllText($lockPath, "$PID $([DateTime]::UtcNow.ToString('o'))")
  } catch { }
}

$sw = [Diagnostics.Stopwatch]::StartNew()
Say "wip-snapshot start (pid $PID)"

# git wrapper: never touches cwd, never takes optional locks (never writes the index opportunistically).
# NOTE: git.exe, never `git` - a PowerShell function named Git shadows the external command (PowerShell is
# case-insensitive), so `& git` inside it would recurse into this very function until the stack dies.
function Git([string]$dir, [string[]]$a) {
  # Native stderr redirected with 2>&1 arrives as ErrorRecord objects, and this script runs with
  # $ErrorActionPreference='Stop': writing one to the pipeline THROWS, or at best leaves the caller
  # reading a meaningless $LASTEXITCODE. `git add -A` prints a CRLF warning on such a working copy, so
  # EVERY repo in that state was reported as a failed capture and produced no ref at all (real clone
  # E:\gh\codai, 2026-11-26: "add -A failed: warning: in the working copy of ... CRLF will be replaced").
  # Run the child under Continue so only git's own exit code decides, and hand the text back as strings.
  $eap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $out = @(& git.exe -C $dir --no-optional-locks @a 2>&1 | ForEach-Object { "$_" }) }
  finally { $ErrorActionPreference = $eap }
  [pscustomobject]@{ Rc = $LASTEXITCODE; Out = $out }
}
# One short answer, or $null: a failed git run returns nothing, and a bare .Trim() on that is a crash.
function GitOne([string]$dir, [string[]]$a) {
  $r = Git $dir $a
  $keep = @($r.Out | Where-Object { $_ -and $_ -notmatch '^(fatal|error|usage|warning)' })
  if ($keep.Count) { return "$($keep[0])".Trim() }
  return $null
}

function Snapshot-One([string]$dir, [string]$role) {
  $rec = [ordered]@{
    ts = [DateTime]::UtcNow.ToString('o'); dir = $dir; repo = (Split-Path $dir -Leaf); role = $role
    status = 'ok'; ref = $null; sha = $null; paths = 0; pushed = $false; pruned = 0; ms = 0
    # Declared up front: Set-StrictMode 3 throws on a property that only appears on the error path, and the
    # reporting loop reads $rec.error for every record.
    error = $null; pushError = $null
  }
  $step = [Diagnostics.Stopwatch]::StartNew()
  $top = GitOne $dir @('rev-parse', '--show-toplevel')
  if (-not $top) { $rec.status = 'not-a-repo'; $rec.ms = [int]$step.ElapsedMilliseconds; return $rec }
  $top = "$top".TrimEnd('\', '/')
  $name = Split-Path $top -Leaf

  # `@()` goes OUTSIDE the member access: `@(git ...).Out` collapses to a STRING when git printed one
  # line, and under Set-StrictMode 3 a string has no .Count ("The property 'Count' cannot be found").
  $st = @((Git $top @('-c', 'core.quotepath=off', 'status', '--porcelain')).Out)
  if (-not $st.Count) { $rec.status = 'clean'; $rec.ms = [int]$step.ElapsedMilliseconds; return $rec }
  $rec.paths = $st.Count

  New-Item -ItemType Directory -Force -Path $IndexRoot | Out-Null
  $idx = Join-Path $IndexRoot ('idx-' + [guid]::NewGuid().ToString('n') + '.tmp')
  $tree = $null
  $oldIdx = $env:GIT_INDEX_FILE
  try {
    $env:GIT_INDEX_FILE = $idx
    $rt = Git $top @('read-tree', 'HEAD')
    if ($rt.Rc -ne 0) { throw 'read-tree HEAD failed' }
    # NO pathspec here, and in particular never ':(exclude).copilot-tmp': naming an IGNORED path as a
    # pathspec makes `git add` exit 1 ("The following paths are ignored by one of your .gitignore files")
    # while producing the SAME tree the plain form produces (measured 2026-11-26 on E:\gh\codai:
    # ':(exclude).copilot-tmp' -> rc=1, `add -A` -> rc=0, both tree ead4f3eebf2e). .copilot-tmp is
    # gitignored everywhere, so plain `add -A` already leaves it out - and the old form made every repo
    # in that state report a failed capture with no ref, i.e. the safety net captured NOTHING.
    $ad = Git $top @('add', '-A')
    # The cause is the LAST stderr line (warnings come first): quoting the first two lines once hid a
    # real 'paths are ignored' error behind two CRLF warnings.
    if ($ad.Rc -ne 0) { throw ('add -A failed (rc ' + $ad.Rc + '): ' + ((@($ad.Out | Where-Object { $_ }) | Select-Object -Last 3) -join ' | ')) }
    $tree = GitOne $top @('write-tree')
    if (-not $tree) { throw 'write-tree returned nothing' }
  } catch {
    $rec.status = 'error'; $rec.error = "$($_.Exception.Message)"
  } finally {
    if ($null -ne $oldIdx) { $env:GIT_INDEX_FILE = $oldIdx } else { Remove-Item Env:\GIT_INDEX_FILE -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $idx -Force -ErrorAction SilentlyContinue
  }
  if (-not $tree) { $rec.ms = [int]$step.ElapsedMilliseconds; return $rec }

  # A tree identical to the newest snapshot for this repo holds nothing new: reuse the ref, skip the commit.
  $prevRef = GitOne $top @('for-each-ref', '--sort=-creatordate', '--count', '1', '--format=%(refname)', "refs/backup/snapshot/$name/")
  if ($prevRef) {
    $prevTree = GitOne $top @('rev-parse', "$prevRef^{tree}")
    if ($prevTree -and $prevTree -eq $tree) {
      $rec.status = 'unchanged'; $rec.ref = $prevRef; $rec.sha = (GitOne $top @('rev-parse', $prevRef))
      $rec.ms = [int]$step.ElapsedMilliseconds; return $rec
    }
  }

  $ts = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
  $ref = "refs/backup/snapshot/$name/$ts"
  $msg = "snapshot: uncommitted state of the $name clone ($($st.Count) path(s), role $role) at $ts; captured by wip-snapshot, nothing discarded"
  $sha = GitOne $top @('commit-tree', $tree, '-p', 'HEAD', '-m', $msg)
  if (-not $sha) { $rec.status = 'error'; $rec.error = 'commit-tree returned nothing'; $rec.ms = [int]$step.ElapsedMilliseconds; return $rec }
  $ur = Git $top @('update-ref', $ref, $sha)
  if ($ur.Rc -ne 0) { $rec.status = 'error'; $rec.error = 'update-ref failed'; $rec.ms = [int]$step.ElapsedMilliseconds; return $rec }
  $rec.ref = $ref; $rec.sha = $sha

  # Bound local growth: keep the newest $Keep snapshot refs per repo. Only refs THIS tool creates under
  # refs/backup/snapshot/<name>/ are ever considered.
  $allRefs = @((Git $top @('for-each-ref', '--sort=-creatordate', '--format=%(refname)', "refs/backup/snapshot/$name/")).Out) |
    ForEach-Object { "$_".Trim() } | Where-Object { $_ }
  foreach ($drop in @($allRefs | Select-Object -Skip $Keep)) {
    if ((Git $top @('update-ref', '-d', $drop)).Rc -eq 0) { $rec.pruned++ }
  }

  if ($Push) {
    # Off-clone copy, one rolling ref per repo so the backup repository does not accumulate refs. Never
    # interactive: a credential prompt inside a scheduled task is a hang, so fail fast instead.
    $env:GIT_TERMINAL_PROMPT = '0'; $env:GCM_INTERACTIVE = 'never'
    $pr = Git $top @('push', '-q', '--no-verify', '--force', $BackupUrl, "$($sha):refs/heads/backup/snapshot/$name/latest")
    $rec.pushed = ($pr.Rc -eq 0)
    if (-not $rec.pushed) { $rec.pushError = (($pr.Out | Select-Object -First 2) -join ' | ') }
  }
  $rec.ms = [int]$step.ElapsedMilliseconds
  return $rec
}

# --- resolve the repo list ---------------------------------------------------------------
$list = [Collections.Generic.List[string]]::new()
if ($All) {
  if (Test-Path -LiteralPath $ConfigPath) {
    try {
      $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
      if ($cfg.PSObject.Properties.Name -contains 'autosync' -and $cfg.autosync.PSObject.Properties.Name -contains 'repos') {
        foreach ($r in @($cfg.autosync.repos)) { if ($r) { $list.Add("$r") } }
      }
    } catch { }
  }
}
foreach ($r in @($Repo)) { if ($r) { foreach ($one in ($r -split ',')) { if ($one) { $list.Add("$one") } } } }
if (-not $list.Count) { Say 'wip-snapshot: -Repo <path> or -All'; exit 2 }

$targets = [Collections.Generic.List[object]]::new()
foreach ($r in @($list | Select-Object -Unique)) {
  if (-not (Test-Path -LiteralPath $r)) { continue }
  $targets.Add([pscustomobject]@{ dir = $r; role = 'clone' })
  if ($IncludeSlots) {
    $slotRoot = Join-Path $WtRoot (Split-Path $r -Leaf)
    if (Test-Path -LiteralPath $slotRoot) {
      foreach ($s in @(Get-ChildItem -LiteralPath $slotRoot -Directory -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath (Join-Path $s.FullName '.git')) { $targets.Add([pscustomobject]@{ dir = $s.FullName; role = 'slot' }) }
      }
    }
  }
}

New-Item -ItemType Directory -Force -Path (Split-Path $Jsonl) | Out-Null
$jsonlEnc = [Text.UTF8Encoding]::new($false)
$sum = [ordered]@{ clone = 0; slot = 0; captured = 0; unchanged = 0; clean = 0; error = 0; pushed = 0; pruned = 0 }
$rather = [Collections.Generic.List[object]]::new()

foreach ($t in $targets) {
  if ($sw.Elapsed.TotalSeconds -gt $MaxSeconds) { Say "wip-snapshot: budget ${MaxSeconds}s reached; remaining dir(s) deferred to the next run"; break }
  $rec = Snapshot-One $t.dir $t.role
  $sum[$t.role] = [int]$sum[$t.role] + 1
  switch ("$($rec.status)") {
    'clean' { $sum.clean = [int]$sum.clean + 1 }
    'unchanged' { $sum.unchanged = [int]$sum.unchanged + 1; $rather.Add($rec) }
    'ok' { $sum.captured = [int]$sum.captured + 1; $rather.Add($rec) }
    'error' { $sum.error = [int]$sum.error + 1; $rather.Add($rec) }
  }
  if ($rec.pushed) { $sum.pushed = [int]$sum.pushed + 1 }
  $sum.pruned = [int]$sum.pruned + [int]$rec.pruned
  [IO.File]::AppendAllText($Jsonl, (($rec | ConvertTo-Json -Compress -Depth 4) + "`n"), $jsonlEnc)
}

# --- the ref and the restore command, every run ------------------------------------------
foreach ($rec in $rather) {
  $what = $(if ($rec.ref) { $rec.ref } else { 'ERROR - nothing captured' })
  Say ("SNAPSHOT {0} [{1}] {2}  ({3} path(s), {4} ms{5})" -f $rec.repo, $rec.role, $what, $rec.paths, $rec.ms, $(if ($rec.error) { ', ' + $rec.error } else { '' }))
  # A restore command with an empty ref (`show :<path>`) is worse than none: say only what is true.
  if ($rec.ref) { Say ("  restore: git -C ""{0}"" show {1}:<path>" -f $rec.dir, $rec.ref) }
}
$runLine = [ordered]@{
  ts = [DateTime]::UtcNow.ToString('o'); kind = 'run'; ms = [int]$sw.ElapsedMilliseconds
  clones = $sum.clone; slots = $sum.slot; captured = $sum.captured; unchanged = $sum.unchanged
  clean = $sum.clean; error = $sum.error; pushed = $sum.pushed; pruned = $sum.pruned; compiler = 'wip-snapshot'
}
[IO.File]::AppendAllText($Jsonl, (($runLine | ConvertTo-Json -Compress -Depth 4) + "`n"), $jsonlEnc)
Say ("wip-snapshot: {0} clone(s) + {1} slot(s) - captured {2}, unchanged {3}, clean {4}, error {5}; pushed {6}; pruned {7}; {8} ms" -f `
    $sum.clone, $sum.slot, $sum.captured, $sum.unchanged, $sum.clean, $sum.error, $sum.pushed, $sum.pruned, [int]$sw.ElapsedMilliseconds)

Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
exit 0
