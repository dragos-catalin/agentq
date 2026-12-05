# probe-missing-tracked.ps1
# ----------------------------------------------------------------------------------------------
# READ-ONLY, machine-wide probe for "phantom" tracked files.
#
# WHY THIS EXISTS
#   On 2026-12-05, 38 tracked files vanished from the worktree of E:\gh\codai while byte-identical
#   to HEAD, with no commit and no journal event explaining it; a second run found the same class
#   in other repos. Nobody knows how widespread it is. This probe answers that question.
#
# STRICTLY READ-ONLY (part of the contract, not a hope)
#   * The ONLY git verbs used are `git ls-files -z` (reads the index) and `git cat-file -e`
#     (object existence). Both are reads. There is NO write, NO `git status` (which refreshes and
#     rewrites .git\index), NO add/rm/checkout, NO fetch, NO network, NO ref or object creation.
#   * Filesystem access is limited to existence checks and directory LastWriteTimeUtc reads.
#   * Consequence the caller relies on: every configured repo's .git\index stays byte-identical
#     across a run, so the probe can be shown to have mutated nothing.
#
# WHAT IT DOES
#   For every repo in agentq-config.json (property `autosync.repos`) that has a `.git`, it lists
#   the TRACKED paths that are ABSENT from the worktree in one pass (`git ls-files` vs the
#   filesystem; ignored/untracked paths never enter the comparison). For each such path it reports:
#     - the parent directory's age in hours (recent => a live in-progress deletion; old => phantom),
#     - whether the path still exists in HEAD (`git cat-file -e HEAD:<path>`),
#     - a class: `old-phantom` when the parent-dir age >= 6 h, else `live-deletion`.
#
# ENCODING
#   git writes paths as raw UTF-8 bytes. Reading that through PowerShell's console codepage
#   corrupts non-ASCII names (U+00F8 -> U+251C U+2555) and turns files that ARE present into false "missing"
#   hits (measured: 4 mmo sample WAV/MP3 files). So git here is spawned through an explicit
#   Process whose StandardOutputEncoding is UTF-8, and paths round-trip byte-exactly: the same
#   string is used for the filesystem test, the parent-dir lookup and the HEAD lookup.
#
# USAGE
#   pwsh -NoProfile -File probe-missing-tracked.ps1
#   pwsh -NoProfile -File probe-missing-tracked.ps1 -Repo E:\gh\codai,E:\gh\brivio
#   pwsh -NoProfile -File probe-missing-tracked.ps1 -Json
#
# EXIT CODE
#   1  when at least one `old-phantom` was found
#   0  otherwise (including a run with nothing missing)
# ----------------------------------------------------------------------------------------------

[CmdletBinding()]
param(
  # Override the repo list (comma-separated, or an array). Default: agentq-config.json autosync.repos.
  [string[]]$Repo,
  # Emit one JSON object instead of the human report.
  [switch]$Json,
  # A finding whose parent directory has not changed for at least this many hours is `old-phantom`.
  [int]$OldPhantomHours = 6
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
# A native (git) nonzero exit or a normal stderr line is something we inspect ourselves; never let
# the harness turn it into a terminating error.
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }

$CfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $HOME '.copilot\bin\agentq-config.json' }

function Get-ConfigRepos {
  if (-not (Test-Path -LiteralPath $CfgPath)) { return @() }
  try {
    $cfg = Get-Content -LiteralPath $CfgPath -Raw | ConvertFrom-Json
  } catch { return @() }
  $auto = $cfg.PSObject.Properties['autosync']
  if (-not $auto -or -not $auto.Value) { return @() }
  $reposProp = $auto.Value.PSObject.Properties['repos']
  if (-not $reposProp -or -not $reposProp.Value) { return @() }
  return @($reposProp.Value)
}

# Parent directory age, in hours: the time since the directory's own LastWriteTimeUtc. A directory's
# LastWriteTime changes when an entry is added/removed/renamed in it, so a folder whose file was
# just deleted reads as "seconds ago" while a folder untouched for days reads as "days". If the
# immediate parent no longer exists, walk up to the nearest existing ancestor (its timestamp still
# records when the subtree was removed). Returns $null only when no ancestor exists at all.
function Get-DirAgeHours([string]$dir) {
  $d = $dir
  while ($d -and -not [IO.Directory]::Exists($d)) {
    $parent = [IO.Path]::GetDirectoryName($d)
    if ([string]::IsNullOrEmpty($parent) -or $parent -eq $d) { return $null }
    $d = $parent
  }
  if ($d -and [IO.Directory]::Exists($d)) {
    return ((Get-Date).ToUniversalTime() - [IO.Directory]::GetLastWriteTimeUtc($d)).TotalHours
  }
  return $null
}

# Run git.exe read-only and decode its stdout as UTF-8 regardless of the console codepage, so
# non-ASCII paths are exact. stdout and stderr are drained concurrently to avoid a pipe deadlock.
# Returns the exit code and the raw stdout text. No shell, no console, no pager, no prompts.
function Invoke-GitUtf8 {
  param([string]$Repo, [string[]]$GitArgs)
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = 'git.exe'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
  $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
  [void]$psi.ArgumentList.Add('-C'); [void]$psi.ArgumentList.Add($Repo)
  foreach ($a in $GitArgs) { [void]$psi.ArgumentList.Add($a) }
  $psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
  $psi.Environment['GIT_PAGER'] = 'cat'
  $p = [System.Diagnostics.Process]::Start($psi)
  $outTask = $p.StandardOutput.ReadToEndAsync()
  $errTask = $p.StandardError.ReadToEndAsync()
  $p.WaitForExit()
  [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $outTask.Result; StdErr = $errTask.Result }
}

# --- repo list -------------------------------------------------------------------------------
$repos =
  if ($PSBoundParameters.ContainsKey('Repo') -and @($Repo).Count -gt 0) {
    @($Repo | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  } else {
    @(Get-ConfigRepos)
  }
$repos = @($repos | ForEach-Object { $_.TrimEnd('\', '/') } | Where-Object { $_ } | Select-Object -Unique)

# --- scan ------------------------------------------------------------------------------------
$repoResults = New-Object System.Collections.ArrayList
$scanned = 0; $skipped = 0
$totalMissing = 0; $totalOld = 0; $totalLive = 0; $withFindings = 0

foreach ($r in $repos) {
  if (-not (Test-Path -LiteralPath $r)) { $skipped++; continue }
  $gitMark = Join-Path $r '.git'
  if (-not (Test-Path -LiteralPath $gitMark)) { $skipped++; continue }
  $scanned++

  # Tracked paths, one pass, NUL-separated (survives any filename), decoded as UTF-8. Reads the
  # index only. `-z` also disables git's path quoting, so the bytes are the real path bytes.
  $res = Invoke-GitUtf8 -Repo $r -GitArgs @('ls-files', '-z')
  $paths = if ($res.StdOut) { @($res.StdOut -split ([char]0) | Where-Object { $_ }) } else { @() }

  $findings = New-Object System.Collections.ArrayList
  $repoMissing = 0; $repoOld = 0; $repoLive = 0

  foreach ($p in $paths) {
    $full = Join-Path $r ($p -replace '/', '\')
    if ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full)) { continue }

    $repoMissing++
    $parentRel = [IO.Path]::GetDirectoryName($p)
    $parentDir = if ([string]::IsNullOrEmpty($parentRel)) { $r } else { Join-Path $r ($parentRel -replace '/', '\') }
    $ageRaw = Get-DirAgeHours $parentDir
    $ageHours = if ($null -eq $ageRaw) { $null } else { [Math]::Round($ageRaw, 2) }

    # Does the path still exist in HEAD? (read-only object lookup; $p is exact UTF-8)
    $headRes = Invoke-GitUtf8 -Repo $r -GitArgs @('cat-file', '-e', ("HEAD:" + $p))
    $inHead = ($headRes.ExitCode -eq 0)

    $class = if (($null -ne $ageHours) -and ($ageHours -ge $OldPhantomHours)) { 'old-phantom' } else { 'live-deletion' }
    if ($class -eq 'old-phantom') { $repoOld++ } else { $repoLive++ }

    [void]$findings.Add([ordered]@{
        path           = $p
        parentDir      = $parentRel
        parentAgeHours = $ageHours
        inHead         = $inHead
        class          = $class
      })
  }

  if ($repoMissing -gt 0) { $withFindings++ }
  $totalMissing += $repoMissing; $totalOld += $repoOld; $totalLive += $repoLive

  [void]$repoResults.Add([ordered]@{
      repo         = (Split-Path $r -Leaf)
      dir          = $r
      missing      = $repoMissing
      oldPhantom   = $repoOld
      liveDeletion = $repoLive
      findings     = @($findings)
    })
}

# --- report ----------------------------------------------------------------------------------
$now = (Get-Date).ToUniversalTime()
if ($Json) {
  $obj = [ordered]@{
    generatedAt       = $now.ToString('o')
    configPath        = $CfgPath
    oldPhantomHours   = $OldPhantomHours
    reposConfigured   = $repos.Count
    reposScanned      = $scanned
    reposSkipped      = $skipped
    reposWithFindings = $withFindings
    totalMissing      = $totalMissing
    oldPhantom        = $totalOld
    liveDeletion      = $totalLive
    repos             = @($repoResults)
  }
  $obj | ConvertTo-Json -Depth 8
}
else {
  Write-Output '=== probe-missing-tracked (READ-ONLY) ==='
  Write-Output ("generatedAt      : " + $now.ToString('o'))
  Write-Output ("config           : " + $CfgPath)
  Write-Output ("repos configured : " + $repos.Count + "   with .git (scanned): " + $scanned + "   skipped: " + $skipped)
  Write-Output ("old-phantom rule : parent dir unchanged for >= " + $OldPhantomHours + " h")
  Write-Output ''
  foreach ($rr in $repoResults) {
    Write-Output ("{0,-22} missing={1,-6} old-phantom={2,-6} live={3}" -f $rr.repo, $rr.missing, $rr.oldPhantom, $rr.liveDeletion)
  }
  Write-Output ''
  Write-Output ("TOTAL repos scanned=" + $scanned + " with-findings=" + $withFindings + " missing=" + $totalMissing + " old-phantom=" + $totalOld + " live-deletion=" + $totalLive)
}

if ($totalOld -gt 0) { exit 1 } else { exit 0 }
