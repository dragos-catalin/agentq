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
