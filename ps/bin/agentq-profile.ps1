# agentq-profile - measure the fleet: per-repo queue wait, gate cost, workspace sharing, slot use.
# Writes a dated JSON baseline (so two runs can be DIFFED) plus a one-screen summary.
# Read-only: it never takes a ticket, a lease or a lock.
#
#   pwsh -NoProfile -File agentq-profile.ps1                 # summary + baseline into ~/.codai/coord/profile/
#   pwsh -NoProfile -File agentq-profile.ps1 -Compare        # also diff against the newest previous baseline
#   pwsh -NoProfile -File agentq-profile.ps1 -Json           # machine-readable only
param(
  [switch]$Compare,
  [switch]$Json,
  [string]$OutDir = (Join-Path $env:USERPROFILE '.codai\coord\profile')
)

$ErrorActionPreference = 'Continue'
$agentq = Join-Path $PSScriptRoot 'agentq.ps1'
if (-not (Test-Path $agentq)) { $agentq = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1' }
$cfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' }
$cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json -AsHashtable

# --- one status read feeds everything ---
$statusRaw = @(& pwsh -NoProfile -File $agentq status -All 2>&1 | ForEach-Object { "$_" })

function Num([string]$s, [string]$re, [double]$def = -1) {
  $m = [regex]::Match($s, $re); if ($m.Success) { return [double]$m.Groups[1].Value }; return $def
}

# land queue per repo:  "== LAND ETA land:<repo>: depth N (M waiting); holder Xm in; hold p50 A / p90 B"
$land = @{}
foreach ($l in $statusRaw) {
  $m = [regex]::Match($l, 'LAND ETA land:(\S+?):\s+depth\s+(\d+)\s*\((\d+) waiting\);\s*holder\s+([\d.]+)m in;\s*hold p50\s+([\d.]+) / p90\s+([\d.]+)')
  if ($m.Success) {
    $land[$m.Groups[1].Value] = [pscustomobject]@{
      depth = [int]$m.Groups[2].Value; waiting = [int]$m.Groups[3].Value
      holderMin = [double]$m.Groups[4].Value; p50 = [double]$m.Groups[5].Value; p90 = [double]$m.Groups[6].Value
    }
  }
}

# slots / leases per repo (the "== SLOTS" section rows are "  <repo>/<slot> <role> <state> ...")
$slotByRepo = @{}
$ids = @{}
foreach ($l in $statusRaw) {
  $m = [regex]::Match($l, '^\s{0,4}([a-z0-9._-]+)/([a-z0-9._-]+)\s+(task|scratch|pregate|release|land|pinned)\s+(\S+)')
  if ($m.Success) {
    $rp = $m.Groups[1].Value
    if (-not $slotByRepo.ContainsKey($rp)) { $slotByRepo[$rp] = @{ total = 0; stale = 0 } }
    $slotByRepo[$rp].total++
    if ($m.Groups[4].Value -match 'STALE') { $slotByRepo[$rp].stale++ }
  }
}

# workspace sharing
$wsMap = $cfg['cloudWorkspaces']
$share = @{}
foreach ($e in $wsMap.GetEnumerator()) {
  $w = "$($e.Value)"; if (-not $share.ContainsKey($w)) { $share[$w] = @() }; $share[$w] += $e.Key
}
$repoWs = @{}
foreach ($e in $wsMap.GetEnumerator()) { $repoWs[$e.Key] = "$($e.Value)" }

# gate cost per repo (optional, from the last gate log; cheap: newest log per repo dir)
$gateSec = @{}
foreach ($rp in $repoWs.Keys) {
  $roots = @((Join-Path 'E:\gh' $rp), (Join-Path 'E:\gh\frontiers' $rp))
  foreach ($root in $roots) {
    if (-not (Test-Path $root)) { continue }
    $logs = @(Get-ChildItem $root -Recurse -Filter '*.log' -File -EA 0 -Depth 5 |
      Where-Object { $_.FullName -match 'build-logs|gate' } | Sort-Object LastWriteTime -Desc | Select-Object -First 1)
    if ($logs.Count) {
      $txt = Get-Content -LiteralPath $logs[0].FullName -Tail 40 -EA 0 | Out-String
      $sec = Num $txt 'TOTAL sec=([\d.]+)'
      if ($sec -lt 0) { $sec = Num $txt 'BUILD OK\s+([\d.]+)s' }
      if ($sec -ge 0) { $gateSec[$rp] = [math]::Round($sec, 1) }
    }
    break
  }
}

# --- assemble ---
$rows = @()
foreach ($rp in ($repoWs.Keys | Sort-Object)) {
  $w = $repoWs[$rp]
  $l = if ($land.ContainsKey($rp)) { $land[$rp] } else { $null }
  $rows += [pscustomobject]@{
    repo      = $rp
    workspace = $w
    shareN    = @($share[$w]).Count
    landDepth = if ($l) { $l.depth } else { 0 }
    waiting   = if ($l) { $l.waiting } else { 0 }
    holderMin = if ($l) { $l.holderMin } else { 0 }
    p50Min    = if ($l) { $l.p50 } else { 0 }
    p90Min    = if ($l) { $l.p90 } else { 0 }
    slots     = if ($slotByRepo.ContainsKey($rp)) { $slotByRepo[$rp].total } else { 0 }
    stale     = if ($slotByRepo.ContainsKey($rp)) { $slotByRepo[$rp].stale } else { 0 }
    gateSec   = if ($gateSec.ContainsKey($rp)) { $gateSec[$rp] } else { $null }
  }
}

$baseline = [pscustomobject]@{
  at = (Get-Date).ToUniversalTime().ToString('o')
  host = $env:COMPUTERNAME
  config = [pscustomobject]@{
    gateMachineCap = $cfg['gateMachineCap']; landCapacity = $cfg['landCapacity']
    landBatch = ($cfg['landBatch'] | ConvertTo-Json -Compress); landBatchMax = $cfg['landBatchMax']
    landPregateScratchWaitMin = $cfg['landPregateScratchWaitMin']
    pregateSlots = ($cfg['pregateSlots'] | ConvertTo-Json -Compress)
    poolParallel = $cfg['poolParallel']; scratchSlots = $cfg['scratchSlots']
  }
  sharing = $share.GetEnumerator() | ForEach-Object { [pscustomobject]@{ workspace = $_.Key; repos = @($_.Value); n = @($_.Value).Count } }
  repos = $rows
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
$file = Join-Path $OutDir "baseline-$stamp.json"
$baseline | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $file -Encoding utf8

if ($Json) { Get-Content -LiteralPath $file -Raw; exit 0 }

Write-Output ("agentq-profile  {0}  (baseline: {1})" -f (Get-Date -Format 'HH:mm:ss'), $file)
Write-Output ''
Write-Output 'WORKSPACE SHARING (one VM = one runner = one job at a time)'
foreach ($s in ($baseline.sharing | Sort-Object -Property n -Descending)) {
  $flag = if ($s.n -gt 1) { ' <-- SERIALISED' } else { '' }
  Write-Output ("  {0,-16} {1,2} repo(s){2}  {3}" -f $s.workspace, $s.n, $flag, (($s.repos | Sort-Object) -join ', '))
}
Write-Output ''
Write-Output 'PER-REPO: land queue + gate cost (p90 > 10m or depth > 2 is the symptom to chase)'
Write-Output ("  {0,-12} {1,-14} {2,3} {3,5} {4,6} {5,6} {6,6} {7,6} {8,7}" -f 'repo', 'workspace', 'shr', 'depth', 'hold', 'p50', 'p90', 'slots', 'gateS')
foreach ($r in ($rows | Sort-Object -Property p90Min -Descending)) {
  Write-Output ("  {0,-12} {1,-14} {2,3} {3,5} {4,5}m {5,5}m {6,5}m {7,6} {8,7}" -f $r.repo, $r.workspace, $r.shareN, $r.landDepth, $r.holderMin, $r.p50Min, $r.p90Min, $r.slots, $(if ($null -ne $r.gateSec) { $r.gateSec } else { '-' }))
}

# --- diff against the previous baseline ---
if ($Compare) {
  $prev = @(Get-ChildItem -LiteralPath $OutDir -Filter 'baseline-*.json' -File | Where-Object { $_.Name -ne (Split-Path $file -Leaf) } | Sort-Object LastWriteTime -Desc | Select-Object -First 1)
  if ($prev.Count) {
    $pj = Get-Content -LiteralPath $prev[0].FullName -Raw | ConvertFrom-Json
    Write-Output ''
    Write-Output ("DELTA vs {0}" -f $prev[0].Name)
    $pmap = @{}; foreach ($r in $pj.repos) { $pmap[$r.repo] = $r }
    foreach ($r in $rows) {
      if (-not $pmap.ContainsKey($r.repo)) { continue }
      $p = $pmap[$r.repo]
      $dP90 = [math]::Round($r.p90Min - [double]$p.p90Min, 1)
      $dDepth = $r.landDepth - [int]$p.landDepth
      if ($dP90 -ne 0 -or $dDepth -ne 0) { Write-Output ("  {0,-12} p90 {1}->{2}m  depth {3}->{4}" -f $r.repo, $p.p90Min, $r.p90Min, $p.landDepth, $r.landDepth) }
    }
  } else { Write-Output ''; Write-Output 'DELTA: no previous baseline to compare' }
}
