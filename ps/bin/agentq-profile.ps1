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
  # -Check: the regression gate. Writes today's baseline as usual, then compares it with the previous
  # one and exits 1 on a MEASURED regression. It deliberately reads only signals that running the gate
  # itself cannot manufacture:
  #   * `depth` is NOT one of them. Depth is the queue at this instant, and a gate that queues its own
  #     land would make it red every time - the classic "gate that fails for a reason it caused".
  #   * sharing per workspace (a config fact: cloudWorkspaces gained a member on a workspace that
  #     already served others), and
  #   * land hold p90 at or over the floor (`-CheckP90Min`, else config `doctorLandWaitP90Min`, else 5).
  #     p90 is historical (agentq prints "n=.., 3d"), so one slow run cannot flip it.
  # Exit: 0 no regression (or no previous baseline: a first run is not a regression), 1 regression.
  [switch]$Check,
  [double]$CheckP90Min = 0,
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

# The regression verdict, kept PURE so it can be driven from a synthetic pair of baselines instead of
# from whatever this machine happens to look like right now (ps\tests\test-agentq-profile.ps1 extracts
# this function by AST and asserts BOTH directions: a regression must be reported, and an unchanged or
# improved shape must NOT be). `$prev` and `$new` are the parsed baseline objects; returns the findings.
function Compare-ProfileBaseline($prev, $new, [double]$floor = 5.0) {
  $findings = @()
  $pshare = @{}
  foreach ($s in $prev.sharing) { $pshare["$($s.workspace)"] = [int]$s.n }
  foreach ($s in $new.sharing) {
    $pn = if ($pshare.ContainsKey("$($s.workspace)")) { $pshare["$($s.workspace)"] } else { 0 }
    if ([int]$s.n -gt $pn) { $findings += "sharing up: '$($s.workspace)' $pn -> $($s.n) repo(s) [$(($s.repos | Sort-Object) -join ', ')]" }
  }
  foreach ($r in $new.repos) {
    if ([double]$r.p90Min -ge $floor) { $findings += "land hold p90 $($r.p90Min) m >= $floor m on land:$($r.repo) (workspace $($r.workspace), sharing $($r.shareN))" }
  }
  # Plain output, NOT `, $findings`: PowerShell unrolls a collection on return, so a caller that wraps
  # the call in @() gets the real list - and an EMPTY result stays empty (Count 0). The comma operator
  # would preserve an empty array but as a ONE-ELEMENT array holding the empty one, so `@(...).Count`
  # read 1 for "no findings" and the gate would have been red on a healthy fleet.
  $findings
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

# --- the regression gate -------------------------------------------------------------------------
if ($Check) {
  $floor = if ($CheckP90Min -gt 0) { $CheckP90Min }
    elseif ($cfg.ContainsKey('doctorLandWaitP90Min')) { [double]$cfg['doctorLandWaitP90Min'] }
    else { 5.0 }
  $prevFiles = @(Get-ChildItem -LiteralPath $OutDir -Filter 'baseline-*.json' -File -EA 0 |
    Where-Object { $_.Name -ne (Split-Path $file -Leaf) } | Sort-Object LastWriteTime -Desc | Select-Object -First 1)
  if (-not $prevFiles.Count) {
    Write-Output 'agentq-profile -Check: no previous baseline to compare (a first run is not a regression) - pass'
    exit 0
  }
  $pj = Get-Content -LiteralPath $prevFiles[0].FullName -Raw | ConvertFrom-Json
  $findings = @(Compare-ProfileBaseline $pj $baseline $floor)
  Write-Output ("agentq-profile -Check  vs {0}  (floor: p90 >= {1} m, or sharing increased)" -f $prevFiles[0].Name, $floor)
  if ($findings.Count) {
    foreach ($f in $findings) { Write-Output "  FAIL $f" }
    Write-Output "  $($findings.Count) measured regression(s) - chase these, or say in the tracker why the new shape is intended"
    exit 1
  }
  Write-Output '  ok - no measured regression (sharing unchanged, every land p90 below the floor)'
  exit 0
}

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
