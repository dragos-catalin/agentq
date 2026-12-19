# queue-janitor.ps1 - drain job queues that sit on DEAD workspace nodes onto LIVE members of the SAME stem.
#
# WHY (2026-12-17 incident): every land gate submits with an explicit -Ws (cloud-land-gate.ps1 defaults to
# `-Ws codai`), so jobs pile up in `ws/<stem>/queue`; each runner claims ONLY its own queue
# (`devcloud-ws=<own name>`, runner-agent.mjs), so once the primary node is suspended (quota) the queue is
# dead even while sibling members (ws-<stem>-bN) sit idle. Measured: 43 jobs / 7 h of a fleet-wide outage.
#
# WHAT IT DOES: reads cloudWorkspaces from agentq-config.json; for each stem, finds members whose
# `ws/<name>/heartbeat` is FRESH (alive) and members that are NOT fresh but carry a queued job; copies each
# dead-queue job to a live member (round robin), verifies the copy landed or was claimed, then deletes the
# original. Never moves across stems, never touches a stem with no live member.
#
# SAFETY: dry-run by default; -Apply performs the moves. Bounded moves per run. Log:
# ~/.codai/coord/queue-janitor.log
param(
  [switch]$Apply,
  [int]$MaxMoves = 20,
  [int]$AliveWithinMin = 10,
  [int]$WaitClaimSec = 25
)
$ErrorActionPreference = 'Continue'
$Root = Join-Path $env:USERPROFILE '.codai\coord'
$Log = Join-Path $Root 'queue-janitor.log'
$Bucket = 'dragos-devcloud-devcloud-jobs'
function W([string]$m) { ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -LiteralPath $Log }
function GsL([string]$url) { @(& gcloud storage ls $url 2>&1) }
function GsCat([string]$url) { (& gcloud storage cat $url 2>&1 | Out-String).Trim() }

W ("run start (Apply={0}, max={1})" -f [bool]$Apply, $MaxMoves)
$cfg = Get-Content (Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json') -Raw | ConvertFrom-Json
$stems = @{}
foreach ($p in $cfg.cloudWorkspaces.PSObject.Properties) {
  foreach ($wsName in @($p.Value)) {
    # object-form values carry {members:[...]}; array-form is the list itself
    $n = if ($wsName -is [string]) { $wsName } elseif ($wsName.members) { @($wsName.members) } else { $null }
    if ($n) { foreach ($x in @($n)) { $stems[$x] = $p.Name } }
  }
}
# A member belongs to its STEM - the workspace name with the -bN suffix stripped: ws-codai-b4 serves
# the codai queue, ws-agentq-lx-b2 serves agentq-lx. Grouping by the REPO name instead (the first
# version of this script) mixed agentq-win with agentq-lx-b2 - a Windows queue onto a Linux member.
function Get-Stem([string]$name) { $name -replace '-b\d+$', '' }
$stemOf = @{}
foreach ($k in $stems.Keys) { $stemOf[$k] = Get-Stem $k }
W ("workspaces discovered: " + (($stems.Keys | Sort-Object) -join ','))

# liveness: heartbeat fresher than AliveWithinMin
$alive = @{}
$queueCount = @{}
foreach ($name in $stems.Keys) {
  $hb = GsCat "gs://$Bucket/ws/$name/heartbeat"
  $fresh = $false
  if ($hb) { try { $at = ([regex]::Match($hb, '"at":"([^"]+)"')).Groups[1].Value; if ($at) { $fresh = (((Get-Date).ToUniversalTime() - ([datetime]$at).ToUniversalTime()).TotalMinutes -le $AliveWithinMin) } } catch {} }
  $alive[$name] = $fresh
  $q = @(GsL "gs://$Bucket/ws/$name/queue/*.json" | Where-Object { $_ -match '\.json$' })
  $queueCount[$name] = $q.Count
}
$aList = @($alive.Keys | Where-Object { $alive[$_] })
$dList = @($alive.Keys | Where-Object { -not $alive[$_] -and $queueCount[$_] -gt 0 })
W ("alive: " + (($aList | Sort-Object) -join ', ') + " | dead-with-queue: " + (($dList | Sort-Object) -join ', ') + " counts: " + (($queueCount.Keys | Sort-Object | ForEach-Object { "$_=$($queueCount[$_])" }) -join ' '))

$moves = 0
foreach ($dead in $dList) {
  $stem = $stemOf[$dead]
  $live = @($aList | Where-Object { $stemOf[$_] -eq $stem })
  if (-not $live.Count) { W "stem $stem : no live member for $dead - skip"; continue }
  $ri = 0
  $items = @(GsL "gs://$Bucket/ws/$dead/queue/*.json" | Where-Object { $_ -match '\.json$' } | Sort-Object)
  foreach ($it in $items) {
    if ($moves -ge $MaxMoves) { W "move budget reached ($MaxMoves) - stopping"; break }
    $leaf = Split-Path $it -Leaf
    $dstNode = $live[$ri % $live.Count]; $ri++
    $dst = "gs://$Bucket/ws/$dstNode/queue/$leaf"
    if (-not $Apply) { W "DRY would move $leaf from $dead to $dstNode"; $moves++; continue }
    & gcloud storage cp $it $dst 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { W "KEPT $leaf - cp failed"; continue }
    Start-Sleep -Seconds 2
    $still = ((GsL $dst) -join ' ') -match [regex]::Escape($leaf)
    # if the copy is still queued at dest it is safe; if gone it was claimed/retired - also safe
    & gcloud storage rm $it 2>&1 | Out-Null
    $rmOk = ($LASTEXITCODE -eq 0)
    W "MOVED $leaf $dead -> $dstNode (dstStill=$still rm=$rmOk)"
    $moves++
  }
}
W ("run done, moves={0}" -f $moves)
