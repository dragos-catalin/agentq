<#
.SYNOPSIS
  Save an agent's scratch work into a durable, content-deduplicated git archive BEFORE anything deletes it.

.WHY THIS EXISTS
  Agents are interrupted and never come back. Their plans, trackers, scripts and results sit in scratch
  directories that the nightly stray-reaper deleted after three days, judged only by the top-level
  directory's LastWriteTime. On 2026-12-05 a complete canonical tracker programme (W1-W9) was found in
  E:\gh\.scratch three days before deletion, by luck. The reaper now calls Save-AgentWork first and
  deletes NOTHING it could not archive (fail closed).

.DESIGN
  One bare git repository (default E:\gh\.archive\agent-work.git, override with $env:AGENTQ_WORK_ARCHIVE).
  Every saved entry becomes one commit under refs/archive/<yyyyMMdd>/<label>-<HHmmss>. Git stores each
  distinct file content once, so twenty near-identical repo exports cost about one.
    - Skipped and listed in the commit's ARCHIVE-SKIPPED.tsv (path, bytes, reason): node_modules, .git,
      build outputs (target, dist, .next, ...), compiled binaries, and any file over -MaxFileMB. These are
      regenerable; the list says what was there.
    - A nested git repository (a .git dir or file) contributes its UNPUSHED commits as a thin bundle
      (ARCHIVE-GIT/<rel>.bundle: branches + HEAD not reachable from any remote-tracking ref) plus
      ARCHIVE-GIT/<rel>.txt (HEAD, branch, remotes, status). Pushed history is recoverable from origin.
    - ARCHIVE-META.txt carries the source path, the label, PURPOSE.txt and the counts.
  An index line per save is appended to <archive>\..\index.jsonl for grep without git.

.USAGE
  work-archive.ps1 save    -Path <dir|file> [-Label <name>] [-MaxFileMB 100]
  work-archive.ps1 list    [-Filter <substring>]
  work-archive.ps1 show    -Ref <ref>                       # file list of one saved entry
  work-archive.ps1 restore -Ref <ref> -To <empty dir>       # materialise it again
  . work-archive.ps1 -Library                                # dot-source: functions only
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)][ValidateSet('save', 'list', 'show', 'restore')][string]$Command,
  [string]$Path,
  [string]$Label,
  [string]$Ref,
  [string]$To,
  [string]$Filter,
  [int]$MaxFileMB = 100,
  [string]$Archive,
  [switch]$Library
)

$script:WaSkipDirs = @('node_modules', '.git', 'target', '.next', 'dist', 'build', '.venv', 'venv', '__pycache__',
  '.turbo', '.gradle', '.pnpm-store', 'coverage', '.cache', '.mypy_cache', '.pytest_cache', '.ruff_cache', 'obj')
$script:WaSkipExt = @('.exe', '.dll', '.pdb', '.obj', '.o', '.lib', '.a', '.so', '.dylib', '.rlib', '.rmeta',
  '.jar', '.class', '.apk', '.aab', '.msi', '.iso', '.vhdx', '.tsbuildinfo', '.pyc')

function Get-WorkArchivePath {
  if ($env:AGENTQ_WORK_ARCHIVE) { return $env:AGENTQ_WORK_ARCHIVE }
  if (Test-Path -LiteralPath 'E:\gh') { return 'E:\gh\.archive\agent-work.git' }
  return (Join-Path $HOME '.codai\archive\agent-work.git')
}

function Initialize-WorkArchive([string]$GitDir) {
  if (Test-Path -LiteralPath (Join-Path $GitDir 'HEAD')) { return }
  New-Item -ItemType Directory -Force -Path $GitDir | Out-Null
  & git init --bare --quiet -- $GitDir 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "git init --bare failed for $GitDir" }
  & git --git-dir=$GitDir config core.longpaths true
  # The archive is the last copy: never let an automatic gc expire anything in it.
  & git --git-dir=$GitDir config gc.pruneExpire never
  & git --git-dir=$GitDir config gc.reflogExpire never
  & git --git-dir=$GitDir config core.logAllRefUpdates always
}

# cmd's redirect hands git the raw bytes of a UTF-8 file, which is what --stdin-paths / --index-info read.
# Every path on this command line is one this script created, so no user text is ever interpolated.
function Invoke-GitFile([string]$GitDir, [string]$GitArgs, [string]$InFile, [string]$OutFile, [hashtable]$EnvVars) {
  $saved = @{}
  if ($EnvVars) { foreach ($k in $EnvVars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $EnvVars[$k]) } }
  try {
    $cmd = "git --git-dir=`"$GitDir`" $GitArgs < `"$InFile`""
    if ($OutFile) { $cmd += " > `"$OutFile`"" }
    & $env:ComSpec /d /c $cmd 2>&1 | Out-Null
    return $LASTEXITCODE
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
}

# Newest LastWriteTime anywhere under $Path (same skip rules as the archive walk), stopping as soon as
# one entry is newer than $StopIfNewerThan. A directory's own stamp only moves when a DIRECT child is
# added or removed, so deep, active work looks old to a top-level check - this is the real age.
function Get-NewestWriteTime([string]$Path, [datetime]$StopIfNewerThan = [datetime]::MaxValue) {
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if (-not $item) { return [datetime]::MinValue }
  $newest = $item.LastWriteTime
  if (-not $item.PSIsContainer) { return $newest }
  $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
  $stack.Push([System.IO.DirectoryInfo]::new($item.FullName))
  while ($stack.Count -gt 0) {
    $d = $stack.Pop()
    try { $children = $d.EnumerateFileSystemInfos() } catch { continue }
    try {
      foreach ($c in $children) {
        if ($c.LastWriteTime -gt $newest) { $newest = $c.LastWriteTime; if ($newest -gt $StopIfNewerThan) { return $newest } }
        if (($c.Attributes -band [IO.FileAttributes]::Directory) -and -not ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
          ($script:WaSkipDirs -notcontains $c.Name)) { $stack.Push([System.IO.DirectoryInfo]$c) }
      }
    } catch { continue }
  }
  return $newest
}

function ConvertTo-RefSafe([string]$s) {
  $s = ($s -replace '[^A-Za-z0-9._-]+', '-').Trim('-.')
  if (-not $s) { $s = 'entry' }
  if ($s.Length -gt 80) { $s = $s.Substring(0, 80).Trim('-.') }
  return $s
}

function Save-NestedRepo([string]$RepoDir, [string]$Rel, [string]$Stage, [System.Collections.Generic.List[object]]$Extra) {
  $relSafe = ($Rel -replace '[\\/:]+', '__'); if (-not $relSafe) { $relSafe = 'root' }
  $info = New-Object System.Collections.Generic.List[string]
  $info.Add("repo: $Rel")
  $head = (& git -C $RepoDir rev-parse --verify -q HEAD 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $head) {
    $info.Add('head: (none - no commits or a broken gitdir; the working files are in the snapshot)')
  } else {
    $info.Add("head: $head")
    $info.Add("branch: $((& git -C $RepoDir symbolic-ref -q --short HEAD 2>$null))")
    foreach ($r in @(& git -C $RepoDir remote -v 2>$null)) { $info.Add("remote: $r") }
    $unpushed = @(& git -C $RepoDir rev-list --branches HEAD --not --remotes 2>$null)
    $info.Add("unpushed-commits: $($unpushed.Count)")
    if ($unpushed.Count -gt 0) {
      $bundle = Join-Path $Stage ("$relSafe.bundle")
      & git -C $RepoDir bundle create --quiet $bundle HEAD --branches --not --remotes 2>&1 | Out-Null
      if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $bundle)) { throw "git bundle failed for nested repo $Rel" }
      $Extra.Add([pscustomobject]@{ Rel = "ARCHIVE-GIT/$relSafe.bundle"; File = $bundle })
      $info.Add("bundle: ARCHIVE-GIT/$relSafe.bundle  (restore: git fetch <bundle> 'refs/heads/*:refs/remotes/archived/*')")
    }
    $st = @(& git -C $RepoDir status --porcelain 2>$null | Select-Object -First 200)
    $info.Add("status (first 200, files themselves are in the snapshot):")
    foreach ($l in $st) { $info.Add("  $l") }
  }
  $txt = Join-Path $Stage ("$relSafe.txt")
  [IO.File]::WriteAllLines($txt, $info, [Text.UTF8Encoding]::new($false))
  $Extra.Add([pscustomobject]@{ Rel = "ARCHIVE-GIT/$relSafe.txt"; File = $txt })
}

<#
  Returns [pscustomobject]@{ Ok; Ref; Commit; Files; Bytes; Skipped; Repos; Error }.
  Never throws: a caller that deletes after this must test .Ok and keep the entry when it is false.
#>
function Save-AgentWork {
  param([Parameter(Mandatory)][string]$Path, [string]$Label, [int]$MaxFileMB = 100, [string]$Archive, [string]$Source = 'manual')
  $res = [pscustomobject]@{ Ok = $false; Ref = $null; Commit = $null; Files = 0; Bytes = [long]0; Skipped = 0; Repos = 0; Error = $null }
  $stage = $null
  try {
    if (-not $Archive) { $Archive = Get-WorkArchivePath }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $full = $item.FullName.TrimEnd('\')
    if (-not $Label) { $Label = $item.Name }
    Initialize-WorkArchive $Archive
    $stage = Join-Path (Split-Path -Parent $Archive) ('.stage-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null

    $files = New-Object System.Collections.Generic.List[object]   # Rel, File
    $skipped = New-Object System.Collections.Generic.List[string]
    $extra = New-Object System.Collections.Generic.List[object]
    $maxBytes = [long]$MaxFileMB * 1MB

    if (-not $item.PSIsContainer) {
      if ($item.Length -le $maxBytes) { $files.Add([pscustomobject]@{ Rel = $item.Name; File = $full }); $res.Bytes += $item.Length }
      else { $skipped.Add("$($item.Name)`t$($item.Length)`tover-$MaxFileMB-MB") }
    } else {
      $stack = New-Object System.Collections.Generic.Stack[string]
      $stack.Push($full)
      while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $relDir = if ($dir.Length -gt $full.Length) { $dir.Substring($full.Length + 1) } else { '' }
        $gitMarker = Join-Path $dir '.git'
        if (Test-Path -LiteralPath $gitMarker) { Save-NestedRepo $dir $relDir $stage $extra; $res.Repos++ }
        try { $children = @([System.IO.DirectoryInfo]::new($dir).EnumerateFileSystemInfos()) }
        catch { $skipped.Add("$relDir`t0`tunreadable: $($_.Exception.Message)"); continue }
        foreach ($c in $children) {
          $rel = if ($relDir) { "$relDir\$($c.Name)" } else { $c.Name }
          if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { $skipped.Add("$rel`t0`treparse-point"); continue }
          if ($c.Attributes -band [IO.FileAttributes]::Directory) {
            if ($script:WaSkipDirs -contains $c.Name) { $skipped.Add("$rel\`t0`tskipped-dir"); continue }
            $stack.Push($c.FullName); continue
          }
          if ($c.Name -eq '.git') { continue }
          if ($rel -match "[`r`n`t]") { $skipped.Add(($rel -replace "[`r`n`t]", '?') + "`t$($c.Length)`tunencodable-name"); continue }
          if ($script:WaSkipExt -contains $c.Extension.ToLowerInvariant()) { $skipped.Add("$rel`t$($c.Length)`tbinary-build-output"); continue }
          if ($c.Length -gt $maxBytes) { $skipped.Add("$rel`t$($c.Length)`tover-$MaxFileMB-MB"); continue }
          $files.Add([pscustomobject]@{ Rel = $rel; File = $c.FullName }); $res.Bytes += $c.Length
        }
      }
    }

    $purpose = ''
    $pp = Join-Path $full 'PURPOSE.txt'
    if ($item.PSIsContainer -and (Test-Path -LiteralPath $pp)) { $purpose = (Get-Content -LiteralPath $pp -Raw -ErrorAction SilentlyContinue) }
    $metaFile = Join-Path $stage 'ARCHIVE-META.txt'
    [IO.File]::WriteAllText($metaFile, (@(
          "source:   $full"
          "label:    $Label"
          "saved-by: $Source (pid $PID, $env:COMPUTERNAME)"
          "saved-at: $((Get-Date).ToString('o'))"
          "newest:   $((Get-NewestWriteTime $full).ToString('o'))"
          "files:    $($files.Count) ($([math]::Round($res.Bytes / 1MB, 1)) MB)"
          "skipped:  $($skipped.Count) (see ARCHIVE-SKIPPED.tsv)"
          "repos:    $($res.Repos) nested git repo(s) (see ARCHIVE-GIT/)"
          ''
          '--- PURPOSE.txt ---'
          $purpose
        ) -join "`n"), [Text.UTF8Encoding]::new($false))
    $extra.Add([pscustomobject]@{ Rel = 'ARCHIVE-META.txt'; File = $metaFile })
    $skipFile = Join-Path $stage 'ARCHIVE-SKIPPED.tsv'
    [IO.File]::WriteAllLines($skipFile, [string[]](@("path`tbytes`treason") + $skipped), [Text.UTF8Encoding]::new($false))
    $extra.Add([pscustomobject]@{ Rel = 'ARCHIVE-SKIPPED.tsv'; File = $skipFile })

    $all = New-Object System.Collections.Generic.List[object]
    $all.AddRange($files); $all.AddRange($extra)
    $pathsFile = Join-Path $stage 'paths.txt'
    $shaFile = Join-Path $stage 'shas.txt'
    [IO.File]::WriteAllLines($pathsFile, [string[]]@($all | ForEach-Object { $_.File }), [Text.UTF8Encoding]::new($false))
    $rc = Invoke-GitFile $Archive 'hash-object -w --no-filters --stdin-paths' $pathsFile $shaFile
    if ($rc -ne 0) { throw "git hash-object failed (exit $rc)" }
    $shas = [IO.File]::ReadAllLines($shaFile)
    if ($shas.Count -ne $all.Count) { throw "git hash-object returned $($shas.Count) ids for $($all.Count) files" }

    $sb = [Text.StringBuilder]::new()
    for ($i = 0; $i -lt $all.Count; $i++) {
      $p = $all[$i].Rel -replace '\\', '/'
      [void]$sb.Append("100644 $($shas[$i])`t$p").Append([char]0)
    }
    $indexInfo = Join-Path $stage 'index-info.bin'
    [IO.File]::WriteAllText($indexInfo, $sb.ToString(), [Text.UTF8Encoding]::new($false))
    $idx = Join-Path $stage 'index'
    $envs = @{ GIT_INDEX_FILE = $idx }
    $rc = Invoke-GitFile $Archive 'update-index -z --add --index-info' $indexInfo $null $envs
    if ($rc -ne 0) { throw "git update-index failed (exit $rc)" }
    $saved = [Environment]::GetEnvironmentVariable('GIT_INDEX_FILE')
    try {
      $env:GIT_INDEX_FILE = $idx
      $tree = (& git --git-dir=$Archive write-tree 2>&1)
      if ($LASTEXITCODE -ne 0) { throw "git write-tree failed: $tree" }
    } finally { $env:GIT_INDEX_FILE = $saved }

    $ts = Get-Date
    $refName = "refs/archive/$($ts.ToString('yyyyMMdd'))/$(ConvertTo-RefSafe $Label)-$($ts.ToString('HHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0, 4))"
    $msgFile = Join-Path $stage 'msg.txt'
    [IO.File]::WriteAllText($msgFile, "archive: $Label`n`nsource: $full`nsaved-by: $Source`nfiles: $($files.Count), skipped: $($skipped.Count), repos: $($res.Repos)`n", [Text.UTF8Encoding]::new($false))
    $commitOut = Join-Path $stage 'commit.txt'
    $ident = @{ GIT_AUTHOR_NAME = 'work-archive'; GIT_AUTHOR_EMAIL = 'work-archive@localhost'; GIT_COMMITTER_NAME = 'work-archive'; GIT_COMMITTER_EMAIL = 'work-archive@localhost' }
    $rc = Invoke-GitFile $Archive "commit-tree $($tree.Trim())" $msgFile $commitOut $ident
    if ($rc -ne 0) { throw "git commit-tree failed (exit $rc)" }
    $commit = ([IO.File]::ReadAllText($commitOut)).Trim()
    & git --git-dir=$Archive update-ref $refName $commit 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git update-ref $refName failed" }
    # Read back: the ref must resolve to the commit and the tree must hold every file we hashed.
    $back = (& git --git-dir=$Archive rev-parse --verify -q $refName 2>$null)
    $count = @(& git --git-dir=$Archive ls-tree -r --name-only $refName 2>$null).Count
    if ($back -ne $commit -or $count -ne $all.Count) { throw "read-back mismatch: ref=$back commit=$commit tree=$count expected=$($all.Count)" }

    $res.Ref = $refName; $res.Commit = $commit; $res.Files = $files.Count; $res.Skipped = $skipped.Count; $res.Ok = $true
    $line = [ordered]@{ at = $ts.ToString('o'); ref = $refName; commit = $commit; source = $full; label = $Label; by = $Source
      files = $files.Count; mb = [math]::Round($res.Bytes / 1MB, 1); skipped = $skipped.Count; repos = $res.Repos; purpose = (($purpose -split "`r?`n")[0]) } | ConvertTo-Json -Compress
    Add-Content -LiteralPath (Join-Path (Split-Path -Parent $Archive) 'index.jsonl') -Value $line -Encoding utf8
  } catch {
    $res.Error = "$($_.Exception.Message) (work-archive.ps1 line $($_.InvocationInfo.ScriptLineNumber))"
  } finally {
    if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
  }
  return $res
}

# Loose objects pile up (one file per blob); pack them so the archive stays one place, not a million.
function Optimize-WorkArchive([string]$Archive) {
  if (-not $Archive) { $Archive = Get-WorkArchivePath }
  if (-not (Test-Path -LiteralPath (Join-Path $Archive 'HEAD'))) { return }
  & git --git-dir=$Archive repack -d -q 2>&1 | Out-Null
  & git --git-dir=$Archive prune-packed 2>&1 | Out-Null
}

if ($Library) { return }
if (-not $Command) { Get-Help $PSCommandPath; exit 2 }
if (-not $Archive) { $Archive = Get-WorkArchivePath }

switch ($Command) {
  'save' {
    if (-not $Path) { Write-Error 'save needs -Path'; exit 2 }
    $r = Save-AgentWork -Path $Path -Label $Label -MaxFileMB $MaxFileMB -Archive $Archive -Source 'work-archive save'
    if (-not $r.Ok) { Write-Error "NOT archived: $($r.Error)"; exit 1 }
    Optimize-WorkArchive $Archive
    "archived $Path -> $($r.Ref) ($($r.Files) files, $($r.Skipped) skipped, $($r.Repos) repo(s))"
    "restore: pwsh -NoProfile -File `"$PSCommandPath`" restore -Ref $($r.Ref) -To <empty dir>"
  }
  'list' {
    $idx = Join-Path (Split-Path -Parent $Archive) 'index.jsonl'
    if (-not (Test-Path -LiteralPath $idx)) { 'archive is empty'; exit 0 }
    Get-Content -LiteralPath $idx | ForEach-Object { $_ | ConvertFrom-Json } |
      Where-Object { -not $Filter -or $_.source -like "*$Filter*" -or $_.label -like "*$Filter*" -or $_.purpose -like "*$Filter*" } |
      ForEach-Object { '{0}  {1,6} files  {2}  <- {3}' -f ([datetime]$_.at).ToString('yyyy-MM-dd HH:mm'), $_.files, $_.ref, $_.source }
  }
  'show' {
    if (-not $Ref) { Write-Error 'show needs -Ref'; exit 2 }
    & git --git-dir=$Archive show --no-patch --format=%B $Ref
    & git --git-dir=$Archive ls-tree -r --name-only $Ref
  }
  'restore' {
    if (-not $Ref -or -not $To) { Write-Error 'restore needs -Ref and -To'; exit 2 }
    if ((Test-Path -LiteralPath $To) -and @(Get-ChildItem -LiteralPath $To -Force).Count -gt 0) { Write-Error "$To is not empty"; exit 2 }
    New-Item -ItemType Directory -Force -Path $To | Out-Null
    $tmpIdx = Join-Path $To '.restore-index'
    $env:GIT_INDEX_FILE = $tmpIdx
    try {
      & git --git-dir=$Archive --work-tree=$To read-tree $Ref
      & git --git-dir=$Archive --work-tree=$To checkout-index -a -f
      if ($LASTEXITCODE -ne 0) { Write-Error 'checkout-index failed'; exit 1 }
    } finally { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $tmpIdx -Force -ErrorAction SilentlyContinue }
    "restored $Ref -> $To"
  }
}
