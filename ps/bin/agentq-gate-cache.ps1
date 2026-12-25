# agentq-gate-cache.ps1 - a content-addressed record of gate verdicts (ADR 0019). Dot-source it; it only
# defines functions.
#
# WHY. A land ran the SAME gate on the SAME content three times (2026-12-24, the B1-B6 land, measured):
# pre-gate round 1 on the rebased topic (52 min), round 2 because origin/main had moved - only
# .agentq/state.json, the tracker mirror that commits every ~15 min - (42 min), then the in-queue gate in
# the land slot (50 min). A verdict depends on the content it ran on; when that is byte-identical, the earlier
# verdict is the answer.
#
# KEY (condition a, coordinator ba444d3f 2026-12-25). The fingerprint is the WHOLE repo at HEAD: every
# tracked blob (`git ls-tree -r HEAD`: mode, object id, path) except the paths matched by the repo's
# explicit exclusion globs, `gateCacheExclude.<repo>` in agentq-config.json (agentq: `.agentq/**`, the
# tracker mirror, which no suite reads), plus the exclusion list itself and the PowerShell and node
# versions. Identical in every checkout of the same content (a leased slot, the land slot, a rebased
# pre-gate); different the moment one byte changes anywhere else - ps/, tools/, docs, the README. A tree
# with ANY modified, staged or untracked (non-ignored) path outside the exclusions has NO fingerprint: its
# files on disk are not the committed content, so it neither reads nor writes a record. Ignored paths
# (.gitignore, itself part of the fingerprint) are suite output, not content.
#
# WHO RECORDS (condition b). Only a FULL green run: ps/tests/run-all.ps1 with every suite, or with the
# repo's whole gate list (`-RepoSuites`, nothing skipped). A narrowed run (-Only, -Skip, AGENTQ_TEST_SKIP)
# never records, and ps/devcloud/gate.ps1 never records by itself.
#
# JOURNAL (condition c). Every record (`gate-cache-record`) and every hit a gate passes on
# (`gate-cache-hit`) is a line in agentq's journal, written with agentq's own protocol (same file, same
# mutex). A record that cannot be journaled is not written, and a hit that cannot be journaled is not used.
#
# TRUST. A record says "this exact content passed these suites, here, at that time". It expires after
# gateCacheTtlHours (default 24): an input outside the repo (the installed axiom, a machine tool) can
# change a verdict, and a day bounds that. A record from the future is ignored. AGENTQ_GATE_NO_CACHE=1
# turns reading and writing off. A repo with no gateCacheExclude entry has no cache: its gate runs as before.

# A glob from gateCacheExclude as an anchored, CASE-SENSITIVE regex over a repo-relative '/' path:
# `**/` any directories, `**` anything, `*` within one segment, `?` one character, a trailing '/' a
# directory. $null for a pattern that is empty, absolute or escapes the repo (`..`): it is dropped, so the
# fingerprint covers MORE, never less. Only a literal leading './' is stripped - NOT .TrimStart('./'), which
# trims a character SET and would turn `.agentq/**` into `agentq/**`.
function ConvertTo-AqGateGlobRegex([string]$Glob) {
  $g = "$Glob".Trim().Replace('\', '/')
  if ($g.StartsWith('./')) { $g = $g.Substring(2) }
  if (-not $g -or $g.StartsWith('/') -or $g -match '^[A-Za-z]:' -or $g -match '(^|/)\.\.(/|$)') { return $null }
  if ($g.EndsWith('/')) { $g += '**' }
  $sb = [Text.StringBuilder]::new('^')
  $i = 0
  while ($i -lt $g.Length) {
    $c = $g[$i]
    if ($c -eq '*') {
      if ($i + 1 -lt $g.Length -and $g[$i + 1] -eq '*') {
        if ($i + 2 -lt $g.Length -and $g[$i + 2] -eq '/') { [void]$sb.Append('(?:.*/)?'); $i += 3; continue }
        [void]$sb.Append('.*'); $i += 2; continue
      }
      [void]$sb.Append('[^/]*'); $i++; continue
    }
    if ($c -eq '?') { [void]$sb.Append('[^/]'); $i++; continue }
    [void]$sb.Append([regex]::Escape([string]$c)); $i++
  }
  [void]$sb.Append('$')
  $sb.ToString()
}

# The repo's cache scope: $null when gateCacheExclude has no entry for it (no cache), otherwise
# @{ exclude = the kept patterns; regex = their regexes; dropped = patterns refused }. `[]` is the whole repo.
function Get-AqGateCacheScope([object]$Cfg, [string]$RepoKey) {
  if (-not ($Cfg -is [Collections.IDictionary]) -or -not $Cfg.Contains('gateCacheExclude')) { return $null }
  $m = $Cfg['gateCacheExclude']
  if (-not ($m -is [Collections.IDictionary]) -or -not $RepoKey -or -not $m.Contains($RepoKey)) { return $null }
  $keep = @(); $rx = @(); $dropped = @()
  foreach ($p in @($m[$RepoKey])) {
    $s = "$p".Trim()
    if (-not $s) { continue }
    $r = ConvertTo-AqGateGlobRegex $s
    if ($r) { $keep += $s; $rx += $r } else { $dropped += $s }
  }
  @{ exclude = @($keep); regex = @($rx); dropped = @($dropped) }
}

function Format-AqGateExclude([hashtable]$Scope) {
  if (-not $Scope -or @($Scope.exclude).Count -eq 0) { return 'the whole repo (no exclusions)' }
  "the whole repo except $(@($Scope.exclude) -join ', ')"
}

function Test-AqGateExcluded([string]$Path, [string[]]$Regex) {
  foreach ($r in $Regex) { if ($r -and [regex]::IsMatch($Path, $r)) { return $true } }
  $false
}

function Get-AqGateCacheTtlHours([object]$Cfg) {
  if ($Cfg -is [Collections.IDictionary] -and $Cfg.Contains('gateCacheTtlHours')) {
    try { $v = [double]$Cfg['gateCacheTtlHours']; if ($v -ge 0) { return $v } } catch { }
  }
  24.0
}

function Get-AqGateCacheDir([string]$RepoKey) {
  $base = if ($env:AGENTQ_GATE_CACHE_DIR) { $env:AGENTQ_GATE_CACHE_DIR }
  else { Join-Path $(if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }) 'gate-green' }
  Join-Path $base $RepoKey
}

# The fingerprint of the content at HEAD (see KEY above), or $null when it cannot be stated exactly: no
# scope, not a git checkout, no HEAD, an unreadable listing, or any modified/staged/untracked path outside
# the exclusions.
function Get-AqGateFingerprint([string]$RepoRoot, [hashtable]$Scope) {
  if (-not $RepoRoot -or -not $Scope) { return $null }
  $rx = @($Scope.regex)
  # Dirt: porcelain v1 with -z, so a path is never quoted or split. A rename or copy entry carries its
  # SOURCE as the next NUL field, and both paths are judged: a rename out of the exclusions adds content,
  # one into them removes content. Only ASCII is compared ('/', '.', the pattern literals), so the console
  # code page cannot move a path across the boundary.
  $st = @(& git -C $RepoRoot --no-optional-locks status --porcelain=v1 -z --untracked-files=all 2>$null)
  if ($LASTEXITCODE -ne 0) { return $null }
  $fields = ($st -join "`n") -split "`0"
  for ($i = 0; $i -lt $fields.Count; $i++) {
    $f = $fields[$i]
    if ($f.Length -lt 4) { continue }
    $xy = $f.Substring(0, 2)
    $paths = @($f.Substring(3))
    if ($xy -match '[RC]' -and $i + 1 -lt $fields.Count) { $i++; $paths += $fields[$i] }
    foreach ($p in $paths) { if (-not (Test-AqGateExcluded $p $rx)) { return $null } }
  }
  $head = "$(& git -C $RepoRoot rev-parse --verify -q HEAD 2>$null)".Trim()
  if ($LASTEXITCODE -ne 0 -or -not $head) { return $null }
  # The content: every tracked entry at HEAD. core.quotePath=true keeps the listing pure ASCII (a special
  # path is C-quoted), so the text - and the key - is the same in every process whatever its code page. The
  # exclusions are matched on the path without its quotes; an escape never contains '/'.
  $ls = @(& git -C $RepoRoot -c core.quotePath=true ls-tree -r --full-tree HEAD 2>$null)
  if ($LASTEXITCODE -ne 0) { return $null }
  $kept = [Collections.Generic.List[string]]::new()
  $excluded = 0
  foreach ($l in $ls) {
    $tab = "$l".IndexOf("`t")
    if ($tab -lt 0) { return $null }
    $path = "$l".Substring($tab + 1)
    $bare = if ($path.Length -ge 2 -and $path.StartsWith('"') -and $path.EndsWith('"')) { $path.Substring(1, $path.Length - 2) } else { $path }
    if (Test-AqGateExcluded $bare $rx) { $excluded++; continue }
    $kept.Add("$l")
  }
  $node = 'none'
  try { $nv = "$(& node --version 2>$null)".Trim(); if ($LASTEXITCODE -eq 0 -and $nv) { $node = $nv } } catch { $node = 'none' }
  $psver = "$($PSVersionTable.PSVersion)"
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $treeHash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($kept -join "`n")))).Replace('-', '').ToLowerInvariant()
    $text = "content=$treeHash|files=$($kept.Count)|exclude=$(@($Scope.exclude) -join ',')|psver=$psver|node=$node"
    $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').Substring(0, 40).ToLowerInvariant()
  } finally { $sha.Dispose() }
  @{ key = $key; head = $head; content = $treeHash; files = $kept.Count; excluded = $excluded; exclude = @($Scope.exclude); psver = $psver; node = $node; text = $text }
}

# Short, human form of a fingerprint for a log line.
function Format-AqGateFingerprint([hashtable]$Fp) {
  if (-not $Fp) { return '' }
  $ex = if (@($Fp.exclude).Count) { ", $($Fp.excluded) excluded by $(@($Fp.exclude) -join ', ')" } else { '' }
  "key $("$($Fp.key)".Substring(0, [Math]::Min(10, "$($Fp.key)".Length))): $($Fp.files) files at $("$($Fp.head)".Substring(0, [Math]::Min(10, "$($Fp.head)".Length)))$ex"
}

# agentq's journal, resolved exactly as agentq.ps1 does ($SysRoot/journal.jsonl; a repo journal under
# journal.d in a multi-user system store).
function Get-AqJournalPath([string]$RepoKey) {
  $root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path (Join-Path $HOME '.codai') 'coord' }
  $sys = if ($env:AGENTQ_SYSTEM_HOME) { $env:AGENTQ_SYSTEM_HOME } elseif (-not $IsWindows -and -not $env:AGENTQ_HOME -and (Test-Path -LiteralPath '/var/lib/agentq/system.json')) { '/var/lib/agentq' } else { $root }
  if ($sys -ne $root -and $RepoKey) {
    $f = Join-Path (Join-Path $sys 'journal.d') (($RepoKey.ToLowerInvariant() -replace '[^a-z0-9._-]', '_') + '.jsonl')
    if (Test-Path -LiteralPath $f) { return $f }
  }
  Join-Path $sys 'journal.jsonl'
}

# Append one event with agentq's journal protocol (Write-Journal in agentq.ps1: the same mutex name, UTF-8
# without BOM, bounded retries). $true only when the line is on disk. The session is AGENTQ_SESSION (a land
# exports its own) or `gate-cache`; no chat is stamped, because a wrong chat is worse than none.
function Write-AqGateCacheEvent([hashtable]$Event) {
  try {
    $e = [ordered]@{}
    foreach ($k in $Event.Keys) { $e[$k] = $Event[$k] }
    $e['ts'] = [DateTime]::UtcNow.ToString('o')
    if (-not $e.Contains('session')) { $e['session'] = if ($env:AGENTQ_SESSION) { "$env:AGENTQ_SESSION" } else { 'gate-cache' } }
    $e['pid'] = $PID
    $line = ($e | ConvertTo-Json -Compress -Depth 6)
    $path = Get-AqJournalPath "$($e['repo'])"
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $m = $null; $got = $false
    try { $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })") } catch { $m = $null }
    if ($m) { try { $got = $m.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $got = $true } catch { $got = $false } }
    try {
      $enc = [Text.UTF8Encoding]::new($false)
      for ($i = 1; $i -le 25; $i++) {
        try { [IO.File]::AppendAllText($path, $line + "`n", $enc); return $true } catch { Start-Sleep -Milliseconds ([Math]::Min(25 * $i, 200)) }
      }
      return $false
    } finally { if ($m) { if ($got) { try { $m.ReleaseMutex() } catch { } }; $m.Dispose() } }
  } catch { return $false }
}

function Read-AqGateGreen([string]$File) {
  if (-not [IO.File]::Exists($File)) { return $null }
  try { $r = [IO.File]::ReadAllText($File) | ConvertFrom-Json -AsHashtable } catch { return $null }
  if (-not ($r -is [Collections.IDictionary])) { return $null }
  $r
}

# The record for this exact content when it is fresh and covers EVERY suite asked for, else $null. A pure
# lookup: the caller that PASSES on it journals the hit (Write-AqGateCacheEvent) and must not pass unjournaled.
function Find-AqGateGreen([string]$RepoKey, [hashtable]$Fp, [string[]]$Suites, [double]$TtlHours) {
  if ($env:AGENTQ_GATE_NO_CACHE -eq '1') { return $null }
  if (-not $Fp -or -not $Fp.key -or -not $Suites -or $Suites.Count -eq 0) { return $null }
  $r = Read-AqGateGreen (Join-Path (Get-AqGateCacheDir $RepoKey) "$($Fp.key).json")
  if (-not $r -or "$($r['key'])" -ne $Fp.key) { return $null }
  $atUnix = 0L
  try { $atUnix = [long]$r['atUnix'] } catch { return $null }
  $ageSec = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $atUnix
  if ($atUnix -le 0 -or $ageSec -lt -300 -or $ageSec -gt ($TtlHours * 3600)) { return $null }
  $have = @{}
  foreach ($s in @($r['suites'])) { $have["$s".Trim().ToLowerInvariant()] = $true }
  foreach ($s in $Suites) { if (-not $have.ContainsKey("$s".Trim().ToLowerInvariant())) { return $null } }
  $r
}

# Record that $Suites passed on this exact content - called by a FULL green run only (condition b). The
# journal line comes FIRST: a record that is not on the journal is never written (condition c). A fresh
# record of the SAME content is merged (the union passed, each part on this content) and dated by its OLDEST
# part, so a merge never extends a verdict's life.
function Write-AqGateGreen([string]$RepoKey, [hashtable]$Fp, [string[]]$Suites, [string]$Source, [int]$Sec, [double]$TtlHours = 24) {
  if ($env:AGENTQ_GATE_NO_CACHE -eq '1') { return $false }
  if (-not $Fp -or -not $Fp.key -or -not $Suites -or $Suites.Count -eq 0) { return $false }
  $dir = Get-AqGateCacheDir $RepoKey
  $file = Join-Path $dir "$($Fp.key).json"
  $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($s in $Suites) { if ("$s".Trim()) { [void]$set.Add("$s".Trim()) } }
  $ran = $set.Count
  $atUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $sources = @($Source)
  $old = Read-AqGateGreen $file
  if ($old -and "$($old['key'])" -eq $Fp.key) {
    $oldAt = 0L; try { $oldAt = [long]$old['atUnix'] } catch { $oldAt = 0L }
    $oldAge = $atUnix - $oldAt
    if ($oldAt -gt 0 -and $oldAge -ge -300 -and $oldAge -le ($TtlHours * 3600)) {
      foreach ($s in @($old['suites'])) { if ("$s".Trim()) { [void]$set.Add("$s".Trim()) } }
      $atUnix = [Math]::Min($atUnix, $oldAt)
      $sources = @(@($old['sources']) + $Source | Where-Object { $_ } | Select-Object -Unique -Last 8)
    }
  }
  $journaled = Write-AqGateCacheEvent @{ event = 'gate-cache-record'; resource = "gate-cache:$RepoKey"; repo = $RepoKey; key = $Fp.key; head = $Fp.head; files = $Fp.files; exclude = @($Fp.exclude); suites = $ran; source = $Source; sec = $Sec }
  if (-not $journaled) { return $false }
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $rec = [ordered]@{
    key = $Fp.key; at = [DateTimeOffset]::FromUnixTimeSeconds($atUnix).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'); atUnix = $atUnix
    suites = @($set); sources = @($sources); sec = $Sec; head = $Fp.head; content = $Fp.content; files = $Fp.files; excluded = $Fp.excluded
    exclude = @($Fp.exclude); psver = $Fp.psver; node = $Fp.node; machine = [Environment]::MachineName
  }
  $tmp = "$file.$PID.tmp"
  [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
  $true
}
