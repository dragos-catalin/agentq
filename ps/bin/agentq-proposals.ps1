# agentq-proposals - TRIAGE the trust-surface proposal queue (owner 2026-11-29: "proposals must not
# queue"). An agent can FILE a proposal at <queue>\<ulid>.proposal.json but cannot retire one, so the
# queue only grows and a later proposal that corrects an earlier one is invisible - applying a
# superseded proposal is a regression. This tool lets the queue be read, de-duplicated and DISPOSED.
#
#   agentq-proposals.ps1 [list]      [-Queue <dir>] [-Json]
#   agentq-proposals.ps1 stale       [-Days N] [-Queue <dir>] [-Json]      (default N = 7)
#   agentq-proposals.ps1 dupes       [-Queue <dir>] [-Json]
#   agentq-proposals.ps1 disposition -Id <ulid> -State <state> -By <id> [-Note x] [-Update] [-Queue <dir>]
#   agentq-proposals.ps1 verify      [-Queue <dir>] [-Json]
#   agentq-proposals.ps1 help
#
# States: always-superseded | superseded-by | applied | not-needed
#
# READ-ONLY except `disposition`, which writes ONE SIDECAR <queue>\<ulid>.disposition.json NEXT TO the
# proposal. A proposal file is never opened for writing, renamed or deleted - it is the owner's record.
# A disposition is idempotent: rewriting it replaces the record but keeps `at` from the first write
# (pass -Update to stamp `at` afresh).
#
# Queue: -Queue <dir>, else $env:AGENTQ_PROPOSALS_DIR, else $HOME\.copilot\rules\proposals.
# Exit:  0 ok, 1 `verify` found a problem, 2 usage / missing target. No verb exits 1 for a read.
[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Position = 0)][string]$Verb = 'list',
  [string]$Queue = '',
  [int]$Days = 7,
  [string]$Id = '',
  [string]$State = '',
  [string]$By = '',
  [string]$Note = '',
  [switch]$Json,
  [switch]$Update,
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)
$ErrorActionPreference = 'Stop'
$PropSuffix = '.proposal.json'
$DispSuffix = '.disposition.json'
$ValidStates = @('always-superseded', 'superseded-by', 'applied', 'not-needed')

# ---- helpers -----------------------------------------------------------------------------------------
function As-Date([string]$s) {
  if (-not $s) { return $null }
  $s = $s.Trim()
  if (-not $s) { return $null }
  try { return [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) } catch { return $null }
}
function NormKey([string]$s) {
  if (-not $s) { return '' }
  $t = $s.ToLowerInvariant()
  $t = [regex]::Replace($t, '[^a-z0-9]+', ' ')
  return $t.Trim()
}
function OneLine([string]$s, [int]$max = 110) {
  if (-not $s) { return '' }
  $t = [regex]::Replace($s, '\s+', ' ').Trim()
  if ($t.Length -gt $max) { return $t.Substring(0, $max - 3) + '...' }
  return $t
}
function Trunc([string]$s, [int]$n) {
  if ($null -eq $s) { return '' }
  if ($s.Length -gt $n) { return $s.Substring(0, [Math]::Max(1, $n - 3)) + '...' }
  return $s
}
function Now-Iso { (Get-Date).ToUniversalTime().ToString('o') }

function Get-ProposalFiles([string]$dir) {
  if (-not [IO.Directory]::Exists($dir)) { return @() }
  @([IO.Directory]::EnumerateFiles($dir, '*.json') | Where-Object { $_.EndsWith($PropSuffix, [StringComparison]::OrdinalIgnoreCase) })
}
function Get-DispositionFiles([string]$dir) {
  if (-not [IO.Directory]::Exists($dir)) { return @() }
  @([IO.Directory]::EnumerateFiles($dir, '*.json') | Where-Object { $_.EndsWith($DispSuffix, [StringComparison]::OrdinalIgnoreCase) })
}
function Get-ProposalPath([string]$dir, [string]$id) { Join-Path $dir ($id + $PropSuffix) }
function Get-DispositionPath([string]$dir, [string]$id) { Join-Path $dir ($id + $DispSuffix) }

# The disposition sidecar for one proposal, or $null. Never writes.
function Read-DispositionFile([string]$side) {
  if (-not [IO.File]::Exists($side)) { return $null }
  try {
    $d = ([IO.File]::ReadAllText($side) | ConvertFrom-Json)
    return [pscustomobject][ordered]@{ state = "$($d.state)"; by = "$($d.by)"; at = "$($d.at)"; note = "$($d.note)"; file = $side }
  } catch {
    return [pscustomobject][ordered]@{ state = '<unparseable>'; by = ''; at = ''; note = $_.Exception.Message; file = $side }
  }
}

function Read-Proposal([string]$file) {
  $name = [IO.Path]::GetFileName($file)
  $id = $name.Substring(0, $name.Length - $PropSuffix.Length)
  $raw = $null; $parse = $null
  try { $raw = [IO.File]::ReadAllText($file) } catch { $parse = "cannot read: $($_.Exception.Message)" }
  $obj = $null
  if (-not $parse) { try { $obj = ($raw | ConvertFrom-Json) } catch { $parse = $_.Exception.Message } }
  $rule = ''; $reasonRaw = ''; $by = ''; $createdAt = $null
  if ($obj) {
    if ($obj.PSObject.Properties['rule']) { $rule = "$($obj.rule)" }
    if ($obj.PSObject.Properties['reason']) { $reasonRaw = "$($obj.reason)" }
    if ($obj.PSObject.Properties['created_by']) { $by = "$($obj.created_by)" }
    if ($obj.PSObject.Properties['created_at']) { $createdAt = As-Date "$($obj.created_at)" }
  }
  if (-not $createdAt) {
    try { $createdAt = [IO.File]::GetLastWriteTimeUtc($file) } catch { $createdAt = [datetime]::UtcNow }
  }
  $age = (([datetime]::UtcNow) - $createdAt.ToUniversalTime()).TotalDays
  if ($age -lt 0) { $age = 0 }
  $dir = [IO.Path]::GetDirectoryName($file)
  [pscustomobject][ordered]@{
    id          = $id
    rule        = $rule
    reasonRaw   = $reasonRaw
    reason      = (OneLine $reasonRaw 110)
    createdBy   = $by
    createdAt   = $createdAt.ToUniversalTime().ToString('o')
    ageDays     = [math]::Round($age, 3)
    normKey     = ((NormKey $rule) + ' || ' + (NormKey $reasonRaw))
    disposition = (Read-DispositionFile (Get-DispositionPath $dir $id))
    file        = $file
    parseError  = $parse
  }
}
function Get-QueueItems([string]$dir) {
  if (-not [IO.Directory]::Exists($dir)) { return @() }
  @(Get-ProposalFiles $dir | ForEach-Object { Read-Proposal $_ })
}
# PowerShell unwraps a single-element array to the element and turns $null into nothing: normalise so
# `@($x).Count` is never 1-for-empty and never 1-for-a-single-object by accident.
function To-ItemArray($x) { @(@($x) | Where-Object { $null -ne $_ }) }
function To-Public($it) {
  [ordered]@{
    id          = $it.id
    ageDays     = $it.ageDays
    rule        = $it.rule
    reason      = $it.reason
    createdBy   = $it.createdBy
    createdAt   = $it.createdAt
    disposition = $(if ($it.disposition) { [ordered]@{ state = $it.disposition.state; by = $it.disposition.by; at = $it.disposition.at; note = $it.disposition.note } } else { $null })
    parseError  = $it.parseError
  }
}
function Get-DupeGroups($items) {
  $map = [ordered]@{}
  foreach ($it in $items) {
    $k = $it.normKey
    if (-not $map.Contains($k)) { $map[$k] = [System.Collections.Generic.List[object]]::new() }
    $map[$k].Add($it)
  }
  $groups = @()
  foreach ($k in $map.Keys) {
    if ($map[$k].Count -gt 1) {
      $members = @($map[$k] | Sort-Object { [datetime]$_.createdAt })
      $groups += [pscustomobject][ordered]@{ key = $k; count = $members.Count; oldest = $members[0].createdAt; members = $members }
    }
  }
  @($groups | Sort-Object { [datetime]$_.oldest })
}

# ---- output ------------------------------------------------------------------------------------------
function Emit-ListJson($items, [string]$dir, $extra) {
  $items = To-ItemArray $items
  $doc = [ordered]@{ at = (Now-Iso); queue = $dir; count = $items.Count; proposals = @($items | ForEach-Object { To-Public $_ }) }
  if ($extra) { foreach ($k in $extra.Keys) { $doc[$k] = $extra[$k] } }
  $doc | ConvertTo-Json -Depth 6 -Compress
}
function Emit-ListText($items, [string]$dir, [string]$title) {
  $items = To-ItemArray $items
  $withDispo = @($items | Where-Object { $_.disposition } | Where-Object { $_.disposition.state -ne '<unparseable>' }).Count
  "$title $dir"
  ('  {0} proposal(s), {1} with a disposition' -f $items.Count, $withDispo)
  if ($items.Count -eq 0) { '  (queue empty)'; return }
  ('  {0,-32} {1,6}  {2,-26} {3,-46} {4,-16} {5}' -f 'ID', 'AGE(d)', 'RULE', 'REASON', 'BY', 'DISPO')
  foreach ($it in ($items | Sort-Object -Property ageDays -Descending)) {
    $dispo = $(if ($it.disposition) { $it.disposition.state } else { '-' })
    ('  {0,-32} {1,6:N2}  {2,-26} {3,-46} {4,-16} {5}' -f (Trunc $it.id 32), [double]$it.ageDays, (Trunc $it.rule 26), (Trunc $it.reason 46), (Trunc $it.createdBy 16), (Trunc $dispo 24))
  }
}
function Show-List($items, [string]$dir, [bool]$asJson, [string]$title, $extra) {
  if ($asJson) { Emit-ListJson $items $dir $extra; return }
  Emit-ListText $items $dir $title
}
function Show-Dupes($items, [string]$dir, [bool]$asJson) {
  $groups = @(Get-DupeGroups $items)
  if ($asJson) {
    [ordered]@{
      at     = (Now-Iso)
      queue  = $dir
      groups = @($groups | ForEach-Object { [ordered]@{ key = $_.key; count = $_.count; ids = @($_.members | ForEach-Object { $_.id }); members = @($_.members | ForEach-Object { [ordered]@{ id = $_.id; createdAt = $_.createdAt; reason = $_.reason } }) } })
    } | ConvertTo-Json -Depth 6 -Compress
    return
  }
  "DUPES $dir - $($groups.Count) group(s) with more than one member"
  if ($groups.Count -eq 0) { '  (no duplicates)'; return }
  $n = 0
  foreach ($g in $groups) {
    $n++
    "[G$n] $($g.count) member(s)  key=" + (Trunc $g.key 110)
    foreach ($m in $g.members) {
      ('      {0,-32} {1}  {2}' -f $m.id, ([datetime]$m.createdAt).ToString('yyyy-MM-dd'), (Trunc $m.reason 70))
    }
  }
}

# ---- verify ------------------------------------------------------------------------------------------
function Invoke-Verify([string]$dir, [bool]$asJson) {
  $problems = [System.Collections.Generic.List[string]]::new()
  $warnings = [System.Collections.Generic.List[string]]::new()
  $info = [System.Collections.Generic.List[string]]::new()
  if (-not [IO.Directory]::Exists($dir)) { $problems.Add("queue directory does not exist: $dir") }
  $files = @(Get-ProposalFiles $dir)
  $before = @{}
  foreach ($f in $files) { try { $before[$f] = [IO.File]::GetLastWriteTimeUtc($f).Ticks } catch { } }
  $items = @(Get-QueueItems $dir)
  foreach ($b in @($items | Where-Object { $_.parseError })) { $warnings.Add("proposal does not parse: $($b.id) ($($b.parseError))") }

  $propIds = @{}
  foreach ($it in $items) { $propIds[$it.id] = $true }
  $sideFiles = @(Get-DispositionFiles $dir)
  $okCount = 0; $badCount = 0
  foreach ($sf in $sideFiles) {
    $nm = [IO.Path]::GetFileName($sf)
    $sid = $nm.Substring(0, $nm.Length - $DispSuffix.Length)
    $err = $null
    try {
      $d = ([IO.File]::ReadAllText($sf) | ConvertFrom-Json)
      foreach ($k in 'id', 'state', 'by', 'at') {
        if (-not $d.PSObject.Properties[$k] -or "$($d.PSObject.Properties[$k].Value)" -eq '') { $err = "missing '$k'"; break }
      }
    } catch { $err = $_.Exception.Message }
    if ($err) { $badCount++; $problems.Add("disposition sidecar invalid: $nm ($err)") }
    else {
      $okCount++
      if (-not $propIds.ContainsKey($sid)) { $warnings.Add("orphan disposition sidecar (no proposal): $nm") }
    }
  }

  $changed = [System.Collections.Generic.List[string]]::new()
  foreach ($f in $files) {
    $now = $null; try { $now = [IO.File]::GetLastWriteTimeUtc($f).Ticks } catch { }
    if ($before.ContainsKey($f) -and $now -ne $before[$f]) { $changed.Add([IO.Path]::GetFileName($f)) }
  }
  if ($changed.Count) { $problems.Add("this tool modified $($changed.Count) proposal file(s): $($changed -join ', ')") }

  $today = (Get-Date).Date
  $todayN = @($files | Where-Object { (Get-Item -LiteralPath $_).LastWriteTime -ge $today }).Count
  $info.Add("proposal files: $($files.Count)")
  $info.Add("disposition sidecars: $okCount ok, $badCount invalid")
  $info.Add("proposal files modified during this run: $($changed.Count)")
  $info.Add("proposal files touched today (by anyone): $todayN")

  $pass = ($problems.Count -eq 0)
  if ($asJson) {
    Write-Host ([ordered]@{ at = (Now-Iso); queue = $dir; pass = $pass; proposals = $files.Count; sidecars = [ordered]@{ ok = $okCount; invalid = $badCount }; problems = @($problems); warnings = @($warnings); info = @($info) } | ConvertTo-Json -Depth 6 -Compress)
    return $pass
  }
  Write-Host "agentq-proposals verify  $(Now-Iso)  queue: $dir"
  foreach ($i in $info) { Write-Host "  - $i" }
  foreach ($w in $warnings) { Write-Host "  warn: $w" }
  foreach ($p in $problems) { Write-Host "  FAIL: $p" }
  if ($pass) { Write-Host 'PASS' } else { Write-Host 'FAIL' }
  return $pass
}

# ---- help --------------------------------------------------------------------------------------------
function Show-Help {
  @'
agentq-proposals - triage the proposal queue (~/.copilot/rules/proposals)

  agentq-proposals.ps1 [list]      [-Queue <dir>] [-Json]
  agentq-proposals.ps1 stale       [-Days N] [-Queue <dir>] [-Json]
  agentq-proposals.ps1 dupes       [-Queue <dir>] [-Json]
  agentq-proposals.ps1 disposition -Id <ulid> -State <state> -By <id> [-Note x] [-Update] [-Queue <dir>]
  agentq-proposals.ps1 verify      [-Queue <dir>] [-Json]

  list   every proposal: id, age(days), rule, one-line reason, author, disposition.
  stale  only proposals older than N days (default 7; -Days 0 = all).
  dupes  groups of proposals with the same normalised rule+reason, oldest first.
  disposition  record a verdict in the sidecar <id>.disposition.json (the proposal file
               is never touched). States: always-superseded | superseded-by | applied | not-needed.
  verify  self-check: queue readable, every sidecar parses, no proposal modified by this tool.

Exit: 0 ok, 1 verify found a problem, 2 usage / missing target.
'@
}

# ---- main --------------------------------------------------------------------------------------------
if ($Rest -and $Rest.Count) { [Console]::Error.WriteLine("agentq-proposals: unexpected argument(s): $($Rest -join ' ')"); exit 2 }
if (-not $Queue) { $Queue = $(if ($env:AGENTQ_PROPOSALS_DIR) { $env:AGENTQ_PROPOSALS_DIR } else { Join-Path $HOME '.copilot\rules\proposals' }) }
$Queue = [IO.Path]::GetFullPath($Queue)
$v = "$Verb".ToLowerInvariant()

switch ($v) {
  'list' {
    Show-List (Get-QueueItems $Queue) $Queue ([bool]$Json) 'QUEUE' $null
    exit 0
  }
  'stale' {
    $items = @(Get-QueueItems $Queue)
    $sel = @($items | Where-Object { ($Days -le 0) -or ($_.ageDays -ge $Days) })
    Show-List $sel $Queue ([bool]$Json) "STALE (>= $Days day(s))" ([ordered]@{ days = $Days; total = $items.Count })
    exit 0
  }
  'dupes' {
    Show-Dupes (Get-QueueItems $Queue) $Queue ([bool]$Json)
    exit 0
  }
  'disposition' {
    if (-not $Id) { [Console]::Error.WriteLine('agentq-proposals disposition: -Id <ulid> is required'); exit 2 }
    if (-not $State) { [Console]::Error.WriteLine("agentq-proposals disposition: -State is required (valid: $($ValidStates -join '|'))"); exit 2 }
    if ($ValidStates -notcontains $State) { [Console]::Error.WriteLine("agentq-proposals disposition: unknown -State '$State' (valid: $($ValidStates -join '|'))"); exit 2 }
    if (-not $By) { [Console]::Error.WriteLine('agentq-proposals disposition: -By <id> is required'); exit 2 }
    $pf = Get-ProposalPath $Queue $Id
    if (-not [IO.File]::Exists($pf)) { [Console]::Error.WriteLine("agentq-proposals disposition: no such proposal: $Id$PropSuffix in $Queue"); exit 2 }
    $side = Get-DispositionPath $Queue $Id
    $at = (Now-Iso)
    if ([IO.File]::Exists($side) -and -not $Update) {
      try { $prev = ([IO.File]::ReadAllText($side) | ConvertFrom-Json); if ($prev.PSObject.Properties['at'] -and "$($prev.at)") { $at = "$($prev.at)" } } catch { }
    }
    $doc = [ordered]@{ id = $Id; state = $State; by = $By; note = $Note; at = $at }
    $jsonText = ($doc | ConvertTo-Json -Depth 6)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $tmp = "$side.tmp$PID"
    [IO.File]::WriteAllText($tmp, ($jsonText + "`n"), $utf8)
    Move-Item -LiteralPath $tmp -Destination $side -Force
    "disposition recorded: $Id -> $State by $By (at $at)"
    exit 0
  }
  'verify' {
    $pass = Invoke-Verify $Queue ([bool]$Json)
    if ($pass) { exit 0 } else { exit 1 }
  }
  'help' { Show-Help; exit 0 }
  '-h' { Show-Help; exit 0 }
  '--help' { Show-Help; exit 0 }
  '-?' { Show-Help; exit 0 }
  default {
    [Console]::Error.WriteLine("agentq-proposals: unknown verb '$Verb'")
    [Console]::Error.WriteLine("  verbs: list, stale, dupes, disposition, verify, help  (try: agentq-proposals help)")
    exit 2
  }
}
