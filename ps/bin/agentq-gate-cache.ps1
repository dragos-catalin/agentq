# agentq-gate-cache.ps1 - a content-addressed record of gate verdicts (ADR 0019). Dot-source it; it only
# defines functions.
#
# WHY. A land ran the SAME gate on the SAME suite inputs three times (2026-12-24, the B1-B6 land, measured):
# pre-gate round 1 on the rebased topic (52 min), round 2 because origin/main had moved - only
# .agentq/state.json, the tracker mirror that commits every ~15 min, which no suite reads - (42 min), then
# the in-queue gate in the land slot (50 min). The land engine had tried to narrow the in-queue gate since
# 2026-12-16 (AGENTQ_GATE_BASE_TREE), but nothing ever read that variable. A suite's verdict depends on
# the files it reads; when those are byte-identical, the earlier verdict is the answer.
#
# KEY. A repo declares the roots its suites read (`gateCacheRoots.<repo>` in agentq-config.json - ps,
# tools and .gitattributes for agentq). The fingerprint is git's own content address of each root at HEAD
# (`git rev-parse HEAD:<root>`) plus the PowerShell and node versions: identical in every checkout of the
# same content (a leased slot, the land slot, a rebased pre-gate), different the moment one byte under a
# root changes. A tree with ANY modified, staged or untracked (non-ignored) path under a root has NO
# fingerprint - its files on disk are not the committed content - so it neither reads nor writes a record.
#
# TRUST. A record says "this exact content passed these suites, here, at that time". A hit is the decision
# install.ps1 already makes with last-green.json for the installed tree. It expires after
# gateCacheTtlHours (default 24): an input outside the roots (the installed axiom, a machine tool) can
# change a verdict, and a day bounds that. A record from the future is ignored. AGENTQ_GATE_NO_CACHE=1
# turns reading and writing off. A repo with no gateCacheRoots has no cache: its gate runs as before.

function Get-AqGateCacheRoots([object]$Cfg, [string]$RepoKey) {
  if (-not ($Cfg -is [Collections.IDictionary]) -or -not $Cfg.Contains('gateCacheRoots')) { return @() }
  $m = $Cfg['gateCacheRoots']
  if (-not ($m -is [Collections.IDictionary]) -or -not $RepoKey -or -not $m.Contains($RepoKey)) { return @() }
  # A root escaping the repo (`..`) or an absolute path is not a root: dropped, never guessed at.
  @(@($m[$RepoKey]) | ForEach-Object { "$_".Trim().Replace('\', '/').Trim('/') } |
      Where-Object { $_ -and $_ -notmatch '(^|/)\.\.(/|$)' -and $_ -notmatch '^[A-Za-z]:' } | Sort-Object -Unique)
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

# The fingerprint of the suite inputs at HEAD, or $null when it cannot be stated exactly (no roots, not a
# git checkout, no HEAD, or any uncommitted/untracked change under a root - see KEY above).
function Get-AqGateFingerprint([string]$RepoRoot, [string[]]$Roots) {
  if (-not $RepoRoot -or -not $Roots -or $Roots.Count -eq 0) { return $null }
  $st = @(& git -C $RepoRoot --no-optional-locks status --porcelain --untracked-files=all -- @Roots 2>$null)
  if ($LASTEXITCODE -ne 0) { return $null }
  if (@($st | Where-Object { "$_".Trim() }).Count -gt 0) { return $null }
  $head = "$(& git -C $RepoRoot rev-parse --verify -q HEAD 2>$null)".Trim()
  if ($LASTEXITCODE -ne 0 -or -not $head) { return $null }
  $parts = [ordered]@{}
  foreach ($r in $Roots) {
    $h = "$(& git -C $RepoRoot rev-parse --verify -q "HEAD:$r" 2>$null)".Trim()
    $parts[$r] = if ($LASTEXITCODE -eq 0 -and $h) { $h } else { 'absent' }
  }
  $node = 'none'
  try { $nv = "$(& node --version 2>$null)".Trim(); if ($LASTEXITCODE -eq 0 -and $nv) { $node = $nv } } catch { $node = 'none' }
  $psver = "$($PSVersionTable.PSVersion)"
  $text = (@($parts.Keys | ForEach-Object { "$_=$($parts[$_])" }) -join ';') + "|psver=$psver|node=$node"
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').Substring(0, 40).ToLowerInvariant() }
  finally { $sha.Dispose() }
  @{ key = $key; roots = $parts; head = $head; psver = $psver; node = $node; text = $text }
}

# Short, human form of a fingerprint for a log line: `ps 1a2b3c4d5e, tools 6f7a8b9c0d`.
function Format-AqGateFingerprint([hashtable]$Fp) {
  if (-not $Fp) { return '' }
  @($Fp.roots.Keys | ForEach-Object { "$_ $("$($Fp.roots[$_])".Substring(0, [Math]::Min(10, "$($Fp.roots[$_])".Length)))" }) -join ', '
}

function Read-AqGateGreen([string]$File) {
  if (-not [IO.File]::Exists($File)) { return $null }
  try { $r = [IO.File]::ReadAllText($File) | ConvertFrom-Json -AsHashtable } catch { return $null }
  if (-not ($r -is [Collections.IDictionary])) { return $null }
  $r
}

# The record for this exact content when it is fresh and covers EVERY suite asked for, else $null.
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

# Record that $Suites passed on this exact content. A fresh record of the SAME content is merged (the union
# passed, each part on this content) and dated by its OLDEST part, so a merge never extends a verdict's life.
function Write-AqGateGreen([string]$RepoKey, [hashtable]$Fp, [string[]]$Suites, [string]$Source, [int]$Sec, [double]$TtlHours = 24) {
  if ($env:AGENTQ_GATE_NO_CACHE -eq '1') { return $false }
  if (-not $Fp -or -not $Fp.key -or -not $Suites -or $Suites.Count -eq 0) { return $false }
  $dir = Get-AqGateCacheDir $RepoKey
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $file = Join-Path $dir "$($Fp.key).json"
  $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($s in $Suites) { if ("$s".Trim()) { [void]$set.Add("$s".Trim()) } }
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
  $rec = [ordered]@{
    key = $Fp.key; at = [DateTimeOffset]::FromUnixTimeSeconds($atUnix).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'); atUnix = $atUnix
    suites = @($set); sources = @($sources); sec = $Sec; head = $Fp.head; roots = $Fp.roots; psver = $Fp.psver; node = $Fp.node
    machine = [Environment]::MachineName
  }
  $tmp = "$file.$PID.tmp"
  [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
  $true
}

# ===== the per-suite result cache (ADR 0019 D3) =========================================================
# WHY. A full run re-ran all ~155 suites after any change, though a change touches the inputs of a few. A suite's
# verdict is recorded under a fingerprint of the files it reads; a later run whose inputs for that suite are
# byte-identical takes the recorded verdict instead of running it. That is the trust the land gate's narrowing has
# placed in the declared input map since 2026-11-26 (a suite whose inputs did not change is skipped), with a
# RECORDED green base instead of an assumed one (the merge-base).
#
# INPUTS of one suite, all as git blob ids at HEAD:
#   - its declared globs (agentq-suite-inputs.ps1). A suite without an entry is NOT cacheable: it always runs.
#   - the GLOBAL inputs (the runner, the config, the map, the gate, this module): a harness change re-runs all.
#   - every repo path its own argv in the run-all table names; a directory stands for everything under it.
#   - .gitattributes (it decides the line endings of every checked-out file).
#   - the dot-source closure of all of the above: `. (Join-Path $PSScriptRoot '<rel>')` code IS the script.
#   - the pwsh and node versions.
# FAIL CLOSED. A dirty tree (a modified, staged or untracked path under the roots) has no fingerprints at all. An
# unmapped suite, a glob this module cannot model or that matches no tracked file (a stale entry), or an argv path
# that is not tracked makes THAT suite uncacheable. A record lives gateCacheTtlHours. AGENTQ_GATE_NO_CACHE=1 or
# AGENTQ_SUITE_NO_CACHE=1 turns reading and writing off. Get-AqSuiteFingerprint needs ConvertFrom-AqGlob, so the
# caller dot-sources agentq-suite-inputs.ps1 too - inside a function when the caller has a $Skip of its own.

function Test-AqSuiteCacheOff { ($env:AGENTQ_GATE_NO_CACHE -eq '1') -or ($env:AGENTQ_SUITE_NO_CACHE -eq '1') }

function Get-AqSuiteCacheDir([string]$RepoKey) {
  $base = if ($env:AGENTQ_GATE_CACHE_DIR) { Join-Path $env:AGENTQ_GATE_CACHE_DIR '_suites' }
  else { Join-Path $(if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }) 'suite-green' }
  Join-Path $base $RepoKey
}

# Every tracked file under the roots at HEAD -> its blob id, read in ONE git call. $null for a dirty tree, no HEAD or
# a failed read: the files on disk are then not the committed content, and nothing may be read or recorded.
function Get-AqTreeBlobs([string]$RepoRoot, [string[]]$Roots) {
  if (-not $RepoRoot -or -not $Roots -or $Roots.Count -eq 0) { return $null }
  $st = @(& git -C $RepoRoot --no-optional-locks status --porcelain --untracked-files=all -- @Roots 2>$null)
  if ($LASTEXITCODE -ne 0) { return $null }
  if (@($st | Where-Object { "$_".Trim() }).Count -gt 0) { return $null }
  $head = "$(& git -C $RepoRoot rev-parse --verify -q HEAD 2>$null)".Trim()
  if ($LASTEXITCODE -ne 0 -or -not $head) { return $null }
  $lines = @(& git -C $RepoRoot -c core.quotepath=off ls-tree -r HEAD -- @Roots 2>$null)
  if ($LASTEXITCODE -ne 0) { return $null }
  $blobs = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $lower = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($l in $lines) {
    # <mode> SP <type> SP <object> TAB <path>
    $tab = $l.IndexOf("`t"); if ($tab -lt 0) { continue }
    $meta = $l.Substring(0, $tab).Split(' ')
    if ($meta.Count -lt 3 -or $meta[1] -ne 'blob') { continue }
    $path = $l.Substring($tab + 1)
    $blobs[$path] = $meta[2]
    $lower[$path.ToLowerInvariant()] = $path
  }
  if ($blobs.Count -eq 0) { return $null }
  @{ head = $head; blobs = $blobs; lower = $lower }
}

# The tracked paths one glob matches (memoised per glob), or $null when the glob cannot be modelled.
function Get-AqGlobPaths([string]$Glob, $Tree, [hashtable]$Memo) {
  if ($Memo.ContainsKey($Glob)) { return , $Memo[$Glob] }
  $rx = ConvertFrom-AqGlob $Glob
  if ($null -eq $rx) { $Memo[$Glob] = $null; return , $null }
  $re = [regex]::new($rx, [Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')
  $hits = [Collections.Generic.List[string]]::new()
  foreach ($p in $Tree.blobs.Keys) { if ($re.IsMatch($p)) { $hits.Add($p) } }
  $arr = $hits.ToArray()
  $Memo[$Glob] = $arr
  , $arr
}

# Add every file a .ps1/.psm1 in $Set dot-sources (`. (Join-Path $PSScriptRoot '<rel>')`, the one form ps/ uses),
# transitively. The text is read from disk: the caller holds a clean tree, so disk is HEAD.
function Add-AqDotSourceClosure([string]$RepoRoot, [hashtable]$Set, $Tree) {
  $rx = [regex]::new("(?m)^\s*\.\s+\(\s*Join-Path\s+\`$PSScriptRoot\s+['""]([^'""]+)['""]\s*\)")
  $queue = [Collections.Generic.Queue[string]]::new()
  foreach ($p in @($Set.Keys)) { $queue.Enqueue($p) }
  while ($queue.Count) {
    $p = $queue.Dequeue()
    if ($p -notmatch '\.psm?1$') { continue }
    $txt = $null
    try { $txt = [IO.File]::ReadAllText((Join-Path $RepoRoot $p)) } catch { continue }
    $dir = if ($p.Contains('/')) { $p.Substring(0, $p.LastIndexOf('/')) } else { '' }
    foreach ($m in $rx.Matches($txt)) {
      $rel = ($m.Groups[1].Value -replace '\\', '/').Trim('/')
      $q = if ($dir) { "$dir/$rel" } else { $rel }
      $actual = $null
      if ($Tree.lower.TryGetValue($q.ToLowerInvariant(), [ref]$actual) -and -not $Set.ContainsKey($actual)) {
        $Set[$actual] = $Tree.blobs[$actual]
        $queue.Enqueue($actual)
      }
    }
  }
}

# The suite environment every fingerprint carries: the pwsh and node versions (one node call per run).
function Get-AqSuiteEnvTag {
  $node = 'none'
  try { $nv = "$(& node --version 2>$null)".Trim(); if ($LASTEXITCODE -eq 0 -and $nv) { $node = $nv } } catch { $node = 'none' }
  "psver=$($PSVersionTable.PSVersion)|node=$node"
}

# The fingerprint of ONE suite's inputs - @{ key; files } - or $null when the suite cannot be cached (see above).
function Get-AqSuiteFingerprint {
  param([string]$Suite, [string[]]$Globs, [string[]]$GlobalGlobs, [string[]]$ArgvPaths, $Tree, [string]$RepoRoot, [string]$EnvTag, [hashtable]$Memo)
  if (-not $Memo) { $Memo = @{} }
  $declared = @($Globs | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
  if (-not $declared.Count -or -not $Tree) { return $null }
  $set = @{}
  foreach ($g in $declared) {
    $hits = Get-AqGlobPaths $g $Tree $Memo
    if ($null -eq $hits -or @($hits).Count -eq 0) { return $null }
    foreach ($p in $hits) { $set[$p] = $Tree.blobs[$p] }
  }
  foreach ($g in @($GlobalGlobs | ForEach-Object { "$_".Trim() } | Where-Object { $_ })) {
    $hits = Get-AqGlobPaths $g $Tree $Memo
    if ($null -eq $hits) { return $null }
    foreach ($p in $hits) { $set[$p] = $Tree.blobs[$p] }
  }
  foreach ($a in @($ArgvPaths | Where-Object { $_ })) {
    $rel = ("$a" -replace '\\', '/').Trim('/')
    $actual = $null
    if ($Tree.lower.TryGetValue($rel.ToLowerInvariant(), [ref]$actual)) { $set[$actual] = $Tree.blobs[$actual]; continue }
    $hits = Get-AqGlobPaths "$rel/**" $Tree $Memo
    if ($null -eq $hits -or @($hits).Count -eq 0) { return $null }
    foreach ($p in $hits) { $set[$p] = $Tree.blobs[$p] }
  }
  $ga = $null
  if ($Tree.lower.TryGetValue('.gitattributes', [ref]$ga)) { $set[$ga] = $Tree.blobs[$ga] }
  Add-AqDotSourceClosure $RepoRoot $set $Tree
  $paths = [string[]]@($set.Keys)
  [Array]::Sort($paths, [StringComparer]::Ordinal)
  $text = "suite=$Suite`n" + ((@($paths | ForEach-Object { "$_=$($set[$_])" })) -join "`n") + "`n$EnvTag"
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').Substring(0, 40).ToLowerInvariant() }
  finally { $sha.Dispose() }
  @{ key = $key; files = $paths.Count }
}

# The record of this suite fingerprint when it is fresh, else $null.
function Find-AqSuiteGreen([string]$RepoKey, [string]$Key, [double]$TtlHours) {
  if ((Test-AqSuiteCacheOff) -or -not $Key) { return $null }
  $r = Read-AqGateGreen (Join-Path (Get-AqSuiteCacheDir $RepoKey) "$Key.json")
  if (-not $r -or "$($r['key'])" -ne $Key) { return $null }
  $atUnix = 0L
  try { $atUnix = [long]$r['atUnix'] } catch { return $null }
  $ageSec = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $atUnix
  if ($atUnix -le 0 -or $ageSec -lt -300 -or $ageSec -gt ($TtlHours * 3600)) { return $null }
  $r
}

# Record that $Suite passed on the inputs $Key names. Only a suite that RAN and passed is ever recorded.
function Write-AqSuiteGreen([string]$RepoKey, [string]$Suite, [string]$Key, [int]$Sec, [string]$Head) {
  if ((Test-AqSuiteCacheOff) -or -not $Key -or -not $Suite) { return $false }
  $dir = Get-AqSuiteCacheDir $RepoKey
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $file = Join-Path $dir "$Key.json"
  $atUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $rec = [ordered]@{ key = $Key; suite = $Suite; at = [DateTimeOffset]::FromUnixTimeSeconds($atUnix).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'); atUnix = $atUnix; sec = $Sec; head = $Head; machine = [Environment]::MachineName }
  $tmp = "$file.$PID.tmp"
  [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
  $true
}